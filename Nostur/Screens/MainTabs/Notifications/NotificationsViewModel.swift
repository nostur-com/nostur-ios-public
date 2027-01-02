//
//  NotificationsViewModel.swift
//  Nostur
//
//  Created by Fabian Lachman on 24/09/2023.
//

import SwiftUI
import Combine
import CoreData

// Use for user defaults but for specific account setting
func accountSpecificKey(_ accountPubkey: String, forKey: String) -> String {
    return ("as_" + accountPubkey + "_" + forKey)
}

// One-time migration: move legacy (non-account-specific) notification timestamps to the active account's keys
func migrateNotificationTimestampsIfNeeded() {
    let migrationKey = "did_migrate_notification_timestamps_v1"
    guard !UserDefaults.standard.bool(forKey: migrationKey) else { return }
    
    let pubkey = AccountsState.shared.activeAccountPublicKey
    guard !pubkey.isEmpty else { return }
    
    let defaults = UserDefaults.standard
    
    if let existingMentionTs = defaults.object(forKey: "last_local_notification_timestamp") as? Double, existingMentionTs > 0 {
        let accountKey = accountSpecificKey(pubkey, forKey: "last_local_notification_timestamp")
        // Only migrate if the account-specific key doesn't already have a value
        if defaults.object(forKey: accountKey) == nil {
            defaults.setValue(existingMentionTs, forKey: accountKey)
        }
    }
    
    if let existingDMTs = defaults.object(forKey: "last_dm_local_notification_timestamp") as? Double, existingDMTs > 0 {
        let accountKey = accountSpecificKey(pubkey, forKey: "last_dm_local_notification_timestamp")
        if defaults.object(forKey: accountKey) == nil {
            defaults.setValue(existingDMTs, forKey: accountKey)
        }
    }
    
    defaults.setValue(true, forKey: migrationKey)
}

private func markPersistentNotificationsAsRead(
    matching predicate: NSPredicate,
    context: NSManagedObjectContext
) {
    let stores = context.persistentStoreCoordinator?.persistentStores ?? []

    if !stores.isEmpty, stores.allSatisfy({ $0.type == NSSQLiteStoreType }) {
        let request = NSBatchUpdateRequest(entityName: "PersistentNotification")
        request.propertiesToUpdate = ["readAt": NSDate()]
        request.predicate = predicate
        request.resultType = .updatedObjectIDsResultType
        _ = try? context.execute(request) as? NSBatchUpdateResult
    }
    else {
        let request = PersistentNotification.fetchRequest()
        request.predicate = predicate
        if let notifications = try? context.fetch(request) {
            let readAt = Date.now
            for notification in notifications {
                notification.readAt = readAt
            }
        }
    }
}

private func notificationMention(from event: Event, context: NSManagedObjectContext) -> Mention {
    let roomTitle: String? = {
        guard event.kind == 1311,
              let aTag = event.otherAtag ?? event.firstA(),
              let liveEvent = Event.fetchReplacableEvent(aTag: aTag, context: context)
        else { return nil }

        if let title = liveEvent.eventTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
           !title.isEmpty {
            return title
        }

        if let summary = liveEvent.eventSummary?.trimmingCharacters(in: .whitespacesAndNewlines),
           !summary.isEmpty {
            return summary
        }

        return nil
    }()

    return Mention(
        eventID: event.id,
        senderPubkey: event.pubkey,
        createdAt: event.created_at,
        name: event.contact?.anyName ?? "",
        message: event.plainText,
        roomTitle: roomTitle
    )
}

class NotificationsViewModel: ObservableObject {
    
    @Published public var tab = "Mentions" // This is for per column tabs. Use @AppStorage("selected_notifications_tab") for pre-Desktop columns
    public var didLoad = false
    
    // Short uuid
    let id: String = String(UUID().uuidString.prefix(48))
    
    public var isMain: Bool {
        self.id == Self.shared.id
    }
    
    private var account: CloudAccount? {
        didSet {
            self.accountDataCache = account?.toStruct()
        }
    }
    private let accountDataLock = NSLock()
    private var storedAccountData: AccountData?
    private var accountDataCache: AccountData? {
        get { accountDataLock.withLock { storedAccountData } }
        set { accountDataLock.withLock { storedAccountData = newValue } }
    }
    private var readStateSubscription: AnyCancellable?
    private var wipeSubscription: AnyCancellable?
    private var pendingReadKeys = Set<PartialKeyPath<CloudAccount>>()
    private var pubkey: String?
    
    private var lastLocalNotificationAt: Int {
        get {
            let key = pubkey.map { accountSpecificKey($0, forKey: "last_local_notification_timestamp") } ?? "last_local_notification_timestamp"
            return UserDefaults.standard.integer(forKey: key)
        }
        set {
            let key = pubkey.map { accountSpecificKey($0, forKey: "last_local_notification_timestamp") } ?? "last_local_notification_timestamp"
            UserDefaults.standard.setValue(newValue, forKey: key)
        }
    }
    
    // Shared is for the main / currently logged in account
    static let publicNotificationKinds = [1,1111,1222,1244,6,16,7,20,1068,9735,9802,30023,34235,1311]
    static let shared = NotificationsViewModel()
    private var sharedRestoreSubscriptionsSubject = PassthroughSubject<Void, Never>()
    
    @MainActor
    public func load(_ pubkey: String) {
        self.pubkey = pubkey
        pendingReadKeys.removeAll()
        self.didLoad = true
#if DEBUG
        L.og.debug("NotificationViewModel.load(\(pubkey))");
#endif
        badgeSubcription?.cancel()
        badgeSubcription = nil
        wipeSubscription?.cancel()
        wipeSubscription = FollowingGuardian.shared.$unreadWipe
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.objectWillChange.send()
                if self.id == Self.shared.id { self.unreadPublisher.send(self.unread) }
            }
        
        notificationNeedsUpdateSubscription?.cancel()
        notificationNeedsUpdateSubscription = nil
        
        restoreRelaySubSubcription?.cancel()
        restoreRelaySubSubcription = nil

        // Not sure if AccountsState is already ready here so fallback to own fetch
        self.account = AccountsState.shared.accounts.first(where: { $0.publicKey == pubkey }) ?? CloudAccount.fetchAccounts(context: context()).first(where: { $0.publicKey == pubkey })
        
