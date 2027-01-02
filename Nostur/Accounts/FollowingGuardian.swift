//
//  FollowingGuardian.swift
//  Nostur
//
//  Created by Fabian Lachman on 02/04/2023.
//

import UIKit
import Combine
import CoreData

// The following guardian, watches for any changes in your contact list
// If contacts are reduced (by another (broken) client) it can ask you to restore
// It also adds new followers you added through other clients

class FollowingGuardian: ObservableObject {
    
    let followingStore = FollowingStore()
    @MainActor @Published var changeReviews: [String: FollowingRecoveryHistory.Reconciliation] = [:]
    @Published var unreadWipe: Set<String> = []
    @Published var wipeNotices: [String: WipeNotice] = [:]
    private var announcedWipe: [String: UUID] = [:]
    private var settledWipeEvents: [String: String] = [:]

    struct WipeNotice: Equatable {
        enum Kind { case ignored, restored, accepted }
        var kind: Kind
        var people: [String]
        var unread: Bool
    }
    @Published var didReceiveContactListThisSession = false

    // The account that didReceiveContactListThisSession belongs to
    var accountPubkey: String?

    // Tests replace it
    var showAlert: @MainActor (ContactListAlert) -> Void = { $0.show() }

    // Set when every relay answered that this account has no contact list (kind 3).
    // It only enables the Follow button. startContactList asks the relays again.
    @Published private(set) var pubkeyWithoutContactList: String?
    private var contactListSearchPubkey: String?
    @MainActor private var retrySearch: Task<Void, Never>?
    @MainActor private var session = UUID()

    // Keep only the requested direction, never a stale list or a view callback.
    // After an account switch or restart only an explicit Retry can apply it.
    @MainActor @Published private(set) var waiting: [String: [String: Bool]] = [:]
    @MainActor @Published var signingRetries: [String: @MainActor () -> Void] = [:]
    @MainActor @Published var needsFollowRefresh: Set<String> = []
    @MainActor private var retries: [String: Task<Void, Never>] = [:]

    static let shared = FollowingGuardian()
    
    var subscriptions = Set<AnyCancellable>()
    var checkForNewTimer:Timer?
    
    init() {
#if DEBUG
        if ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PREVIEWS"] == "1" {
            return
        }
#endif
        listenForAccountChanged()
    }
    
    @MainActor private var lastRefresh: (owner: String, time: TimeInterval)?

    // Restoring feed subscriptions does not request the owner's kind 3.
    @MainActor
    func refreshOwnList() {
        let owner = AccountsState.shared.activeAccountPublicKey
        guard owner == accountPubkey, !owner.isEmpty, owner != GUEST_ACCOUNT_PUBKEY,
              AccountsState.shared.loggedInAccount?.account.isFullAccount == true else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if let lastRefresh, lastRefresh.owner == owner, now - lastRefresh.time < 5 { return }
        lastRefresh = (owner, now)
        req(RM.getAuthorContactsList(pubkey: owner, subscriptionId: "RM.getAuthorContactsList"), accountPubkey: owner)
    }

    func checkForUpdatedContactList() {
        guard !AccountsState.shared.activeAccountPublicKey.isEmpty else { return }
#if DEBUG
        L.og.info("FollowingGuardian: Checking for updated contact list")
#endif
        req(RM.getAuthorContactsList(pubkey: AccountsState.shared.activeAccountPublicKey, subscriptionId: "RM.getAuthorContactsList"))
        req(RM.getUserMetadata(pubkey: AccountsState.shared.activeAccountPublicKey, subscriptionId: "RM.getUserMetadata"))
    }
    
    func listenForAccountChanged() {
        receiveNotification(.activeAccountChanged)
            .debounce(for: .seconds(1), scheduler: RunLoop.main)
            .sink { notification in
                let account = notification.object as! CloudAccount
                guard account.isFullAccount else { return }
#if DEBUG
                L.user.debug("Fetch kind 0 and 3, after .activeAccountChanged")
#endif
                req(RM.getAuthorContactsList(pubkey: account.publicKey, subscriptionId: "RM.getAuthorContactsList"))
                req(RM.getUserMetadata(pubkey: AccountsState.shared.activeAccountPublicKey, subscriptionId: "RM.getUserMetadata"))
            }
            .store(in: &subscriptions)
    }
    
    #if DEBUG
    // Isolated startup tests only. Never replace a live review or cancel an edit.
    @MainActor
    fileprivate func stillMatches(_ candidate: CloudFollowingStorage.StartupReview, on account: CloudAccount) -> Bool {
        let key = candidate.owner
        let rows = AccountsState.shared.accounts.filter { !$0.isDeleted && $0.publicKey == key }
        return rows.count == 1 && rows.first === account && account.isFullAccount
            && AccountsState.shared.activeAccountPublicKey == key && accountPubkey == key
            && didReceiveContactListThisSession && followingStore.latest[key]?.id == candidate.eventID
            && followingStore.signing[key] == nil && Unpublisher.shared.queuedContactList(of: key) == nil
            && LegacyFollowingRow(account) == candidate.row
    }

    @MainActor
    fileprivate func holdStartupReview(_ candidate: CloudFollowingStorage.StartupReview, on account: CloudAccount) {
        if let existing = followingStore.reviews[candidate.owner], existing.startup == nil { return }
        guard stillMatches(candidate, on: account) else { return }
        if followingStore.reviews[candidate.owner]?.startup == candidate { return }
        holdForReview(candidate.missing, key: candidate.owner)
        followingStore.reviews[candidate.owner]?.startup = candidate
    }
    #endif

    @MainActor
    func resolve(_ review: RemovedPubkeys, on account: CloudAccount, action: ReviewAction) {
        #if DEBUG
        if review.startup != nil || followingStore.awaitingStartup(account.publicKey) {
            followingStore.startupChecks[account.publicKey]?.resolve(review, on: account, action: action, guardian: self)
            return
        }
        #endif
        if followingStore.usesPrimary(account.publicKey) { applyResolution(review, on: account, action: action); return }
        if followingStore.resolveReview(review, on: account, action: action, guardian: self) { return }
        applyResolution(review, on: account, action: action)
    }

    @MainActor
    func applyResolution(_ review: RemovedPubkeys, on account: CloudAccount, action: ReviewAction) {
        let key = account.publicKey
        guard key == review.accountPubkey, key == AccountsState.shared.activeAccountPublicKey,
              followingStore.reviews[key]?.id == review.id else { return }
        #if DEBUG
        if let candidate = followingStore.reviews[key]?.startup {
            guard stillMatches(candidate, on: account), candidate.missing == review.pubkeys else { return }
            if action == .restore { account.followingHashtags.formUnion(candidate.hashtags) }
        }
        #endif
        followingStore.reviews[key] = nil
        if followingStore.usesPrimary(key) {
            let previous = account.displayedFollows
            var people = previous.people
            if action == .remove { people.subtract(review.pubkeys) }
            if action == .restore { people.formUnion(review.earlierRemovals.subtracting(previous.silent)) }
            let target = FollowingStore.Snapshot(key: key, people: people, silent: previous.silent, hashtags: previous.hashtags)
            followingStore.acceptPrimary(target, on: account, origin: .guardian)
            if action == .restore { account.publishNewContactList(restoring: true) }
            if account.managedObjectContext === DataProvider.shared().viewContext { DataProvider.shared().saveToDiskNow(.viewContext) }
            return
        }
        switch action {
        case .remove: removeFollowing(review.pubkeys, on: account)
        case .restore, .ignore:
            restoreFollowing(on: account, removed: review.pubkeys, republish: action == .restore)
        }
    }

    enum ReviewAction { case remove, restore, ignore }

    @MainActor
    private func followNewContacts(added: Set<String>, account: CloudAccount) {
        guard !added.isEmpty else { return }
        account.objectWillChange.send()
        
        // In one step, because each write copies the full list
        account.followingPubkeys.formUnion(added)

        let changedPubkey = account.publicKey
        let context = bg()
        context.perform {
            for pubkey in added {
                let contact = Contact.fetchByPubkey(pubkey, context: context)
                if let contact {
                    contact.couldBeImposter = 0
                    contact.similarToPubkey = nil
                }
                else {
                    let newContact = Contact.instance(of: pubkey)
                    newContact.couldBeImposter = 0
                    newContact.similarToPubkey = nil
                }
            }
            
            Task { @MainActor in
                DataProvider.shared().saveToDiskNow()
                guard let loggedInAccount = AccountsState.shared.loggedInAccount, loggedInAccount.pubkey == changedPubkey else { return }
                loggedInAccount.reloadFollows()
            }
        }
    }
    
    @MainActor
    private func followTags(_ tags: [String], account: CloudAccount) {
        guard !tags.isEmpty else { return }
        account.objectWillChange.send()
        let normalized = Set(tags.map { $0.lowercased().trimmingCharacters(in: .whitespacesAndNewlines) })
        if !normalized.isSubset(of: account.followingHashtags) {
            account.followingHashtags.formUnion(normalized)
        }
    }
    
    @MainActor
    func restoreFollowing(on account: CloudAccount, removed: Set<String>, republish: Bool = true) {
        guard account.publicKey == AccountsState.shared.activeAccountPublicKey else { return }
        let additions = removed.subtracting(account.privateFollowingPubkeys).subtracting(account.followingPubkeys)
        followNewContacts(added: additions, account: account)
        followingStore.record(account, origin: .guardian)
        if republish { account.publishNewContactList(restoring: true) }
        DataProvider.shared().saveToDiskNow(.viewContext)
    }

    @MainActor
    func removeFollowing(_ pubkeys: Set<String>, on account: CloudAccount) {
        guard account.publicKey == AccountsState.shared.activeAccountPublicKey else { return }
        let previous = FollowingStore.Snapshot(account)
        account.followingPubkeys.subtract(pubkeys)
        followingStore.record(account, origin: .guardian, previous: previous)
        AccountsState.shared.loggedInAccount?.reloadFollows()
        DataProvider.shared().saveToDiskNow()
    }
}

