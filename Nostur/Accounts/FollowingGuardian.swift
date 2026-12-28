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
            .debounce(for: .seconds(7), scheduler: RunLoop.main)
            .sink { notification in
                let account = notification.object as! CloudAccount
                guard account.isFullAccount else { return }
#if DEBUG
                L.user.debug("Fetch kind 0 and 3, 7 seconds after .activeAccountChanged")
#endif
                req(RM.getAuthorContactsList(pubkey: account.publicKey, subscriptionId: "RM.getAuthorContactsList"))
                req(RM.getUserMetadata(pubkey: AccountsState.shared.activeAccountPublicKey, subscriptionId: "RM.getUserMetadata"))
            }
            .store(in: &subscriptions)
    }
    
    @MainActor
    func presentReview(for key: String) {
        guard key == AccountsState.shared.activeAccountPublicKey,
              let review = followingStore.reviews[key] else { return }
        guard review.pubkeys.count < 10 else {
            sendNotification(.requestConfirmationChangedFollows, review)
            return
        }
        let context = bg()
        Task { @MainActor in
            let names = await context.perform {
                Contact.fetchByPubkeys(Array(review.pubkeys), context: context)
                    .map { String($0.anyName.prefix(30)) }.joined(separator: ", ")
            }
            guard key == AccountsState.shared.activeAccountPublicKey,
                  self.followingStore.reviews[key]?.id == review.id else { return }
            var named = review
            named.namesString = names
            sendNotification(.requestConfirmationChangedFollows, named)
        }
    }

    @MainActor
    func resolve(_ review: RemovedPubkeys, on account: CloudAccount, action: ReviewAction) {
        let key = account.publicKey
        guard key == review.accountPubkey, key == AccountsState.shared.activeAccountPublicKey,
              followingStore.reviews[key]?.id == review.id else { return }
        followingStore.reviews[key] = nil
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
        account.followingPubkeys.subtract(pubkeys)
        followingStore.record(account, origin: .guardian)
        AccountsState.shared.loggedInAccount?.reloadFollows()
        DataProvider.shared().saveToDiskNow()
    }
}

// MARK: - When is a contact list loaded?

// The app saves each list that a relay sends. A saved list counts as loaded only after our follows have it,
// because the next list that we publish replaces it.
extension FollowingGuardian {