        bg().perform { [weak self] in
            self?.needsUpdate = true
        }
        self.unreadMentions_ = 0
        self.unreadNewPosts_ = 0
        self.unreadNewFollowers_ = 0
        self.unreadReposts_ = 0
        self.unreadReactions_ = 0
        self.unreadZaps_ = 0
        self.unreadFailedZaps_ = 0
        self.unreadRelayConfig_ = 0
        startTimer()
        setupCheckNeedsUpdateListeners()
        setupRestoreRelaySubSubscriptions()
        setupAccountChangedListener()
        if let account { bindReadState(to: account, sync: .shared) }
        if IS_CATALYST {
            setupBadgeNotifications()
        }
        NotificationsViewModel.restoreSubscriptions()
        if isMain {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { // Give time for AUTH / "auth-required:"
                bg().perform { [weak self] in
                    guard let accountData = self?.accountDataCache else { return }
                    self?.checkForEverything(accountData: accountData, force: true)
                }
            }
        }
    }
    private var accountChangedSubscription: AnyCancellable?
    private var badgeSubcription: AnyCancellable?
    
    private func setupAccountChangedListener() {
        guard isMain else { return }
        guard accountChangedSubscription == nil else { return }
        accountChangedSubscription = receiveNotification(.activeAccountChanged)
            .sink { [weak self] notification in
                Task { @MainActor in
                    let account = notification.object as! CloudAccount
                    guard let currentPubkey = self?.pubkey, currentPubkey != account.publicKey else { return }
                    self?.load(account.publicKey)
                }
            }
    }
    
    public var needsUpdate: Bool = true // Importer or other parts will set this flag to true if anything incoming is part of a notification. Only then the notification queries will run. (instead of before, every 15 sec, even for no reason)
    // is true at start, then false after each notification check
    
    public func checkNeedsUpdate(_ notification: PersistentNotification) {
        bg().perform { [weak self] in
            guard let self else { return }
            self.needsUpdate = true
            
#if DEBUG
            L.og.debug("⏱️⏱️ NotificationsViewModel persistent notification update: \(notification.type.rawValue)")
#endif
            
            switch notification.type {
            case .newPosts:
                guard self.isMain, !self.muteNewPosts else { return }
                self.checkForUnreadNewPosts()
            case .newFollowers:
                guard notification.pubkey == self.pubkey, !self.muteFollows else { return }
                self.checkForUnreadNewFollowers()
            case .failedZap, .failedZaps, .failedZapsTimeout, .failedLightningInvoice:
                guard notification.pubkey == self.pubkey else { return }
                self.checkForUnreadFailedZaps()
            case .relayConfigNotOptimal:
                guard self.isMain else { return }
                self.checkForUnreadRelayConfig()
            case .none:
                return
            }
        }
    }
    
    public func checkNeedsUpdate(_ event: Event) {
        guard let accountData = self.accountDataCache else { return }
        guard let pubkey = self.pubkey else { return }
        switch event.kind {
        case 1,1111,1222,1244,4,20,1068,9802,30023,34235,1311: // TODO: Should check if not muted or blocked
            let isMention = event.flags != "is_update"
                && event.pubkey != pubkey
                && event.fastPs.contains(where: { $0.1 == pubkey })
            let decision = Self.mergeNeedsUpdate(current: needsUpdate, eventIsNotification: isMention)
            needsUpdate = decision.needsUpdate
            if isMention {
                ViewUpdates.shared.feedUpdates.send(
                    FeedUpdate(type: .Mentions, accountPubkey: pubkey)
                )
            }
            if decision.shouldCheckNow {
                self.checkForUnreadMentions(accountData: accountData)
            }
        case 6, 16:
            // TODO: Should ignore blocked or muted
            let decision = Self.mergeNeedsUpdate(current: needsUpdate, eventIsNotification: event.otherPubkey == pubkey)
            needsUpdate = decision.needsUpdate
            if decision.shouldCheckNow && !muteReposts {
                self.checkForUnreadReposts(accountData: accountData)
            }
        case 7:
            // TODO: Should ignore if blocked? (NOT zapFromRequest.pubkey IN %@)
            let decision = Self.mergeNeedsUpdate(current: needsUpdate, eventIsNotification: event.otherPubkey == pubkey)
            needsUpdate = decision.needsUpdate
            if decision.shouldCheckNow && !muteReactions {
                self.checkForUnreadReactions(accountData: accountData)
            }
        case 9735:
            // TODO: Should ignore if blocked? (NOT zapFromRequest.pubkey IN %@)
            let decision = Self.mergeNeedsUpdate(current: needsUpdate, eventIsNotification: event.otherPubkey == pubkey)
            needsUpdate = decision.needsUpdate
            if decision.shouldCheckNow && !muteZaps {
                self.checkForUnreadZaps(accountData: accountData)
            }
        default:
            return
        }
    }
    
    /// Feed imports send every saved event through `checkNeedsUpdate`. Unrelated notes must
    /// not clear a pending unread recount; only `checkForEverything` resets the flag.
    static func mergeNeedsUpdate(current: Bool, eventIsNotification: Bool) -> (needsUpdate: Bool, shouldCheckNow: Bool) {
        guard eventIsNotification else {
            return (current, false)
        }
        return (true, !current)
    }
    
    // Total for the notifications tab on the main tab bar
    public var unread: Int {
        unreadMentions + (muteNewPosts ? 0 : unreadNewPosts) + (muteReactions ? 0 : unreadReactions) + (muteZaps ? 0 : (unreadZaps + unreadFailedZaps)) + (muteFollows ? 0 : unreadNewFollowers) + (muteReposts ? 0 : unreadReposts) + unreadRelayConfig
    }
    
    @MainActor
    func unread(for pubkey: String) -> Int {
        self.pubkey == pubkey ? unread : 0
    }

    public var unreadPublisher = PassthroughSubject<Int, Never>()
    
    public var unreadMentions: Int { unreadMentions_ }
    
    public var unreadNewPosts: Int {
        guard !muteNewPosts else { return 0 }
        if self.isMain { // New Posts is no longer account based. 
            return unreadNewPosts_
        }
        return 0 // New Posts is no longer account based.
    }
        
    public var unreadNewFollowers: Int {
        guard !muteFollows else { return 0 }
        let wipe = FollowingGuardian.shared.unreadWipe.contains(pubkey ?? "") ? 1 : 0
        return unreadNewFollowers_ + wipe
    }
    
    public var unreadReposts: Int {
        guard !muteReposts else { return 0 }
        return unreadReposts_
    }
    
    public var unreadReactions: Int {
        guard !muteReactions else { return 0 }
        return unreadReactions_
    }
    
    public var unreadZaps: Int {
        guard !muteZaps else { return 0 }
        return unreadZaps_
    }
    
    public var unreadFailedZaps: Int { unreadFailedZaps_ }
    
    public var unreadRelayConfig: Int { unreadRelayConfig_ }
    
    
    // Don't read these @Published vars, only set them. Use the computed above instead because they correctly return 0 when muted
    @Published var unreadMentions_: Int = 0 {      // 1,1111,1222,1244,20,1068,9802,30023,34235,1311
        didSet {
            if unreadMentions_ > oldValue, let accountPubkey = self.pubkey {
                sendNotification(.newNotification, NewNotification(type: .newMentions, pubkey: accountPubkey))
            }
            if self.id == NotificationsViewModel.shared.id {
                unreadPublisher.send(unread)
            }
        }
    }
    @Published var unreadNewPosts_: Int = 0 {      // 1,20,1068,9802,30023,34235
        didSet {
            if self.id == NotificationsViewModel.shared.id {
                unreadPublisher.send(unread)
            }
        }
    }
    @Published var unreadNewFollowers_: Int = 0 {  // custom
        didSet {
            if unreadNewFollowers_ > oldValue, let accountPubkey = self.pubkey {
                sendNotification(.newNotification, NewNotification(type: .newFollowers, pubkey: accountPubkey))
            }
            if self.id == NotificationsViewModel.shared.id {
                unreadPublisher.send(unread)
            }
        }
    }
    @Published var unreadReposts_: Int = 0 {     // 6
        didSet {
            if unreadReposts_ > oldValue, let accountPubkey = self.pubkey {
                sendNotification(.newNotification, NewNotification(type: .newReposts, pubkey: accountPubkey))
            }
            if self.id == NotificationsViewModel.shared.id {
                unreadPublisher.send(unread)
            }
        }
    }
    @Published var unreadReactions_: Int = 0 {  // 7
        didSet {
            if unreadReactions_ > oldValue, let accountPubkey = self.pubkey {
                sendNotification(.newNotification, NewNotification(type: .newReactions, pubkey: accountPubkey))
            }
            if self.id == NotificationsViewModel.shared.id {
                unreadPublisher.send(unread)
            }
        }
    }
    @Published var unreadZaps_: Int = 0 {       // 9735
        didSet {
            if unreadZaps_ > oldValue, let accountPubkey = self.pubkey {
                sendNotification(.newNotification, NewNotification(type: .newZaps, pubkey: accountPubkey))
            }
            if self.id == NotificationsViewModel.shared.id {
                unreadPublisher.send(unread)
            }
        }
    }
    @Published var unreadFailedZaps_: Int = 0 {  // custom
        didSet {
            if self.id == NotificationsViewModel.shared.id {
                unreadPublisher.send(unread)
            }
        }
    }
    @Published var unreadRelayConfig_: Int = 0 {  // too many read relays
        didSet {
            if self.id == NotificationsViewModel.shared.id {
                unreadPublisher.send(unread)
            }
        }
    }
    
    public var muteFollows: Bool {
        get { UserDefaults.standard.bool(forKey: "notifications_mute_follows") }
        set { UserDefaults.standard.setValue(newValue, forKey: "notifications_mute_follows") }
    }
    
    public var muteReactions: Bool {
        get { UserDefaults.standard.bool(forKey: "notifications_mute_reactions") }
        set { UserDefaults.standard.setValue(newValue, forKey: "notifications_mute_reactions") }
    }
    
    public var muteReposts: Bool {
        get { UserDefaults.standard.bool(forKey: "notifications_mute_reposts") }
        set { UserDefaults.standard.setValue(newValue, forKey: "notifications_mute_reposts") }
    }
    
    public var muteZaps: Bool {
        get { UserDefaults.standard.bool(forKey: "notifications_mute_zaps") }
        set { UserDefaults.standard.setValue(newValue, forKey: "notifications_mute_zaps") }
    }
    
    public var muteNewPosts: Bool {
        get { UserDefaults.standard.bool(forKey: "notifications_mute_new_posts") }
        set { UserDefaults.standard.setValue(newValue, forKey: "notifications_mute_new_posts") }
    }
    
    
    private var timer: Timer?
    
    private let q = NotificationFetchRequests()
    
    // TODO: kind 6 reposts, should check if the reposted post is actually from .pubkey, not just mentioned in p
    
    private var notificationNeedsUpdateSubscription: AnyCancellable?
    
    private func setupCheckNeedsUpdateListeners() {
        guard notificationNeedsUpdateSubscription == nil else { return }
        notificationNeedsUpdateSubscription = FeedsCoordinator.shared.notificationNeedsUpdateSubject
            .sink { [weak self] needsUpdateInfo in
                if let event = needsUpdateInfo.event {
                    self?.checkNeedsUpdate(event)
                }
                else if let persistentNotification = needsUpdateInfo.persistentNotification {
                    self?.checkNeedsUpdate(persistentNotification)
                }
            }
    }
    
    private func setupRestoreRelaySubSubscriptions() {
        if restoreRelaySubSubcription == nil { // Subscribe to the singleton
            restoreRelaySubSubcription = NotificationsViewModel.shared.sharedRestoreSubscriptionsSubject
                .debounce(for: .seconds(1.2), scheduler: RunLoop.main)
                .throttle(for: .seconds(10.0), scheduler: RunLoop.main, latest: false)
                .sink { [weak self] _ in
                    Task { @MainActor in
                        self?.relayCheckNewestNotifications()
                        self?.relayCheckSinceNotifications()
                    }
                }
        }
    }
    
    // Save sub on each instance
    private var restoreRelaySubSubcription: AnyCancellable?
    
    static public func restoreSubscriptions() {
        NotificationsViewModel.shared.sharedRestoreSubscriptionsSubject.send()
    }
    
    @MainActor
    func bindReadState(to account: CloudAccount, sync: ReadStateSync) {
        self.account = account
        self.pubkey = account.publicKey
        readStateSubscription = sync.changedAccounts
            .filter { [weak self] pubkeys in self?.pubkey.map(pubkeys.contains) ?? false }
            .handleEvents(receiveOutput: { [weak self] _ in
                // Invalidate queued results immediately; debounce only the recount.
                self?.accountDataCache = self?.account?.toStruct()
            })
            .debounce(for: .milliseconds(100), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                self?.checkImmediately(reason: "readStateChanged", force: true, refreshSubscriptions: false)
            }
    }

    @MainActor
    func isReadSnapshotCurrent(_ snapshot: AccountData) -> Bool {
        guard let account, !account.isDeleted, accountDataCache == snapshot else { return false }
        // A merge can precede the coordinator's observer callback. Check the live
        // main-context cursors too before publishing a count or scheduling a banner.
        return account.publicKey == snapshot.publicKey &&
            account.lastSeenPostCreatedAt == snapshot.lastSeenPostCreatedAt &&
            account.lastSeenRepostCreatedAt == snapshot.lastSeenRepostCreatedAt &&
            account.lastSeenReactionCreatedAt == snapshot.lastSeenReactionCreatedAt &&
            account.lastSeenZapCreatedAt == snapshot.lastSeenZapCreatedAt
    }

    @MainActor
    func isBackgroundMentionSnapshotCurrent(_ snapshot: AccountData, in context: NSManagedObjectContext = viewContext()) -> Bool {
        // Background refresh can run before AppView has loaded this model.
        guard pubkey == nil || pubkey == snapshot.publicKey,
              !pendingReadKeys.contains(\CloudAccount.lastSeenPostCreatedAt),
              let current = try? CloudAccount.fetchAccount(publicKey: snapshot.publicKey, context: context)
        else { return false }
        return current.lastSeenPostCreatedAt == snapshot.lastSeenPostCreatedAt
    }

    public func checkImmediately(reason: String, force: Bool = false, refreshSubscriptions: Bool = true) {
        Task { @MainActor [weak self] in
            guard let self, let pubkey = self.pubkey else { return }
            let request = CloudAccount.fetchRequest()
            request.predicate = NSPredicate(format: "publicKey_ == %@", pubkey)
            if let account = try? viewContext().fetch(request).first {
                self.account = account
            }
            guard let accountData = self.accountDataCache else { return }
            bg().perform { [weak self] in
                guard let self else { return }
                self.needsUpdate = true
                self.checkForEverything(accountData: accountData, force: force, refreshSubscriptions: refreshSubscriptions)
            }
        }
    }

    @MainActor
    private func setupBadgeNotifications() {
        guard isMain, badgeSubcription == nil else { return }
        Task { @MainActor [weak self] in
            let center = UNUserNotificationCenter.current()
            guard (try? await center.requestAuthorization(options: [.badge, .provisional])) == true,
                  let self, self.badgeSubcription == nil else { return }
            // Use emitted values: objectWillChange runs before @Published stores
            // its new value and used to leave the dock badge one update behind.
            self.badgeSubcription = Publishers.CombineLatest3(
                self.unreadPublisher.prepend(self.unread),
                DMsVM.shared.$unread,
                DMsVM.shared.$unreadNewRequestsCount
            )
            .receive(on: RunLoop.main)
            .sink { notifications, messages, requests in
                setAppIconBadgeCount(notifications + messages + requests, center: center)
            }
        }
    }

    // From now, stays active
    private func relayCheckNewestNotifications() {
        guard let accountPubkey = self.pubkey else { return }
        let calendar = Calendar.current
        let ago = calendar.date(byAdding: .minute, value: -1, to: Date())!
        let sinceNTimestamp = NTimestamp(date: ago)
        
        // Public req for notifications
        req(RM.getMentions(pubkeys: [accountPubkey], kinds: Self.publicNotificationKinds,
                           subscriptionId: "-OPEN-Notifications-\(self.id)", since: sinceNTimestamp),
            activeSubscriptionId: "-OPEN-Notifications-\(self.id)")
        
        // Separate req for kind 4, because possibly needs auth
        
        // 2 days ago to deal with NIP-17 randomized created_at
        let sinceTwoDaysAgo: NTimestamp = NTimestamp(timestamp: Int(Date.now.addingTimeInterval(-2 * 24 * 60 * 60).timeIntervalSince1970))
        req(RM.getMentions(pubkeys: [accountPubkey], kinds: [4,1059],
                           subscriptionId: "-OPEN-Notifications-\(self.id)-A", since: sinceTwoDaysAgo),
            activeSubscriptionId: "-OPEN-Notifications-\(self.id)-A")
    }
    
    @MainActor
    public var requestSince: Int64 { // TODO: If event .created_at, is in the future don't save date
        let oneWeekAgo = (Int64(Date.now.timeIntervalSince1970) - 604_800)
        guard let account else { return oneWeekAgo }
        guard let accountPubkey = self.pubkey else { return oneWeekAgo }
        
        let key = accountSpecificKey(accountPubkey, forKey: "last_dm_local_notification_timestamp")
        let lastDMLocalNotificationTimestamp = UserDefaults.standard.integer(forKey: key)
        
        return [
            oneWeekAgo,
            account.lastSeenRepostCreatedAt,
            account.lastSeenPostCreatedAt,
            account.lastSeenZapCreatedAt,
            account.lastSeenReactionCreatedAt,
            max(Int64(lastDMLocalNotificationTimestamp),oneWeekAgo)
        ].sorted(by: >).first!
    }
    
    // Check since last notification
    @MainActor
    private func relayCheckSinceNotifications() {
        // THIS ONE IS TO CATCH UP, WILL CLOSE AFTER EOSE
        guard let accountPubkey = self.pubkey else { return }
        let since = NTimestamp(timestamp: Int(self.requestSince))
        bg().perform { [weak self] in
            guard let self else { return }
            self.needsUpdate = true
            
            DispatchQueue.main.async {
                req(RM.getMentions(pubkeys: [accountPubkey], kinds: Self.publicNotificationKinds, subscriptionId: "Notifications-CATCHUP-\(self.id)", since: since))
                
                // Separate req for kind 4, because possibly needs auth
                // 2 days ago to deal with NIP-17 randomized created_at
                let sinceTwoDaysAgo: NTimestamp = NTimestamp(timestamp: Int(Date.now.addingTimeInterval(-2 * 24 * 60 * 60).timeIntervalSince1970))
                req(RM.getMentions(pubkeys: [accountPubkey], kinds: [4,1059], subscriptionId: "NotificationsDM-CATCHUP-\(self.id)", since: sinceTwoDaysAgo))
            }
        }
    }
    
    
    // PLAN:
    // Query events for counts
    // But only fetch and parse recent to show on screen.
    
    @MainActor
    private func startTimer() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 15.0, repeats: true) { [weak self] timer in
            bg().perform { [weak self] in
                if (AppState.shared.appIsInBackground && !IS_CATALYST) {
                    guard let accountData = self?.accountDataCache else { return }
                    self?.checkForUnreadMentions(accountData: accountData)
                }
                else {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 4.0) { // Give time for AUTH / "auth-required:"
                        bg().perform { [weak self] in
                            guard let accountData = self?.accountDataCache else { return }
                            self?.checkForEverything(accountData: accountData)
                            
                            if let self, self.id == NotificationsViewModel.shared.id {
                                OfflinePosts.checkForOfflinePosts() // Not really part of notifications but easy to add here and reuse the same timer
                            }
                        }
                    }
                }
            }
        }
        timer?.tolerance = 5.0
    }
    
    private func checkForEverything(accountData: AccountData, force: Bool = false, refreshSubscriptions: Bool = true) {
        guard (!AppState.shared.appIsInBackground || IS_CATALYST) else {
#if DEBUG
            L.og.debug("NotificationViewModel.checkForEverything() \(self.pubkey): skipping, app in background.");
#endif
            return
        }
        shouldBeBg()
        
        defer {
            if isMain && refreshSubscriptions {
                // Enqueue behind the active account's local count queries.
                bg().perform {
                    Task { @MainActor in
                        OtherAccountNotifications.shared.schedule(afterChecking: accountData.publicKey)
                    }
                }
            }
        }

        guard needsUpdate else { return }
                
        guard !Importer.shared.isImporting || force else {
#if DEBUG
            L.og.debug("⏳ NotificationsViewModelcheckForEverything() \(accountData.publicKey) Still importing, new notifications check skipped.");
#endif
            return
        }
        
        needsUpdate = false // don't check again. Wait for something to set needsUpdate to true to check again.
#if DEBUG
        L.og.debug("💜 NotificationsViewModel.checkForEverything() \(accountData.publicKey) needsUpdate, updating unread counts...")
#endif

        if refreshSubscriptions { self.relayCheckNewestNotifications() }
        
        bg().perform { [weak self] in self?.checkForUnreadMentions(accountData: accountData) }
        bg().perform { [weak self] in
            guard let self else { return }
            guard !self.muteNewPosts else { return }
            self.checkForUnreadNewPosts()
        }
        bg().perform { [weak self] in
            guard let self else { return }
            guard !self.muteReposts else { return }
            self.checkForUnreadReposts(accountData: accountData)
        }
        bg().perform { [weak self] in
            guard let self else { return }
            guard !self.muteFollows else { return }
            self.checkForUnreadNewFollowers()
        }
        bg().perform { [weak self] in
            guard let self else { return }
            guard !self.muteReactions else { return }
            self.checkForUnreadReactions(accountData: accountData)
        }
        bg().perform { [weak self] in
            guard let self else { return }
            guard !self.muteZaps else { return }
            self.checkForUnreadZaps(accountData: accountData)
        }
        bg().perform { [weak self] in
            self?.checkForUnreadFailedZaps()
        }
        bg().perform { [weak self] in
            guard let self else { return }
            guard self.isMain else { return }
            self.checkForUnreadRelayConfig()
        }
    }
    
    public func refreshRelayConfigUnread() {
        bg().perform { [weak self] in
            self?.checkForUnreadRelayConfig()
        }
    }
    
    public func checkForUnreadMentions(accountData: AccountData) {
        //TODO: Should check if there is actual mention in .content
        shouldBeBg()
        let unreadMentions = q.unreadMentions(accountData: accountData, context: bg())

        let unreadMentionsCount = unreadMentions.count
        
        // For notifications we don't need to total unread, we need total new since last notification, because we don't want to repeat the same notification
        // Most accurate would be to track per mention if we already had a local notification for it. (TODO)
        // For now we just track the timestamp since last notification. (potential problems: inaccurate timestamps? time zones? not account-based?)
        let mentionsForNotification = !isMain ? [] : unreadMentions
            .filter { ($0.created_at > lastLocalNotificationAt) && (!SettingsStore.shared.receiveLocalNotificationsLimitToFollows || accountData.followingPubkeys.contains($0.pubkey)) }
            .map { notificationMention(from: $0, context: bg()) }
        
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isReadSnapshotCurrent(accountData),
                  !self.pendingReadKeys.contains(\CloudAccount.lastSeenPostCreatedAt) else { return }
            if unreadMentionsCount != self.unreadMentions_ {
                if SettingsStore.shared.receiveLocalNotifications {
                    
                    // Show notification on Mac: ALWAYS (but only for main account)
                    // On iOS: Only if app is in background
                    if isMain && (IS_CATALYST || AppState.shared.appIsInBackground) && !mentionsForNotification.isEmpty {
                        Task { @MainActor in
                            await scheduleMentionNotification(mentionsForNotification, pubkey: accountData.publicKey)
                        }
                    }
                }
                
                self.unreadMentions_ = min(unreadMentionsCount,9999)
            }
        }
    }    
    
    // async for background fetch, copy paste of checkForUnreadMentions() with withCheckedContinuation added
    public func checkForUnreadMentionsBackground(accountData: AccountData) async -> [String] {
#if DEBUG
        L.og.debug("NotificationsViewModel.checkForUnreadMentionsBackground() \(accountData.anyName)")
#endif
        let result: (Int, [Mention])? = await withCheckedContinuation { [weak self] continuation in
            bg().perform {
                guard let self else { continuation.resume(returning: nil); return }
                let fetchRequest = self.q.unreadMentionsQuery(resultType: .managedObjectResultType, accountData: accountData)
                 
                let unreadMentionsWithSpam = ((try? bg().fetch(fetchRequest)) ?? [])
                let unreadMentions = ((try? bg().fetch(fetchRequest)) ?? [])
                    .filter { !$0.isSpam } // need to filter so can't use .countResultType - Also we use it for local notifications now.
                
                    // Hellthread handling
                    .filter {
                    
                        // check if actual mention is in content (if there are more than 20 Ps, potential hellthread)
                        if $0.fastPs.count > 20 {
                            // but always allow if its a root post
                            if $0.replyToId == nil && $0.replyToRootId == nil {
                                return true
                            }
                            
                            // but always allow if direct reply to own post
                            if let replyToId = $0.replyToId {
                                if let replyTo = Event.fetchEvent(id: replyToId, context: bg()) {
                                    if replyTo.pubkey == accountData.publicKey { // direct reply to our post
                                        return true
                                    }
                                    // direct reply to someone elses post, check if we are actually mentioned in content. (we don't check old [0], [1] style...)
                                    return $0.content != nil && $0.content!.contains(accountData.npub)
                                }
                                // We don't have our own event? Maybe new app user
                                return false // fallback to false
                            }
                            
                            // our npub is in content? (we don't check old [0], [1] style...)
                            return $0.content != nil && $0.content!.contains(accountData.npub)
                        }
                        
                        return true
                    }
                    
                let unreadMentionsCount = unreadMentions.count
                
#if DEBUG
                L.og.debug("NotificationsViewModel.checkForUnreadMentionsBackground() \(accountData.anyName): unreadMentionsCount \(unreadMentionsCount), with spam: \(unreadMentionsWithSpam.count)")
#endif
                
                // For notifications we don't need to total unread, we need total new since last notification, because we don't want to repeat the same notification
                // Most accurate would be to track per mention if we already had a local notification for it. (TODO)
                // For now we just track the timestamp since last notification. (potential problems: inaccurate timestamps? time zones? not account-based?)
                let mentionsForNotification = unreadMentions
                    .filter { ($0.created_at > self.lastLocalNotificationAt) && (!SettingsStore.shared.receiveLocalNotificationsLimitToFollows || accountData.followingPubkeys.contains($0.pubkey)) }
                    .map { notificationMention(from: $0, context: bg()) }
                
#if DEBUG
                L.og.debug("NotificationsViewModel.checkForUnreadMentionsBackground() \(accountData.anyName): mentions for notifications: \(mentionsForNotification.count)")
#endif
                
                continuation.resume(returning: (unreadMentionsCount, mentionsForNotification))
            }
        }
        guard let (unreadMentionsCount, mentionsForNotification) = result, !Task.isCancelled else { return [] }
        let countChanged = await MainActor.run {
            guard self.isBackgroundMentionSnapshotCurrent(accountData),
                  unreadMentionsCount != self.unreadMentions_ else { return false }
            self.unreadMentions_ = min(unreadMentionsCount, 9999)
            return true
        }
        if countChanged && !mentionsForNotification.isEmpty {
            return await scheduleMentionNotification(mentionsForNotification, pubkey: accountData.publicKey)
        }
        return []
    }
    
    private func checkForUnreadNewPosts() {
        guard self.isMain else { return } // New Posts is not account based
        shouldBeBg()
        let fetchRequest = q.unreadNewPostsQuery()
        let unreadNewPosts = (try? bg().count(for: fetchRequest)) ?? 0
        
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if unreadNewPosts != self.unreadNewPosts_ {
                self.unreadNewPosts_ = min(unreadNewPosts,9999)
            }
        }
    }
    
    private func checkForUnreadReposts(accountData: AccountData) {
        shouldBeBg()
        
        let fetchRequest = q.unreadRepostsQuery(resultType: .managedObjectResultType, accountData: accountData)
        let unreadReposts = ((try? bg().fetch(fetchRequest)) ?? [])
            .filter { !$0.isSpam } // Need to filter so can't use .countResultType
            .count
        
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isReadSnapshotCurrent(accountData),
                  !self.pendingReadKeys.contains(\CloudAccount.lastSeenRepostCreatedAt) else { return }
            if unreadReposts != self.unreadReposts_ {
                self.unreadReposts_ = min(unreadReposts,9999)
            }
        }
    }
    
    private func checkForUnreadNewFollowers() {
        shouldBeBg()
        guard let accountPubkey = self.pubkey else { return }
        
        let fetchRequest = q.unreadNewFollowersQuery(accountPubkey: accountPubkey)
        let unreadNewFollowers = (try? bg().count(for: fetchRequest)) ?? 0
        
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if unreadNewFollowers != self.unreadNewFollowers_ {
                self.unreadNewFollowers_ = min(unreadNewFollowers,9999)
            }
        }
    }
    
    private func checkForUnreadReactions(accountData: AccountData) {
        shouldBeBg()
        let unreadReactions = q.unreadReactionCount(accountData: accountData, context: bg())

        DispatchQueue.main.async { [weak self] in
            guard let self, self.isReadSnapshotCurrent(accountData),
                  !self.pendingReadKeys.contains(\CloudAccount.lastSeenReactionCreatedAt) else { return }
            if unreadReactions != self.unreadReactions_ {
                self.unreadReactions_ = min(unreadReactions,9999)
            }
        }
    }

    private func checkForUnreadZaps(accountData: AccountData) {
        shouldBeBg()
        
        let fetchRequest = q.unreadZapsQuery(resultType: .managedObjectResultType, accountData: accountData)
        let unreadZaps = ((try? bg().fetch(fetchRequest)) ?? [])
            .filter { !$0.isSpam } // Need to filter so can't use .countResultType
            .count
        
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isReadSnapshotCurrent(accountData),
                  !self.pendingReadKeys.contains(\CloudAccount.lastSeenZapCreatedAt) else { return }
            if unreadZaps != self.unreadZaps_ {
                self.unreadZaps_ = min(unreadZaps,9999)
            }
        }
    }
    
    private func checkForUnreadFailedZaps() {
        shouldBeBg()
        guard let accountPubkey = self.pubkey else { return }
        
        let fetchRequest = q.unreadFailedZapsQuery(accountPubkey: accountPubkey)
        let unreadFailedZaps = (try? bg().count(for: fetchRequest)) ?? 0
        
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if unreadFailedZaps != self.unreadFailedZaps_ {
                self.unreadFailedZaps_ = min(unreadFailedZaps,9999)
            }
        }
    }
    
    private func checkForUnreadRelayConfig() {
        shouldBeBg()
        
        let fetchRequest = q.unreadRelayConfigQuery()
        let unreadRelayConfig = (try? bg().count(for: fetchRequest)) ?? 0
        
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if unreadRelayConfig != self.unreadRelayConfig_ {
                self.unreadRelayConfig_ = min(unreadRelayConfig, 1)
            }
        }
    }
    
    // -- MARK: Mark as read
    
    @MainActor
    private func applyReadTimestamp(_ timestamp: Int64, keyPath: ReferenceWritableKeyPath<CloudAccount, Int64>, accountID: NSManagedObjectID) {
        guard let account, account.objectID == accountID, !account.isDeleted else { return }
        account[keyPath: keyPath] = max(account[keyPath: keyPath], timestamp)
        pendingReadKeys.remove(keyPath)
        ReadStateSync.shared.reconcile([account])
        accountDataCache = account.toStruct()
        guard let context = account.managedObjectContext else { return }
        context.perform {
            guard context.hasChanges else { return }
            do { try context.save() }
            catch { L.og.error("Could not save notification read state: \(error)") }
        }
    }

    // Muted tabs skip unread counting, but opening them still records read progress.
    func needsRead(forTab tab: String) -> Bool {
        switch tab {
        case "Mentions", "Posts": return unreadMentions_ > 0
        case "New Posts": return isMain && (muteNewPosts || unreadNewPosts_ > 0)
        case "Reactions": return muteReactions || unreadReactions_ > 0
        case "Reposts": return muteReposts || unreadReposts_ > 0
        case "Zaps": return muteZaps || unreadZaps_ + unreadFailedZaps_ > 0
        case "Followers": return muteFollows || unreadNewFollowers_ > 0
        default: return false
        }
    }

    @MainActor func markVisibleNotificationsAsRead(_ target: NotificationReadTarget) {
        guard pubkey == target.pubkey else { return }
        if unreadRelayConfig > 0 { markRelayConfigAsRead() }
        guard needsRead(forTab: target.tab) else { return }
        switch target.tab {
        case "Mentions", "Posts": markMentionsAsRead()
        case "New Posts": markNewPostsAsRead()
        case "Reactions": markReactionsAsRead()
        case "Reposts": markRepostsAsRead()
        case "Zaps": markZapsAsRead()
        case "Followers": markNewFollowersAsRead()
        default: break
        }
    }

    @MainActor public func markMentionsAsRead() {
        self.unreadMentions_ = 0
        guard let account = self.account else { return }
        let finishBadgeRead = OtherAccountNotifications.shared.beginRead(.mentions, for: account.publicKey)
        let accountData = account.toStruct()
        self.accountDataCache = accountData
        pendingReadKeys.insert(\CloudAccount.lastSeenPostCreatedAt)
        let accountID = account.objectID
        let lastSeenPostCreatedAt = account.lastSeenPostCreatedAt
        
        bg().perform { [self] in
            let r = q.unreadMentionsQuery(resultType: .managedObjectResultType, accountData: accountData)
            r.fetchLimit = 1
            
            if let mostRecent = try? bg().fetch(r).first {
                let mostRecentCreated_at = mostRecent.created_at
                DispatchQueue.main.async {
                    defer { finishBadgeRead() }
                    self.applyReadTimestamp(mostRecentCreated_at, keyPath: \CloudAccount.lastSeenPostCreatedAt, accountID: accountID)
                }
            }
            else {
#if DEBUG
                L.og.info("🔴🔴 markMentionsAsRead() - Falling back to 2 days before (should not happen)")
#endif
                let twoDaysAgoOrNewer = max(lastSeenPostCreatedAt, (Int64(Date.now.timeIntervalSince1970) - 172_800))
                DispatchQueue.main.async {
                    defer { finishBadgeRead() }
                    self.applyReadTimestamp(twoDaysAgoOrNewer, keyPath: \CloudAccount.lastSeenPostCreatedAt, accountID: accountID)
                }
            }
            DataProvider.shared().saveToDiskNow(.bgContext)
        }
    }
    
    @MainActor public func markNewPostsAsRead() {
        guard self.isMain else { return } // New Posts is not account based
        self.unreadNewPosts_ = 0
        
        bg().perform { [weak self] in
            guard let self = self else { return }
            markPersistentNotificationsAsRead(
                matching: NSPredicate(format: "readAt == nil AND type_ == %@ AND NOT id == nil", PNType.newPosts.rawValue),
                context: bg()
            )

            DataProvider.shared().saveToDiskNow(.bgContext)
        }
    }
    
    @MainActor public func markRepostsAsRead() {
        self.unreadReposts_ = 0
        guard let account = self.account else { return }
        let finishBadgeRead = OtherAccountNotifications.shared.beginRead(.reposts, for: account.publicKey)
        let accountData = account.toStruct()
        self.accountDataCache = accountData
        pendingReadKeys.insert(\CloudAccount.lastSeenRepostCreatedAt)
        let accountID = account.objectID
        let lastSeenRepostCreatedAt = account.lastSeenRepostCreatedAt
        
        bg().perform { [self] in
            let r = q.unreadRepostsQuery(resultType: .managedObjectResultType, accountData: accountData)
            r.fetchLimit = 1
            
            if let mostRecent = try? bg().fetch(r).first {
                let mostRecentCreated_at = mostRecent.created_at
                DispatchQueue.main.async {
                    defer { finishBadgeRead() }
                    self.applyReadTimestamp(mostRecentCreated_at, keyPath: \CloudAccount.lastSeenRepostCreatedAt, accountID: accountID)
                }
            }
            else {
                let twoDaysAgoOrNewer = max(lastSeenRepostCreatedAt, (Int64(Date.now.timeIntervalSince1970) - 172_800))
                DispatchQueue.main.async {
                    defer { finishBadgeRead() }
                    self.applyReadTimestamp(twoDaysAgoOrNewer, keyPath: \CloudAccount.lastSeenRepostCreatedAt, accountID: accountID)
                }
            }
            DataProvider.shared().saveToDiskNow(.bgContext)
        }
    }
    
    @MainActor public func markReactionsAsRead() {
        self.unreadReactions_ = 0
        guard let account = self.account else { return }
        let finishBadgeRead = OtherAccountNotifications.shared.beginRead(.reactions, for: account.publicKey)
        let accountData = account.toStruct()
        self.accountDataCache = accountData
        pendingReadKeys.insert(\CloudAccount.lastSeenReactionCreatedAt)
        let accountID = account.objectID
        let lastSeenReactionCreatedAt = account.lastSeenReactionCreatedAt
        
        bg().perform { [self] in
            let r = q.unreadReactionsQuery(resultType: .managedObjectResultType, accountData: accountData)
            r.fetchLimit = NotificationFetchRequests.FETCH_LIMIT
            
            let mostRecent = ((try? bg().fetch(r)) ?? [])
                .first(where: { !$0.isSpam && !self.q.isDMReaction($0, context: bg()) })
            
            if let mostRecent {
                let mostRecentCreated_at = mostRecent.created_at
                DispatchQueue.main.async {
                    defer { finishBadgeRead() }
                    self.applyReadTimestamp(mostRecentCreated_at, keyPath: \CloudAccount.lastSeenReactionCreatedAt, accountID: accountID)
                }
            }
            else {
                let twoDaysAgoOrNewer = max(lastSeenReactionCreatedAt, (Int64(Date.now.timeIntervalSince1970) - 172_800))
                DispatchQueue.main.async {
                    defer { finishBadgeRead() }
                    self.applyReadTimestamp(twoDaysAgoOrNewer, keyPath: \CloudAccount.lastSeenReactionCreatedAt, accountID: accountID)
                }
            }
            DataProvider.shared().saveToDiskNow(.bgContext)
        }
    }
    
    @MainActor public func markZapsAsRead() {
        self.unreadZaps_ = 0
        self.unreadFailedZaps_ = 0
        guard let account = self.account else { return }
        let finishBadgeRead = OtherAccountNotifications.shared.beginRead(.zaps, for: account.publicKey)
        let accountData = account.toStruct()
        self.accountDataCache = accountData
        pendingReadKeys.insert(\CloudAccount.lastSeenZapCreatedAt)
        let accountID = account.objectID
        let lastSeenZapCreatedAt = account.lastSeenZapCreatedAt
        
        bg().perform { [self] in
            let r = q.unreadZapsQuery(resultType: .managedObjectResultType, accountData: accountData)
            
            r.fetchLimit = 1
            
            let timestamp = (try? bg().fetch(r).first?.created_at)
                ?? max(lastSeenZapCreatedAt, Int64(Date.now.timeIntervalSince1970) - 172_800)

            // Also do failed zap notifications
            markPersistentNotificationsAsRead(
                matching: NSPredicate(format: "readAt == nil AND pubkey == %@ AND type_ IN %@", accountData.publicKey, [PNType.failedLightningInvoice.rawValue,PNType.failedZap.rawValue,PNType.failedZaps.rawValue,PNType.failedZapsTimeout.rawValue]),
                context: bg()
            )

            DataProvider.shared().saveToDiskNow(.bgContext) {
                DispatchQueue.main.async {
                    defer { finishBadgeRead() }
                    self.applyReadTimestamp(timestamp, keyPath: \CloudAccount.lastSeenZapCreatedAt, accountID: accountID)
                }
            }
        }
    }
    
    @MainActor public func markNewFollowersAsRead() {
        guard let accountPubkey = self.pubkey else { return }
        self.unreadNewFollowers_ = 0
        let finishBadgeRead = OtherAccountNotifications.shared.beginRead(.followers, for: accountPubkey)
        
        bg().perform { [weak self] in

            markPersistentNotificationsAsRead(
                matching: NSPredicate(
                    format: "readAt == nil AND pubkey == %@ AND type_ == %@ AND NOT id == nil",
                    accountPubkey,
                    PNType.newFollowers.rawValue
                ),
                context: bg()
            )

            DataProvider.shared().saveToDiskNow(.bgContext) {
                DispatchQueue.main.async { [weak self] in
                    finishBadgeRead()
                    // A count query may have finished while the save was pending.
                    if self?.pubkey == accountPubkey { self?.unreadNewFollowers_ = 0 }
                }
            }
        }
    }
    
    @MainActor public func markRelayConfigAsRead() {
        guard self.isMain else { return }
        self.unreadRelayConfig_ = 0
        
        bg().perform {
            markPersistentNotificationsAsRead(
                matching: NSPredicate(
                    format: "readAt == nil AND type_ == %@ AND NOT id == nil",
                    PNType.relayConfigNotOptimal.rawValue
                ),
                context: bg()
            )
            DataProvider.shared().saveToDiskNow(.bgContext)
        }
    }
    
}