// MARK: - When is a contact list loaded?

// The app saves each list that a relay sends. A saved list counts as loaded only after our follows have it,
// because the next list that we publish replaces it.
extension FollowingGuardian {

    @MainActor
    func reconcileCloud(_ account: CloudAccount, checked: Bool = false) {
        if followingStore.usesPrimary(account.publicKey) { return }
        if !checked, followingStore.checkChangedMirror(account) { return }
        let missing = followingStore.reconcileCloud(account)
        guard !missing.isEmpty else { return }
        let key = account.publicKey
        let allMissing = missing.union(followingStore.reviews[key]?.pubkeys ?? [])
        holdForReview(allMissing, key: key)
        announceWipeIfNeeded(on: account)
    }

    @MainActor
    func reviewLegacyReplacement(_ event: NEvent, on account: CloudAccount, missing: Set<String>, hashtags: Set<String>) {
        if isSettledWipe(event) { return }
        let key = account.publicKey
        let previous = followingStore.latest[key]
        account.followingPubkeys.formUnion(missing)
        account.followingHashtags.formUnion(hashtags)
        if account.managedObjectContext === DataProvider.shared().viewContext {
            DataProvider.shared().saveToDiskNow(.viewContext)
        }
        followingStore.latest[key] = event
        holdForReview(missing, key: key)
        followingStore.merged(account)
        followingStore.record(account, origin: .cloud)
        if key == accountPubkey {
            didReceiveContactListThisSession = true
            if let la = AccountsState.shared.loggedInAccount, la.account === account {
                la.refreshDerivedFollows()
                la.finishLoadingFollowingList()
            }
            assessRemoval(on: account, after: previous)
            announceWipeIfNeeded(on: account)
        }
    }

    @MainActor
    private func assessRemoval(on account: CloudAccount, after previous: NEvent?) {
        applyOrdinaryRemoval(on: account, after: previous)
    }

