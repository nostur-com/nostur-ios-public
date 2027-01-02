//
//  LoggedInAccount.swift
//  Nostur
//
//  Created by Fabian Lachman on 20/09/2023.
//

import SwiftUI
import CoreData
import NostrEssentials

/// A value snapshot that can be replaced and read from unrelated queues.
/// Keep the critical sections limited to copying the in-memory value.
final class FollowingPublicKeysSnapshot: @unchecked Sendable {
    private let lock = NSLock()
    private var storedValue: Set<String> = []

    var value: Set<String> {
        get {
            lock.lock()
            defer { lock.unlock() }
            return storedValue
        }
        set {
            lock.lock()
            storedValue = newValue
            lock.unlock()
        }
    }
}

// Helpers, cache etc for CloudAccount
// Must be initialized with account
class LoggedInAccount: ObservableObject, Equatable, Hashable {

    func hash(into hasher: inout Hasher) {
        hasher.combine(account.publicKey)
    }
    
    static func == (lhs: LoggedInAccount, rhs: LoggedInAccount) -> Bool {
        lhs.account.publicKey == rhs.account.publicKey
    }
    
    @MainActor
    public init(_ account: CloudAccount, onboardingTracker: NewOnboardingTracker? = nil) {
        self.onboardingTracker = onboardingTracker
        self.bg = Nostur.bg()
        self.account = account
        self.pubkey = account.publicKey
        self.setupAccount(account)
    }
    
    @Published
    public var pubkey: String
    
    @Published
    public var viewFollowingPublicKeys: Set<String> = []

    @Published
    public private(set) var hasLoadedFollowingList = false

    @Published
    public private(set) var hasFailedLoadingFollowingList = false
    
    
    
    public var outboxLoader: OutboxLoader? = nil
    
    // BG high speed
    public var accountCache: AccountCache?
    private let followingPublicKeysSnapshot = FollowingPublicKeysSnapshot()
    public var followingPublicKeys: Set<String> {
        get { followingPublicKeysSnapshot.value }
        set { followingPublicKeysSnapshot.value = newValue }
    }
    public var followingCache: [String: FollowCache] = [:]
    
    // View context
    @Published
    var account: CloudAccount {
        didSet { // REMINDER, didSet does not run on init!
            Task { @MainActor [weak self] in
                guard let self else { return }
                if oldValue.publicKey != account.publicKey {
                    self.setupAccount(account)
                }
            }
        }
    }
    
    // BG context
    public var bgAccount: CloudAccount? = nil
    public var mutedWords: [String] = []
    
   
    
    
    
    
    // Other
    private var bg: NSManagedObjectContext
    private let onboardingTracker: NewOnboardingTracker?
}

extension LoggedInAccount {
    
    // USER ACTIONS/METHODS - TRIGGERED FROM VIEWS
    @MainActor
    public func isFollowing(pubkey: String) -> Bool {
        viewFollowingPublicKeys.contains(pubkey)
    }
    
    @MainActor
    public func isPrivateFollowing(pubkey: String) -> Bool {
        account.pendingSilentFollows.contains(pubkey)
    }
    
    @MainActor
    func toggleFollow(_ pubkey: String) {
        // Use the owning account, even if a feed cache has not refreshed yet.
        if FollowingGuardian.shared.followingStore.projectedPeople(account).contains(pubkey) || account.pendingSilentFollows.contains(pubkey) {
            unfollow(pubkey)
        } else {
            follow(pubkey)
        }
    }