class NotificationFetchRequests {
    
    static let FETCH_LIMIT = 999
    
    func unreadMentions(accountData: AccountData, context: NSManagedObjectContext) -> [Event] {
        let fetchRequest = unreadMentionsQuery(resultType: .managedObjectResultType, accountData: accountData)

        return ((try? context.fetch(fetchRequest)) ?? [])
            .filter { !$0.isSpam } // need to filter so can't use .countResultType - Also we use it for local notifications now.

            // Hellthread handling
            .filter {

                // check if actual mention is in content (if there are more than 20 Ps, potential hellthread)
                if $0.fastPs.count > 20 {
                    // but always allow if its a root post
                    if $0.replyToId == nil && $0.replyToRootId == nil {
                        return true
                    }

                    // but always allow if direct reply to own post
                    if let replyToId = $0.replyToId {
                        if let replyTo = Event.fetchEvent(id: replyToId, context: context) {
                            if replyTo.pubkey == accountData.publicKey { // direct reply to our post
                                return true
                            }
                            // direct reply to someone elses post, check if we are actually mentioned in content. (we don't check old [0], [1] style...)
                            return $0.content != nil && $0.content!.contains(accountData.npub)
                        }
                        // We don't have our own event? Maybe new app user
                        return false // fallback to false
                    }

                    // our npub is in content? (we don't check old [0], [1] style...)
                    return $0.content != nil && $0.content!.contains(accountData.npub)
                }

                return true
            }
    }