    // Ordinary removals apply immediately. Wipe protection still holds a
    // catastrophic list, but Notifications no longer asks to Accept or Restore.
    @MainActor
    func applyOrdinaryRemoval(on account: CloudAccount, after previous: NEvent? = nil) {
        let key = account.publicKey
        guard let review = followingStore.reviews[key],
              AccountsState.shared.activeAccountPublicKey == key,
              followingStore.publicationBatches[key] == nil else { return }
        let incoming = account.displayedFollows.people.subtracting(review.pubkeys)
        do {
            try FollowingRemovalPolicy.check(before: account.displayedFollows.people, incoming: incoming,
                                              earlier: review.earlierRemovals, baseline: nil)
        } catch {
            return
        }
        // A signed ordinary removal must update this device even when
        // CloudFollowingList/Revision cannot resolve the review.
        applyResolution(review, on: account, action: .remove)
        if !followingStore.usesPrimary(key), let writer = followingStore.ordinaryWriter(for: account) {
            Task { @MainActor in
                _ = try? await writer.acceptOrdinaryRow(owner: account.publicKey, row: LegacyFollowingRow(account))
            }
        }
    }

    @MainActor
    func announceWipeIfNeeded(on account: CloudAccount) {
        let key = account.publicKey
        guard let review = followingStore.reviews[key],
              AccountsState.shared.activeAccountPublicKey == key else { return }
        if let latest = followingStore.latest[key], isSettledWipe(latest) { return }
        let incoming = account.displayedFollows.people.subtracting(review.pubkeys)
        do {
            try FollowingRemovalPolicy.check(before: account.displayedFollows.people, incoming: incoming,
                                              earlier: review.earlierRemovals, baseline: nil)
            return
        } catch {
            guard announcedWipe[key] != review.id else { return }
            announcedWipe[key] = review.id
            let count = review.pubkeys.count
            showAlert(.wipe(count: count, restore: {
                guard self.followingStore.reviews[key]?.id == review.id else { return }
                self.restoreWipedList(on: account)
            }, unfollow: {
                guard self.followingStore.reviews[key]?.id == review.id else { return }
                self.acceptWipedList(on: account)
            }, ignore: {
                guard self.followingStore.reviews[key]?.id == review.id else { return }
                self.ignoreWipedList(on: account)
            }))
        }
    }

    @MainActor
    func restoreWipedList(on account: CloudAccount) {
        let key = account.publicKey
        guard let review = followingStore.reviews[key],
              AccountsState.shared.activeAccountPublicKey == key else { return }
        let people = review.pubkeys.sorted()
        applyResolution(review, on: account, action: .restore)
        unreadWipe.remove(key)
        settleWipe(key)
        wipeNotices[key] = WipeNotice(kind: .restored, people: people, unread: false)
    }

    @MainActor
    func acceptWipedList(on account: CloudAccount) {
        let key = account.publicKey
        guard let review = followingStore.reviews[key],
              AccountsState.shared.activeAccountPublicKey == key else { return }
        let people = review.pubkeys.sorted()
        applyResolution(review, on: account, action: .remove)
        unreadWipe.remove(key)
        announcedWipe[key] = nil
        settleWipe(key)
        wipeNotices[key] = WipeNotice(kind: .accepted, people: people, unread: false)
        account.publishNewContactList(removing: Set(people))
        if !followingStore.usesPrimary(key), let writer = followingStore.ordinaryWriter(for: account) {
            Task { @MainActor in
                _ = try? await writer.acceptOrdinaryRow(owner: key, row: LegacyFollowingRow(account))
            }
        }
    }

    @MainActor
    func ignoreWipedList(on account: CloudAccount) {
        let key = account.publicKey
        guard let review = followingStore.reviews[key],
              AccountsState.shared.activeAccountPublicKey == key else { return }
        unreadWipe.insert(key)
        settleWipe(key)
        wipeNotices[key] = WipeNotice(kind: .ignored, people: review.pubkeys.sorted(), unread: true)
        openWipeNotice()
    }

    @MainActor
    private func settleWipe(_ key: String) {
        if let id = followingStore.latest[key]?.id {
            settledWipeEvents[key] = id
        }
    }

    @MainActor
    private func isSettledWipe(_ list: NEvent) -> Bool {
        settledWipeEvents[list.publicKey] == list.id
    }

    @MainActor
    func refollowIgnoredWipe(on account: CloudAccount) {
        let key = account.publicKey
        if wipeNotices[key]?.kind == .ignored, followingStore.reviews[key] != nil {
            restoreWipedList(on: account)
            return
        }
        guard wipeNotices[key]?.kind == .accepted, let people = wipeNotices[key]?.people else { return }
        _ = followingStore.edit(account, adding: Set(people), ordinary: true)
    }

    @MainActor
    func unfollowRestored(_ people: Set<String>, on account: CloudAccount) {
        guard AccountsState.shared.activeAccountPublicKey == account.publicKey else { return }
        _ = followingStore.edit(account, removing: people, ordinary: true)
    }

    @MainActor
    func markWipeRead(_ owner: String) {
        unreadWipe.remove(owner)
    }

    @MainActor
    private func openWipeNotice() {
        UserDefaults.standard.set("Notifications", forKey: "selected_tab")
        UserDefaults.standard.set("Followers", forKey: "selected_notifications_tab")
        #if targetEnvironment(macCatalyst)
        MacColumnsVM.shared.selectedTab = "Notifications"
        MacColumnsVM.shared.selectedNotificationsTab = "Followers"
        #endif
    }

    @MainActor
    private func holdForReview(_ missing: Set<String>, key: String) {
        followingStore.reviews[key] = RemovedPubkeys(accountPubkey: key, pubkeys: missing)
        // Neither the timer nor a late signature can resolve a review.
        followingStore.signing[key] = nil
        Unpublisher.shared.queue.removeAll { $0.type == .contactList && $0.nEvent.publicKey == key }
    }

    // A cached copy can seed the display but cannot prove a relay was checked.
    @MainActor
    func mergeCachedList(_ list: NEvent, checked: Bool = false) {
        #if DEBUG
        guard followingStore.startupChecks[list.publicKey] == nil else { return }
        #endif
        guard let la = AccountsState.shared.loggedInAccount, la.pubkey == list.publicKey,
              la.account.publicKey == list.publicKey, !didReceiveContactListThisSession else { return }
        if followingStore.holdingList(list.publicKey) || followingStore.deferListIfRecovering(list, cached: true) { return }
        if followingStore.usesPrimary(list.publicKey) { return }
        if !checked, followingStore.checkCachedHistory(list, on: la.account) { return }
        merge(list, into: la.account)
        la.finishLoadingFollowingList()
    }

    @MainActor
    func receivedNewContactList(_ list: NEvent) {
        processContactList(list, checked: false)
    }