    @MainActor
    public func follow(_ pubkey: String, ordinary: Bool = false) {
        guard FollowingGuardian.shared.followingStore.followExplicitly(pubkey, on: account, ordinary: ordinary) else { return }
        viewFollowingPublicKeys.insert(pubkey)

        let viewFollowingPublicKeys = viewFollowingPublicKeys
        
        bg.perform { [weak self] in
            guard let self else { return }
            
            let contact: Contact = Contact.fetchByPubkey(pubkey, context: self.bg) ?? Contact(context: self.bg)
            contact.pubkey = pubkey
            contact.couldBeImposter = 0
            contact.similarToPubkey = nil
            
            self.followingPublicKeys = viewFollowingPublicKeys
            
            let pfpURL: URL? = if let picture = contact.picture, picture.prefix(7) != "http://" {
                URL(string: picture)
            }
            else {
                nil
            }
            
            self.followingCache[contact.pubkey] = FollowCache(
                anyName: contact.anyName,
                pfpURL: pfpURL,
                bgContact: contact
            )
            
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                sendNotification(.followsChanged, self.viewFollowingPublicKeys)
                sendNotification(.followingAdded, pubkey)
            }
        }
    }
    
    @MainActor
    public func multiFollow(_ pubkeys: Set<String>) {
        // Bulk actions must not promote a private entry or put it back in
        // the in-memory Following cache when the edit skipped that person.
        let pubkeys = pubkeys.subtracting(account.privateFollowingPubkeys)
        guard !pubkeys.isEmpty, FollowingGuardian.shared.followingStore.edit(account, adding: pubkeys) else { return }
        viewFollowingPublicKeys.formUnion(pubkeys)

        let viewFollowingPublicKeys = viewFollowingPublicKeys
        
        bg.perform { [weak self] in
            guard let self else { return }
            
            for pubkey in pubkeys {
                let contact: Contact = Contact.fetchByPubkey(pubkey, context: self.bg) ?? Contact(context: self.bg)
                contact.pubkey = pubkey
                contact.couldBeImposter = 0
                contact.similarToPubkey = nil
                
                let pfpURL: URL? = if let picture = contact.picture, picture.prefix(7) != "http://" {
                    URL(string: picture)
                }
                else {
                    nil
                }
                
                self.followingCache[contact.pubkey] = FollowCache(
                    anyName: contact.anyName,
                    pfpURL: pfpURL,
                    bgContact: contact
                )
            }
            
            self.followingPublicKeys = viewFollowingPublicKeys
            
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                sendNotification(.followsChanged, self.viewFollowingPublicKeys)
                sendNotification(.followingAdded)
            }
        }
    }
    
    @MainActor
    public func unfollow(_ pubkey: String, ordinary: Bool = false) {
        guard FollowingGuardian.shared.followingStore.edit(account, removing: [pubkey], ordinary: ordinary) else { return }
        viewFollowingPublicKeys.remove(pubkey)

        let viewFollowingPublicKeys = viewFollowingPublicKeys
        
        bg.perform { [weak self] in
            guard let self else { return }

            self.followingPublicKeys = viewFollowingPublicKeys
            self.followingCache[pubkey] = nil
            
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                sendNotification(.followsChanged, self.viewFollowingPublicKeys)
            }
        }
    }
    
    @MainActor
    public func report(pubkey: String, eventId: String, reportType: ReportType, note:String = "", includeProfile:Bool = false) -> NEvent? {
        guard account.isFullAccount else { AppSheetsModel.shared.readOnlySheetVisible = true; return nil }
        
        let report = EventMessageBuilder.makeReportEvent(pubkey: pubkey, eventId: eventId, type: reportType, note: note, includeProfile: includeProfile)

        guard let signedEvent = try? account.signEvent(report) else {
            L.og.error("🔴🔴🔴🔴🔴 COULD NOT SIGN EVENT 🔴🔴🔴🔴🔴")
            return nil
        }
        return signedEvent
    }
    
    @MainActor
    public func reportContact(pubkey:String, reportType:ReportType, note:String = "") -> NEvent? {
        guard account.isFullAccount else { AppSheetsModel.shared.readOnlySheetVisible = true; return nil }
        
        let report = EventMessageBuilder.makeReportContact(pubkey: pubkey, type: reportType, note: note)

        guard let signedEvent = try? account.signEvent(report) else {
            L.og.error("🔴🔴🔴🔴🔴 COULD NOT SIGN EVENT 🔴🔴🔴🔴🔴")
            return nil
        }
        return signedEvent
    }
    
    @MainActor
    public func deletePost(_ eventId:String) -> NEvent? {
        guard account.isFullAccount else { AppSheetsModel.shared.readOnlySheetVisible = true; return nil }
        
        let deletion = EventMessageBuilder.makeDeleteEvent(eventId: eventId)

        guard let signedEvent = try? account.signEvent(deletion) else {
            L.og.error("🔴🔴🔴🔴🔴 COULD NOT SIGN EVENT 🔴🔴🔴🔴🔴")
            return nil
        }
        return signedEvent
    }
    
    
    
    @MainActor
    private func setupAccount(_ account: CloudAccount) {
        self.pubkey = account.publicKey
        FollowingGuardian.shared.accountChanged(to: account)
        FollowingGuardian.shared.reconcileCloud(account)
        
        let follows = account.followingMembership.feedAuthors // if we do this in bg.perform it loads too late for other views
        self.viewFollowingPublicKeys = follows
        self.followingPublicKeys = follows
        self.hasLoadedFollowingList = follows.count > 1 || account.flagsSet.contains("nostur_created")
        self.hasFailedLoadingFollowingList = false
        let accountObjectID = account.objectID
        let accountPubkey = account.publicKey
        let queuedContactList = Unpublisher.shared.queuedContactList(of: accountPubkey)
        if !hasLoadedFollowingList {
            loadFollowingList()
        }
        
        // Remove currently active "Following" subscriptions from connected sockets
        ConnectionPool.shared.removeActiveAccountSubscriptions()
        
        self.bg.perform { [weak self] in
            guard let self = self else { return }
            guard let bgAccount = try? self.bg.existingObject(with: accountObjectID) as? CloudAccount else {
                L.og.notice("🔴🔴 Problem loading bgAccount")
                return
            }
            self.bgAccount = bgAccount
            self.accountCache = AccountCache(accountPubkey)
            
            self.followingCache = bgAccount.loadFollowingCache()
            self.reprocessContactListIfNeeded(bgAccount, queued: queuedContactList)
            
            self.updateAccountFromKind0(bgAccount)
            
            DispatchQueue.main.async {
                // Probably should not use this. Observe LoggedInAccount instead
                sendNotification(.activeAccountChanged, account)
            }
            
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                if SettingsStore.shared.webOfTrustLevel == SettingsStore.WebOfTrustLevel.off.rawValue {
                    Task { @MainActor in
                        await DMsVM.shared.reload(accountPubkey: self.pubkey)
                    }
                }
                else {
                    WebOfTrust.shared.loadWoT()
                }
                
                if SettingsStore.shared.enableOutboxRelays {   
                    self.outboxLoader = OutboxLoader(pubkey: self.pubkey, follows: follows, cp: ConnectionPool.shared)
                }
            }
        }
    }
    
    private func updateAccountFromKind0(_ bgAccount: CloudAccount) {
        guard let kind0 = Event.fetchEventsBy(pubkey: bgAccount.publicKey, andKind: 0, context: self.bg).first else { return }
        guard let content = kind0.content else { return }
        
        let decoder = JSONDecoder()
        guard let metaData = try? decoder.decode(NSetMetadata.self, from: content.data(using: .utf8, allowLossyConversion: false)!) else {
            return
        }
        bgAccount.name = metaData.name ?? ""
        if bgAccount.name == "" { // fallback
            bgAccount.name = metaData.display_name ?? ""
        }
        bgAccount.about = metaData.about ?? ""
        bgAccount.picture = metaData.picture ?? ""
        bgAccount.banner = metaData.banner ?? ""
        bgAccount.nip05 = metaData.nip05 ?? ""
        bgAccount.lud16 = metaData.lud16 ?? ""
        bgAccount.lud06 = metaData.lud06 ?? ""
    }
    
    
    // If CloudAccount is following has 12 pubkeys, but kind 3 in db has 21 pubkeys and is newest, it will not update at login
    // So we need to handle the existing kind 3 as if .newFollowingListFromRelay
    // Above situation can happen if we fetched the kind 3 before the account was added. So as work around on account change
    // is to check the kind 3 and handle again if needed
    public func reprocessContactListIfNeeded(_ account: CloudAccount, queued: NEvent?) {
        guard let kind3 = FollowingGuardian.newestContactList(of: account.publicKey, queued: queued, context: context()) else {
            return
        }
        if !Set(kind3.pTags().filter(isValidPubkey)).isSubset(of: account.followingPubkeys)
            || !Set(kind3.tTags()).isSubset(of: account.followingHashtags) {
            DispatchQueue.main.async {
                FollowingGuardian.shared.mergeCachedList(kind3)
                sendNotification(.newFollowingListFromRelay, kind3)
            }
        }
    }
    
    @MainActor
    public func reloadFollows() {
        // The sidebar and feed must read the same account, including unsaved edits.
        // A background refetch can lag behind a view-context merge and overwrite
        // the new follow list with an empty snapshot during first login.
        applyCloudAccountFeedChange()
    }

    @MainActor
    public func loadFollowingList(retrying: Bool = false) {
        guard !hasLoadedFollowingList else { return }
        hasFailedLoadingFollowingList = false
        let pubkey = self.pubkey
        Task { @MainActor [weak self] in
            do {
                guard let self, self.pubkey == pubkey else { return }
                try await (self.onboardingTracker ?? .shared).start(pubkey: pubkey, retryFollowingList: retrying)
            }
            catch {
                L.onboarding.error("Failed to resume account onboarding: \(error)")
                guard let self, self.pubkey == pubkey else { return }
                self.markFollowingListLoadFailed()
            }
        }
    }

    @MainActor
    public func markFollowingListLoadFailed() {
        guard !hasLoadedFollowingList else { return }
        hasFailedLoadingFollowingList = true
    }

    @MainActor
    public func finishLoadingFollowingList() {
        reloadFollows()
        // Publish completion only after the view's follow snapshot is current.
        hasLoadedFollowingList = true
        hasFailedLoadingFollowingList = false
    }

    /// Refreshes feed-driving follow state after an in-place Core Data/CloudKit merge. Reading
    /// from the view-context account also keeps this correct for unsaved local edits.
    @MainActor
    public func applyCloudAccountFeedChange() {
        FollowingGuardian.shared.reconcileCloud(account)
        refreshDerivedFollows()
    }

    @MainActor
    func refreshDerivedFollows() {
        let follows = account.followingMembership.feedAuthors
        viewFollowingPublicKeys = follows
        followingPublicKeys = follows
        bg.perform { [weak self] in
            guard let self, let bgAccount = self.bgAccount else { return }
            bgAccount.invalidateFollowingCaches()
            self.followingCache = bgAccount.loadFollowingCache()
        }
        sendNotification(.followsChanged, follows)
    }
}


public struct FollowCache {
    public let anyName: String
    public var pfpURL: URL?
    public var bgContact: Contact?
}
