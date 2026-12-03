//
//  NewOnboardingTracker.swift
//  Nostur
//
//  Created by Fabian Lachman on 10/05/2023.
//

import Foundation
import CoreData
import Combine
import NostrEssentials

class NewOnboardingTracker {
    
    static let shared = NewOnboardingTracker()
    
    private var guestAlreadyStarted = false
    
    // Who are we onboarding?
    private var pubkey: String?
    private var sessionID = UUID()
    private let followingListRetryInterval: TimeInterval
    private let sendRequest: (String) -> Void

    init(followingListRetryInterval: TimeInterval = 8, sendRequest: @escaping (String) -> Void = { req($0) }) {
        self.followingListRetryInterval = followingListRetryInterval
        self.sendRequest = sendRequest
    }
    
    // Tasks backlog
    private var backlog = Backlog(backlogDebugName: "NewOnboardingTracker")
    private var subscriptions = Set<AnyCancellable>()
    
    // Completed tasks?
    private var fetchedOwnProfileTask = false { // Fetched own profile (KIND 0)
        didSet {
            DataProvider.shared().saveToDiskNow(.bgContext)
        }
    }
    private var fetchedFollowsTask = false { // Fetched follows (Ps in KIND 3)
        didSet {
            DataProvider.shared().saveToDiskNow(.bgContext)
        }
    }
    
    private var fetchedOutboxRelaysTask = false { // Fetched relay metadata (kind 10002)
        didSet {
            DataProvider.shared().saveToDiskNow(.bgContext)
        }
    }
    
    private var fetchedProfilesOfFollowsTask = false { // Fetched profiles of follows (KIND 0 of Ps in OWN KIND 3)
        didSet {
            DataProvider.shared().saveToDiskNow(.bgContext)
            if fetchedProfilesOfFollowsTask {
                self.stopAfterDelay() // If we reached here we have completed the onboarding.
            }
        }
    }
    
    private var bg = DataProvider.shared().bg
    private let onboardingStateLock = NSLock()
    private var onboardingActive = false
    private var account: CloudAccount? {
        didSet {
            let active = account != nil
            onboardingStateLock.withLock { onboardingActive = active }
        }
    }
    
    public var isOnboarding: Bool {
        onboardingStateLock.withLock { onboardingActive }
    }

    public func start(pubkey: String, retryFollowingList: Bool = false) async throws {
        try await bg.perform {
            try self.startInternal(pubkey: pubkey, retryFollowingList: retryFollowingList) {
                if let account = try? CloudAccount.fetchAccount(publicKey: pubkey, context: self.bg) {
                    self.account = account
                }
                else {
                    throw "No account in database"
                }
            }
        }
    }

    public func start(accountObjectID: NSManagedObjectID, pubkey: String) async throws {
        try await bg.perform {
            try self.startInternal(pubkey: pubkey) {
                guard let account = try? self.bg.existingObject(with: accountObjectID) as? CloudAccount else {
                    throw "No account in database"
                }
                self.account = account
            }
        }
    }

    private func startInternal(pubkey: String, retryFollowingList: Bool = false, accountResolver: () throws -> Void) throws {
        if self.pubkey == pubkey && self.account != nil && (!retryFollowingList || fetchedFollowsTask) { return }
        if pubkey == GUEST_ACCOUNT_PUBKEY {
            // Delayed guest prefetch must not replace an existing-account login.
            if let currentPubkey = self.pubkey, currentPubkey != GUEST_ACCOUNT_PUBKEY, self.account != nil { return }
            if guestAlreadyStarted { return }
            guestAlreadyStarted = true
        }
        
        self.backlog.clear()
        self.subscriptions.forEach { $0.cancel() }
        self.subscriptions.removeAll()
        
        self.backlog = Backlog(backlogDebugName: "NewOnboardingTracker")
        self.pubkey = pubkey
        self.sessionID = UUID()
        let sessionID = self.sessionID
        
        Importer.shared.importedMessagesFromSubscriptionIds
            .sink { [weak self] subscriptionIds in
                self?.bg.perform {
                    guard let self, self.sessionID == sessionID else { return }
                    let reqTasks = self.backlog.tasks(with: subscriptionIds)
                    reqTasks.forEach { task in task.process() }
                    // ReqTask handles only the first response; kind 3 can arrive
                    // after the profile, so consume subsequent matching imports too.
                    if !reqTasks.isEmpty { self.processMissingAccountData() }
                }
            }
        .store(in: &subscriptions)
        
        L.onboarding.info("✈️✈️ OnboardingTracker.start(\(pubkey.short))")
        try accountResolver()
        self.fetchedOwnProfileTask = false
        self.fetchedFollowsTask = false
        self.fetchedProfilesOfFollowsTask = false
        self.fetchedOutboxRelaysTask = false
        self.fetchProfileAndFollows()
    }
    