    // A migrated account has one accepted list. Only signed relay changes
    // and deliberate user edits can change it, never a compatibility import.
    @MainActor
    private func receivePrimary(_ event: NEvent, on account: CloudAccount) {
        let key = event.publicKey
        guard followingStore.allowsIncoming(event),
              event.pTags().allSatisfy(isValidPubkey),
              (try? event.verified(logInvalidID: false)) == true else { return }
        let current = account.displayedFollows
        let people = Set(event.pTags()).subtracting(current.silent)
        let missing = current.people.subtracting(people)
        let tags = Set(event.tTags().map { $0.lowercased().trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
        guard followingStore.signing[key] == nil, Unpublisher.shared.queuedContactList(of: key) == nil else { return }
        if followingStore.latest[key]?.id == event.id {
            if key == accountPubkey { didReceiveContactListThisSession = true }
            return
        }
        followingStore.latest[key] = event
        followingStore.merged(account)
        if key == accountPubkey { didReceiveContactListThisSession = true }
        if FollowingRemovalPolicy.suspicious(before: current.people.count, missing: missing.count, after: people.count) {
            let protected = FollowingStore.Snapshot(key: key, people: current.people.union(people),
                                                    silent: current.silent, hashtags: current.hashtags.union(tags))
            holdForReview(missing, key: key)
            followingStore.acceptPrimary(protected, on: account, origin: .guardian)
            announceWipeIfNeeded(on: account)
        } else {
            followingStore.reviews[key] = nil
            let target = FollowingStore.Snapshot(key: key, people: people, silent: current.silent, hashtags: tags)
            followingStore.acceptPrimary(target, on: account, event: event, origin: .relay)
        }
        if let la = AccountsState.shared.loggedInAccount, la.account === account { la.finishLoadingFollowingList() }
        if account.managedObjectContext === DataProvider.shared().viewContext { DataProvider.shared().saveToDiskNow(.viewContext) }
    }

    @MainActor
    func processContactList(_ list: NEvent, checked: Bool) {
        let key = list.publicKey
        let accounts = AccountsState.shared.accounts.filter { !$0.isDeleted && $0.publicKey == key }
        guard let account = accounts.first else { return }
        let previous = followingStore.latest[key]
        guard list.kind == .contactList, list.createdAt.timestamp < Int.max else { return }
        if isSettledWipe(list) { return }
        if followingStore.deferListIfRecovering(list, cached: false) { return }
        if let previous, previous.createdAt.timestamp > list.createdAt.timestamp ||
            (previous.createdAt.timestamp == list.createdAt.timestamp && previous.id < list.id) { return }
        #if DEBUG
        if let check = followingStore.startupChecks[key] {
            // A previously accepted removal can be undone by merging before
            // the stored decision is read. Hold the candidate separately.
            accounts.forEach { $0.invalidateFollowingCaches() }
            followingStore.latest[key] = list
            if key == accountPubkey { didReceiveContactListThisSession = true }
            check.retry(on: account, guardian: self)
            return
        }
        #endif
        if followingStore.usesPrimary(key) {
            guard accounts.count == 1 else { return }
            receivePrimary(list, on: account)
            return
        }
        if !checked, accounts.count == 1, followingStore.checkHistories(list, on: account) { return }
        // A restore approves one specific replacement. Once superseded it
        // must neither be merged back nor block unrelated relay edits.
        Unpublisher.shared.queue.removeAll { item in
            guard item.type == .contactList, item.nEvent.publicKey == key,
                  let source = item.savedEdit?.reviewSource else { return false }
            return source.eventID != list.id
        }
        let queued = Unpublisher.shared.queuedContactList(of: key)
        accounts.forEach { $0.invalidateFollowingCaches() }
        if accounts.count == 1 { followingStore.checkRecoveredList(list, account: account) }
        let pending = followingStore.pendingRemovals(for: key)
        var protected = accounts.reduce(into: Set<String>()) { $0.formUnion($1.followingPubkeys) }
        let hidden = accounts.reduce(into: Set<String>()) { $0.formUnion($1.privateFollowingPubkeys) }
        guard protected.isDisjoint(with: hidden) else {
            if accountPubkey == key { didReceiveContactListThisSession = false }
            return
        }
        if queued != nil || followingStore.signing[key] != nil, let previous {
            // Local additions have not been published yet. Their absence is expected.
            protected.formIntersection(previous.pTags())
        }
        let missing = protected.subtracting(list.pTags()).subtracting(pending.people)
            .subtracting(followingStore.recoveredAdditions(for: key))
        let repeated = previous?.id == list.id
        let eligible = checked && !repeated && followingStore.reviews[key] == nil &&
            followingStore.signing[key] == nil && queued == nil && accounts.count == 1
        followingStore.latest[key] = list
        for row in accounts {
            merge(list, into: row)
            if let queued, queued.id != list.id { merge(queued, into: row) }
        }
        if accounts.count == 1 { followingStore.merged(account) }
        if !repeated {
            followingStore.reviews[key] = nil
            if !missing.isEmpty, account.isFullAccount {
                holdForReview(missing, key: key)
            }
        }
        followingStore.record(account, origin: .relay)
        if key == accountPubkey {
            didReceiveContactListThisSession = true
            if let la = AccountsState.shared.loggedInAccount, la.pubkey == key, la.account.publicKey == key {
                la.finishLoadingFollowingList()
            }
            assessRemoval(on: account, after: eligible ? previous : nil)
            announceWipeIfNeeded(on: account)
        }
        if let queued, queued.id != list.id, followingStore.reviews[key] == nil {
            account.publishNewContactList(restoring: true)
        }
        DataProvider.shared().saveToDiskNow(.viewContext)
    }

    // A list that the app has already, or an older one. Our follows can still miss the newest saved list,
    // for example when the app saved it before the user added the account.
    func receivedKnownContactList(of pubkey: String) {
        Task { @MainActor in
            guard pubkey == accountPubkey else { return }
            let queued = Unpublisher.shared.queuedContactList(of: pubkey)
            let context = bg()
            let current = session
            let newest = await context.perform { () -> NEvent? in
                // It may have arrived before login and still be in the delayed save batch.
                if Event.fetchMostRecentEventBy(pubkey: pubkey, andKind: 3, context: context)?.isInserted == true {
                    do { try context.save() } catch { return nil }
                }
                return Self.newestContactList(of: pubkey, queued: queued, context: context)
            }
            guard let newest, current == session, pubkey == accountPubkey else { return }
            // A duplicate relay response can point to a newer saved event
            // than the one applied this session. Never replay a local draft.
            if didReceiveContactListThisSession {
                guard queued == nil, !followingStore.saving(pubkey), followingStore.signing[pubkey] == nil,
                      Unpublisher.shared.queuedContactList(of: pubkey) == nil,
                      let applied = followingStore.latest[pubkey],
                      newest.createdAt.timestamp > applied.createdAt.timestamp ||
                        (newest.createdAt.timestamp == applied.createdAt.timestamp && newest.id < applied.id)
                else { return }
            }
            receivedNewContactList(newest)
        }
    }

    // The app saves its own new list only when it sends it, some seconds after the change. Until then the newest
    // saved list is older, and could undo an unfollow. Read the queue before you enter the context: Unpublisher asks
    // the context to save a list when it removes it from the queue, so we always find the list in one of the two.
    static func newestContactList(of pubkey: String, queued: NEvent?, context: NSManagedObjectContext) -> NEvent? {
        let row = Event.fetchMostRecentEventBy(pubkey: pubkey, andKind: 3, context: context)
        guard row?.isInserted != true, row?.isDeleted != true else { return nil }
        let saved = row?.toNEvent()
        if let saved, (try? saved.verified(logInvalidID: false)) != true { return nil }
        guard let queued, queued.createdAt.timestamp >= saved?.createdAt.timestamp ?? 0 else { return saved }
        return queued
    }

    // Never removes a follow. An app that lost the list can be the one that published the newest list.
    @MainActor
    private func merge(_ list: NEvent, into account: CloudAccount) {
        account.invalidateFollowingCaches() // A change from iCloud does not update them
        let follows = Set(list.pTags().filter(isValidPubkey))
        let removed = followingStore.pendingRemovals(for: account.publicKey)
        let additions = follows.subtracting(account.followingPubkeys)
            .subtracting(removed.people).subtracting(account.privateFollowingPubkeys)
        followNewContacts(added: additions, account: account)
        followTags(list.tTags().filter {
            !removed.hashtags.contains($0.lowercased().trimmingCharacters(in: .whitespacesAndNewlines))
        }, account: account)
    }
}

// MARK: - The check for every action that publishes the contact list

extension FollowingGuardian {

    // Call it for another account, and also for a new key of the same account
    @MainActor
    func accountChanged(to account: CloudAccount) {
        retrySearch?.cancel()
        retrySearch = nil
        stopRetries()
        waiting[account.publicKey] = nil
        UserDefaults.standard.removeObject(forKey: "waitingFollows." + account.publicKey)
        session = UUID()
        contactListSearchPubkey = nil
        pubkeyWithoutContactList = nil
        accountPubkey = account.publicKey
        // A brand new account has no list. For the others, wait for kind 3 from a relay.
        didReceiveContactListThisSession = followingStore.activate(account)
        #if DEBUG
        followingStore.startupChecks[account.publicKey]?.retry(on: account, guardian: self)
        #endif
    }

    @MainActor
    func canPublishContactList(for account: CloudAccount) -> Bool {
        (followingStore.usesPrimary(account.publicKey) || !DataProvider.shared().hasActiveCloudKitImport) && canEditFollows(of: account)
    }

    // Only the final relay handoff needs to wait for unrelated imports.
    @MainActor
    func canEditFollows(of account: CloudAccount) -> Bool {
        guard !account.isDeleted, !followingStore.awaitingStartup(account.publicKey),
              followingStore.usesPrimary(account.publicKey) || !DataProvider.shared().hasActiveCloudKitImport || followingStore.hasAcceptedRow(account),
              followingStore.isConsistent(account),
              followingStore.reviews[account.publicKey] == nil else { return false }
        if account.publicKey == accountPubkey { return didReceiveContactListThisSession }
        return followingStore.hasMergedList(for: account)
    }

    // Follow or Unfollow edits the list already on screen. Wipe protection
    // still holds a catastrophic incoming list. History checks can finish later.
    @MainActor
    func canApplyOrdinaryFollow(of account: CloudAccount) -> Bool {
        guard !account.isDeleted, account.isFullAccount,
              followingStore.isConsistent(account) else { return false }
        if followingStore.usesPrimary(account.publicKey) { return true }
        if canEditFollows(of: account) { return true }
        if account.publicKey == accountPubkey {
            return didReceiveContactListThisSession
                || followingStore.reviews[account.publicKey] != nil
        }
        return followingStore.hasMergedList(for: account)
    }

    // A notice can render from saved membership. Only a tap needs a writable
    // list. Retry briefly without relaxing the receipt or account checks.
    @MainActor
    func requestRefollow(_ group: FollowingRemovalGroup, selected: Set<String>,
                         on account: CloudAccount, individual: Bool) async -> Bool {
        let current = session
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        for attempt in 0...8 {
            if attempt > 0 {
                do { try await Task.sleep(nanoseconds: 500_000_000) }
                catch { return false }
            }
            guard !Task.isCancelled, current == session, !account.isDeleted,
                  ProcessInfo.processInfo.systemUptime < deadline,
                  account.publicKey == group.owner, accountPubkey == group.owner,
                  AccountsState.shared.activeAccountPublicKey == group.owner,
                  changeReviews[group.owner] == nil, followingStore.reviews[group.owner] == nil,
                  group.allows(selected, individual: individual, from: account.displayedFollows)
            else { return false }
            if followingStore.refollow(group, confirmed: selected, on: account, individual: individual) {
                return true
            }
        }
        return false
    }

    @MainActor
    func remember(_ following: Bool?, person: String, owner: String) {
        if owner == accountPubkey {
            retries.removeValue(forKey: person)?.cancel()
        }
        var changes = waiting[owner] ?? [:]
        guard changes[person] != following else { return }
        changes[person] = following
        waiting[owner] = changes
        UserDefaults.standard.set(changes, forKey: "waitingFollows." + owner)
    }

    @MainActor
    func forgetRequests(_ owner: String) {
        if owner == accountPubkey { stopRetries() }
        signingRetries[owner] = nil
        needsFollowRefresh.remove(owner)
        waiting[owner] = nil
        UserDefaults.standard.removeObject(forKey: "waitingFollows." + owner)
    }

    @MainActor
    private func stopRetries() {
        for task in retries.values { task.cancel() }
        retries.removeAll()
    }

    @MainActor
    func requestFollow(_ person: String, following: Bool, on account: CloudAccount) {
        guard !account.isDeleted, account.isFullAccount else { return }
        let owner = account.publicKey
        guard owner == accountPubkey, owner == AccountsState.shared.activeAccountPublicKey else { return }
        if applyFollow(person, following: following, on: account) {
            remember(nil, person: person, owner: owner)
            return
        }
        remember(nil, person: person, owner: owner)
        changeFollows(of: account) {
            _ = self.applyFollow(person, following: following, on: account)
        }
    }

    @MainActor
    private func applyFollow(_ person: String, following: Bool, on account: CloudAccount) -> Bool {
        guard canApplyOrdinaryFollow(of: account) else { return false }
        let state = getFollowState(account, pubkey: person)
        let desired: FollowState = following ? .following : .unfollowed
        if state == desired { return true }
        if let la = AccountsState.shared.loggedInAccount, la.account === account {
            if following { la.follow(person, ordinary: true) } else { la.unfollow(person, ordinary: true) }
            return getFollowState(account, pubkey: person) == desired
        }
        return following ? followingStore.followExplicitly(person, on: account, ordinary: true)
                         : followingStore.edit(account, removing: [person], ordinary: true)
    }

    // Runs the change only when the new list cannot replace a list that did not load yet.
    // Otherwise it asks the user to start a new list, or tells why nothing changed.
    @MainActor
    func changeFollows(of account: CloudAccount, _ change: @escaping @MainActor () -> Void) {
        if followingStore.reviews[account.publicKey] != nil, account.publicKey == accountPubkey {
            if canApplyOrdinaryFollow(of: account) { change() }
            return
        }
        // A read-only account publishes nothing
        if canEditFollows(of: account) || !account.isFullAccount {
            change()
        }
        else if account.publicKey != accountPubkey {
            return
        }
        else if followingStore.awaitingStartup(account.publicKey) || DataProvider.shared().hasActiveCloudKitImport {
            followingStore.refreshParallelCopy()
            checkForUpdatedContactList()
        }
        else if canStartContactList(for: account) {
            let current = session
            showAlert(.startNewList(onAgree: {
                Task {
                    guard current == self.session, !account.isDeleted else { return }
                    // The list can arrive while the question is on screen
                    if !self.canPublishContactList(for: account) {
                        guard await self.startContactList(for: account) else { return }
                    }
                    guard current == self.session, self.canPublishContactList(for: account) else { return }
                    change()
                }
            }))
        }
        else {
            // The first request can fail, for example without internet
            checkForUpdatedContactList()
            // When no relay has a list, the next try asks to start a new one
            Task { await searchContactList(for: account) }
        }
    }
}

enum ContactListAlert {
    case startNewList(onAgree: @MainActor () -> Void)
    case wipe(count: Int, restore: @MainActor () -> Void, unfollow: @MainActor () -> Void, ignore: @MainActor () -> Void)

    // The alert has its own window, because the sheet or menu with the button can close at the same time.
    // That would also close an alert of that sheet.
    @MainActor
    func show() {
        guard let appWindow = UIApplication.shared.keyWindow, let scene = appWindow.windowScene else { return }
        let window = UIWindow(windowScene: scene)
        window.windowLevel = .alert
        window.overrideUserInterfaceStyle = appWindow.rootViewController?.traitCollection.userInterfaceStyle ?? .unspecified
        let presenter = UIViewController()
        window.rootViewController = presenter
        window.isHidden = false

        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        func addButton(_ title: String, _ style: UIAlertAction.Style, _ action: @escaping @MainActor () -> Void = {}) {
            alert.addAction(UIAlertAction(title: title, style: style) { _ in
                window.isHidden = true // Only the buttons keep the window alive
                action()
            })
        }
        if case .startNewList(let onAgree) = self {
            addButton(String(localized: "Start new list"), .default, onAgree)
            addButton(String(localized: "Cancel"), .cancel)
        }
        if case .wipe(let count, let restore, let unfollow, let ignore) = self {
            addButton(String(localized: "Restore follow list"), .default, restore)
            addButton(String(localized: "Unfollow \(count) people"), .destructive, unfollow)
            addButton(String(localized: "Ignore"), .cancel, ignore)
        }
        presenter.present(alert, animated: true)
    }

    private var title: String {
        switch self {
        case .startNewList: String(localized: "No following list found. Start a new one?")
        case .wipe: String(localized: "Following may have been wiped")
        }
    }

    private var message: String {
        switch self {
        case .startNewList: String(localized: "If you already follow people in another app, the new list can replace that list.")
        case .wipe(let count, _, _, _): String(localized: "\(count) follows are missing from the latest list, perhaps by another app. Your follows were kept.")
        }
    }
}

// MARK: - Accounts that have no contact list yet

extension FollowingGuardian {

    @MainActor
    func canStartContactList(for account: CloudAccount) -> Bool {
        !followingStore.usesPrimary(account.publicKey) && !followingStore.awaitingStartup(account.publicKey) && pubkeyWithoutContactList == account.publicKey && account.followingPubkeys.isEmpty
            && !DataProvider.shared().hasActiveCloudKitImport && followingStore.reviews[account.publicKey] == nil
    }

    // Only the account-level search schedules retries. Multiple visible buttons
    // share one task, and a switch invalidates even a late successful answer.
    @MainActor
    func discoverIfNeeded(for account: CloudAccount) {
        guard retrySearch == nil, !didReceiveContactListThisSession, account.isFullAccount,
              account.publicKey == accountPubkey, account.followingPubkeys.isEmpty else { return }
        let current = session
        retrySearch = Task { @MainActor [weak account] in
            defer { if current == session { retrySearch = nil } }
            for delay in [0, 3, 10] {
                if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay) * 1_000_000_000) }
                guard let account, !Task.isCancelled, current == session, !account.isDeleted,
                      !didReceiveContactListThisSession, !canStartContactList(for: account) else { return }
                await searchContactList(for: account)
            }
        }
    }

    // A later call tries again when a relay did not answer
    @MainActor
    func searchContactList(for account: CloudAccount) async {
        let pubkey = account.publicKey
        guard !didReceiveContactListThisSession, pubkeyWithoutContactList != pubkey, contactListSearchPubkey != pubkey else { return }
        let current = session
        contactListSearchPubkey = pubkey
        let isConfirmed = await hasNoContactList(account)
        guard session == current else { return }
        if contactListSearchPubkey == pubkey { contactListSearchPubkey = nil }
        if isConfirmed { pubkeyWithoutContactList = pubkey }
    }

    // Call only after the user agreed to start a new list. This asks the relays again,
    // because the list or the relay settings can change after the first search.
    @MainActor
    func startContactList(for account: CloudAccount) async -> Bool {
        guard canStartContactList(for: account) else { return false }
        let current = session
        let confirmed = await hasNoContactList(account)
        guard session == current else { return false }
        guard confirmed else {
            pubkeyWithoutContactList = nil
            return false
        }
        didReceiveContactListThisSession = true
        return true
    }

    @MainActor
    private func hasNoContactList(_ account: CloudAccount) async -> Bool {
        guard account.isFullAccount, account.followingPubkeys.isEmpty else { return false }
        let pubkey = account.publicKey
        await DataProvider.shared().waitForActiveCloudKitImports()
        guard !DataProvider.shared().hasActiveCloudKitImport,
              await Self.relaysHaveNoContactList(of: pubkey) else { return false }
        // The account can change, or a list can arrive, while we wait
        return !Task.isCancelled && !account.isDeleted && account.publicKey == pubkey
            && !didReceiveContactListThisSession && !DataProvider.shared().hasActiveCloudKitImport
            && followingStore.latest[pubkey] == nil
            && !AccountsState.shared.accounts.contains { $0.publicKey == pubkey && !$0.followingPubkeys.isEmpty }
            && AccountsState.shared.activeAccountPublicKey == pubkey
            && account.followingPubkeys.isEmpty
    }

    // A timeout, an error or an incomplete answer must never count as "no list":
    // the list can still exist, and a new list would replace it.
    @MainActor
    private static func relaysHaveNoContactList(of pubkey: String) async -> Bool {
        let bgContext = bg()
        let (relays, storedList, storedMetadata, knownContacts) = await bgContext.perform {
            let relays = CloudRelay.fetchAll(context: bgContext).map { $0.toStruct() }
                .filter { ($0.read || $0.write) && !$0.excludedPubkeys.contains(pubkey) }
            let list = Event.fetchReplacableEvent(3, pubkey: pubkey, context: bgContext) != nil
            let metadata = Event.fetchReplacableEvent(10002, pubkey: pubkey, context: bgContext)?.toNEvent()
            let request = CloudAccount.fetchRequest()
            request.predicate = NSPredicate(format: "publicKey_ == %@", pubkey)
            let contacts = (try? bgContext.fetch(request).contains { !($0.followingPubkeys_ ?? "").isEmpty }) ?? true
            return (relays, list, metadata, contacts)
        }
        guard !relays.isEmpty, !storedList, !knownContacts else { return false }
        let answers = await query(relays, for: pubkey, kinds: [3, 10002])
        guard completeAndEmpty(answers, for: pubkey) else { return false }

        // A relay cannot direct us to arbitrary hosts with unsigned metadata.
        var metadata = storedMetadata
        for response in answers.flatMap({ $0.page?.events ?? [] }) where response.kind == 10002 {
            guard response.pubkey == pubkey,
                  let data = try? JSONEncoder().encode(response),
                  let event = try? JSONDecoder().decode(NEvent.self, from: data) else { return false }
            if event.createdAt.timestamp > (metadata?.createdAt.timestamp ?? -1) {
                metadata = event
            }
        }
        guard let metadata else { return true }
        let configured = Set(relays.map(\.id))
        let missing = Set(metadata.tags.filter { $0.type == "r" && $0.tag[safe: 2] != "read" }
            .map { RelayData.new(url: $0.value).id }).subtracting(configured)
        guard !missing.isEmpty else { return true }
        guard missing.count <= 12, SettingsStore.shared.enableOutboxRelays,
              (try? metadata.verified(logInvalidID: false)) == true,
              missing.allSatisfy({ LegacyRelayConfiguration.isRelayURL($0) && $0.hasPrefix("wss://") }) else { return false }
        let additional = missing.map { RelayData.new(url: $0, read: true) }
        return completeAndEmpty(await query(additional, for: pubkey, kinds: [3]), for: pubkey)
    }

    private typealias Answer = (relay: RelayData, page: YearReviewRelayPage?)

    @MainActor
    private static func query(_ relays: [RelayData], for pubkey: String, kinds: [Int]) async -> [Answer] {
        await withTaskGroup(of: Answer.self) { group in
            var iterator = relays.makeIterator()
            func add(_ relay: RelayData) {
                group.addTask {
                    (relay, try? await YearReviewRelayInbox.request(relay: relay, filter: ["authors": [pubkey], "kinds": kinds]))
                }
            }
            for _ in 0..<4 { if let relay = iterator.next() { add(relay) } }
            var answers: [Answer] = []
            for await answer in group {
                answers.append(answer)
                if let relay = iterator.next() { add(relay) }
            }
            return answers
        }
    }

    @MainActor
    private static func completeAndEmpty(_ answers: [Answer], for pubkey: String) -> Bool {
        guard !Task.isCancelled, AccountsState.shared.activeAccountPublicKey == pubkey else { return false }
        let found = answers.filter { $0.page?.events.contains { $0.kind == 3 && $0.pubkey == pubkey } ?? false }.map(\.relay)
        if !found.isEmpty {
            found.forEach { ConnectionPool.shared.addConnection($0) }
            req(RM.getAuthorContactsList(pubkey: pubkey), relays: Set(found))
            return false
        }
        return !answers.isEmpty && answers.allSatisfy { $0.page?.hasMore == false }
    }
}

