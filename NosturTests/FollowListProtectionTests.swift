import CoreData
import NostrEssentials
import XCTest
@testable import Nostur

/// An action that publishes a new contact list (kind 3) must wait until the old one has loaded.
@MainActor
final class FollowListProtectionTests: XCTestCase {
    private let guardian = FollowingGuardian.shared
    private var testContext: NSManagedObjectContext!
    private var accounts: [CloudAccount] = []
    private var alerts: [ContactListAlert] = []

    private var wasReceived = false
    private var previousPubkey: String?
    private var previousAlert: (@MainActor (ContactListAlert) -> Void)!

    override func setUp() async throws {
        let coordinator = NSPersistentStoreCoordinator(managedObjectModel: DataProvider.shared().container.managedObjectModel)
        try coordinator.addPersistentStore(ofType: NSInMemoryStoreType, configurationName: nil, at: nil)
        testContext = NSManagedObjectContext(concurrencyType: .mainQueueConcurrencyType)
        testContext.persistentStoreCoordinator = coordinator

        wasReceived = guardian.didReceiveContactListThisSession
        previousPubkey = guardian.accountPubkey
        previousAlert = guardian.showAlert
        guardian.didReceiveContactListThisSession = false
        guardian.showAlert = { [weak self] in self?.alerts.append($0) }
    }

    override func tearDown() async throws {
        // Unpublisher sends its queue to relays after 9 seconds
        let pubkeys = accounts.map(\.publicKey)
        Unpublisher.shared.queue.removeAll { pubkeys.contains($0.nEvent.publicKey) }
        accounts.forEach { $0.privateKey = nil }

        guardian.didReceiveContactListThisSession = wasReceived
        guardian.accountPubkey = previousPubkey
        guardian.showAlert = previousAlert
    }

    private func pubkey() -> String {
        (UUID().uuidString + UUID().uuidString).replacingOccurrences(of: "-", with: "").lowercased()
    }

    // Uses a new test key.
    // An active account without follows asks the relays for its list after a refused action. A test must not do that,
    // so give such an account a follow.
    private func makeAccount(_ keys: Keys? = nil, flags: Set<String> = ["full_account"], context: NSManagedObjectContext? = nil) throws -> CloudAccount {
        let keys = try keys ?? Keys.newKeys()
        let entity = DataProvider.shared().container.managedObjectModel.entitiesByName["CloudAccount"]!
        let account = CloudAccount(entity: entity, insertInto: context ?? testContext)
        account.publicKey = keys.publicKeyHex
        account.privateKey = keys.privateKeyHex
        account.flagsSet = flags
        accounts.append(account)
        XCTAssertNotNil(account.privateKey, "Without a key nothing is published, so the tests would prove nothing")
        return account
    }

    private func publishedList(of account: CloudAccount) -> NEvent? {
        Unpublisher.shared.queue.last { $0.type == .contactList && $0.nEvent.publicKey == account.publicKey }?.nEvent
    }

    // MARK: Hashtags

    func testHashtagActionsBeforeListLoadedChangeNothing() throws {
        let account = try makeAccount()
        account.followingPubkeys = [pubkey()]
        account.followingHashtags = ["bitcoin"]
        guardian.accountPubkey = account.publicKey
        let tile = FollowHashtagTile(hashtag: "nostr", account: account)

        tile.follow("nostr")
        tile.unfollow("bitcoin")

        XCTAssertNil(publishedList(of: account))
        XCTAssertEqual(account.followingHashtags, ["bitcoin"])
        XCTAssertEqual(alerts.count, 2)
        guard case .notLoaded = alerts.first else { return XCTFail("The user must know why nothing changed") }
    }

    func testHashtagActionAfterListLoadedKeepsTheOldList() throws {
        let account = try makeAccount()
        let follow = pubkey()
        account.followingPubkeys = [follow]
        guardian.accountPubkey = account.publicKey
        guardian.didReceiveContactListThisSession = true

        FollowHashtagTile(hashtag: "nostr", account: account).follow("nostr")

        let list = try XCTUnwrap(publishedList(of: account))
        XCTAssertEqual(list.pTags(), [follow])
        XCTAssertEqual(list.tTags(), ["nostr"])
        XCTAssertTrue(alerts.isEmpty)
    }