    func unreadReactionCount(accountData: AccountData, context: NSManagedObjectContext) -> Int {
        let request = unreadReactionsQuery(resultType: .managedObjectResultType, accountData: accountData)
        return ((try? context.fetch(request)) ?? [])
            .filter { !$0.isSpam && !isDMReaction($0, context: context) }
            .count
    }

    // Giftwrapped DM reactions can still leak into normal reaction queries.
    // Treat as DM reaction if the reaction itself has a groupId or if its target event is a DM kind/group.
    fileprivate func isDMReaction(_ event: Event, context: NSManagedObjectContext) -> Bool {
        guard event.kind == 7 else { return false }
        if event.groupId != nil { return true }
        guard let reactionToId = event.reactionToId,
              let target = Event.fetchEvent(id: reactionToId, context: context) else { return false }
        return target.groupId != nil || [4, 14, 15].contains(target.kind)
    }

    func unreadMentionsQuery(resultType: NSFetchRequestResultType = .countResultType, accountData: AccountData) -> NSFetchRequest<Event> {
        let mutedRootIds = AppState.shared.bgAppState.mutedRootIds
        let blockedPubkeys = AppState.shared.bgAppState.blockedPubkeys

        let r = Event.fetchRequest()
        r.predicate = NSPredicate(format:
                                    "created_at > %i " +
                                    "AND NOT pubkey IN %@ " +
                                    "AND kind IN {1,1111,1222,1244,20,1068,9802,30023,34235,1311} " +
                                    "AND tagsSerialized CONTAINS %@ " +
                                    "AND NOT id IN %@ " + // mutedRootIds
                                    "AND (replyToRootId == nil OR NOT replyToRootId IN %@) " + // mutedRootIds
                                    "AND (replyToId == nil OR NOT replyToId IN %@) " + // mutedRootIds
                                    "AND flags != \"is_update\" ",
                                    accountData.lastSeenPostCreatedAt,
                                    blockedPubkeys + [accountData.publicKey],
                                    serializedP(accountData.publicKey),
                                    mutedRootIds,
                                    mutedRootIds,
                                    mutedRootIds)
        
        r.fetchLimit = Self.FETCH_LIMIT
        r.sortDescriptors = [NSSortDescriptor(keyPath:\Event.created_at, ascending: false)]
        r.resultType = resultType
        
        return r
    }
    