#if DEBUG
/// Installed explicitly on disposable accounts before login. No normal
/// startup path registers a check or opens a recovery directory.
@MainActor
final class FollowingStartupCheck {
    private let directory: URL
    private let container: NSPersistentContainer
    private var generation = UUID()
    private var subscriptions = Set<AnyCancellable>()
    private var held: FollowingRecoveryBuffer?
    private var authorizedRestoreID: String?

    func permitsQueuedRestore(_ event: NEvent) -> Bool {
        guard case .awaitingRelay = decision else { return false }
        return event.id == authorizedRestoreID
    }
    private(set) var blocked = true
    private(set) var decision: CloudFollowingStorage.StartupDecision?
    // Let disposable-store tests suspend a completed read before the
    // MainActor validates its account, generation and signed event.
    var beforeApplyingRead: (@MainActor (CloudFollowingStorage.StartupDecision?) async -> Void)?
    private(set) var assessment: Task<Void, Never>?

    init(directory: URL, container: NSPersistentContainer) {
        self.directory = directory
        self.container = container
    }

    func retry(on account: CloudAccount, guardian: FollowingGuardian) {
        let owner = account.publicKey
        if subscriptions.isEmpty {
            let coordinator = container.persistentStoreCoordinator
            NotificationCenter.default.publisher(for: .NSPersistentStoreRemoteChange, object: coordinator)
                .map { _ in () }
                .merge(with: NotificationCenter.default.publisher(for: NSManagedObjectContext.didSaveObjectsNotification)
                    .filter { ($0.object as? NSManagedObjectContext)?.persistentStoreCoordinator === coordinator }
                    .map { _ in () })
                .sink { [weak self, weak guardian] in
                    Task { @MainActor in
                        guard let self, let guardian,
                              let account = AccountsState.shared.accounts.first(where: { !$0.isDeleted && $0.publicKey == owner }),
                              guardian.followingStore.startupChecks[owner] === self else { return }
                        self.retry(on: account, guardian: guardian)
                    }
                }.store(in: &subscriptions)
        }
        assess(on: account, guardian: guardian, approval: nil)
    }