    func testHashtagFromFeedSettingsKeepsHashtagsThatLoadedLater() throws {
        let account = try makeAccount()
        account.followingPubkeys = [pubkey()]
        guardian.accountPubkey = account.publicKey
        let previousAccounts = AccountsState.shared.accounts
        AccountsState.shared.accounts = [account]
        defer { AccountsState.shared.accounts = previousAccounts }
        let entity = DataProvider.shared().container.managedObjectModel.entitiesByName["CloudFeed"]!
        let feed = CloudFeed(entity: entity, insertInto: testContext)
        feed.accountPubkey = account.publicKey

        let earlyDraft = FeedSettingsDraft(feed: feed)
        earlyDraft.followingHashtags = ["nostr"]
        let draft = FeedSettingsDraft(feed: feed)
        draft.followingHashtags = ["nostr"]

        earlyDraft.apply()
        XCTAssertNil(publishedList(of: account))
        XCTAssertTrue(account.followingHashtags.isEmpty)

        account.followingHashtags = ["bitcoin"]
        guardian.didReceiveContactListThisSession = true
        draft.apply()
        XCTAssertEqual(Set(try XCTUnwrap(publishedList(of: account)).tTags()), ["bitcoin", "nostr"])
    }

    // MARK: Contacts

    func testContactActionBeforeListLoadedChangesNothing() throws {
        let account = try makeAccount()
        let oldFollow = pubkey()
        account.followingPubkeys = [oldFollow]
        let loggedInAccount = LoggedInAccount(account)

        NRContact.instance(of: pubkey()).follow(la: loggedInAccount)
        NRContact.instance(of: oldFollow).unfollow(loggedInAccount)

        XCTAssertNil(publishedList(of: account))
        XCTAssertEqual(account.followingPubkeys, [oldFollow])
        XCTAssertEqual(alerts.count, 2)
    }

    // The post menu, the contact list and the follow pack use these functions
    func testLastStopPublishesNothingBeforeListLoaded() throws {
        let account = try makeAccount()
        let loggedInAccount = LoggedInAccount(account)
        let follow = pubkey()

        loggedInAccount.follow(follow)
        XCTAssertNil(publishedList(of: account))
        loggedInAccount.unfollow(follow)
        XCTAssertNil(publishedList(of: account))
        loggedInAccount.multiFollow([follow, pubkey()])
        XCTAssertNil(publishedList(of: account))

        guardian.didReceiveContactListThisSession = true
        loggedInAccount.follow(follow)
        XCTAssertNotNil(publishedList(of: account))
    }

    // MARK: Other accounts

    func testLoadedListOfActiveAccountDoesNotCountForAnotherAccount() throws {
        let active = try makeAccount()
        let other = try makeAccount()
        let oldFollow = pubkey()
        active.followingPubkeys = [oldFollow]
        guardian.accountPubkey = active.publicKey
        guardian.didReceiveContactListThisSession = true
        let newFollow = pubkey()
        let sheet = MultiFollowSheet(pubkey: newFollow, name: "Test")

        sheet.toggleAccount(other)
        XCTAssertNil(publishedList(of: other))
        XCTAssertTrue(other.followingPubkeys.isEmpty)
        guard case .otherAccount = alerts.last else { return XCTFail("The user must know that the account is not active") }

        sheet.toggleAccount(active)
        XCTAssertEqual(Set(try XCTUnwrap(publishedList(of: active)).pTags()), [oldFollow, newFollow])
        XCTAssertEqual(alerts.count, 1)
    }

    func testAccountCreatedInNosturNeedsNoOldList() throws {
        let created = try makeAccount(flags: ["nostur_created", "full_account"])
        _ = LoggedInAccount(created)
        FollowHashtagTile(hashtag: "nostr", account: created).follow("nostr")
        XCTAssertEqual(try XCTUnwrap(publishedList(of: created)).tTags(), ["nostr"])

        // Also when another account is active
        _ = LoggedInAccount(try makeAccount())
        FollowHashtagTile(hashtag: "bitcoin", account: created).follow("bitcoin")
        XCTAssertEqual(Set(try XCTUnwrap(publishedList(of: created)).tTags()), ["bitcoin", "nostr"])
        XCTAssertTrue(alerts.isEmpty)
    }

    // MARK: Restore

    func testRestoreStillPublishesBeforeListLoaded() async throws {
        let viewContext = DataProvider.shared().viewContext
        let account = try makeAccount(context: viewContext)
        let previousActive = AccountsState.shared.activeAccountPublicKey
        AccountsState.shared.activeAccountPublicKey = account.publicKey
        defer {
            AccountsState.shared.activeAccountPublicKey = previousActive
            viewContext.delete(account)
            try? viewContext.save()
        }
        XCTAssertEqual(Nostur.account()?.publicKey, account.publicKey)
        let removed = pubkey()

        guardian.restoreFollowing(removed: [removed])
        try await waitUntil { self.publishedList(of: account) != nil }

        XCTAssertEqual(publishedList(of: account)?.pTags(), [removed])
        // The account object is deleted before tearDown
        account.privateKey = nil
        Unpublisher.shared.queue.removeAll { $0.nEvent.publicKey == account.publicKey }
        accounts.removeAll { $0 === account }
    }