    @MainActor
    func reconcileCloud(_ account: CloudAccount) {
        let missing = followingStore.reconcileCloud(account)
        guard !missing.isEmpty else { return }
        let key = account.publicKey
        let allMissing = missing.union(followingStore.reviews[key]?.pubkeys ?? [])
        holdForReview(allMissing, key: key)
        presentReview(for: key)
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
    func mergeCachedList(_ list: NEvent) {
        guard let la = AccountsState.shared.loggedInAccount, la.pubkey == list.publicKey,
              la.account.publicKey == list.publicKey, !didReceiveContactListThisSession else { return }
        merge(list, into: la.account)
        la.finishLoadingFollowingList()
    }

    @MainActor
    func receivedNewContactList(_ list: NEvent) {
        let key = list.publicKey
        let accounts = AccountsState.shared.accounts.filter { !$0.isDeleted && $0.publicKey == key }
        guard let account = accounts.first else { return }
        let previous = followingStore.latest[key]
        guard list.kind == .contactList, list.createdAt.timestamp < Int.max else { return }
        if let previous, previous.createdAt.timestamp > list.createdAt.timestamp ||
            (previous.createdAt.timestamp == list.createdAt.timestamp && previous.id < list.id) { return }
        let queued = Unpublisher.shared.queuedContactList(of: key)
        let pending = followingStore.pendingRemovals(for: key)
        accounts.forEach { $0.invalidateFollowingCaches() }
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
        let repeated = previous?.id == list.id
        followingStore.latest[key] = list
        for row in accounts {
            merge(list, into: row)
            if let queued, queued.id != list.id { merge(queued, into: row) }
        }
        if accounts.count == 1 { followingStore.merged(account) }
        followingStore.record(account, origin: .relay)
        if !repeated {
            followingStore.reviews[key] = nil
            if !missing.isEmpty, account.isFullAccount {
                holdForReview(missing, key: key)
            }
        }
        if key == accountPubkey {
            didReceiveContactListThisSession = true
            if let la = AccountsState.shared.loggedInAccount, la.pubkey == key, la.account.publicKey == key {
                la.finishLoadingFollowingList()
            }
            if followingStore.reviews[key] != nil { presentReview(for: key) }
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
            guard pubkey == accountPubkey, !didReceiveContactListThisSession else { return }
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
            // When the list loaded while we waited, a second merge could undo an unfollow
            guard let newest, current == session, pubkey == accountPubkey, !didReceiveContactListThisSession else { return }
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
        session = UUID()
        contactListSearchPubkey = nil
        pubkeyWithoutContactList = nil
        accountPubkey = account.publicKey
        // A brand new account has no list. For the others, wait for kind 3 from a relay.
        didReceiveContactListThisSession = followingStore.activate(account)
    }

    @MainActor
    func canPublishContactList(for account: CloudAccount) -> Bool {
        guard !account.isDeleted, !DataProvider.shared().hasActiveCloudKitImport,
              followingStore.isConsistent(account),
              followingStore.reviews[account.publicKey] == nil else { return false }
        if account.publicKey == accountPubkey { return didReceiveContactListThisSession }
        return followingStore.hasMergedList(for: account)
    }

    // Runs the change only when the new list cannot replace a list that did not load yet.
    // Otherwise it asks the user to start a new list, or tells why nothing changed.
    @MainActor
    func changeFollows(of account: CloudAccount, _ change: @escaping @MainActor () -> Void) {
        if followingStore.reviews[account.publicKey] != nil, account.publicKey == accountPubkey {
            presentReview(for: account.publicKey)
            return
        }
        // A read-only account publishes nothing
        if canPublishContactList(for: account) || !account.isFullAccount {
            change()
        }
        else if account.publicKey != accountPubkey {
            showAlert(.otherAccount)
        }
        else if canStartContactList(for: account) {
            let current = session
            showAlert(.startNewList(onAgree: {
                Task {
                    guard current == self.session, !account.isDeleted else { return }
                    // The list can arrive while the question is on screen
                    if !self.canPublishContactList(for: account) {
                        guard await self.startContactList(for: account) else { return self.showAlert(.notLoaded) }
                    }
                    guard current == self.session, self.canPublishContactList(for: account) else { return }
                    change()
                }
            }))
        }
        else {
            showAlert(.notLoaded)
            // The first request can fail, for example without internet
            checkForUpdatedContactList()
            // When no relay has a list, the next try asks to start a new one
            Task { await searchContactList(for: account) }
        }
    }
}

enum ContactListAlert {
    case startNewList(onAgree: @MainActor () -> Void)
    case notLoaded
    case otherAccount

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
        else {
            addButton(String(localized: "OK"), .default)
        }
        presenter.present(alert, animated: true)
    }

    private var title: String {
        switch self {
        case .startNewList: String(localized: "No following list found. Start a new one?")
        case .notLoaded, .otherAccount: String(localized: "Your following list has not loaded yet")
        }
    }

    private var message: String {
        switch self {
        case .startNewList: String(localized: "If you already follow people in another app, the new list can replace that list.")
        case .notLoaded: String(localized: "Nothing was changed. Try again when the list has loaded.")
        case .otherAccount: String(localized: "Nothing was changed. Switch to this account first, then try again.")
        }
    }
}

// MARK: - Accounts that have no contact list yet

extension FollowingGuardian {

    @MainActor
    func canStartContactList(for account: CloudAccount) -> Bool {
        pubkeyWithoutContactList == account.publicKey && account.followingPubkeys.isEmpty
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