    func unreadNewPostsQuery(resultType: NSFetchRequestResultType = .countResultType) -> NSFetchRequest<PersistentNotification> {
        let r = PersistentNotification.fetchRequest()
        r.predicate = NSPredicate(format: "readAt == nil AND type_ == %@ AND NOT id == nil", PNType.newPosts.rawValue)
        r.fetchLimit = Self.FETCH_LIMIT
        r.sortDescriptors = [NSSortDescriptor(keyPath:\PersistentNotification.createdAt, ascending: false)]
        r.resultType = .countResultType
        r.resultType = resultType
         
        return r
    }
    
    func unreadRepostsQuery(resultType: NSFetchRequestResultType = .countResultType, accountData: AccountData) -> NSFetchRequest<Event> {
        let mutedRootIds = AppState.shared.bgAppState.mutedRootIds
        let blockedPubkeys = AppState.shared.bgAppState.blockedPubkeys

        let r = Event.fetchRequest()
        r.predicate = NSPredicate(format:
                                    "created_at > %i " +
                                    "AND otherPubkey == %@ " +
                                    "AND kind IN {6,16} " +
                                    "AND NOT pubkey IN %@ " +
                                    "AND NOT id IN %@ ",
                                    accountData.lastSeenRepostCreatedAt,
                                    accountData.publicKey,
                                    (blockedPubkeys + [accountData.publicKey]),
                                    mutedRootIds)
        
        r.fetchLimit = Self.FETCH_LIMIT
        r.sortDescriptors = [NSSortDescriptor(keyPath:\Event.created_at, ascending: false)]
        r.resultType = resultType
        
        return r
    }
    