    func resolve(_ review: RemovedPubkeys, on account: CloudAccount,
                 action: FollowingGuardian.ReviewAction, guardian: FollowingGuardian) {
        guard let candidate = review.startup, guardian.stillMatches(candidate, on: account),
              guardian.followingStore.reviews[candidate.owner]?.id == review.id else { return }
        assess(on: account, guardian: guardian, approval: (review, action))
    }

    private func assess(on account: CloudAccount, guardian: FollowingGuardian,
                        approval: (RemovedPubkeys, FollowingGuardian.ReviewAction)?) {
        blocked = true
        decision = nil
        let token = UUID()
        generation = token
        let owner = account.publicKey
        let event = guardian.followingStore.latest[owner]
        let row = LegacyFollowingRow(account)
        guard guardian.accountPubkey == owner, guardian.didReceiveContactListThisSession, let event else { return }
        assessment = Task { @MainActor [weak account, weak guardian] in
            let result = try? await CloudFollowingStorage.startup(owner: owner, event: event,
                                                                  directory: directory, in: container)
            await beforeApplyingRead?(result)
            guard generation == token, let account, !account.isDeleted, let guardian,
                  guardian.followingStore.startupChecks[owner] === self,
                  guardian.accountPubkey == owner, AccountsState.shared.activeAccountPublicKey == owner,
                  guardian.followingStore.latest[owner]?.id == event.id,
                  LegacyFollowingRow(account) == row else { return }
            if let previous = guardian.followingStore.reviews[owner]?.startup, result != .review(previous) {
                guardian.followingStore.reviews[owner] = nil
                held = nil
            }
            switch result {
            case .current(let read), .resolved(let read, _):
                let snapshot = FollowingStore.Snapshot(account)
                guard read.matches(snapshot), snapshot.matches(event) else { return }
                guardian.followingStore.merged(account)
                blocked = false
                authorizedRestoreID = nil
            case .resumeMerge(let id):
                do {
                    try await FollowingRecoveryBuffer.resumeMerge(id: id, owner: owner, directory: directory, in: container)
                } catch {
                    decision = .conflict
                    return
                }
                guard generation == token, !account.isDeleted,
                      guardian.followingStore.startupChecks[owner] === self else { return }
                retry(on: account, guardian: guardian)
                return
            case .finishLocalRestore(let saved, let people, let hashtags):
                guard saved == row, account.isFullAccount,
                      guardian.followingStore.reviews[owner] == nil,
                      guardian.followingStore.signing[owner] == nil,
                      Unpublisher.shared.queuedContactList(of: owner) == nil,
                      !DataProvider.shared().hasActiveCloudKitImport else { return }
                account.followingHashtags = hashtags
                guardian.restoreFollowing(on: account, removed: people, republish: false)
            case .review(let candidate):
                guard guardian.stillMatches(candidate, on: account) else { return }
                if let (review, action) = approval, review.startup == candidate,
                   guardian.followingStore.reviews[owner]?.id == review.id,
                   review.pubkeys == candidate.missing, !DataProvider.shared().hasActiveCloudKitImport,
                   let held {
                    let choice: FollowingRecoveryHistory.Resolution.Choice
                    switch action {
                    case .remove: choice = .remove
                    case .restore: choice = .restore
                    case .ignore: choice = .ignore
                    }
                    do { try await held.accept(candidate, choice: choice) }
                    catch { return }
                    guard generation == token, guardian.followingStore.startupChecks[owner] === self,
                          !account.isDeleted, guardian.stillMatches(candidate, on: account),
                          guardian.followingStore.reviews[owner]?.id == review.id,
                          !DataProvider.shared().hasActiveCloudKitImport else { return }
                    self.held = nil
                    blocked = false
                    guardian.applyResolution(review, on: account, action: action)
                    if action == .restore {
                        authorizedRestoreID = Unpublisher.shared.queuedContactList(of: owner)?.id
                    }
                    return
                } else {
                    guard let buffer = try? await FollowingRecoveryBuffer.hold(candidate, directory: directory),
                          generation == token, guardian.followingStore.startupChecks[owner] === self,
                          !account.isDeleted, guardian.stillMatches(candidate, on: account) else { return }
                    held = buffer
                    guardian.holdStartupReview(candidate, on: account)
                }
            default:
                break
            }
            decision = result
        }
    }
}
#endif