    // MARK: When is the list loaded?

    func testCopyFromSecondRelayDoesNotCountBeforeImport() async throws {
        let keys = try Keys.newKeys()
        let previousActive = AccountsState.shared.activeAccountPublicKey
        AccountsState.shared.activeAccountPublicKey = keys.publicKeyHex
        defer {
            AccountsState.shared.activeAccountPublicKey = previousActive
            Importer.shared.shouldBeDelaying = false
        }
        let list = try {
            var list = NEvent(content: "", kind: .contactList, tags: [NostrTag(["p", pubkey()])])
            return try list.sign(keys)
        }()

        Importer.shared.shouldBeDelaying = true
        for url in ["wss://first.example.invalid", "wss://second.example.invalid"] {
            let client = Nostur.RelayConnection(RelayData.new(url: url, read: true), queue: DispatchQueue(label: "test-follow-list"))
            MessageParser.shared.socketReceivedMessage(text: "[\"EVENT\",\"test-follow-list\",\(list.eventJson())]", relayUrl: url, client: client)
        }
        await bg().perform {}
        try await Task.sleep(nanoseconds: 200_000_000)
        await bg().perform {}
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertFalse(guardian.didReceiveContactListThisSession, "The list still waits for the importer")

        Importer.shared.shouldBeDelaying = false
        Importer.shared.addedRelayMessage.send()
        try await waitUntil { self.guardian.didReceiveContactListThisSession }
        XCTAssertTrue(guardian.didReceiveContactListThisSession)

        let author = keys.publicKeyHex
        try await bg().perform {
            let events = Event.fetchRequest()
            events.predicate = NSPredicate(format: "pubkey == %@", author)
            try bg().fetch(events).forEach { bg().delete($0) }
            try bg().save()
        }
    }

    // The app saves none of these lists, so our follows do not have them
    func testListThatWasNotSavedDoesNotCount() async throws {
        let keys = try Keys.newKeys()
        let previousActive = AccountsState.shared.activeAccountPublicKey
        AccountsState.shared.activeAccountPublicKey = keys.publicKeyHex
        defer { AccountsState.shared.activeAccountPublicKey = previousActive }
        let list = { (tags: String) in
            "{\"id\":\"\(self.pubkey())\",\"pubkey\":\"\(keys.publicKeyHex)\",\"created_at\":1700000000,\"kind\":3,\"tags\":\(tags),\"content\":\"\",\"sig\":\"00\"}"
        }

        for (reason, event) in [("Our parser cannot read an empty tag", list("[[],[\"p\",\"\(pubkey())\"]]")),
                                ("The signature is wrong", list("[[\"p\",\"\(pubkey())\"]]"))] {
            for url in ["wss://first.example.invalid", "wss://second.example.invalid"] {
                let client = Nostur.RelayConnection(RelayData.new(url: url, read: true), queue: DispatchQueue(label: "test-follow-list"))
                MessageParser.shared.socketReceivedMessage(text: "[\"EVENT\",\"test-follow-list\",\(event)]", relayUrl: url, client: client)
                // Wait until the importer is done with this copy
                try await Task.sleep(nanoseconds: 500_000_000)
                let waiting = await bg().perform { MessageParser.shared.messageBucketCount }
                XCTAssertEqual(waiting, 0)
            }
            XCTAssertFalse(guardian.didReceiveContactListThisSession, reason)
            guardian.didReceiveContactListThisSession = false
        }
    }

    // MARK: Alert

    // The feed settings close directly after they show the alert
    func testAlertStaysWhenTheSheetBelowItCloses() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let root = UIViewController()
        let sheet = UIViewController()
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        root.present(sheet, animated: false)
        try await waitUntil { root.presentedViewController === sheet && !sheet.isBeingPresented }

        ContactListAlert.notLoaded.show()
        root.dismiss(animated: true)
        try await waitUntil { root.presentedViewController == nil }
        try await Task.sleep(nanoseconds: 500_000_000)

        let alerts = scene.windows.filter { !$0.isHidden && $0.rootViewController?.presentedViewController is UIAlertController }
        XCTAssertEqual(alerts.count, 1)
        alerts.forEach { $0.isHidden = true }
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(5)
        while !condition(), Date() < deadline { try await Task.sleep(nanoseconds: 50_000_000) }
    }
}
