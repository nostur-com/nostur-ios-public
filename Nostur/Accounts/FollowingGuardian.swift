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
    
    @Published var didReceiveContactListThisSession = false

    // The account that didReceiveContactListThisSession belongs to
    var accountPubkey: String?

    // Tests replace it
    var showAlert: @MainActor (ContactListAlert) -> Void = { $0.show() }

    // Set when every relay answered that this account has no contact list (kind 3).
    // It only enables the Follow button. startContactList asks the relays again.
    @Published private(set) var pubkeyWithoutContactList: String?
    private var contactListSearchPubkey: String?

    static let shared = FollowingGuardian()
    
    var subscriptions = Set<AnyCancellable>()
    var checkForNewTimer:Timer?
    
    init() {
#if DEBUG
        if ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PREVIEWS"] == "1" {
            return
        }
#endif
        listenForNewContactListEvents()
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
    
    func listenForNewContactListEvents() {
        receiveNotification(.newFollowingListFromRelay)
            .receive(on: RunLoop.main)
            .sink { [weak self] notification in
                let nEvent = notification.object as! NEvent
                guard nEvent.kind == .contactList else { return }
                guard nEvent.publicKey == AccountsState.shared.activeAccountPublicKey else { return }
                guard let loggedInAccount = AccountsState.shared.loggedInAccount else { return }
                let account = loggedInAccount.account
                
                // TODO: Ask about removed contacts for all accounts, not just active
                let removed = account.followingPubkeys.subtracting(nEvent.pTags())

                Task { @MainActor in
                    self?.merge(nEvent, into: account)
                    guard loggedInAccount.pubkey == nEvent.publicKey else { return }
                    loggedInAccount.finishLoadingFollowingList()
                }
                
                guard account.isFullAccount else { return }
                
                if !removed.isEmpty {
                    if removed.count < 10 {
                        bg().perform {
                            let removedContacts = Contact.fetchByPubkeys(Array(removed), context: bg())
                            let names = removedContacts.map { String($0.anyName.prefix(30)) }.joined(separator: ", ")
                            DispatchQueue.main.async {
                                sendNotification(.requestConfirmationChangedFollows, RemovedPubkeys(pubkeys: removed, namesString: names))
                            }
                        }
                    }
                    else {
                        sendNotification(.requestConfirmationChangedFollows, RemovedPubkeys(pubkeys: removed))
                        L.og.info("FollowingGuardian: receiveNotification(.newFollowingListFromRelay): removed: \(removed)")
                    }
                }
            }
            .store(in: &subscriptions)
    }
    
    func followNewContacts(added :Set<String>, account: CloudAccount) {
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
    
    func followTags(_ tags:[String], account: CloudAccount) {
        guard !tags.isEmpty else { return }
        account.objectWillChange.send()
        for tag in tags {
            account.followingHashtags.insert(tag.lowercased().trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }
    
    func restoreFollowing(removed: Set<String>, republish: Bool = true) {
        guard let account = account() else { return }
        let context = bg()
        
        // The contacts that were removed need to be added back
        for pubkey in removed {
            account.followingPubkeys.insert(pubkey)
        }
        
        context.perform {
            for pubkey in removed {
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
                AccountsState.shared.loggedInAccount?.reloadFollows()
                guard republish else { return }
                account.publishNewContactList(restoring: true)
            }
        }
    }
    
    @MainActor
    func removeFollowing(_ pubkeys:Set<String>) {
        guard let account = account() else { return }
        account.followingPubkeys.subtract(pubkeys)
        AccountsState.shared.loggedInAccount?.reloadFollows()
        DataProvider.shared().saveToDiskNow()
    }
}

// MARK: - When is a contact list loaded?

// The app saves each list that a relay sends. A saved list counts as loaded only after our follows have it,
// because the next list that we publish replaces it.
extension FollowingGuardian {

    // A list that is new to the app. Merge it also for an account that is not active: an account that was
    // created in Nostur does not wait for its list, so nothing would merge it later.
    @MainActor
    func receivedNewContactList(_ list: NEvent) {
        // iCloud can give duplicates of an account, until the app removes them
        let accounts = AccountsState.shared.accounts.filter { $0.publicKey == list.publicKey }
        guard let account = accounts.first else { return }
        accounts.forEach { merge(list, into: $0) }

        // A change that waits to be sent would replace this list, so build it again with the follows of both lists.
        // It passed the check before, and the user can have another account now. So skip the check.
        if let queued = Unpublisher.shared.queuedContactList(of: list.publicKey), queued.id != list.id {
            merge(queued, into: account) // A duplicate can have other follows
            account.publishNewContactList(restoring: true)
        }

        guard list.publicKey == accountPubkey else { return }
        didReceiveContactListThisSession = true
#if DEBUG
        L.og.info("🙂🙂 FollowingGuardian.didReceiveContactListThisSession")
#endif
    }

    // A list that the app has already, or an older one. Our follows can still miss the newest saved list,
    // for example when the app saved it before the user added the account.
    func receivedKnownContactList(of pubkey: String) {
        Task { @MainActor in
            guard pubkey == accountPubkey, !didReceiveContactListThisSession else { return }
            let queued = Unpublisher.shared.queuedContactList(of: pubkey)
            let context = bg()
            let newest = await context.perform { Self.newestContactList(of: pubkey, queued: queued, context: context) }
            // When the list loaded while we waited, a second merge could undo an unfollow
            guard let newest, !didReceiveContactListThisSession else { return }
            receivedNewContactList(newest)
        }
    }

    // The app saves its own new list only when it sends it, some seconds after the change. Until then the newest
    // saved list is older, and could undo an unfollow. Read the queue before you enter the context: Unpublisher asks
    // the context to save a list when it removes it from the queue, so we always find the list in one of the two.
    static func newestContactList(of pubkey: String, queued: NEvent?, context: NSManagedObjectContext) -> NEvent? {
        let saved = Event.fetchMostRecentEventBy(pubkey: pubkey, andKind: 3, context: context)?.toNEvent()
        guard let queued, queued.createdAt.timestamp >= saved?.createdAt.timestamp ?? 0 else { return saved }
        return queued
    }

    // Never removes a follow. An app that lost the list can be the one that published the newest list.
    @MainActor
    private func merge(_ list: NEvent, into account: CloudAccount) {
        account.invalidateFollowingCaches() // A change from iCloud does not update them
        let follows = Set(list.pTags().filter(isValidPubkey))
        followNewContacts(added: follows.subtracting(account.followingPubkeys), account: account)
        followTags(list.tTags(), account: account)
    }
}

// MARK: - The check for every action that publishes the contact list

extension FollowingGuardian {

    // Call it for another account, and also for a new key of the same account
    @MainActor
    func accountChanged(to account: CloudAccount) {
        accountPubkey = account.publicKey
        // A brand new account has no list. For the others, wait for kind 3 from a relay.
        didReceiveContactListThisSession = account.flagsSet.contains("nostur_created")
    }

    // We only know if the list of the active account has loaded. For another account the answer is no,
    // except when it was created in Nostur.
    @MainActor
    func canPublishContactList(for account: CloudAccount) -> Bool {
        if account.flagsSet.contains("nostur_created") { return true }
        return didReceiveContactListThisSession && account.publicKey == accountPubkey
    }

    // Runs the change only when the new list cannot replace a list that did not load yet.
    // Otherwise it asks the user to start a new list, or tells why nothing changed.
    @MainActor
    func changeFollows(of account: CloudAccount, _ change: @escaping @MainActor () -> Void) {
        // A read-only account publishes nothing
        if canPublishContactList(for: account) || !account.isFullAccount {
            change()
        }
        else if account.publicKey != accountPubkey {
            showAlert(.otherAccount)
        }
        else if canStartContactList(for: account) {
            showAlert(.startNewList(onAgree: {
                Task {
                    // The list can arrive while the question is on screen
                    if !self.canPublishContactList(for: account) {
                        guard await self.startContactList(for: account) else { return self.showAlert(.notLoaded) }
                    }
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
    }

    // A later call tries again when a relay did not answer
    @MainActor
    func searchContactList(for account: CloudAccount) async {
        let pubkey = account.publicKey
        guard !didReceiveContactListThisSession, pubkeyWithoutContactList != pubkey, contactListSearchPubkey != pubkey else { return }
        contactListSearchPubkey = pubkey
        let isConfirmed = await hasNoContactList(account)
        if contactListSearchPubkey == pubkey { contactListSearchPubkey = nil }
        if isConfirmed { pubkeyWithoutContactList = pubkey }
    }

    // Call only after the user agreed to start a new list. This asks the relays again,
    // because the list or the relay settings can change after the first search.
    @MainActor
    func startContactList(for account: CloudAccount) async -> Bool {
        guard await hasNoContactList(account) else {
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
        guard await Self.relaysHaveNoContactList(of: pubkey) else { return false }
        // The account can change, or a list can arrive, while we wait
        return !didReceiveContactListThisSession
            && AccountsState.shared.activeAccountPublicKey == pubkey
            && account.followingPubkeys.isEmpty
    }

    // A timeout, an error or an incomplete answer must never count as "no list":
    // the list can still exist, and a new list would replace it.
    @MainActor
    private static func relaysHaveNoContactList(of pubkey: String) async -> Bool {
        let bgContext = bg()
        let (relays, storedEvents) = await bgContext.perform {
            // Include write-only relays. We publish there, so a new list would replace an old one there.
            let relays = CloudRelay.fetchAll(context: bgContext).map { $0.toStruct() }.filter { $0.read || $0.write }
            let events = [3, 10002].compactMap { Event.fetchReplacableEvent($0, pubkey: pubkey, context: bgContext) }
            return (relays, events.map { (kind: Int($0.kind), createdAt: $0.created_at, tags: $0.tags().map(\.tag)) })
        }
        guard !relays.isEmpty, !storedEvents.contains(where: { $0.kind == 3 }) else { return false }

        let answers = await withTaskGroup(of: (relay: RelayData, page: YearReviewRelayPage?).self) { group in
            for relay in relays {
                group.addTask {
                    (relay, try? await YearReviewRelayInbox.request(relay: relay, filter: ["authors": [pubkey], "kinds": [3, 10002]]))
                }
            }
            return await group.reduce(into: []) { $0.append($1) }
        }

        let relaysWithList = answers.filter { $0.page?.events.contains { $0.kind == 3 } ?? false }.map(\.relay)
        guard relaysWithList.isEmpty else {
            // The request above does not import events. Import the list, that also enables the Follow button.
            relaysWithList.forEach { ConnectionPool.shared.addConnection($0) }
            req(RM.getAuthorContactsList(pubkey: pubkey), relays: Set(relaysWithList))
            return false
        }
        guard answers.allSatisfy({ $0.page?.hasMore == false }) else { return false }

        // The account can publish to a relay that is not in our settings, so we did not ask it
        let receivedEvents = answers.flatMap { $0.page?.events ?? [] }.map { (kind: $0.kind, createdAt: $0.createdAt, tags: $0.tags) }
        let relayList = (storedEvents + receivedEvents).filter { $0.kind == 10002 }.max { $0.createdAt < $1.createdAt }
        let writeRelays = (relayList?.tags ?? [])
            .filter { $0.first == "r" && $0[safe: 2] != "read" }
            .compactMap { $0[safe: 1] }
            .map { RelayData.new(url: $0).id }
        return Set(writeRelays).isSubset(of: relays.map(\.id))
    }
}