    func unreadNewFollowersQuery(resultType: NSFetchRequestResultType = .countResultType, accountPubkey: String) -> NSFetchRequest<PersistentNotification> {
        let r = PersistentNotification.fetchRequest()
        r.predicate = NSPredicate(format: "readAt == nil AND type_ == %@ AND pubkey == %@ AND NOT id == nil", PNType.newFollowers.rawValue, accountPubkey)
        r.fetchLimit = Self.FETCH_LIMIT
        r.sortDescriptors = [NSSortDescriptor(keyPath:\PersistentNotification.createdAt, ascending: false)]
        r.resultType = .countResultType
        r.resultType = resultType
         
        return r
    }
    
    func unreadReactionsQuery(resultType: NSFetchRequestResultType = .countResultType, accountData: AccountData) -> NSFetchRequest<Event> {
        let blockedPubkeys = AppState.shared.bgAppState.blockedPubkeys
        let r = Event.fetchRequest()
        r.predicate = NSPredicate(format:
                                    "created_at > %i " +
                                    "AND otherPubkey == %@ " +
                                    "AND groupId == nil " + // Skip DM reactions
                                    "AND NOT pubkey IN %@ " +
                                    "AND kind == 7",
                                    accountData.lastSeenReactionCreatedAt,
                                    accountData.publicKey,
                                    (blockedPubkeys + [accountData.publicKey]))
        r.fetchLimit = Self.FETCH_LIMIT
        r.sortDescriptors = [NSSortDescriptor(keyPath:\Event.created_at, ascending: false)]
        r.resultType = resultType
        
        return r
    }
    