    private func stopAfterDelay() {
        let sessionID = self.sessionID
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(10)) {
            if let account = Nostur.account(), !AccountsState.shared.activeAccountPublicKey.isEmpty && account.publicKey == AccountsState.shared.activeAccountPublicKey {
                WebOfTrust.shared.loadWoT()
            }
            self.bg.perform { [weak self] in
                guard let self, self.sessionID == sessionID else { return }
                self.cancel()
            }
        }
    }
    
    public func abort(pubkey: String) {
        bg.perform {
            guard self.pubkey == pubkey else { return }
            self.sessionID = UUID()
            self.backlog.clear()
            self.account = nil
        }
    }
    
    private func cancel() {
        guard self.account != nil else { return }
        L.onboarding.info("✈️✈️✈️✈️✈️✈️ ONBOARDING COMPLETED/CANCELLED \(String(describing: self.account?.getFollowingPublicKeys(includeBlocked: true).count) ) follows for \(self.account?.name ?? "") \(self.account?.display_name ?? "")")
        self.account = nil
    }
    
    private func fetchProfileAndFollows() {
        guard let pubkey = self.pubkey else { return }
//        guard let account = self.account else { return }
        
        // We maybe already have kind 0
        self.processKind0()
        
        // We maybe already have kind 3
        self.processKind3()
        
        // We maybe already have kind 10002
        self.processKind10002()
        let sessionID = self.sessionID
        
        let fetchProfileAndFollowsTask = ReqTask(
            timeout: max(backlog.timeout, followingListRetryInterval * 3 + 2),
            prefix: "FPF-",
            reqCommand: { (taskId) in
                L.onboarding.info("\(taskId) ✈️✈️ fetchProfileAndFollowsTask.reqCommand()")
                guard self.fetchedOwnProfileTask == false || self.fetchedFollowsTask == false else {
                    L.onboarding.info("\(taskId) ✈️✈️ SKIPPED - ALREADY HAVE BOTH")
                    return
                }

                self.sendRequest(RM.getUserMetadataAndContactList(pubkey: pubkey, subscriptionId: taskId))
            },
            processResponseCommand: { [weak self] (taskId, _, _) in
                L.onboarding.info("\(taskId) ✈️✈️ fetchProfileAndFollowsTask.processResponseCommand()")
                self?.bg.perform {
                    guard let self, self.sessionID == sessionID else { return }
                    self.processMissingAccountData()
                }
            })

        guard !self.fetchedOwnProfileTask || !self.fetchedFollowsTask else { return }
        backlog.add(fetchProfileAndFollowsTask)
        fetchProfileAndFollowsTask.fetch()
        if !fetchedFollowsTask {
            scheduleFollowingListRetry(pubkey: pubkey, subscriptionID: fetchProfileAndFollowsTask.subscriptionId, retriesRemaining: 2)
        }
    }

    private func scheduleFollowingListRetry(pubkey: String, subscriptionID: String, retriesRemaining: Int) {
        let sessionID = self.sessionID
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + followingListRetryInterval) { [weak self] in
            self?.bg.perform {
                guard let self, self.sessionID == sessionID, self.account != nil, !self.fetchedFollowsTask else { return }
                // The list may have landed through another subscription while this request was waiting.
                self.processKind3()
                guard !self.fetchedFollowsTask else { return }
                guard retriesRemaining > 0 else {
                    Task { @MainActor in
                        ConnectionPool.shared.closeSubscription(subscriptionID)
                        guard let account = AccountsState.shared.loggedInAccount, account.pubkey == pubkey else { return }
                        account.markFollowingListLoadFailed()
                    }
                    return
                }
                // A fresh REQ with the same ID replaces the subscription on each relay.
                self.sendRequest(RM.getAuthorContactsList(pubkey: pubkey, subscriptionId: subscriptionID))
                self.scheduleFollowingListRetry(pubkey: pubkey, subscriptionID: subscriptionID, retriesRemaining: retriesRemaining - 1)
            }
        }
    }

    private func processMissingAccountData() {
        if !fetchedOwnProfileTask { processKind0() }
        if !fetchedFollowsTask { processKind3() }
        if !fetchedOutboxRelaysTask { processKind10002() }
    }
    
    public var didFetchKind3 = PassthroughSubject<Event, Never>()
    
    private func processKind3() {
        L.onboarding.info("✈️✈️ processing kind 3")
        guard let pubkey = self.pubkey else { return }
        guard let account = self.account else { return }
        if let kind3 = Event.fetchReplacableEvent(3, pubkey: pubkey, context: self.bg) {
            didFetchKind3.send(kind3)
            let pTags = kind3.fastPs.map { $0.1 }
            let existingAndCreatedContacts = self.createContactsFromPs(pTags, isOwnAccount: account.isFullAccount)
            account.followingPubkeys.formUnion(Set(pTags))
            
            let tTags = kind3.fastTs.map { $0.1 }
            for tag in tTags {
                account.followingHashtags.insert(tag.lowercased().trimmingCharacters(in: .whitespacesAndNewlines))
            }
            
            DataProvider.shared().saveToDiskNow(.bgContext)
            
            DispatchQueue.main.async {
                guard let loggedInAccount = AccountsState.shared.loggedInAccount,
                      loggedInAccount.pubkey == pubkey else { return }
                // The background save merges asynchronously. Apply the imported
                // additions to the view account before refreshing feed state.
                loggedInAccount.account.followingPubkeys.formUnion(Set(pTags))
                loggedInAccount.finishLoadingFollowingList()
            }
            self.fetchedFollowsTask = true
            
            self.createRelaysFromKind3Content(kind3.content ?? "")
            L.onboarding.info("✈️✈️ created relays from kind 3")
            
            L.onboarding.info("✈️✈️ processed kind 3")
            self.fetchProfilesOfFollows(pTags)
        }
        else {
            L.onboarding.info("✈️✈️ kind 3 not found. ")
        }
    }
    
    private func processKind0() {
        guard let pubkey = self.pubkey else { return }
        if let kind0 = Event.fetchReplacableEvent(0, pubkey: pubkey, context: self.bg) {
            
            self.preloadAccountInfo(kind0)
            
            self.fetchedOwnProfileTask = true
        }
    }
    
    private func processKind10002() {
        L.onboarding.info("✈️✈️ processing kind 10002")
        guard let pubkey = self.pubkey else { return }
        if let kind10002 = Event.fetchReplacableEvent(10002, pubkey: pubkey, context: self.bg) {
            
            self.createRelaysFromKind10002(kind10002)
            self.fetchedOutboxRelaysTask = true
            L.onboarding.info("✈️✈️ created relays from kind 10002")
        }
        else {
            L.onboarding.info("✈️✈️ kind 10002 not found. ")
        }
    }
    
    private func preloadAccountInfo(_ kind0:Event) {
        guard let content = kind0.content else { return }
        guard let account = self.account else { return }
        
        let decoder = JSONDecoder()
        
        guard let metaData = try? decoder.decode(NSetMetadata.self, from: content.data(using: .utf8, allowLossyConversion: false)!) else {
            return
        }

        account.objectWillChange.send()
        account.name = metaData.name ?? ""
        if account.name == "" { // fallback
            account.name = metaData.display_name ?? ""
        }
        account.about = metaData.about ?? ""
        account.picture = metaData.picture ?? ""
        account.banner = metaData.banner ?? ""
        account.nip05 = metaData.nip05 ?? ""
        account.lud16 = metaData.lud16 ?? ""
        account.lud06 = metaData.lud06 ?? ""
        L.onboarding.info("✈️✈️ Preloaded account info")
    }
    
    private func fetchProfilesOfFollows(_ pTags:[String]) {
        guard !self.fetchedProfilesOfFollowsTask else { return }
        let sessionID = self.sessionID
        let fetchProfilesOfFollowsTask = ReqTask(
            prefix: "FPoF-",
            reqCommand: { (taskId) in
                L.onboarding.info("\(taskId) ✈️✈️ fetchProfilesOfFollowsTask.reqCommand()")
                self.sendRequest(RM.getUserMetadata(pubkeys: pTags, subscriptionId: taskId))
            },
            processResponseCommand: { [weak self] (taskId, _, _) in
                self?.bg.perform {
                    guard let self, self.sessionID == sessionID else { return }
                    L.onboarding.info("\(taskId) ✈️✈️ fetchProfilesOfFollowsTask.processResponseCommand()")
                    self.fetchedProfilesOfFollowsTask = true
                }
            })
        backlog.add(fetchProfilesOfFollowsTask)
        fetchProfilesOfFollowsTask.fetch()
    }
    
    private func createContactsFromPs(_ pTags: [String], isOwnAccount: Bool = false) -> [Contact] {
        return pTags.map { pTag in
            let contact = Contact.instance(of: pTag)
            contact.couldBeImposter = isOwnAccount ? 0 : -1 // If we are already following from own account, mark as NOT imposter
            return contact
        }
    }
    
    private func createRelaysFromKind3Content(_ content:String) {
        guard let pubkey = self.pubkey else { return }
        // Load existing relays if found in .content
        if !content.isEmpty, let contentData = content.data(using: .utf8), AccountManager.shared.hasPrivateKey(pubkey: pubkey) {
            do {
                let decoder = JSONDecoder()
                let relays = try decoder.decode(Kind3Relays.self, from: contentData)
                if !relays.relays.isEmpty {
                    L.onboarding.info("✈️✈️✈️ found \(relays.relays.count) existing relays")
                }
                relays.relays.forEach { relay in
                    let fr = CloudRelay.fetchRequest()
                    if relay.url.suffix(1) == "/" {
                        let relayWithoutSlash = String(relay.url.dropLast(1))
                        fr.predicate = NSPredicate(format: "url_ == %@ OR url_ == %@", relay.url.lowercased(), relayWithoutSlash.lowercased())
                    }
                    else {
                        let relayWithSlash = relay.url + "/"
                        fr.predicate = NSPredicate(format: "url_ == %@ OR url_ == %@", relay.url.lowercased(), relayWithSlash.lowercased())
                    }
                    L.onboarding.info("✈️✈️✈️ adding \(relay.url) ")
                    if let existingRelay = try? self.bg.fetch(fr).first {
                        existingRelay.read = relay.readWrite.read ?? false
                        existingRelay.write = relay.readWrite.write ?? false
                    }
                    else {
                        let newRelay = CloudRelay(context: self.bg)
                        newRelay.url_ = relay.url.lowercased()
                        newRelay.read = relay.readWrite.read ?? false
                        newRelay.write = relay.readWrite.write ?? false
                        newRelay.createdAt = Date()
                    }
                }
                RelayConfigHealth.check(context: self.bg)
            } catch {
                L.og.error("Error decoding JSON: \(error)")
            }
        }
    }
    
    private func createRelaysFromKind10002(_ event: Event) {
        guard let pubkey = self.pubkey, AccountManager.shared.hasPrivateKey(pubkey: pubkey) else { return }
        
        let relayTags = event.fastTags.filter { tag in
            tag.0 == "r"
        }
        
        for relayTag in relayTags {
            let relayUrl = normalizeRelayUrl(relayTag.1)
            let fr = CloudRelay.fetchRequest()
            if relayUrl.suffix(1) == "/" {
                let relayWithoutSlash = String(relayUrl.dropLast(1))
                fr.predicate = NSPredicate(format: "url_ == %@ OR url_ == %@", relayUrl, relayWithoutSlash)
            }
            else {
                let relayWithSlash = relayUrl + "/"
                fr.predicate = NSPredicate(format: "url_ == %@ OR url_ == %@", relayUrl, relayWithSlash)
            }
            L.onboarding.info("✈️✈️✈️ adding \(relayUrl) ")
            if let existingRelay = try? self.bg.fetch(fr).first {
                existingRelay.read = relayTag.2 == nil || relayTag.2 == "read"
                existingRelay.write = relayTag.2 == nil || relayTag.2 == "write"
            }
            else {
                let newRelay = CloudRelay(context: self.bg)
                newRelay.url_ = relayUrl
                newRelay.read = relayTag.2 == nil || relayTag.2 == "read"
                newRelay.write = relayTag.2 == nil || relayTag.2 == "write"
                newRelay.createdAt = Date()
            }
            DataProvider.shared().saveToDiskNow(.bgContext)
        }
        RelayConfigHealth.check(context: self.bg)
    }
}
