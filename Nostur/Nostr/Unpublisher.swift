//
//  Unpublisher.swift
//  Nostur
//
//  Created by Fabian Lachman on 10/02/2023.
//

import Foundation
import CoreData
import UIKit
import NostrEssentials

/**
 Publish events after 9 seconds, gives time to undo before sending. (accidental likes etc)
 also immediately publishes all when app goes to background
 
 To publish:
 let cancellationId = up.publish(nEvent)
 event.liked = true
 
 To cancel:
 if cancellationId != nil && up.cancel(cancellationId) {
 event.liked = false
 }
 
 */
class Unpublisher {
    
    enum type {
        case other
        case contactList
    }
    
    static let publishDelay: TimeInterval = 9
    var timer: Timer?
    var queue: [Unpublished] = []
    @MainActor private var preparingReactions: [UUID: Task<Void, Never>] = [:]
    
    static let shared = Unpublisher()
    
    private init() {
        self.timer = Timer.scheduledTimer(timeInterval: 3, target: self, selector: #selector(onNextTick), userInfo: nil, repeats: true)
        self.timer?.tolerance = 1.0
        NotificationCenter.default.addObserver(self, selector: #selector(appMovedToBackground), name: UIApplication.willResignActiveNotification, object: nil)
    }
    
    // Removes any existing ofType from the queue, before adding this one
    // For example after rapid follow/unfollow, creates new clEvents, only publish the last one
    // Also, we can have multiple of same type from different accounts, so check if pubkey is the same too before removing
    func publishLast(_ nEvent: NEvent, ofType: Unpublisher.type, removals: FollowingStore.Removals = .init(), savedEdit: FollowingStore.SavedEdit? = nil) -> UUID {
        queue.removeAll(where: { $0.type == ofType && nEvent.publicKey == $0.nEvent.publicKey })
        let cancellationId = UUID()
        queue.append(Unpublished(type: ofType, cancellationId: cancellationId, nEvent: nEvent, createdAt: Date.now, removals: removals, savedEdit: savedEdit))
        return cancellationId
    }
    
    @MainActor
    func queuedContactList(of pubkey: String) -> NEvent? {
        queue.last { $0.type == .contactList && $0.nEvent.publicKey == pubkey }?.nEvent
    }

    func publish(_ nEvent: NEvent, cancellationId: UUID? = nil, lockToThisRelay: RelayData? = nil) -> UUID {
        // if an event with the same id is already in the queue, replace it and reset the timer
        if queue.first(where: { $0.nEvent.id == nEvent.id }) != nil {
            queue = queue.filter { $0.nEvent.id != nEvent.id } // remove existing
            
#if DEBUG
            L.og.info("Going to publish event.id after 9 sec: \(nEvent.id) - replaced existing event in queue")
#endif
            let cancellationId = cancellationId ?? UUID()
            
            // add the new event
            queue.append(Unpublished(type:.other, cancellationId: cancellationId, nEvent: nEvent, createdAt: Date.now, lockToThisRelay: lockToThisRelay))
            return cancellationId
        }
        
#if DEBUG
        L.og.info("Going to publish event.id after 9 sec: \(nEvent.id)")
#endif
        let cancellationId = cancellationId ?? UUID()
        queue.append(Unpublished(type:.other, cancellationId: cancellationId, nEvent: nEvent, createdAt: Date.now, lockToThisRelay: lockToThisRelay))
        return cancellationId
    }
    
    func publishNow(_ nEvent: NEvent, skipDB: Bool = false, lockToThisRelay: RelayData? = nil) {
        sendToRelays(nEvent, skipDB: skipDB, lockToThisRelay: lockToThisRelay)
    }

    func publishPreparedPost(_ event: NEvent, lockToThisRelay: RelayData?, pendingID: String?,
                             onDispatched: @escaping @MainActor () -> Void) {
        sendToRelays(event, lockToThisRelay: lockToThisRelay, clearComposerDraft: false,
                     pendingProofPostID: pendingID, onDispatched: onDispatched)
    }

    @MainActor
    func prepareReaction(_ event: NEvent, target: Int, account: CloudAccount, cancellationId: UUID,
                         onFailure: @escaping () -> Void) {
        preparingReactions[cancellationId] = Task { @MainActor in
            do {
                let mined = try await PostProofOfWork.mine(event, target: target)
                let signed = try await signPreparedEvent(mined, account: account)
                guard preparingReactions.removeValue(forKey: cancellationId) != nil else { return }
                _ = publish(signed, cancellationId: cancellationId)
            } catch {
                guard preparingReactions.removeValue(forKey: cancellationId) != nil else { return }
                onFailure()
            }
        }
    }

    @MainActor
    func cancelPreparingReaction(_ id: UUID) -> Bool {
        guard let task = preparingReactions.removeValue(forKey: id) else { return false }
        task.cancel()
        return true
    }
    
    func cancel(_ cancellationId: UUID, eventId: String? = nil) -> Bool {
        let beforeCount = queue.count
        queue.removeAll {
            $0.cancellationId == cancellationId
                || (eventId != nil && $0.nEvent.id == eventId)
        }
        return beforeCount != queue.count
    }
    
    @MainActor
    private func readyToSend(_ item: Unpublished) -> Bool {
        guard item.type == .contactList else { return true }
        return item.savedEdit == nil && FollowingGuardian.shared.followingStore.canSend(item.nEvent)
    }

    // Keep the item cancellable while checking disk. Timer, background and
    // Send Now must all claim the same queue entry exactly once.
    @MainActor private var checking = Set<UUID>()

    @MainActor
    private func checkProtected(_ item: Unpublished) {
        guard item.savedEdit != nil, checking.insert(item.cancellationId).inserted else { return }
        Task { @MainActor in
            defer { checking.remove(item.cancellationId) }
            await dispatchProtected(item) { event in
                self.handoffContactList(event)
                FollowingGuardian.shared.followingStore.dispatched(event)
            }
        }
    }

    // No suspension between the final check and relay handoff. Do not put
    // an unapproved replacement in the event cache while checking storage.
    @MainActor
    func handoffContactList(_ event: NEvent) {
        publishNow(event, skipDB: true)
        let context = bg()
        context.perform {
            let stored = Event.fetchEvent(id: event.id, context: context) ?? Event.saveEvent(event: event, context: context)
            stored.flags = "sent"
            stored.cancellationId = nil
            DataProvider.shared().saveToDiskNow(.bgContext)
        }
        sendNotification(.publishingEvent, event.id)
    }

    @MainActor
    func dispatchProtected(_ item: Unpublished, deliver: (NEvent) -> Void) async {
        guard item.type == .contactList, let saved = item.savedEdit else { return }
        let event = item.nEvent
        let key = event.publicKey
        let store = FollowingGuardian.shared.followingStore
        func stillQueued() -> Bool {
            saved.reviewIsCurrent(owner: key, store: store) && queue.contains { $0.cancellationId == item.cancellationId && $0.nEvent.id == event.id &&
                $0.savedEdit?.revision == saved.revision }
        }
        guard stillQueued(), store.canSend(event) else { return }
        do { try await saved.writer.verify(saved.revision, owner: key, row: saved.row) }
        catch {
            guard stillQueued() else { return }
            // Ordinary Follow/Unfollow already matches CloudAccount. CloudKit
            // history must not drop that signed kind 3.
            if !saved.ordinary {
                queue.removeAll { $0.cancellationId == item.cancellationId }
                return
            }
        }
        guard stillQueued(), store.canSend(event),
              let account = AccountsState.shared.accounts.first(where: { !$0.isDeleted && $0.publicKey == key }),
              LegacyFollowingRow(account) == saved.row else { return }
        queue.removeAll { $0.cancellationId == item.cancellationId }
        deliver(event)
    }

    @MainActor
    func sendNow(_ cancellationId: UUID, eventId: String? = nil) -> Bool {
        guard let queued = queue.first(where: {
            $0.cancellationId == cancellationId
                || (eventId != nil && $0.nEvent.id == eventId)
        }) else { return false }

        if queued.savedEdit != nil { checkProtected(queued); return true }
        guard readyToSend(queued) else { return false }
        queue.removeAll { $0.nEvent.id == queued.nEvent.id }
        sendToRelays(queued.nEvent, lockToThisRelay: queued.lockToThisRelay)
        return true
    }
    
    @MainActor @objc func onNextTick(notification: NSNotification) {
        guard !queue.isEmpty else { return }
        
        let now = Date()
        let due = queue.filter { $0.isDue(at: now) }
        due.forEach { checkProtected($0) }
        due.filter { readyToSend($0) }
            .forEach({ [weak self] item in
                self?.sendToRelays(item.nEvent, lockToThisRelay: item.lockToThisRelay)
                self?.queue.removeAll { q in
                    q.cancellationId == item.cancellationId
                }
            })
    }
    
    @MainActor @objc func appMovedToBackground(notification: NSNotification) {
        guard !queue.isEmpty else { return }
        queue.forEach { checkProtected($0) }
        let ready = queue.filter { readyToSend($0) }
        let sending = Set(ready.map(\.cancellationId))
        queue.removeAll { sending.contains($0.cancellationId) }
        ready.forEach { sendToRelays($0.nEvent, lockToThisRelay: $0.lockToThisRelay) }
        
        // lets also save context here...
#if DEBUG
        L.og.debug("DataProvider.shared().saveToDisk() from Unpublisher.appMovedToBackground ")
#endif
        DataProvider.shared().saveToDisk()
    }
    
    private func sendToRelays(_ nEvent: NEvent, skipDB: Bool = false, lockToThisRelay: RelayData? = nil,
                              clearComposerDraft: Bool = true, pendingProofPostID: String? = nil,
                              onDispatched: (@MainActor () -> Void)? = nil) {
        // Polls in the Undo queue are signed but have not been sent.
        if nEvent.kind == .poll { PollArchive.remember(nEvent) }
        if nEvent.kind == .nwcRequest {
#if DEBUG
            L.og.debug("⚡️ Sending .nwcRequest to NWC relay")
#endif
            ConnectionPool.shared.sendMessage(
                NosturClientMessage(
                    clientMessage: NostrEssentials.ClientMessage(type: .REQ),
                    onlyForNWCRelay: true,
                    relayType: .READ,
                    message: nEvent.wrappedEventJson()
                ),
                accountPubkey: nEvent.publicKey
            )
            return
        }
        
        if skipDB {
            ConnectionPool.shared.sendMessage(
                NosturClientMessage(
                    clientMessage: NostrEssentials.ClientMessage(type: .EVENT, event: nEvent.toNostrEssentialsEvent()),
                    relayType: .WRITE,
                    nEvent: nEvent
                ),
                relays: lockToThisRelay != nil ? Set([lockToThisRelay!]) : [],
                accountPubkey: nEvent.publicKey
            )
            return
        }

        let bgContext = bg()
        
        // Always save event first
        // Save or update event
        
        bgContext.perform { 
            if let dbEvent = Event.fetchEvent(id: nEvent.id, context: bgContext) {
                // We already have it in db
                if let pendingProofPostID {
                    self.presentPublishedProofPost(dbEvent, replacing: pendingProofPostID)
                }
                
                DispatchQueue.main.async {
                    sendNotification(.publishingEvent, nEvent.id) // to remove 'undo send' from view
                    
                    // Clear draft
                    if clearComposerDraft && Set([.textNote, .picture, .shortVoiceMessage, .shortVoiceMessageComment, .shortVideos, .comment, .poll]).contains(nEvent.kind) {
                        Drafts.shared.draft = ""
                        Drafts.shared.restoreDraft = ""
                    }
                }
                
                ConnectionPool.shared.sendMessage(
                    NosturClientMessage(
                        clientMessage: NostrEssentials.ClientMessage(type: .EVENT, event: nEvent.toNostrEssentialsEvent()),
                        relayType: .WRITE,
                        nEvent: nEvent
                    ),
                    relays: lockToThisRelay != nil ? Set([lockToThisRelay!]) : [],
                    accountPubkey: nEvent.publicKey
                )
                
                dbEvent.flags = "sent"
                dbEvent.cancellationId = nil
                ViewUpdates.shared.updateNRPost.send(dbEvent)
            }
            else {
                // Event not in db yet
                let savedEvent = Event.saveEvent(event: nEvent, context: bgContext)
                if let pendingProofPostID {
                    self.presentPublishedProofPost(savedEvent, replacing: pendingProofPostID)
                }
                
                // UPDATE THINGS THAT THIS EVENT RELATES TO. LIKES CACHE ETC (REACTIONS)
                if nEvent.kind == .reaction {
                    Event.updateReactionTo(savedEvent, context: bgContext)
                    
                    let reactionEventId = nEvent.id
                    let reactionContent = nEvent.content
                    let reactionPublicKey = nEvent.publicKey
                    Task { @MainActor in
                        if let accountCache = accountCache(), accountCache.pubkey == reactionPublicKey {
                            accountCache.addReaction(reactionEventId, reactionType: reactionContent)
                        }
                    }
                }
                
                if ([1,1111,1222,1244,6,20,22,1068,9802,30023,34235,34236].contains(savedEvent.kind)) {
                    // Extract plain scalar values from managed object while on bg thread
                    let savedKind = savedEvent.kind
                    let savedPubkey = savedEvent.pubkey
                    let savedFirstQuoteId = savedEvent.firstQuoteId
                    let savedReplyToId = savedEvent.replyToId
                    DispatchQueue.main.async {
                        if let singleRelay = lockToThisRelay {
                            sendNotification(.newSingleRelayPostSaved, (savedEvent, singleRelay))
                        }
                        else {
                            sendNotification(.newPostSaved, savedEvent)
                        }
                    }
                    Task { @MainActor in
                        if savedKind == 6 {
                            if let accountCache = accountCache(), accountCache.pubkey == savedPubkey, let firstquoteId = savedFirstQuoteId {
                                accountCache.addReposted(firstquoteId)
                            }
                        }
                        else if Set([1,1111,1244]).contains(savedKind) {
                            if let accountCache = accountCache(), accountCache.pubkey == savedPubkey, let replyToId = savedReplyToId {
                                accountCache.addRepliedTo(replyToId)
                            }
                        }
                    }
                }
                DispatchQueue.main.async {
                    sendNotification(.publishingEvent, nEvent.id) // to remove 'undo send' from view
                    // Clear draft
                    if clearComposerDraft && Set([.textNote, .picture, .shortVoiceMessage, .shortVoiceMessageComment, .shortVideos, .poll]).contains(nEvent.kind) {
                        Drafts.shared.draft = ""
                        Drafts.shared.restoreDraft = ""
                    }
                }
                
                ConnectionPool.shared.sendMessage(
                    NosturClientMessage(
                        clientMessage: NostrEssentials.ClientMessage(type: .EVENT, event: nEvent.toNostrEssentialsEvent()),
                        relayType: .WRITE,
                        nEvent: nEvent
                    ),
                    relays: lockToThisRelay != nil ? Set([lockToThisRelay!]) : [],
                    accountPubkey: nEvent.publicKey
                )
                savedEvent.flags = "sent"
                DataProvider.shared().saveToDiskNow(.bgContext)
            }
            if nEvent.kind == .contactList {
                Task { @MainActor in FollowingGuardian.shared.followingStore.dispatched(nEvent) }
            }
            if let onDispatched {
                DispatchQueue.main.async { onDispatched() }
            }
        }
    }

    /// Called on the background context before the normal new-post notification is queued.
    private func presentPublishedProofPost(_ event: Event, replacing pendingID: String) {
        event.flags = "sent"
        let post = NRPost(event: event, withRepliesCount: true, feedRowID: pendingID)
        let publication = PublishedProofPost(pendingID: pendingID, post: post)
        DispatchQueue.main.async {
            sendNotification(.publishedProofPost, publication)
        }
    }
}

extension Unpublisher {
    struct Unpublished {
        var type: Unpublisher.type
        var cancellationId: UUID
        var nEvent: NEvent
        var createdAt: Date

        // Coalesce rapid edits, but don't wait out the post undo window.
        func isDue(at now: Date) -> Bool {
            let delay = type == .contactList && savedEdit != nil ? 1 : Unpublisher.publishDelay
            return now.timeIntervalSince(createdAt) >= delay
        }

        var lockToThisRelay: RelayData?
        var removals = FollowingStore.Removals()
        var savedEdit: FollowingStore.SavedEdit?
    }
}