    func unreadZapsQuery(resultType: NSFetchRequestResultType = .countResultType, accountData: AccountData) -> NSFetchRequest<Event> {
        let blockedPubkeys = AppState.shared.bgAppState.blockedPubkeys

        let r = Event.fetchRequest()
        r.predicate = NSPredicate(format:
                                    "created_at > %i " + // AFTER LAST SEEN
                                    "AND otherPubkey == %@" + // ONLY TO ME
                                    "AND kind == 9735 " + // ONLY ZAPS
                                    "AND NOT fromPubkey IN %@", // NOT FROM BLOCKED PUBKEYS. TODO: Maybe need another index like .otherPubkey
                                    accountData.lastSeenZapCreatedAt,
                                    accountData.publicKey,
                                    blockedPubkeys)
        r.fetchLimit = Self.FETCH_LIMIT
        r.sortDescriptors = [NSSortDescriptor(keyPath:\Event.created_at, ascending: false)]
        r.resultType = resultType
        
        return r
    }
    
    func unreadFailedZapsQuery(resultType: NSFetchRequestResultType = .countResultType, accountPubkey: String) -> NSFetchRequest<PersistentNotification> {
        let r = PersistentNotification.fetchRequest()
        r.predicate = NSPredicate(format: "readAt == nil AND pubkey == %@ AND type_ IN %@", 
                                  accountPubkey,
                                  [
                                    PNType.failedZap.rawValue,
                                    PNType.failedZaps.rawValue, // Error
                                    PNType.failedZapsTimeout.rawValue, // Timeout
                                    PNType.failedLightningInvoice.rawValue
                                  ]
        )
        r.fetchLimit = Self.FETCH_LIMIT
        r.sortDescriptors = [NSSortDescriptor(keyPath:\PersistentNotification.createdAt, ascending: false)]
        r.resultType = resultType
                
        return r
    }
    
    func unreadRelayConfigQuery(resultType: NSFetchRequestResultType = .countResultType) -> NSFetchRequest<PersistentNotification> {
        let r = PersistentNotification.fetchRequest()
        r.predicate = NSPredicate(format: "readAt == nil AND type_ == %@ AND NOT id == nil", PNType.relayConfigNotOptimal.rawValue)
        r.fetchLimit = 1
        r.sortDescriptors = [NSSortDescriptor(keyPath:\PersistentNotification.createdAt, ascending: false)]
        r.resultType = resultType
        return r
    }
}

struct NewNotification {
    let type: NewNotificationType
    let pubkey: String
}

enum NewNotificationType {
    case newMentions
    case newUnreadNewPosts
    case newReposts
    case newReactions
    case newZaps
    case newFollowers
}
