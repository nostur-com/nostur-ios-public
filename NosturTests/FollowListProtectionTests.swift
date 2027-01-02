import Combine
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
    private var previousActive = ""
    private var previousAccounts: [CloudAccount] = []
    private var previousBgPubkeys: Set<String> = []

    override func setUp() async throws {
        let coordinator = NSPersistentStoreCoordinator(managedObjectModel: DataProvider.shared().container.managedObjectModel)
        try coordinator.addPersistentStore(ofType: NSInMemoryStoreType, configurationName: nil, at: nil)
        testContext = NSManagedObjectContext(concurrencyType: .mainQueueConcurrencyType)
        testContext.persistentStoreCoordinator = coordinator

        wasReceived = guardian.didReceiveContactListThisSession
        previousPubkey = guardian.accountPubkey
        previousAlert = guardian.showAlert
        previousActive = AccountsState.shared.activeAccountPublicKey
        previousAccounts = AccountsState.shared.accounts
        previousBgPubkeys = await bg().perform { AccountsState.shared.bgAccountPubkeys }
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
        AccountsState.shared.activeAccountPublicKey = previousActive
        AccountsState.shared.accounts = previousAccounts
        let bgPubkeys = previousBgPubkeys
        try await bg().perform {
            AccountsState.shared.bgAccountPubkeys = bgPubkeys
            let events = Event.fetchRequest()
            events.predicate = NSPredicate(format: "pubkey IN %@", pubkeys)
            try bg().fetch(events).forEach { bg().delete($0) }
            try bg().save()
        }
    }

    private func pubkey() -> String {
        (UUID().uuidString + UUID().uuidString).replacingOccurrences(of: "-", with: "").lowercased()
    }

    // Uses a new test key.
    // An active account without follows asks the relays for its list after a refused action. A test must not do that,
    // so give such an account a follow.
    private func makeAccount(flags: Set<String> = ["full_account"], context: NSManagedObjectContext? = nil) throws -> CloudAccount {
        let keys = try Keys.newKeys()
        let entity = DataProvider.shared().container.managedObjectModel.entitiesByName["CloudAccount"]!
        let account = CloudAccount(entity: entity, insertInto: context ?? testContext)
        account.publicKey = keys.publicKeyHex
        account.privateKey = keys.privateKeyHex
        account.flagsSet = flags
        accounts.append(account)
        XCTAssertNotNil(account.privateKey, "Without a key nothing is published, so the tests would prove nothing")
        return account
    }

    private func logIn(_ active: CloudAccount, others: [CloudAccount] = []) async {
        AccountsState.shared.accounts = [active] + others
        AccountsState.shared.activeAccountPublicKey = active.publicKey
        guardian.accountChanged(to: active)
        let pubkeys = Set(AccountsState.shared.accounts.map(\.publicKey))
        await bg().perform { AccountsState.shared.bgAccountPubkeys = pubkeys }
    }

    private func publishedList(of account: CloudAccount) -> NEvent? {
        Unpublisher.shared.queuedContactList(of: account.publicKey)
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
        XCTAssertTrue(alerts.isEmpty)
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
        AccountsState.shared.accounts = [account]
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

    func testContactActionBeforeListLoadedChangesNothing() async throws {
        let account = try makeAccount()
        let oldFollow = pubkey()
        account.followingPubkeys = [oldFollow]
        let loggedInAccount = LoggedInAccount(account)

        await logIn(account)
        defer { guardian.forgetRequests(account.publicKey) }
        guardian.didReceiveContactListThisSession = false
        let added = pubkey()
        NRContact.instance(of: added).follow(la: loggedInAccount)
        NRContact.instance(of: oldFollow).unfollow(loggedInAccount)

        XCTAssertNil(publishedList(of: account))
        XCTAssertEqual(account.followingPubkeys, [oldFollow])
        XCTAssertTrue(alerts.isEmpty)
        XCTAssertNil(guardian.waiting[account.publicKey]?[added])
        XCTAssertNil(guardian.waiting[account.publicKey]?[oldFollow])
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
        XCTAssertTrue(account.followingPubkeys.isEmpty)
        XCTAssertFalse(loggedInAccount.isFollowing(pubkey: follow))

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
        XCTAssertTrue(alerts.isEmpty)

        sheet.toggleAccount(active)
        XCTAssertEqual(Set(try XCTUnwrap(publishedList(of: active)).pTags()), [oldFollow, newFollow])
        XCTAssertTrue(alerts.isEmpty)
    }

    // A remote signer can change the key of the active account
    func testNewKeyOfTheSameAccountNeedsItsOwnList() throws {
        let account = try makeAccount()
        guardian.accountChanged(to: account)
        guardian.didReceiveContactListThisSession = true
        XCTAssertTrue(guardian.canPublishContactList(for: account))

        account.privateKey = nil // It is stored under the old key
        account.publicKey = pubkey()
        guardian.accountChanged(to: account)
        XCTAssertFalse(guardian.canPublishContactList(for: account))
        guardian.didReceiveContactListThisSession = true
        XCTAssertTrue(guardian.canPublishContactList(for: account))
    }

    func testOnlyFirstActivationOfLocallyGeneratedKeySkipsDiscovery() throws {
        let created = try makeAccount(flags: ["nostur_created", "full_account"])
        guardian.followingStore.generated(created)
        guardian.accountChanged(to: created)
        FollowHashtagTile(hashtag: "nostr", account: created).follow("nostr")
        XCTAssertEqual(try XCTUnwrap(publishedList(of: created)).tTags(), ["nostr"])

        guardian.accountChanged(to: try makeAccount())
        XCTAssertFalse(guardian.canPublishContactList(for: created))
        guardian.accountChanged(to: created)
        XCTAssertFalse(guardian.canPublishContactList(for: created))
    }

    func testReturningNosturCreatedAccountCannotPublishBeforeMerge() throws {
        let account = try makeAccount(flags: ["nostur_created", "full_account"])
        guardian.accountChanged(to: account)
        account.publishNewContactList()
        XCTAssertNil(publishedList(of: account))
        XCTAssertFalse(guardian.didReceiveContactListThisSession)
    }

    func testInactiveEditRequiresMergeForThatAccountInstance() async throws {
        let active = try makeAccount()
        let other = try makeAccount()
        await logIn(active, others: [other])
        let old = pubkey(), added = pubkey()
        try await receive(list(of: other, follows: [old]), from: "wss://first.example.invalid")
        MultiFollowSheet(pubkey: added, name: "Test").toggleAccount(other)
        XCTAssertEqual(Set(try XCTUnwrap(publishedList(of: other)).pTags()), [old, added])
        XCTAssertFalse(guardian.canPublishContactList(for: active))
    }

    // MARK: Old relays

    // The relays are in the content of the contact list. The editor copies the follows from the newest saved list.
    func testRelayEditorWaitsForTheNewestList() async throws {
        let connections = disconnectRelays()
        defer { reconnectRelays(connections) }
        let account = try makeAccount()
        let (oldFollow, followFromOtherApp) = (pubkey(), pubkey())
        account.followingPubkeys = [oldFollow]
        try await logIn(makeAccount())
        try await receive(list(of: account, follows: [oldFollow], content: oldRelays), from: "wss://first.example.invalid")
        await logIn(account)

        var isPublished = false
        let editor = try LegacyRelayEditor(account: account, configuration: XCTUnwrap(LegacyRelayConfiguration(content: oldRelays))) { _ in
            isPublished = true
        }
        editor.publish()
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertFalse(isPublished, "A relay can have a newer list")
        XCTAssertTrue(alerts.isEmpty)

        let newerList = try list(of: account, follows: [oldFollow, followFromOtherApp], content: oldRelays, createdAt: 1_700_000_001)
        try await receive(newerList, from: "wss://second.example.invalid")
        editor.publish()
        try await waitUntil { isPublished }
        XCTAssertTrue(isPublished)
        let published = await savedList(of: account)
        XCTAssertGreaterThan(try XCTUnwrap(published).createdAt.timestamp, 1_700_000_001)
        XCTAssertEqual(Set(try XCTUnwrap(published).pTags()), [oldFollow, followFromOtherApp])
        XCTAssertTrue(alerts.isEmpty)
    }

    func testRelayEditorDoesNotReplaceTheListOfAnotherAccount() async throws {
        let connections = disconnectRelays()
        defer { reconnectRelays(connections) }
        let active = try makeAccount()
        let other = try makeAccount()
        await logIn(active, others: [other])
        guardian.didReceiveContactListThisSession = true
        try await receive(list(of: other, follows: [pubkey()], content: oldRelays), from: "wss://first.example.invalid")

        var isPublished = false
        try LegacyRelayEditor(account: other, configuration: XCTUnwrap(LegacyRelayConfiguration(content: oldRelays))) { _ in
            isPublished = true
        }.publish()
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertFalse(isPublished, "We only know that the list of the active account has loaded")
        XCTAssertTrue(alerts.isEmpty)
    }

    private let oldRelays = #"{"wss://relay.example.invalid":{"read":true,"write":true}}"#

    private func savedList(of account: CloudAccount) async -> NEvent? {
        let pubkey = account.publicKey
        return await bg().perform { Event.fetchReplacableEvent(3, pubkey: pubkey, context: bg())?.toNEvent() }
    }

    // The editor sends the list at once. No test may contact a real relay.
    private func disconnectRelays() -> [String: Nostur.RelayConnection] {
        ConnectionPool.shared.queue.sync(flags: .barrier) {
            defer { ConnectionPool.shared.connections = [:] }
            return ConnectionPool.shared.connections
        }
    }

    // Unpublisher gives the list to the pool in bg()
    private func reconnectRelays(_ connections: [String: Nostur.RelayConnection]) {
        bg().perform {
            ConnectionPool.shared.queue.async(flags: .barrier) { ConnectionPool.shared.connections = connections }
        }
    }

    // MARK: Restore

    func testDelayedCloudReplacementCannotFlushAStaleQueuedList() async throws {
        let account = try makeAccount()
        let old = pubkey(), local = pubkey(), remote = pubkey()
        account.followingPubkeys = [old]
        await logIn(account)
        guardian.didReceiveContactListThisSession = true
        let store = guardian.followingStore
        guardian.reconcileCloud(account)
        XCTAssertTrue(store.edit(account, adding: [local]))
        let pending = try XCTUnwrap(publishedList(of: account))
        XCTAssertTrue(store.canSend(pending))
        account.followingPubkeys_ = remote
        XCTAssertFalse(store.canSend(pending))
        guardian.reconcileCloud(account)
        XCTAssertNil(publishedList(of: account))
        XCTAssertEqual(account.followingPubkeys, [old, local, remote])
        let review = try XCTUnwrap(store.reviews[account.publicKey])
        XCTAssertEqual(review.pubkeys, [old, local])
        guardian.resolve(review, on: account, action: .ignore)
        XCTAssertNil(publishedList(of: account))
    }

    func testIdenticalDuplicateArrivingAfterSigningBlocksQueuedPublication() async throws {
        let account = try makeAccount()
        account.followingPubkeys = [pubkey()]
        await logIn(account)
        guardian.didReceiveContactListThisSession = true
        let store = guardian.followingStore
        XCTAssertTrue(store.edit(account, adding: [pubkey()]))
        let pending = try XCTUnwrap(publishedList(of: account))
        XCTAssertTrue(store.canSend(pending))
        let duplicate = try makeAccount()
        duplicate.privateKey = nil
        duplicate.publicKey = account.publicKey
        duplicate.followingPubkeys = account.followingPubkeys
        AccountsState.shared.accounts.append(duplicate)
        XCTAssertFalse(store.canSend(pending))
        XCTAssertEqual(publishedList(of: account)?.id, pending.id)
        XCTAssertEqual(duplicate.followingPubkeys, account.followingPubkeys)
        XCTAssertFalse(duplicate.isDeleted)
    }

    func testDuplicateWithConflictingPrivacyCannotPublish() async throws {
        let account = try makeAccount(), duplicate = try makeAccount()
        duplicate.privateKey = nil
        duplicate.publicKey = account.publicKey
        let hidden = pubkey()
        duplicate.privateFollowingPubkeys = [hidden]
        account.followingPubkeys = [hidden]
        await logIn(account, others: [duplicate])
        guardian.didReceiveContactListThisSession = true
        XCTAssertFalse(guardian.followingStore.edit(account, adding: [pubkey()]))
        XCTAssertNil(publishedList(of: account))
        XCTAssertTrue(duplicate.followingPubkeys.isEmpty)
        XCTAssertEqual(duplicate.privateFollowingPubkeys, [hidden])
    }

    func testFollowEditsPreservePetnamesRelayHintsAndUnrelatedTags() async throws {
        let account = try makeAccount()
        await logIn(account)
        let retained = pubkey(), added = pubkey(), silent = pubkey()
        account.privateFollowingPubkeys = [silent]
        let tags = [["p", retained, "wss://hint.example.invalid", "My friend"], ["t", "Nostr"], ["client", "example"]]
        var list = NEvent(content: oldRelays, kind: .contactList, tags: tags.map(NostrTag.init))
        let signed = try list.sign(Keys(privateKeyHex: XCTUnwrap(account.privateKey)))
        guardian.receivedNewContactList(signed)
        XCTAssertTrue(guardian.followingStore.edit(account, adding: [added, silent]))
        let queued = try XCTUnwrap(publishedList(of: account))
        XCTAssertEqual(queued.tags.map(\.tag), tags + [["p", added]])
        XCTAssertTrue(guardian.followingStore.canSend(queued))
        XCTAssertEqual(queued.content, oldRelays)
    }

    func testUnsavedListNeverUnlocksPublication() async throws {
        let account = try makeAccount()
        let key = account.publicKey
        await logIn(account)
        var list = NEvent(content: "", kind: .contactList, tags: [NostrTag(["p", pubkey()])])
        let signed = try list.sign(Keys(privateKeyHex: XCTUnwrap(account.privateKey)))
        let context = DataProvider.shared().newTaskContext()
        let found = await context.perform {
            let unsaved = Event.fromNEvent(nEvent: signed, context: context)
            defer { context.rollback() }
            return unsaved.isInserted && FollowingGuardian.newestContactList(of: key, queued: nil, context: context) == nil
        }
        XCTAssertTrue(found)
        XCTAssertFalse(guardian.canPublishContactList(for: account))
    }

    func testThousandFollowWipeAndRestoreThroughImporter() async throws {
        let account = try makeAccount()
        let original = Set((1...1000).map { String(format: "%064x", $0) })
        let silent = pubkey(), newcomer = pubkey()
        account.followingPubkeys = original
        account.privateFollowingPubkeys = [silent]
        account.followingHashtags = ["kept"]
        await logIn(account)
        let key = account.publicKey
        let wipe = try list(of: account, follows: [newcomer], hashtags: ["new"], content: oldRelays)
        try await receive(wipe, from: "wss://wipe.example.invalid")
        let review = try XCTUnwrap(guardian.followingStore.reviews[key])
        XCTAssertEqual(alerts.count, 1)
        XCTAssertEqual(review.pubkeys, original)
        let expected = original.union([newcomer])
        XCTAssertEqual(account.followingPubkeys, expected)
        XCTAssertFalse(guardian.canPublishContactList(for: account))
        account.publishNewContactList()
        XCTAssertNil(publishedList(of: account))
        guardian.resolve(review, on: account, action: .restore)
        let restored = try XCTUnwrap(publishedList(of: account))
        XCTAssertEqual(restored.publicKey, key)
        XCTAssertTrue(try restored.verified())
        XCTAssertEqual(restored.pTags().count, 1001)
        XCTAssertEqual(Set(restored.pTags()), expected)
        XCTAssertEqual(Set(restored.tTags()), ["kept", "new"])
        XCTAssertEqual(restored.content, oldRelays)
        XCTAssertEqual(account.privateFollowingPubkeys, [silent])
        XCTAssertNil(guardian.followingStore.reviews[key])
        guardian.resolve(review, on: account, action: .remove)
        XCTAssertEqual(account.followingPubkeys, expected)
        XCTAssertEqual(Unpublisher.shared.queue.filter { $0.nEvent.publicKey == key }.count, 1)
    }

    func testIgnoreAndAcceptAreLocalAndStaleDecisionsCannotRemovePeople() async throws {
        let account = try makeAccount()
        let original = Set([pubkey(), pubkey()]), added = pubkey()
        account.followingPubkeys = original
        await logIn(account)
        for i in 0...2 {
            let event = try list(of: account, follows: [added], createdAt: 1_700_000_000 + i)
            let previous = guardian.followingStore.reviews[account.publicKey]
            try await receive(event, from: "wss://wipe.example.invalid")
            if let previous { guardian.resolve(previous, on: account, action: .remove) }
            XCTAssertEqual(account.followingPubkeys, original.union([added]))
            let review = try XCTUnwrap(guardian.followingStore.reviews[account.publicKey])
            if i == 0 { guardian.resolve(review, on: account, action: .ignore) }
            if i == 2 { guardian.resolve(review, on: account, action: .remove) }
            XCTAssertNil(publishedList(of: account))
        }
        XCTAssertEqual(account.followingPubkeys, [added])
    }

    func testRestoreStillPublishesBeforeListLoaded() async throws {
        let account = try makeAccount()
        await logIn(account)
        let removed = pubkey()
        guardian.restoreFollowing(on: account, removed: [removed])
        XCTAssertEqual(publishedList(of: account)?.pTags(), [removed])
    }

    func testStaleGuardianDecisionCannotChangePreviousAccount() async throws {
        let previous = try makeAccount(), current = try makeAccount()
        let kept = pubkey()
        previous.followingPubkeys = [kept]
        await logIn(current, others: [previous])
        guardian.restoreFollowing(on: previous, removed: [pubkey()])
        guardian.removeFollowing([kept], on: previous)
        XCTAssertEqual(previous.followingPubkeys, [kept])
        XCTAssertTrue(current.followingPubkeys.isEmpty)
        XCTAssertNil(publishedList(of: previous))
        XCTAssertNil(publishedList(of: current))
    }

    // MARK: When is the list loaded?

    func testCopyFromSecondRelayDoesNotCountBeforeImport() async throws {
        let account = try makeAccount()
        await logIn(account)
        defer { Importer.shared.shouldBeDelaying = false }
        let follow = pubkey()
        let list = try list(of: account, follows: [follow])

        Importer.shared.shouldBeDelaying = true
        socketReceived(list, from: "wss://first.example.invalid")
        socketReceived(list, from: "wss://second.example.invalid")
        await bg().perform {}
        try await Task.sleep(nanoseconds: 200_000_000)
        await bg().perform {}
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertFalse(guardian.didReceiveContactListThisSession, "The list still waits for the importer")

        Importer.shared.shouldBeDelaying = false
        Importer.shared.addedRelayMessage.send()
        try await waitUntil { self.guardian.didReceiveContactListThisSession }
        XCTAssertTrue(guardian.didReceiveContactListThisSession)
        XCTAssertEqual(account.followingPubkeys, [follow])
    }

    func testOlderListCountsWhenTheAppHasANewerOne() async throws {
        let account = try makeAccount()
        await logIn(account)
        let follow = pubkey()
        try await receive(list(of: account, follows: [follow], createdAt: 1_700_000_001), from: "wss://first.example.invalid")
        XCTAssertTrue(guardian.didReceiveContactListThisSession)

        // For example after an account switch: the first copy goes through the importer, the second one is a duplicate
        let olderList = try list(of: account, follows: [pubkey()], createdAt: 1_700_000_000)
        for url in ["wss://second.example.invalid", "wss://third.example.invalid"] {
            guardian.didReceiveContactListThisSession = false
            account.followingPubkeys = []
            try await receive(olderList, from: url)
            XCTAssertTrue(guardian.didReceiveContactListThisSession, url)
            XCTAssertEqual(account.followingPubkeys, [follow], "Our follows must have the newest list, \(url)")
        }
    }

    // The app saves none of these lists, so our follows do not have them
    func testListThatWasNotSavedDoesNotCount() async throws {
        let account = try makeAccount()
        await logIn(account)
        let list = { (tags: String) in
            "{\"id\":\"\(self.pubkey())\",\"pubkey\":\"\(account.publicKey)\",\"created_at\":1700000000,\"kind\":3,\"tags\":\(tags),\"content\":\"\",\"sig\":\"00\"}"
        }

        for (reason, event) in [("Our parser cannot read an empty tag", list("[[],[\"p\",\"\(pubkey())\"]]")),
                                ("The signature is wrong", list("[[\"p\",\"\(pubkey())\"]]"))] {
            try await receive(event, from: "wss://first.example.invalid")
            try await receive(event, from: "wss://second.example.invalid")
            XCTAssertFalse(guardian.didReceiveContactListThisSession, reason)
            guardian.didReceiveContactListThisSession = false
        }
    }

    // MARK: Does a saved list reach our follows?

    // The new list has as many people as our follows, so its size does not show that somebody is missing
    func testListThatArrivedForAnInactiveAccountIsNotLost() async throws {
        for flags in [["full_account"], ["full_account", "nostur_created"]] as [Set<String>] {
            let active = try makeAccount()
            let other = try makeAccount(flags: flags)
            let (oldFollow, followFromOtherApp, newFollow) = (pubkey(), pubkey(), pubkey())
            other.followingPubkeys = [oldFollow]
            await logIn(active, others: [other])
            let list = try list(of: other, follows: [followFromOtherApp], hashtags: ["nostr"])
            try await receive(list, from: "wss://first.example.invalid")
            XCTAssertFalse(guardian.didReceiveContactListThisSession, "It is not the list of the active account")

            await logIn(other, others: [active])
            try await receive(list, from: "wss://second.example.invalid")
            let review = try XCTUnwrap(guardian.followingStore.reviews[other.publicKey])
            XCTAssertEqual(review.pubkeys, [oldFollow])
            guardian.resolve(review, on: other, action: .ignore)
            MultiFollowSheet(pubkey: newFollow, name: "Test").toggleAccount(other)

            let published = try XCTUnwrap(publishedList(of: other))
            XCTAssertEqual(Set(published.pTags()), [oldFollow, followFromOtherApp, newFollow], "\(flags)")
            XCTAssertEqual(published.tTags(), ["nostr"], "\(flags)")
        }
    }

    // For example the list of a friend, and later the user logs in with that account
    func testListThatWasSavedBeforeTheAccountWasAddedIsNotLost() async throws {
        let account = try makeAccount()
        let (oldFollow, followFromOtherApp) = (pubkey(), pubkey())
        account.followingPubkeys = [oldFollow]
        try await logIn(makeAccount())
        let list = try list(of: account, follows: [followFromOtherApp])
        try await receive(list, from: "wss://first.example.invalid")
        XCTAssertEqual(account.followingPubkeys, [oldFollow])

        await logIn(account)
        try await receive(list, from: "wss://second.example.invalid")
        XCTAssertTrue(guardian.didReceiveContactListThisSession)
        XCTAssertEqual(account.followingPubkeys, [oldFollow, followFromOtherApp])
    }

    // These requests send no notification about the new list
    func testListForTheWebOfTrustIsNotLost() async throws {
        let account = try makeAccount()
        let (oldFollow, followFromOtherApp) = (pubkey(), pubkey())
        account.followingPubkeys = [oldFollow]
        await logIn(account)
        try await receive(list(of: account, follows: [followFromOtherApp]), from: "wss://first.example.invalid", subscription: "WoTFol-test")
        XCTAssertTrue(guardian.didReceiveContactListThisSession)
        XCTAssertEqual(account.followingPubkeys, [oldFollow, followFromOtherApp])
    }

    func testCopyOfTheListDoesNotUndoAnUnfollow() async throws {
        let account = try makeAccount()
        await logIn(account)
        let (follow, unfollow) = (pubkey(), pubkey())
        let list = try list(of: account, follows: [follow, unfollow])
        try await receive(list, from: "wss://first.example.invalid")
        XCTAssertEqual(account.followingPubkeys, [follow, unfollow])

        account.followingPubkeys = [follow]
        try await receive(list, from: "wss://second.example.invalid")
        XCTAssertEqual(account.followingPubkeys, [follow])
    }

    func testNewRelayListPreservesPendingRemovalsAndPrivateMembership() async throws {
        let account = try makeAccount()
        await logIn(account)
        let removed = pubkey(), silent = pubkey(), added = pubkey(), kept = pubkey()
        try await receive(list(of: account, follows: [removed, silent, kept], hashtags: ["old"]),
                          from: "wss://first.example.invalid")
        account.followingPubkeys.remove(removed)
        account.publishNewContactList(removing: [removed])
        account.followingPubkeys.remove(silent)
        account.privateFollowingPubkeys.insert(silent)
        account.publishNewContactList(removing: [silent])
        FollowHashtagTile(hashtag: "old", account: account).unfollow("old")
        try await receive(list(of: account, follows: [removed, silent, kept, added],
                               hashtags: ["old", "new"], createdAt: 1_700_000_001),
                          from: "wss://second.example.invalid")
        let queued = try XCTUnwrap(publishedList(of: account))
        XCTAssertEqual(Set(queued.pTags()), [kept, added])
        XCTAssertEqual(queued.tTags(), ["new"])
        XCTAssertEqual(account.followingPubkeys, [kept, added])
        XCTAssertEqual(account.privateFollowingPubkeys, [silent])
    }

    // The change waits some seconds before the app sends it, and it replaces the list from the other app
    func testListFromAnotherAppReachesAChangeThatWaitsToBeSent() async throws {
        let account = try makeAccount()
        let other = try makeAccount()
        await logIn(account, others: [other])
        let (oldFollow, newFollow, followFromOtherApp, secondFollow) = (pubkey(), pubkey(), pubkey(), pubkey())
        try await receive(list(of: account, follows: [oldFollow]), from: "wss://first.example.invalid")
        XCTAssertNil(publishedList(of: account), "The user changed nothing")

        MultiFollowSheet(pubkey: newFollow, name: "Test").toggleAccount(account)
        try await receive(list(of: account, follows: [oldFollow, followFromOtherApp], hashtags: ["nostr"], createdAt: 1_700_000_001),
                          from: "wss://second.example.invalid")
        let published = try XCTUnwrap(publishedList(of: account))
        XCTAssertEqual(Set(published.pTags()), [oldFollow, newFollow, followFromOtherApp])
        XCTAssertEqual(published.tTags(), ["nostr"])

        // The user switches to another account before the app sends the change
        await logIn(other, others: [account])
        try await receive(list(of: account, follows: [oldFollow, followFromOtherApp, secondFollow], createdAt: 1_700_000_002),
                          from: "wss://third.example.invalid")
        XCTAssertEqual(Set(try XCTUnwrap(publishedList(of: account)).pTags()), [oldFollow, newFollow, followFromOtherApp, secondFollow])
        XCTAssertEqual(Unpublisher.shared.queue.filter { $0.nEvent.publicKey == account.publicKey }.count, 1)
        XCTAssertNil(publishedList(of: other))
    }

    // The two rows of the same account can have different follows
    func testDuplicateFromICloudDoesNotRemoveAChangeThatWaitsToBeSent() async throws {
        let account = try makeAccount()
        let duplicate = try makeAccount()
        duplicate.privateKey = nil // It is stored under the old key
        duplicate.publicKey = account.publicKey
        await logIn(account)
        AccountsState.shared.accounts = [duplicate, account]
        let (oldFollow, newFollow, followFromOtherApp) = (pubkey(), pubkey(), pubkey())
        try await receive(list(of: account, follows: [oldFollow]), from: "wss://first.example.invalid")
        MultiFollowSheet(pubkey: newFollow, name: "Test").toggleAccount(account)

        try await receive(list(of: account, follows: [oldFollow, followFromOtherApp], createdAt: 1_700_000_001),
                          from: "wss://second.example.invalid")
        XCTAssertEqual(Set(try XCTUnwrap(publishedList(of: account)).pTags()), [oldFollow, newFollow, followFromOtherApp])
    }

    // The app saves a changed list only when it sends it, so the newest saved list still has the unfollowed person
    func testAccountSwitchDoesNotUndoAnUnfollowThatWaitsToBeSent() async throws {
        let account = try makeAccount()
        let other = try makeAccount()
        await logIn(account, others: [other])
        let (follow, unfollow) = (pubkey(), pubkey())
        let list = try list(of: account, follows: [follow, unfollow])
        try await receive(list, from: "wss://first.example.invalid")
        account.followingPubkeys = [follow]
        account.publishNewContactList()

        await logIn(other, others: [account])
        await logIn(account, others: [other])
        try await receive(list, from: "wss://second.example.invalid")
        XCTAssertTrue(guardian.didReceiveContactListThisSession)
        XCTAssertEqual(account.followingPubkeys, [follow])

        // The user removes the account and adds it again. Its follows must come back.
        account.followingPubkeys = []
        await logIn(account)
        try await receive(list, from: "wss://third.example.invalid")
        XCTAssertTrue(guardian.didReceiveContactListThisSession)
        XCTAssertEqual(account.followingPubkeys, [follow])
    }

    // An account switch looks at the saved list, also when no relay answers
    func testAccountSwitchReadsTheListThatWaitsToBeSent() async throws {
        let account = try makeAccount()
        await logIn(account)
        let (follow, unfollow) = (pubkey(), pubkey())
        try await receive(list(of: account, follows: [follow, unfollow]), from: "wss://first.example.invalid")
        var lists: [Set<String>] = []
        let subscription = receiveNotification(.newFollowingListFromRelay)
            .compactMap { $0.object as? NEvent }
            .filter { $0.publicKey == account.publicKey }
            .sink { lists.append(Set($0.pTags())) }
        defer { subscription.cancel() }

        account.followingPubkeys = [follow]
        account.publishNewContactList()
        await switchAccount(to: account, follows: [follow])
        XCTAssertEqual(lists, [], "The app has the newest list already")

        await switchAccount(to: account, follows: [])
        XCTAssertEqual(lists, [[follow]])

        Unpublisher.shared.queue.removeAll { $0.nEvent.publicKey == account.publicKey }
        await switchAccount(to: account, follows: [])
        XCTAssertEqual(lists, [[follow], [follow, unfollow]])
    }

    // A real switch loads the account from the database and starts the feeds, so call only the part for the list
    private func switchAccount(to account: CloudAccount, follows: Set<String>) async {
        let loggedInAccount = LoggedInAccount(account)
        let pubkey = account.publicKey
        let queued = Unpublisher.shared.queuedContactList(of: pubkey)
        await bg().perform {
            let bgAccount = CloudAccount(context: bg())
            bgAccount.publicKey = pubkey
            bgAccount.followingPubkeys = follows
            loggedInAccount.reprocessContactListIfNeeded(bgAccount, queued: queued)
            bg().delete(bgAccount)
        }
        await Task.yield()
        try? await Task.sleep(nanoseconds: 100_000_000)
    }

    func testKnownNewerListReachesAlreadyLoadedAccount() async throws {
        let account = try makeAccount()
        await logIn(account)
        let first = pubkey(), second = pubkey()
        try await receive(list(of: account, follows: [first]), from: "wss://first.example.invalid")
        let older = try XCTUnwrap(guardian.followingStore.latest[account.publicKey])
        try await receive(list(of: account, follows: [first, second], createdAt: 1_700_000_001), from: "wss://second.example.invalid")
        // The importer has saved the newer event, but the live session still has the first list.
        guardian.followingStore.latest[account.publicKey] = older
        account.followingPubkeys = [first]
        XCTAssertTrue(guardian.didReceiveContactListThisSession)
        guardian.receivedKnownContactList(of: account.publicKey)
        try await waitUntil { account.followingPubkeys.contains(second) }
        XCTAssertEqual(account.followingPubkeys, [first, second])
    }

    func testKnownListWaitsForABusyImporterButTheAppDoesNot() async throws {
        let account = try makeAccount()
        await logIn(account)
        let follow = pubkey()
        try await receive(list(of: account, follows: [follow]), from: "wss://first.example.invalid")
        account.followingPubkeys = []
        guardian.didReceiveContactListThisSession = false

        let releaseImport = DispatchSemaphore(value: 0)
        defer { releaseImport.signal() }
        await withCheckedContinuation { (started: CheckedContinuation<Void, Never>) in
            bg().perform {
                started.resume()
                _ = releaseImport.wait(timeout: .now() + 5)
            }
        }
        let start = Date()
        guardian.receivedKnownContactList(of: account.publicKey)
        await Task.yield()
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.1)
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertFalse(guardian.didReceiveContactListThisSession, "Our follows do not have the saved list yet")

        releaseImport.signal()
        try await waitUntil { self.guardian.didReceiveContactListThisSession }
        XCTAssertTrue(guardian.didReceiveContactListThisSession)
        XCTAssertEqual(account.followingPubkeys, [follow])
    }

    private func list(of account: CloudAccount, follows: [String], hashtags: [String] = [], content: String = "", createdAt: Int = 1_700_000_000) throws -> String {
        var list = NEvent(content: content, kind: .contactList, tags: follows.map { NostrTag(["p", $0]) } + hashtags.map { NostrTag(["t", $0]) })
        list.createdAt = NTimestamp(timestamp: createdAt)
        return try list.sign(Keys(privateKeyHex: XCTUnwrap(account.privateKey))).eventJson()
    }

    // Returns when the importer is done with the event
    private func receive(_ event: String, from url: String, subscription: String = "test-follow-list") async throws {
        socketReceived(event, from: url, subscription: subscription)
        try await Task.sleep(nanoseconds: 500_000_000)
        let waiting = await bg().perform { MessageParser.shared.messageBucketCount }
        XCTAssertEqual(waiting, 0)
    }

    private func socketReceived(_ event: String, from url: String, subscription: String = "test-follow-list") {
        let client = Nostur.RelayConnection(RelayData.new(url: url, read: true), queue: DispatchQueue(label: "test-follow-list"))
        MessageParser.shared.socketReceivedMessage(text: "[\"EVENT\",\"\(subscription)\",\(event)]", relayUrl: url, client: client)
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

        ContactListAlert.startNewList(onAgree: {}).show()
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

#if DEBUG
extension FollowListProtectionTests {
    func testMatchingDuplicateHeadsDoNotAuthorizePublication() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = NSPersistentContainer(name: "Offline", managedObjectModel: DataProvider.shared().container.managedObjectModel)
        try store.persistentStoreCoordinator.addPersistentStore(ofType: NSSQLiteStoreType,
            configurationName: "Cloud", at: root.appendingPathComponent("Offline.sqlite"))
        let context = store.viewContext
        let account = try makeAccount(context: context)
        let owner = account.publicKey
        let person = pubkey()
        account.followingPubkeys = [person]
        try context.save()
        let journal = FollowingRecoveryJournal(directory: root)
        let source = FollowingMigration(owner: owner, rows: [LegacyFollowingRow(account)])
        let capture = try await journal.capture(source)
        try await CloudFollowingStorage.copyInitial(capture, journal: journal, in: store)
        let duplicate = CloudFollowingList(context: context)
        duplicate.ownerPubkey = owner
        duplicate.revisionID = capture.id.uuidString
        try context.save()

        let check = FollowingStartupCheck(directory: root, container: store)
        guardian.followingStore.startupChecks[owner] = check
        defer { guardian.followingStore.forget(owner) }
        await logIn(account)
        try await receive(list(of: account, follows: [person]), from: "wss://offline.example.invalid")
        try await waitUntil { check.decision != nil }
        XCTAssertEqual(check.decision, .equivalentRoots(.init(owner: owner, revisionID: capture.id,
                                                             people: [person], hashtags: []), aliases: []))
        XCTAssertTrue(check.blocked)
        XCTAssertFalse(guardian.canPublishContactList(for: account))
        let event = try XCTUnwrap(guardian.followingStore.latest[owner])
        XCTAssertFalse(guardian.followingStore.canSend(event))
        account.publishNewContactList(restoring: true)
        XCTAssertNil(publishedList(of: account))
    }

    func testStartupDiscardsReadsAfterAccountSwitchEditAndDelayedImport() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = NSPersistentContainer(name: "Delayed", managedObjectModel: DataProvider.shared().container.managedObjectModel)
        let url = root.appendingPathComponent("Delayed.sqlite")
        try store.persistentStoreCoordinator.addPersistentStore(ofType: NSSQLiteStoreType,
            configurationName: "Cloud", at: url)
        let context = store.viewContext
        let account = try makeAccount(context: context)
        let other = try makeAccount()
        other.followingPubkeys = [pubkey()]
        let owner = account.publicKey
        let person = pubkey()
        account.followingPubkeys = [person]
        try context.save()
        let journal = FollowingRecoveryJournal(directory: root)
        let capture = try await journal.capture(FollowingMigration(owner: owner, rows: [LegacyFollowingRow(account)]))
        try await CloudFollowingStorage.copyInitial(capture, journal: journal, in: store)
        let check = FollowingStartupCheck(directory: root, container: store)
        guardian.followingStore.startupChecks[owner] = check
        defer {
            check.beforeApplyingRead = nil
            guardian.followingStore.forget(owner)
            guardian.followingStore.forget(other.publicKey)
        }
        var unsigned = NEvent(content: "", kind: .contactList, tags: [NostrTag(["p", person])])
        let event = try unsigned.sign(Keys(privateKeyHex: XCTUnwrap(account.privateKey)))
        let read = CloudFollowingStorage.ProtectedRead(owner: owner, revisionID: capture.id,
                                                       people: [person], hashtags: [])
        await logIn(account, others: [other])
        check.beforeApplyingRead = { result in
            XCTAssertEqual(result, .current(read))
            await self.logIn(other, others: [account])
        }
        guardian.receivedNewContactList(event)
        let switched = try XCTUnwrap(check.assessment)
        await switched.value
        XCTAssertEqual(guardian.accountPubkey, other.publicKey)
        XCTAssertNil(check.decision)
        XCTAssertTrue(check.blocked)
        XCTAssertFalse(guardian.followingStore.canSend(event))

        await logIn(account, others: [other])
        check.beforeApplyingRead = { result in
            XCTAssertEqual(result, .current(read))
            account.followingHashtags = ["edited"]
        }
        guardian.receivedNewContactList(event)
        let edited = try XCTUnwrap(check.assessment)
        await edited.value
        XCTAssertEqual(account.followingHashtags, ["edited"])
        XCTAssertNil(check.decision)
        XCTAssertTrue(check.blocked)
        XCTAssertFalse(guardian.canPublishContactList(for: account))
        context.rollback()
        account.invalidateFollowingCaches()

        // A separate coordinator won't send this check a local context save.
        // Deliver the remote notification while an older valid read is held.
        let remote = NSPersistentContainer(name: "Remote", managedObjectModel: store.managedObjectModel)
        try remote.persistentStoreCoordinator.addPersistentStore(ofType: NSSQLiteStoreType,
            configurationName: "Cloud", at: url)
        let original = try XCTUnwrap(context.fetch(NSFetchRequest<CloudFollowingRevision>(entityName: "CloudFollowingRevision")).first?.payload)
        let duplicate = CloudFollowingRevision(context: remote.viewContext)
        duplicate.ownerPubkey = owner
        duplicate.revisionID = capture.id.uuidString
        duplicate.payload = original
        check.beforeApplyingRead = { result in
            check.beforeApplyingRead = nil
            XCTAssertEqual(result, .current(read))
            do { try remote.viewContext.save() }
            catch { return XCTFail("Could not save delayed import: \(error)") }
            NotificationCenter.default.post(name: .NSPersistentStoreRemoteChange, object: store.persistentStoreCoordinator)
            do { try await self.waitUntil { check.decision != nil } }
            catch { return XCTFail("Interrupted waiting for remote verification: \(error)") }
            XCTAssertEqual(check.decision, .equivalentRoots(read, aliases: []))
        }
        check.retry(on: account, guardian: guardian)
        let stale = try XCTUnwrap(check.assessment)
        await stale.value
        XCTAssertEqual(check.decision, .equivalentRoots(read, aliases: []))
        XCTAssertTrue(check.blocked)
        XCTAssertFalse(guardian.followingStore.canSend(event))
        XCTAssertNil(publishedList(of: account))

        // Same ID and decoded membership, different bytes. This is no longer
        // an exact replay of an immutable revision.
        let plist = try PropertyListSerialization.propertyList(from: original, format: nil)
        let changed = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        XCTAssertNotEqual(original, changed)
        duplicate.payload = changed
        try remote.viewContext.save()
        NotificationCenter.default.post(name: .NSPersistentStoreRemoteChange, object: store.persistentStoreCoordinator)
        try await waitUntil { check.decision == .conflict }
        XCTAssertEqual(check.decision, .conflict)
        XCTAssertTrue(check.blocked)
        XCTAssertFalse(guardian.canPublishContactList(for: account))
        XCTAssertNil(publishedList(of: account))
    }

    func testMigratedRevisionProtectsDisposableAccountThroughSignedWipeAndRestore() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = NSPersistentContainer(name: "Drill", managedObjectModel: DataProvider.shared().container.managedObjectModel)
        try store.persistentStoreCoordinator.addPersistentStore(ofType: NSSQLiteStoreType,
            configurationName: "Cloud", at: root.appendingPathComponent("Drill.sqlite"))
        let context = store.viewContext
        let account = try makeAccount(context: context)
        let owner = account.publicKey
        let original = Set((1...1000).map { String(format: "%064x", $0) })
        let hidden = pubkey(), newcomer = pubkey()
        account.followingPubkeys = original
        account.privateFollowingPubkeys = [hidden]
        account.followingHashtags = ["kept"]
        try context.save()
        let journal = FollowingRecoveryJournal(directory: root)
        let source = FollowingMigration(owner: owner, rows: [LegacyFollowingRow(account)])
        let capture = try await journal.capture(source)
        try await CloudFollowingStorage.copyInitial(capture, journal: journal, in: store)
        XCTAssertNil(publishedList(of: account))

        // Lose the legacy public state before login. Reopen the protected
        // revision on a fresh context and validate against the original receipt.
        account.followingPubkeys = [newcomer]
        account.followingHashtags = ["new"]
        try context.save()
        account.invalidateFollowingCaches()
        let verified = try await journal.verifiedCopies(for: owner)
        XCTAssertEqual(verified.count, 1)
        let copy = try XCTUnwrap(verified.first)
        let revision = try XCTUnwrap(context.fetch(NSFetchRequest<CloudFollowingRevision>(entityName: "CloudFollowingRevision")).first)
        let encoded = try XCTUnwrap(revision.payload)
        revision.payload = nil
        try context.save()
        let check = FollowingStartupCheck(directory: root, container: store)
        guardian.followingStore.startupChecks[owner] = check
        defer { guardian.followingStore.forget(owner) }
        await logIn(account)
        XCTAssertNil(publishedList(of: account))
        let wipe = try list(of: account, follows: [newcomer], hashtags: ["new"], content: oldRelays)
        try await receive(wipe, from: "wss://wipe.example.invalid")
        XCTAssertEqual(account.followingPubkeys, [newcomer])
        let event = try XCTUnwrap(guardian.followingStore.latest[owner])
        try await waitUntil { check.decision == .waiting }
        XCTAssertEqual(check.decision, .waiting)
        XCTAssertFalse(guardian.canPublishContactList(for: account))
        XCTAssertFalse(guardian.followingStore.canSend(event))
        account.publishNewContactList(restoring: true)
        XCTAssertNil(publishedList(of: account))
        XCTAssertNil(guardian.followingStore.reviews[owner])
        revision.payload = encoded
        try context.save()
        try await waitUntil { self.guardian.followingStore.reviews[owner] != nil }
        let decision = try XCTUnwrap(check.decision)
        guard case .review(let candidate) = decision else { return XCTFail("Expected review") }
        XCTAssertEqual(candidate.revisionID, capture.id)
        XCTAssertEqual(candidate.hashtags, ["kept"])
        // An edited event and a row changed after assessment are both stale.
        var tampered = event
        tampered.content += " "
        let invalid = try await CloudFollowingStorage.assessStartup(owner: owner, event: tampered, in: store)
        XCTAssertEqual(invalid, .conflict)
        XCTAssertEqual(account.followingPubkeys, [newcomer])
        XCTAssertEqual(account.followingHashtags, ["new"])
        let review = try XCTUnwrap(guardian.followingStore.reviews[owner])
        XCTAssertEqual(review.pubkeys, original)
        XCTAssertFalse(guardian.canPublishContactList(for: account))
        XCTAssertNil(publishedList(of: account))
        account.privateFollowingPubkeys = [hidden, try XCTUnwrap(original.first)]
        guardian.resolve(review, on: account, action: .restore)
        XCTAssertNil(publishedList(of: account))
        XCTAssertEqual(account.followingPubkeys, [newcomer])
        XCTAssertEqual(guardian.followingStore.reviews[owner]?.id, review.id)
        account.privateFollowingPubkeys = [hidden]
        // A competing import while the review is displayed invalidates approval.
        let otherHead = NSEntityDescription.insertNewObject(forEntityName: "CloudFollowingList", into: context) as! CloudFollowingList
        otherHead.ownerPubkey = owner
        otherHead.revisionID = UUID().uuidString
        try context.save()
        try await waitUntil { check.decision == .conflict }
        XCTAssertEqual(check.decision, .conflict)
        XCTAssertNil(guardian.followingStore.reviews[owner])
        guardian.resolve(review, on: account, action: .restore)
        XCTAssertEqual(check.decision, .conflict)
        XCTAssertNil(publishedList(of: account))
        context.delete(otherHead)
        try context.save()
        try await waitUntil { check.decision == decision }
        let fresh = try XCTUnwrap(guardian.followingStore.reviews[owner])
        XCTAssertNotEqual(fresh.id, review.id)
        guardian.resolve(review, on: account, action: .restore)
        XCTAssertEqual(check.decision, decision)
        XCTAssertNil(publishedList(of: account))
        guardian.resolve(fresh, on: account, action: .restore)
        try await waitUntil { self.publishedList(of: account) != nil }
        let restored = try XCTUnwrap(publishedList(of: account))
        try context.save()
        try await waitUntil { check.decision != nil }
        guard case .awaitingRelay = check.decision else { return XCTFail("Expected pending relay acknowledgement") }
        XCTAssertTrue(guardian.followingStore.canSend(restored))
        XCTAssertFalse(guardian.followingStore.canSend(event))
        // Remove the signed event well before the nine-second send timer.
        let count = Unpublisher.shared.queue.filter { $0.nEvent.publicKey == owner }.count
        Unpublisher.shared.queue.removeAll { $0.nEvent.publicKey == owner }
        XCTAssertEqual(count, 1)
        XCTAssertTrue(try restored.verified())
        XCTAssertEqual(restored.publicKey, owner)
        XCTAssertEqual(restored.pTags().count, 1001)
        XCTAssertEqual(Set(restored.pTags()), original.union([newcomer]))
        XCTAssertEqual(Set(restored.tTags()), ["kept", "new"])
        XCTAssertEqual(restored.content, oldRelays)
        XCTAssertEqual(account.privateFollowingPubkeys, [hidden])
        try context.save()
        let reader = store.newBackgroundContext()
        let rows = try await reader.perform { try reader.fetch(CloudAccount.fetchRequest()).map(LegacyFollowingRow.init) }
        let persisted = try FollowingMigration(owner: owner, rows: rows).prepare()
        XCTAssertEqual(try persisted.unpack(), Set(restored.pTags()))
        let reopened = try await CloudFollowingStorage.initialRecoveryCopy(owner: owner, id: capture.id, in: store)
        XCTAssertEqual(reopened, copy)
        guardian.receivedNewContactList(restored)
        try await waitUntil { !check.blocked }
        XCTAssertFalse(check.blocked)
        XCTAssertNil(publishedList(of: account))
    }

    func testRestartRequiresFreshReviewAndPreservesAcceptedRemoval() async throws {
        try await checkRestart(choice: .remove)
    }

    func testInterruptedRestoreRepairsLocallyWithoutSigningAgain() async throws {
        try await checkRestart(choice: .restore)
    }

    func testInterruptedIgnoreKeepsFollowsLocalWithoutRepublishing() async throws {
        try await checkRestart(choice: .ignore)
    }

    private func checkRestart(choice: FollowingRecoveryHistory.Resolution.Choice) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = NSPersistentContainer(name: "Restart", managedObjectModel: DataProvider.shared().container.managedObjectModel)
        try store.persistentStoreCoordinator.addPersistentStore(ofType: NSSQLiteStoreType,
            configurationName: "Cloud", at: root.appendingPathComponent("Restart.sqlite"))
        let context = store.viewContext
        let account = try makeAccount(context: context)
        let owner = account.publicKey
        defer { guardian.followingStore.forget(owner) }
        let lost = pubkey(), retained = pubkey(), hidden = pubkey()
        account.followingPubkeys = [lost, retained]
        account.followingHashtags = ["before"]
        account.privateFollowingPubkeys = [hidden]
        try context.save()
        let journal = FollowingRecoveryJournal(directory: root)
        let source = FollowingMigration(owner: owner, rows: [LegacyFollowingRow(account)])
        let capture = try await journal.capture(source)
        try await CloudFollowingStorage.copyInitial(capture, journal: journal, in: store)
        account.followingPubkeys = [retained]
        account.followingHashtags = ["after"]
        try context.save()
        let signed = try list(of: account, follows: [retained], hashtags: ["after"])
        let event = try JSONDecoder().decode(NEvent.self, from: Data(signed.utf8))

        func restart() async throws -> FollowingStartupCheck {
            guardian.followingStore.forget(owner)
            context.refresh(account, mergeChanges: false)
            account.invalidateFollowingCaches()
            let check = FollowingStartupCheck(directory: root, container: store)
            guardian.followingStore.startupChecks[owner] = check
            await logIn(account)
            XCTAssertFalse(guardian.canPublishContactList(for: account))
            guardian.receivedNewContactList(event)
            try await waitUntil { check.decision != nil }
            XCTAssertNil(publishedList(of: account))
            return check
        }

        let first = try await restart()
        guard case .review(let candidate) = first.decision else { return XCTFail("Expected initial review") }
        let old = try XCTUnwrap(guardian.followingStore.reviews[owner])
        let persisted = try XCTUnwrap(FollowingRecoveryBuffer.savedHistory(owner: owner, directory: root)?.review)
        XCTAssertEqual(persisted.eventID, event.id)
        let waiting = try await CloudFollowingStorage.startup(owner: owner, event: nil, directory: root, in: store)
        XCTAssertEqual(waiting, .pendingReview(persisted.id))
        let replacement = try list(of: account, follows: [retained], hashtags: ["after"], content: "other")
        let unrelated = try JSONDecoder().decode(NEvent.self, from: Data(replacement.utf8))
        let changed = try await CloudFollowingStorage.startup(owner: owner, event: unrelated, directory: root, in: store)
        XCTAssertEqual(changed, .conflict)
        let resumed = try await restart()
        XCTAssertEqual(resumed.decision, .review(candidate))
        let review = try XCTUnwrap(guardian.followingStore.reviews[owner])
        XCTAssertNotEqual(review.id, old.id)
        guardian.resolve(old, on: account, action: .restore)
        XCTAssertTrue(resumed.blocked)
        XCTAssertNil(publishedList(of: account))

        if choice == .remove {
            guardian.resolve(review, on: account, action: .remove)
            try await waitUntil { !resumed.blocked }
            XCTAssertFalse(resumed.blocked)
            try context.save()
        } else {
            // Simulate process termination just after the atomic decision,
            // before Guardian updates the legacy account or signs anything.
            let writer = try await FollowingRecoveryBuffer.hold(candidate, directory: root)
            try await writer.accept(candidate, choice: choice)
            do {
                try await writer.accept(candidate, choice: choice)
                XCTFail("A consumed approval must be single-use")
            } catch FollowingMigration.Failure.sourceChanged {}
        }
        let saved = try XCTUnwrap(FollowingRecoveryBuffer.savedHistory(owner: owner, directory: root))
        XCTAssertNil(saved.review)
        XCTAssertEqual(saved.resolution?.choice, choice)
        XCTAssertEqual(saved.resolution?.eventID, event.id)
        let expected: Set<String> = choice == .remove ? [retained] : [lost, retained]
        XCTAssertEqual(try saved.current.revision.unpack(), expected)
        let after = try await restart()
        if choice == .remove {
            let resolved = CloudFollowingStorage.ProtectedRead(owner: owner, revisionID: saved.current.revision.id,
                                                               people: expected, hashtags: ["after"])
            XCTAssertEqual(after.decision, .resolved(resolved, pendingSync: true))
            XCTAssertNil(after.decision?.protectedRead)
            XCTAssertTrue(guardian.canPublishContactList(for: account))
            // A delayed client republishes the pre-removal list with a newer timestamp.
            let stale = try list(of: account, follows: [lost, retained], hashtags: ["before"], createdAt: 1_700_000_001)
            guardian.receivedNewContactList(try JSONDecoder().decode(NEvent.self, from: Data(stale.utf8)))
            try await waitUntil { after.decision == .conflict }
            XCTAssertEqual(after.decision, .conflict)
            XCTAssertFalse(guardian.canPublishContactList(for: account))
        } else {
            XCTAssertTrue(after.blocked)
            XCTAssertEqual(account.followingPubkeys, expected)
            try context.save()
            let replay = try await restart()
            XCTAssertEqual(replay.decision, .awaitingRelay(saved.current.revision.id))
            XCTAssertTrue(replay.blocked)
        }
        XCTAssertEqual(account.followingPubkeys, expected)
        XCTAssertEqual(account.privateFollowingPubkeys, [hidden])
        XCTAssertEqual(account.followingHashtags, choice == .restore ? ["before", "after"] : ["after"])
        XCTAssertNil(guardian.followingStore.reviews[owner])
        XCTAssertNil(publishedList(of: account))
    }
}
#endif

#if DEBUG
extension FollowListProtectionTests {
    private func withProtectedReviewAccount(
        _ body: (CloudAccount, NSPersistentContainer, URL, Set<String>, String) async throws -> Void
    ) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let container = NSPersistentContainer(name: "Reviews", managedObjectModel: DataProvider.shared().container.managedObjectModel)
        try container.persistentStoreCoordinator.addPersistentStore(ofType: NSSQLiteStoreType,
            configurationName: "Cloud", at: root.appendingPathComponent("Review.sqlite"))
        let context = container.viewContext
        context.automaticallyMergesChangesFromParent = true
        let account = try makeAccount(context: context)
        let owner = account.publicKey, hidden = pubkey()
        let people = Set((1...1000).map { String(format: "%064x", $0) })
        account.followingPubkeys = people
        account.privateFollowingPubkeys = [hidden]
        account.followingHashtags = ["kept"]
        try context.save()
        let journal = FollowingRecoveryJournal(directory: root)
        let capture = try await journal.capture(.init(owner: owner, rows: [LegacyFollowingRow(account)]))
        try await CloudFollowingStorage.copyInitial(capture, journal: journal, in: container)
        let store = guardian.followingStore
        store.installTestWriter(FollowingParallelCopy(directory: root, store: container))
        defer {
            store.forget(owner)
            store.installTestWriter(nil)
        }
        await logIn(account)
        guardian.didReceiveContactListThisSession = true
        try await body(account, container, root, people, hidden)
        await store.waitForEdits()
    }

    func testAutomaticMigrationOnlyCopiesCheckedUnchangedAccountsWithoutPublishing() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let container = NSPersistentContainer(name: "Upgrade", managedObjectModel: DataProvider.shared().container.managedObjectModel)
        try container.persistentStoreCoordinator.addPersistentStore(ofType: NSSQLiteStoreType,
            configurationName: "Cloud", at: directory.appendingPathComponent("Upgrade.sqlite"))
        let context = container.viewContext
        let account = try makeAccount(context: context)
        let owner = account.publicKey, silent = pubkey(), newcomer = pubkey()
        let people = Set((1...1000).map { String(format: "%064x", $0) })
        account.followingPubkeys = people
        account.privateFollowingPubkeys = [silent]
        account.followingHashtags = ["kept"]
        try context.save()
        await logIn(account)
        let store = guardian.followingStore
        let writer = FollowingParallelCopy(directory: directory, store: container)
        store.installTestWriter(writer)
        defer { store.forget(owner); store.installTestWriter(nil) }
        store.recoverInterruptedEdits([account], using: writer)
        XCTAssertTrue(store.migrationRows([account]).isEmpty)
        await store.waitForEdits()
        XCTAssertTrue(store.migrationRows([account, account]).isEmpty)
        store.signing[owner] = (UUID(), .init())
        XCTAssertTrue(store.migrationRows([account]).isEmpty)
        store.signing[owner] = nil
        store.reviews[owner] = RemovedPubkeys(accountPubkey: owner, pubkeys: people)
        XCTAssertTrue(store.migrationRows([account]).isEmpty)
        store.reviews[owner] = nil
        let old = store.migrationRows([account])
        XCTAssertEqual(old[owner], LegacyFollowingRow(account))
        account.followingPubkeys.insert(newcomer)
        try context.save()
        let stale = try await writer.refresh(eligible: old)
        XCTAssertEqual(stale.matched, 0)
        XCTAssertNil(try FollowingRecoveryBuffer.savedHistory(owner: owner, directory: directory))
        let rows = store.migrationRows([account])
        let first = try await writer.refresh(eligible: rows)
        XCTAssertEqual(first.matched, 1)
        let saved = try XCTUnwrap(FollowingRecoveryBuffer.savedHistory(owner: owner, directory: directory))
        XCTAssertTrue(try saved.current.revision.unpack() == people.union([newcomer]))
        XCTAssertEqual(saved.current.revision.hashtags, ["kept"])
        let second = try await writer.refresh(eligible: rows)
        XCTAssertEqual(second.matched, 1)
        XCTAssertEqual(try context.count(for: NSFetchRequest<CloudFollowingList>(entityName: "CloudFollowingList")), 1)
        XCTAssertEqual(try context.count(for: NSFetchRequest<CloudFollowingRevision>(entityName: "CloudFollowingRevision")), 1)
        XCTAssertEqual(rows[owner], LegacyFollowingRow(account))
        XCTAssertEqual(account.privateFollowingPubkeys, [silent])
        XCTAssertNil(publishedList(of: account))
    }

    func testGuardianThresholds() {
        for (before, missing, after, expected) in [
            (1,1,0,false), (5,1,4,false), (5,5,0,true), (100,3,97,false),
            (300,50,250,false), (1000,200,800,false), (40,35,5,true),
            (1000,999,1,true), (100,90,100,true), (20,10,10,true),
            (21,10,11,false), (18,9,9,false), (5,0,10,false)
        ] {
            XCTAssertEqual(FollowingRemovalPolicy.suspicious(before: before, missing: missing, after: after), expected)
        }
    }

    private func deliver(_ people: Set<String>, to account: CloudAccount, at offset: Int) async throws {
        let json = try list(of: account, follows: people.sorted(), hashtags: ["kept"], createdAt: 1_700_000_000 + offset)
        guardian.receivedNewContactList(try JSONDecoder().decode(NEvent.self, from: Data(json.utf8)))
        await guardian.followingStore.waitForEdits()
    }

    func testCumulativeWipeRestoresEarlierLossesAndKeepsAddition() async throws {
        try await withProtectedReviewAccount { account, container, root, original, hidden in
            let owner = account.publicKey, store = guardian.followingStore
            let writer = FollowingParallelCopy(directory: root, store: container)
            store.installTestWriter(writer)
            store.recoverInterruptedEdits([account], using: writer)
            await store.waitForEdits()
            let sorted = original.sorted()
            for count in [1000, 800, 600] {
                let people = Set(sorted.prefix(count))
                try await deliver(people, to: account, at: 1000 - count)
                XCTAssertNil(store.reviews[owner])
                XCTAssertEqual(account.followingPubkeys, people)
            }
            let added = pubkey()
            try await deliver(Set(sorted.prefix(500)).union([added]), to: account, at: 500)
            let review = try XCTUnwrap(store.reviews[owner])
            XCTAssertEqual(review.earlierRemovals.count, 400)
            XCTAssertEqual(review.restoreCount, 500)
            XCTAssertEqual(account.followingPubkeys.count, 601)
            XCTAssertNil(publishedList(of: account))
            guardian.resolve(review, on: account, action: .restore)
            await store.waitForEdits()
            XCTAssertNil(store.reviews[owner])
            XCTAssertEqual(account.followingPubkeys, original.union([added]))
            XCTAssertEqual(account.privateFollowingPubkeys, [hidden])
            let event = try XCTUnwrap(Unpublisher.shared.queuedContactList(of: owner))
            XCTAssertEqual(Set(event.pTags()), original.union([added]))
            XCTAssertEqual(Set(event.tTags()), ["kept"])
        }
    }

    func testGradualReplacementsCannotHideHalfTheOriginalList() async throws {
        try await withProtectedReviewAccount { account, container, root, original, _ in
            let store = guardian.followingStore
            let writer = FollowingParallelCopy(directory: root, store: container)
            store.installTestWriter(writer)
            store.recoverInterruptedEdits([account], using: writer)
            await store.waitForEdits()
            let sorted = original.sorted()
            let additions = (1001...1500).map { String(format: "%064x", $0) }
            for n in [0, 250, 500] {
                let replacement = Set(sorted.dropFirst(n)).union(additions.prefix(n))
                try await deliver(replacement, to: account, at: n)
                if n < 500 { XCTAssertNil(store.reviews[account.publicKey]) }
            }
            let review = try XCTUnwrap(store.reviews[account.publicKey])
            XCTAssertEqual(review.restoreCount, 500)
            XCTAssertTrue(account.followingPubkeys.isSuperset(of: additions))
            XCTAssertNil(publishedList(of: account))
        }
    }

    func testQuietLossWindowAndStaleListAfterRestart() async throws {
        try await withProtectedReviewAccount { account, container, root, original, _ in
            let owner = account.publicKey, store = guardian.followingStore
            let writer = FollowingParallelCopy(directory: root, store: container)
            store.installTestWriter(writer)
            store.recoverInterruptedEdits([account], using: writer)
            await store.waitForEdits()
            let sorted = original.sorted()
            for offset in 0...2 {
                try await deliver(Set(sorted.dropFirst(offset)), to: account, at: offset)
            }
            let latest = try XCTUnwrap(store.latest[owner])
            let history = try XCTUnwrap(FollowingRecoveryBuffer.savedHistory(owner: owner, directory: root))
            let notices = try await FollowingRemovalReceipt.notices(owner: owner, in: container)
            XCTAssertEqual(notices.count, 2)
            let last = try XCTUnwrap(notices.compactMap { $0.receipt.automaticAt }.max())
            let context = container.viewContext
            XCTAssertEqual(try FollowingRemovalReceipt.recentLosses(owner: owner, now: last, history: history,
                                                                    in: context).people, Set(sorted.prefix(2)))
            XCTAssertTrue(try FollowingRemovalReceipt.recentLosses(owner: owner, now: last.addingTimeInterval(86400),
                                                                   history: history, in: context).people.isEmpty)
            store.forget(owner)
            await store.waitForEdits()
            let restarted = FollowingParallelCopy(directory: root, store: container)
            store.installTestWriter(restarted)
            guardian.accountChanged(to: account)
            store.recoverInterruptedEdits([account], using: restarted)
            await store.waitForEdits()
            try await deliver(original, to: account, at: 0)
            XCTAssertNil(store.latest[owner])
            XCTAssertTrue(account.followingPubkeys == Set(sorted.dropFirst(2)))
            guardian.receivedNewContactList(latest)
            await store.waitForEdits()
            XCTAssertEqual(store.latest[owner]?.id, latest.id)
            XCTAssertNil(store.reviews[owner])
            XCTAssertTrue(account.followingPubkeys == Set(sorted.dropFirst(2)))
        }
    }

    func testQuietRemovalReplayAndRefollowSigningRetry() async throws {
        try await withProtectedReviewAccount { account, container, root, original, hidden in
            let owner = account.publicKey, store = guardian.followingStore
            let writer = FollowingParallelCopy(directory: root, store: container)
            store.installTestWriter(writer)
            store.recoverInterruptedEdits([account], using: writer)
            await store.waitForEdits()
            let removed = Set(original.sorted().prefix(3))
            try await deliver(original, to: account, at: 0)
            try await deliver(original.subtracting(removed), to: account, at: 1)
            let latest = try XCTUnwrap(store.latest[owner])
            guardian.receivedNewContactList(latest)
            await store.waitForEdits()
            try await deliver(original, to: account, at: 0)
            XCTAssertNil(store.reviews[owner])
            XCTAssertEqual(account.followingPubkeys, original.subtracting(removed))
            let groups = try await FollowingRemovalGroup.load(owner, in: container)
            XCTAssertEqual(groups.count, 1)
            let group = try XCTUnwrap(groups.first)
            let snapshot = FollowingStore.Snapshot(account)
            XCTAssertTrue(group.allows(Set(removed.prefix(1)), individual: true, from: snapshot))
            XCTAssertFalse(group.allows(removed, individual: true, from: snapshot))
            XCTAssertFalse(group.allows([hidden], individual: true, from: snapshot))
            XCTAssertFalse(store.refollow(group, confirmed: Set(removed.prefix(1)), on: account))
            FollowingReadCache.shared.hold(snapshot, for: owner)
            defer { FollowingReadCache.shared.hold(nil, for: owner) }
            XCTAssertTrue(store.awaitingStartup(owner))
            XCTAssertEqual(group.missing(from: account.displayedFollows), removed)
            let refollowTask = Task { @MainActor in
                await guardian.requestRefollow(group, selected: removed, on: account, individual: false)
            }
            try await Task.sleep(nanoseconds: 100_000_000)
            XCTAssertFalse(store.saving(owner))
            XCTAssertNil(publishedList(of: account))
            FollowingReadCache.shared.hold(nil, for: owner)
            let accepted = await refollowTask.value
            XCTAssertTrue(accepted)
            XCTAssertFalse(store.refollow(group, confirmed: removed, on: account))
            await store.waitForEdits()
            XCTAssertEqual(account.followingPubkeys, original)
            XCTAssertEqual(account.privateFollowingPubkeys, [hidden])
            let item = try XCTUnwrap(Unpublisher.shared.queue.first { $0.nEvent.publicKey == owner })
            let saved = try XCTUnwrap(item.savedEdit)
            XCTAssertTrue(saved.refollow)
            Unpublisher.shared.queue.removeAll { $0.nEvent.publicKey == owner }
            let request = UUID()
            store.signing[owner] = (request, item.removals)
            await account.finishContactListSignature(item.nEvent, owner: owner, request: request,
                                                     expectedID: "wrong", saved: saved)
            XCTAssertNil(publishedList(of: account))
            XCTAssertTrue(alerts.isEmpty)
            let retry = try XCTUnwrap(guardian.signingRetries.removeValue(forKey: owner))
            retry()
            retry()
            for _ in 0..<100 where publishedList(of: account) == nil { try await Task.sleep(nanoseconds: 10_000_000) }
            let events = Unpublisher.shared.queue.filter { $0.nEvent.publicKey == owner }
            XCTAssertEqual(events.count, 1)
            XCTAssertEqual(Set(try XCTUnwrap(events.first).nEvent.pTags()), original)
        }
    }

    func testUnfollowWaitsQuietlyAndAppliesOnceToVerifiedList() async throws {
        try await withProtectedReviewAccount { account, _, _, original, _ in
            let owner = account.publicKey
            let person = try XCTUnwrap(original.first)
            FollowingReadCache.shared.hold(.init(account), for: owner)
            defer { FollowingReadCache.shared.hold(nil, for: owner) }
            guardian.didReceiveContactListThisSession = true
            guardian.requestFollow(person, following: false, on: account)
            guardian.requestFollow(person, following: false, on: account)
            await guardian.followingStore.waitForEdits()
            XCTAssertNil(guardian.waiting[owner]?[person])
            XCTAssertEqual(account.followingPubkeys, original.subtracting([person]))
            XCTAssertTrue(alerts.isEmpty)
        }
    }

    func testCancelledOrSwitchedRequestsDoNotPublish() async throws {
        try await withProtectedReviewAccount { account, _, _, original, _ in
            let owner = account.publicKey
            let person = try XCTUnwrap(original.first)
            let other = pubkey()
            FollowingReadCache.shared.hold(.init(account), for: owner)
            guardian.requestFollow(person, following: false, on: account)
            guardian.requestFollow(other, following: true, on: account)
            await logIn(try makeAccount())
            FollowingReadCache.shared.hold(nil, for: owner)
            await logIn(account)
            try await Task.sleep(nanoseconds: 1_300_000_000)
            XCTAssertNil(guardian.waiting[owner]?[other])
            XCTAssertNil(publishedList(of: account))
            XCTAssertTrue(alerts.isEmpty)
        }
    }

    func testHeldAccountKeepsAcceptedListWithoutClaimingVerification() async throws {
        try await withProtectedReviewAccount { account, _, _, original, _ in
            let key = account.publicKey
            let cache = FollowingReadCache()
            let accepted = FollowingStore.Snapshot(account)
            cache.hold(accepted, for: key)
            let person = try XCTUnwrap(original.first)
            account.followingPubkeys = []
            account.followingHashtags = []
            cache.replace([:])
            XCTAssertEqual(cache.resolve(account).people, original)
            XCTAssertEqual(cache.resolve(account).hashtags, accepted.hashtags)
            XCTAssertNil(cache.resolve(account).revisionID)
            account.privateFollowingPubkeys.insert(person)
            XCTAssertFalse(cache.resolve(account).people.contains(person))
            cache.hold(nil, for: key)
            XCTAssertTrue(cache.resolve(account).people.isEmpty)
        }
    }

    func testLegacyAdditionRequiresMatchingLiveListAndSurvivesRestart() async throws {
        try await withProtectedReviewAccount { account, container, root, original, hidden in
            let owner = account.publicKey, added = pubkey()
            let writer = FollowingParallelCopy(directory: root, store: container)
            let store = guardian.followingStore
            store.installTestWriter(writer)
            store.recoverInterruptedEdits([account], using: writer)
            await store.waitForEdits()
            let before = try list(of: account, follows: original.sorted(), hashtags: ["kept"])
            guardian.receivedNewContactList(try JSONDecoder().decode(NEvent.self, from: Data(before.utf8)))
            await store.waitForEdits()
            account.followingPubkeys.insert(added)
            account.followingHashtags.insert("extra")
            try container.viewContext.save()
            guardian.reconcileCloud(account)
            await store.waitForEdits()
            XCTAssertTrue(store.holdingList(owner))
            XCTAssertFalse(guardian.canPublishContactList(for: account))
            // The unverified legacy row is visible to the safety checks
            // but must not flip the profile button or feed membership.
            XCTAssertTrue(FollowingStore.Snapshot(account).people.contains(added))
            XCTAssertEqual(account.followingMembership.people, original)
            XCTAssertEqual(account.displayedFollows.hashtags, ["kept"])
            XCTAssertEqual(getFollowState(account, pubkey: added), .unfollowed)
            let updated = original.union([added])
            let json = try list(of: account, follows: updated.sorted(), hashtags: ["kept", "extra"], createdAt: 1_700_000_001)
            let event = try JSONDecoder().decode(NEvent.self, from: Data(json.utf8))
            guardian.receivedNewContactList(event)
            await store.waitForEdits()
            XCTAssertEqual(account.followingMembership.people, updated)
            XCTAssertEqual(account.displayedFollows.hashtags, ["kept", "extra"])
            XCTAssertEqual(getFollowState(account, pubkey: added), .following)
            XCTAssertFalse(store.holdingList(owner))
            XCTAssertNil(store.reviews[owner])
            XCTAssertNil(publishedList(of: account))
            let second = pubkey()
            account.followingPubkeys.insert(second)
            try container.viewContext.save()
            let burst = try list(of: account, follows: updated.union([second]).sorted(), hashtags: ["kept", "extra"], createdAt: 1_700_000_002)
            guardian.receivedNewContactList(try JSONDecoder().decode(NEvent.self, from: Data(burst.utf8)))
            await store.waitForEdits()
            XCTAssertFalse(store.holdingList(owner))
            XCTAssertNil(store.reviews[owner])
            XCTAssertNil(publishedList(of: account))
            await writer.background()
            let history = try XCTUnwrap(FollowingRecoveryBuffer.savedHistory(owner: owner, directory: root))
            XCTAssertEqual(try history.current.revision.unpack(), updated.union([second]))
            XCTAssertEqual(history.earlier.count, 1)
            XCTAssertEqual(history.current.revision.hashtags, ["extra", "kept"])
            XCTAssertNil(history.current.publications)
            XCTAssertEqual(try history.earlier.first?.revision.unpack(), original)
            let reopened = FollowingParallelCopy(directory: root, store: container)
            let row = LegacyFollowingRow(account)
            let base = try await reopened.editBase(owner: owner, row: row)
            XCTAssertEqual(base, history.current.revision.id)
            try await reopened.verify(history.current.revision.id, owner: owner, row: row)
            XCTAssertEqual(account.privateFollowingPubkeys, [hidden])
        }
    }

    func testLegacyHashtagRemovalWaitsForExplicitFieldThenRetriesWithoutAnotherEvent() async throws {
        try await withProtectedReviewAccount { account, container, root, original, hidden in
            let owner = account.publicKey
            let writer = FollowingParallelCopy(directory: root, store: container)
            let store = guardian.followingStore
            store.installTestWriter(writer)
            store.recoverInterruptedEdits([account], using: writer)
            await store.waitForEdits()
            let json = try list(of: account, follows: original.sorted())
            let event = try JSONDecoder().decode(NEvent.self, from: Data(json.utf8))
            for value: String? in [nil, "   "] {
                account.followingHashtags_ = value
                try container.viewContext.save()
                guardian.receivedNewContactList(event)
                await store.waitForEdits()
                XCTAssertTrue(store.holdingList(owner))
                XCTAssertFalse(guardian.canPublishContactList(for: account))
                XCTAssertNil(store.reviews[owner])
                let saved = try FollowingRecoveryBuffer.savedHistory(owner: owner, directory: root)
                XCTAssertNil(saved?.pending)
                XCTAssertEqual(saved?.current.revision.hashtags, ["kept"])
            }
            account.followingHashtags = []
            try container.viewContext.save()
            guardian.reconcileCloud(account)
            await store.waitForEdits()
            XCTAssertFalse(store.holdingList(owner))
            XCTAssertTrue(guardian.canPublishContactList(for: account))
            XCTAssertNil(store.reviews[owner])
            XCTAssertNil(publishedList(of: account))
            await writer.background()
            let history = try XCTUnwrap(FollowingRecoveryBuffer.savedHistory(owner: owner, directory: root))
            XCTAssertEqual(history.earlier.last?.revision.hashtags, ["kept"])
            XCTAssertEqual(history.current.revision.hashtags, [])
            XCTAssertEqual(try history.current.revision.unpack(), original)
            XCTAssertNil(history.current.publications)
            XCTAssertEqual(account.privateFollowingPubkeys, [hidden])
            let reopened = FollowingParallelCopy(directory: root, store: container)
            let row = LegacyFollowingRow(account)
            let id = try await reopened.editBase(owner: owner, row: row)
            XCTAssertEqual(id, history.current.revision.id)
            try await reopened.verify(history.current.revision.id, owner: owner, row: row)
        }
    }

    func testSplitLegacyDeliveryHoldsPrivateOverlapAndGroupsTagChanges() async throws {
        try await withProtectedReviewAccount { account, container, root, original, hidden in
            let owner = account.publicKey, added = pubkey()
            let writer = FollowingParallelCopy(directory: root, store: container)
            let store = guardian.followingStore
            store.installTestWriter(writer)
            store.recoverInterruptedEdits([account], using: writer)
            await store.waitForEdits()
            let updated = original.union([added])
            let json = try list(of: account, follows: updated.sorted(), hashtags: ["kept", "new"])
            let event = try JSONDecoder().decode(NEvent.self, from: Data(json.utf8))
            account.followingPubkeys = updated
            try container.viewContext.save()
            guardian.receivedNewContactList(event)
            await store.waitForEdits()
            XCTAssertTrue(store.holdingList(owner))
            account.followingHashtags = ["kept", "new"]
            account.privateFollowingPubkeys.insert(added)
            try container.viewContext.save()
            guardian.reconcileCloud(account)
            await store.waitForEdits()
            XCTAssertTrue(store.holdingList(owner))
            XCTAssertFalse(guardian.canPublishContactList(for: account))
            XCTAssertNil(publishedList(of: account))
            account.privateFollowingPubkeys = [hidden]
            try container.viewContext.save()
            guardian.reconcileCloud(account)
            await store.waitForEdits()
            XCTAssertFalse(store.holdingList(owner))
            account.followingHashtags = ["new"]
            try container.viewContext.save()
            let next = try list(of: account, follows: updated.sorted(), hashtags: ["new"], createdAt: 1_700_000_001)
            guardian.receivedNewContactList(try JSONDecoder().decode(NEvent.self, from: Data(next.utf8)))
            await store.waitForEdits()
            XCTAssertFalse(store.holdingList(owner))
            XCTAssertNil(store.reviews[owner])
            XCTAssertNil(publishedList(of: account))
            await writer.background()
            let history = try XCTUnwrap(FollowingRecoveryBuffer.savedHistory(owner: owner, directory: root))
            XCTAssertEqual(history.earlier.count, 1)
            XCTAssertEqual(history.current.revision.hashtags, ["new"])
            XCTAssertEqual(try history.current.revision.unpack(), updated)
            XCTAssertEqual(account.privateFollowingPubkeys, [hidden])
        }
    }

    func testLegacyWipeDuringOpenGroupProtectsTheLatestAddition() async throws {
        try await withProtectedReviewAccount { account, container, root, original, hidden in
            let owner = account.publicKey, added = pubkey(), stranger = pubkey()
            let writer = FollowingParallelCopy(directory: root, store: container)
            let store = guardian.followingStore
            store.installTestWriter(writer)
            store.recoverInterruptedEdits([account], using: writer)
            await store.waitForEdits()
            let protected = original.union([added])
            account.followingPubkeys = protected
            try container.viewContext.save()
            let first = try list(of: account, follows: protected.sorted(), hashtags: ["kept"])
            guardian.receivedNewContactList(try JSONDecoder().decode(NEvent.self, from: Data(first.utf8)))
            await store.waitForEdits()
            let pending = try XCTUnwrap(FollowingRecoveryBuffer.savedHistory(owner: owner, directory: root)?.pending)
            XCTAssertEqual(try pending.revision.unpack(), protected)

            account.followingPubkeys = [stranger]
            account.followingHashtags = []
            try container.viewContext.save()
            let wipe = try list(of: account, follows: [stranger], createdAt: 1_700_000_001)
            guardian.receivedNewContactList(try JSONDecoder().decode(NEvent.self, from: Data(wipe.utf8)))
            await store.waitForEdits()
            let review = try XCTUnwrap(store.reviews[owner])
            XCTAssertEqual(review.pubkeys, protected)
            XCTAssertFalse(guardian.canPublishContactList(for: account))
            try container.viewContext.save()
            guardian.resolve(review, on: account, action: .ignore)
            await store.waitForEdits()
            XCTAssertNil(store.reviews[owner])
            let history = try XCTUnwrap(FollowingRecoveryBuffer.savedHistory(owner: owner, directory: root))
            XCTAssertEqual(try history.current.revision.unpack(), protected.union([stranger]))
            XCTAssertEqual(history.current.revision.hashtags, ["kept"])
            XCTAssertEqual(account.privateFollowingPubkeys, [hidden])
            XCTAssertNil(publishedList(of: account))
        }
    }

    func testLegacyReplacementOnColdStartReviewsProtectedPeopleBeforeAnyPublication() async throws {
        for wipe in [false, true] {
            try await withProtectedReviewAccount { account, container, root, original, hidden in
                let owner = account.publicKey, newcomer = pubkey()
                let missing = wipe ? original : Set(original.prefix(1))
                let legacy = original.subtracting(missing).union([newcomer])
                account.followingPubkeys = legacy
                account.followingHashtags = ["new"]
                try container.viewContext.save()
                let store = guardian.followingStore
                store.forget(owner)
                let writer = FollowingParallelCopy(directory: root, store: container)
                store.installTestWriter(writer)
                store.recoverInterruptedEdits([account], using: writer)
                await store.waitForEdits()
                XCTAssertEqual(account.followingMembership.people, original)
                XCTAssertEqual(account.followingMembership.hashtags, ["kept"])
                XCTAssertEqual(account.followingPubkeys, legacy)
                XCTAssertFalse(guardian.canEditFollows(of: account))
                XCTAssertNil(publishedList(of: account))
                let json = try list(of: account, follows: legacy.sorted(), hashtags: ["new"])
                guardian.receivedNewContactList(try JSONDecoder().decode(NEvent.self, from: Data(json.utf8)))
                await store.waitForEdits()
                let review = try XCTUnwrap(store.reviews[owner])
                XCTAssertEqual(review.pubkeys, missing)
                XCTAssertEqual(account.followingPubkeys, original.union([newcomer]))
                XCTAssertEqual(account.followingHashtags, ["kept", "new"])
                XCTAssertEqual(account.privateFollowingPubkeys, [hidden])
                XCTAssertNil(publishedList(of: account))
                try container.viewContext.save()
                guardian.resolve(review, on: account, action: wipe ? .ignore : .remove)
                await store.waitForEdits()
                XCTAssertNil(store.reviews[owner])
                let history = try XCTUnwrap(FollowingRecoveryBuffer.savedHistory(owner: owner, directory: root))
                XCTAssertEqual(try history.current.revision.unpack(), wipe ? original.union([newcomer]) : legacy)
                XCTAssertEqual(try history.earlier.first?.revision.unpack(), original)
                XCTAssertNil(publishedList(of: account))
                if !wipe {
                    // Even a newer signature cannot prove that a stale client
                    // intentionally restored the person we just removed.
                    account.followingPubkeys = original.union([newcomer])
                    try container.viewContext.save()
                    let stale = try list(of: account, follows: account.followingPubkeys.sorted(),
                                         hashtags: ["kept", "new"], createdAt: 1_700_000_002)
                    guardian.receivedNewContactList(try JSONDecoder().decode(NEvent.self, from: Data(stale.utf8)))
                    await store.waitForEdits()
                    XCTAssertTrue(store.holdingList(owner))
                    XCTAssertFalse(guardian.canPublishContactList(for: account))
                    let retained = try XCTUnwrap(FollowingRecoveryBuffer.savedHistory(owner: owner, directory: root))
                    XCTAssertEqual(retained.current, history.current)
                    XCTAssertNil(retained.pending)
                    XCTAssertNil(publishedList(of: account))
                }
            }
        }
    }

    func testRepeatedHeadBlocksGuardianUntilImportIsComplete() async throws {
        try await withProtectedReviewAccount { account, container, root, original, hidden in
            let owner = account.publicKey
            let store = guardian.followingStore
            let writer = FollowingParallelCopy(directory: root, store: container)
            store.installTestWriter(writer)
            store.recoverInterruptedEdits([account], using: writer)
            await store.waitForEdits()
            let context = container.viewContext
            let head = try XCTUnwrap(context.fetch(NSFetchRequest<CloudFollowingList>(entityName: "CloudFollowingList")).first)
            let duplicate = CloudFollowingList(context: context)
            duplicate.ownerPubkey = owner
            duplicate.revisionID = head.revisionID
            try context.save()
            let json = try list(of: account, follows: original.sorted(), hashtags: ["kept"])
            let event = try JSONDecoder().decode(NEvent.self, from: Data(json.utf8))
            guardian.receivedNewContactList(event)
            XCTAssertTrue(store.awaitingStartup(owner))
            await store.waitForEdits()
            XCTAssertTrue(store.holdingList(owner))
            XCTAssertFalse(guardian.canPublishContactList(for: account))
            XCTAssertFalse(store.edit(account, adding: [pubkey()]))
            XCTAssertNil(publishedList(of: account))

            context.delete(duplicate)
            try context.save()
            guardian.receivedNewContactList(event)
            await store.waitForEdits()
            XCTAssertFalse(store.awaitingStartup(owner))
            XCTAssertTrue(guardian.canPublishContactList(for: account))
            XCTAssertEqual(account.followingPubkeys, original)
            XCTAssertEqual(account.privateFollowingPubkeys, [hidden])
            XCTAssertNil(publishedList(of: account))
        }
    }

    func testProtectedGuardianChoicesKeepPreWipeHistoryAndOnlyRestorePublishesOnce() async throws {
        for action in [FollowingGuardian.ReviewAction.restore, .ignore, .remove] {
            try await withProtectedReviewAccount { account, container, root, original, hidden in
                let store = guardian.followingStore
                let owner = account.publicKey, newcomer = pubkey()
                let json = try list(of: account, follows: [newcomer], hashtags: ["new"], content: oldRelays)
                let wipe = try JSONDecoder().decode(NEvent.self, from: Data(json.utf8))
                guardian.receivedNewContactList(wipe)
                try container.viewContext.save()
                let review = try XCTUnwrap(store.reviews[owner])
                XCTAssertEqual(review.pubkeys, original)
                guardian.resolve(review, on: account, action: action)
                guardian.resolve(review, on: account, action: .remove)
                XCTAssertNil(publishedList(of: account))
                XCTAssertEqual(store.reviews[owner]?.id, review.id)
                await store.waitForEdits()
                XCTAssertNil(store.reviews[owner])
                let history = try XCTUnwrap(FollowingRecoveryBuffer.savedHistory(owner: owner, directory: root))
                let union = original.union([newcomer])
                let expected: Set<String> = action == .remove ? [newcomer] : union
                XCTAssertEqual(account.followingPubkeys, expected)
                XCTAssertEqual(account.privateFollowingPubkeys, [hidden])
                XCTAssertEqual(try history.current.revision.unpack(), expected)
                XCTAssertEqual(history.current.revision.hashtags, ["kept", "new"])
                XCTAssertEqual(try history.earlier.first?.revision.unpack(), original)
                XCTAssertEqual(history.resolution?.eventID, wipe.id)
                XCTAssertNil(history.mirrorIntent)
                let imported = try await CloudFollowingStorage.editHistory(owner: owner, head: history.current.revision.id, in: container)
                XCTAssertEqual(imported.current.revision, history.current.revision)
                let notices = try await FollowingRemovalReceipt.notices(owner: owner, in: container)
                if action == .remove {
                    XCTAssertEqual(history.resolution?.choice, .remove)
                    XCTAssertEqual(try history.earlier.last?.revision.unpack(), union)
                    XCTAssertEqual(notices.count, 1)
                    let notice = try XCTUnwrap(notices.first)
                    XCTAssertFalse(notice.isRead)
                    XCTAssertEqual(notice.receipt.beforeID, history.earlier.last?.revision.id)
                    XCTAssertEqual(notice.receipt.timestamp, wipe.createdAt.timestamp)
                    XCTAssertEqual(notice.receipt.eventID, wipe.id)
                    XCTAssertEqual(try notice.receipt.removed(), original)
                    try await notice.receipt.noticeID.markRead(in: container)
                    let read = try await FollowingRemovalReceipt.notices(owner: owner, in: container)
                    XCTAssertEqual(read.first?.isRead, true)
                    XCTAssertEqual(read.first?.receipt, notice.receipt)
                } else {
                    XCTAssertTrue(notices.isEmpty)
                }
                if action == .ignore { XCTAssertEqual(history.resolution?.choice, .ignore) }
                guard action == .restore else {
                    XCTAssertNil(publishedList(of: account))
                    return
                }
                XCTAssertEqual(history.resolution?.choice, .restore)
                let item = try XCTUnwrap(Unpublisher.shared.queue.first { $0.nEvent.publicKey == owner })
                XCTAssertEqual(item.savedEdit?.revision, history.current.revision.id)
                XCTAssertEqual(Set(item.nEvent.pTags()), union)
                XCTAssertEqual(item.nEvent.content, oldRelays)
                XCTAssertTrue(try item.nEvent.verified(logInvalidID: false))
                var sent = [String]()
                await Unpublisher.shared.dispatchProtected(item) { sent.append($0.id) }
                await Unpublisher.shared.dispatchProtected(item) { sent.append($0.id) }
                XCTAssertEqual(sent, [item.nEvent.id])
            }
        }
    }

    func testRemovalGroupsKeepExactPeopleAndReadOnlyTheOpenedEvents() async throws {
        try await withProtectedReviewAccount { account, container, _, original, _ in
            let owner = account.publicKey
            let keys = Array(original.sorted().prefix(4))
            @MainActor func receipt(_ seconds: Int, _ removed: Set<String>) throws -> FollowingRemovalReceipt {
                let revision = try FollowingMigration.pack(owner: owner, id: UUID(), people: original, hashtags: [])
                let json = try list(of: account, follows: original.subtracting(removed).sorted(), createdAt: 1_700_000_000 + seconds)
                let event = try JSONDecoder().decode(NEvent.self, from: Data(json.utf8))
                return try FollowingRemovalReceipt(before: revision, event: event, missing: removed)
            }
            let first = try receipt(0, [keys[0]])
            let second = try receipt(1, [keys[1], keys[2]])
            let third = try receipt(61, [keys[2], keys[3]])
            let late = try receipt(62, [keys[0]])
            for item in [third, first, second] { try item.insertIfNeeded(in: container.viewContext) }
            try container.viewContext.save()
            let notices = try await FollowingRemovalReceipt.notices(owner: owner, in: container)
            let groups = try FollowingRemovalGroup.groups(owner: owner, notices: notices.reversed())
            XCTAssertEqual(groups.count, 2)
            let opened = try XCTUnwrap(groups.first)
            XCTAssertEqual(opened.people, Array(keys.dropFirst()))
            XCTAssertEqual(opened.eventIDs, [third.eventID, second.eventID])
            XCTAssertEqual(groups.last?.people, [keys[0]])
            XCTAssertTrue(try FollowingRemovalGroup.groups(owner: pubkey(), notices: notices).isEmpty)
            try late.insertIfNeeded(in: container.viewContext)
            try container.viewContext.save()
            let refreshed = try await FollowingRemovalReceipt.notices(owner: owner, in: container)
            XCTAssertNil(try FollowingRemovalGroup.detail(owner: pubkey(), eventIDs: opened.eventIDs, notices: refreshed))
            XCTAssertNil(try FollowingRemovalGroup.detail(owner: owner, eventIDs: opened.eventIDs, notices: [notices[0]]))
            let detail = try XCTUnwrap(FollowingRemovalGroup.detail(owner: owner, eventIDs: opened.eventIDs, notices: refreshed))
            XCTAssertEqual(detail.people, opened.people)
            try await FollowingNoticeID.markRead(detail.unread, in: container)
            try await FollowingNoticeID.markRead(detail.unread, in: container)
            let after = try await FollowingRemovalReceipt.notices(owner: owner, in: container)
            XCTAssertEqual(after.filter(\.isRead).map { $0.receipt.eventID }, opened.eventIDs)
            XCTAssertEqual(after.filter { !$0.isRead }.map { $0.receipt.eventID }, [late.eventID, first.eventID])
            let history = try FollowingRemovalGroup.detail(owner: owner, eventIDs: opened.eventIDs, notices: after)
            XCTAssertEqual(history?.people, opened.people)
            XCTAssertEqual(history?.unread.count, 0)
        }
    }

    func testKnownNosturPublicationDoesNotCreateAnExternalRemovalNotice() throws {
        let account = try makeAccount()
        let kept = pubkey(), removed = pubkey()
        account.followingPubkeys = [kept, removed]
        let owner = account.publicKey
        let original = FollowingMigration(owner: owner, rows: [LegacyFollowingRow(account)])
        let now = Date()
        var history = FollowingRecoveryHistory(verified: try original.prepare(), at: now)
        let json = try list(of: account, follows: [kept])
        let event = try JSONDecoder().decode(NEvent.self, from: Data(json.utf8))
        account.followingPubkeys = [kept]
        try history.recordPublication(event, edits: .init(removed: [removed]),
                                      source: .init(owner: owner, rows: [LegacyFollowingRow(account)]), at: now)
        history.flush(at: now, background: true)
        try history.record(original.prepare(), at: now)
        try history.resolveMerged(original, event: event, missing: [removed], choice: .remove, at: now)
        XCTAssertNotNil(history.mirrorIntent)
        XCTAssertNil(history.mirrorIntent?.removal)
    }

    func testDamagedRemovalReceiptStopsGuardianBeforeChangingEitherList() async throws {
        try await withProtectedReviewAccount { account, container, root, original, hidden in
            let owner = account.publicKey, store = guardian.followingStore
            let json = try list(of: account, follows: [], hashtags: ["kept"])
            let wipe = try JSONDecoder().decode(NEvent.self, from: Data(json.utf8))
            guardian.receivedNewContactList(wipe)
            let context = container.viewContext
            let broken = NSEntityDescription.insertNewObject(forEntityName: "CloudTask", into: context) as! CloudTask
            broken.accountPubkey_ = owner
            broken.type = .followingRemoval
            broken.value = wipe.id + ".damaged"
            try context.save()
            let review = try XCTUnwrap(store.reviews[owner])
            guardian.resolve(review, on: account, action: .remove)
            await store.waitForEdits()
            XCTAssertEqual(store.reviews[owner]?.id, review.id)
            XCTAssertEqual(account.followingPubkeys, original)
            XCTAssertEqual(account.privateFollowingPubkeys, [hidden])
            let history = try XCTUnwrap(FollowingRecoveryBuffer.savedHistory(owner: owner, directory: root))
            XCTAssertNil(history.mirrorIntent)
            XCTAssertEqual(try history.current.revision.unpack(), original)
            XCTAssertNil(publishedList(of: account))
            let notices = try await FollowingRemovalReceipt.notices(owner: owner, in: container)
            XCTAssertTrue(notices.isEmpty)
        }
    }

    func testProtectedGuardianRejectsSupersededReviewAndDuplicateHead() async throws {
        try await withProtectedReviewAccount { account, container, _, original, _ in
            let owner = account.publicKey, store = guardian.followingStore
            let first = try list(of: account, follows: [])
            guardian.receivedNewContactList(try JSONDecoder().decode(NEvent.self, from: Data(first.utf8)))
            let review = try XCTUnwrap(store.reviews[owner])
            guardian.resolve(review, on: account, action: .remove)
            let next = try list(of: account, follows: [try XCTUnwrap(original.first)], createdAt: 1_700_000_001)
            guardian.receivedNewContactList(try JSONDecoder().decode(NEvent.self, from: Data(next.utf8)))
            await store.waitForEdits()
            let current = try XCTUnwrap(store.reviews[owner])
            XCTAssertNotEqual(current.id, review.id)
            let duplicate = CloudFollowingList(context: container.viewContext)
            duplicate.ownerPubkey = owner
            duplicate.revisionID = UUID().uuidString
            try container.viewContext.save()
            guardian.resolve(current, on: account, action: .restore)
            await store.waitForEdits()
            XCTAssertEqual(store.reviews[owner]?.id, current.id)
            XCTAssertEqual(account.followingPubkeys, original)
            XCTAssertNil(publishedList(of: account))
            XCTAssertTrue(alerts.isEmpty)
        }
    }

    func testMatchingNewerRelayListRetiresQueuedRestoreWithoutSending() async throws {
        try await withProtectedReviewAccount { account, _, _, original, _ in
            let owner = account.publicKey, store = guardian.followingStore
            let wipe = try list(of: account, follows: [])
            let event = try JSONDecoder().decode(NEvent.self, from: Data(wipe.utf8))
            guardian.receivedNewContactList(event)
            guardian.resolve(try XCTUnwrap(store.reviews[owner]), on: account, action: .restore)
            await store.waitForEdits()
            let item = try XCTUnwrap(Unpublisher.shared.queue.first { $0.nEvent.publicKey == owner })
            guardian.receivedNewContactList(event)
            XCTAssertEqual(publishedList(of: account)?.id, item.nEvent.id)
            let json = try list(of: account, follows: Array(original), hashtags: ["kept"], createdAt: 1_700_000_001)
            let newer = try JSONDecoder().decode(NEvent.self, from: Data(json.utf8))
            guardian.receivedNewContactList(newer)
            XCTAssertNil(publishedList(of: account))
            await Unpublisher.shared.dispatchProtected(item) { _ in XCTFail("Sent superseded restore") }
            _ = try await store.checkRelayEdit(account, event: newer)
        }
    }

    func testProtectedRestoreCannotSendAfterAccountSwitchOrCompetingHead() async throws {
        try await withProtectedReviewAccount { account, container, _, _, _ in
            let owner = account.publicKey, store = guardian.followingStore
            let wipe = try list(of: account, follows: [])
            guardian.receivedNewContactList(try JSONDecoder().decode(NEvent.self, from: Data(wipe.utf8)))
            let review = try XCTUnwrap(store.reviews[owner])
            guardian.resolve(review, on: account, action: .restore)
            await store.waitForEdits()
            let item = try XCTUnwrap(Unpublisher.shared.queue.first { $0.nEvent.publicKey == owner })
            AccountsState.shared.activeAccountPublicKey = pubkey()
            await Unpublisher.shared.dispatchProtected(item) { _ in XCTFail("Sent after account switch") }
            AccountsState.shared.activeAccountPublicKey = owner
            let duplicate = CloudFollowingList(context: container.viewContext)
            duplicate.ownerPubkey = owner
            duplicate.revisionID = UUID().uuidString
            try container.viewContext.save()
            await Unpublisher.shared.dispatchProtected(item) { _ in XCTFail("Sent after protected history changed") }
            XCTAssertNil(publishedList(of: account))
        }
    }

    func testLegacyRelayEditorPublishesWithVerifiedHistoryWithoutCreatingFollowRevision() async throws {
        let connections = disconnectRelays()
        defer { reconnectRelays(connections) }
        try await withProtectedReviewAccount { account, container, root, original, hidden in
            let json = try list(of: account, follows: Array(original), hashtags: ["kept"], content: oldRelays)
            try await receive(json, from: "wss://legacy.example.invalid")
            let owner = account.publicKey
            let initial = try await CloudFollowingStorage.verifyInitialImport(owner: owner, in: container)
            XCTAssertNotNil(initial)
            var published = false
            let editor = try LegacyRelayEditor(account: account, configuration: XCTUnwrap(LegacyRelayConfiguration(content: oldRelays))) { _ in
                published = true
            }
            editor.publish()
            try await waitUntil { published }
            let saved = await savedList(of: account)
            let replacement = try XCTUnwrap(saved)
            XCTAssertEqual(Set(replacement.pTags()), original)
            XCTAssertEqual(Set(replacement.tTags()), ["kept"])
            XCTAssertFalse(replacement.pTags().contains(hidden))
            XCTAssertGreaterThan(replacement.createdAt.timestamp, 1_700_000_000)
            let state = try XCTUnwrap(FollowingRecoveryBuffer.savedHistory(owner: owner, directory: root))
            XCTAssertEqual(state.current.revision.id, initial)
            XCTAssertNil(state.pending)
        }
    }

    func testLegacyRelayEditPinsProtectedRevisionAcrossSigning() async throws {
        try await withProtectedReviewAccount { account, container, _, original, _ in
            let json = try list(of: account, follows: Array(original), hashtags: ["kept"], content: oldRelays)
            let latest = try JSONDecoder().decode(NEvent.self, from: Data(json.utf8))
            let store = guardian.followingStore
            store.latest[account.publicKey] = latest
            let proof = try await store.checkRelayEdit(account, event: latest)
            XCTAssertNotNil(proof.revision)
            let configuration = try XCTUnwrap(LegacyRelayConfiguration(content: oldRelays))
            var replacement = try configuration.replacementEvent(for: latest, editing: configuration.relays)
            let signed = try replacement.sign(Keys(privateKeyHex: XCTUnwrap(account.privateKey)))
            _ = try await store.checkRelayEdit(account, event: signed, previous: proof)
            let duplicate = CloudFollowingList(context: container.viewContext)
            duplicate.ownerPubkey = account.publicKey
            duplicate.revisionID = proof.revision?.uuidString
            try container.viewContext.save()
            do {
                _ = try await store.checkRelayEdit(account, event: signed, previous: proof)
                XCTFail("Duplicate protected head authorized publication")
            } catch is FollowingMigration.Failure {}
            XCTAssertNil(publishedList(of: account))
        }
    }

    func testRestartDuringSigningQueueAndHandoffNeverReplaysAndGuardsAgainstOldLists() async throws {
        enum Cut { case signing, queued, handedOff, recorded }
        for cut in [Cut.signing, .queued, .handedOff, .recorded] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: root) }
            let container = NSPersistentContainer(name: "Restart", managedObjectModel: DataProvider.shared().container.managedObjectModel)
            try container.persistentStoreCoordinator.addPersistentStore(ofType: NSSQLiteStoreType,
                configurationName: "Cloud", at: root.appendingPathComponent("Restart.sqlite"))
            let context = container.viewContext
            context.automaticallyMergesChangesFromParent = true
            let account = try makeAccount(context: context)
            let owner = account.publicKey
            let kept = pubkey(), removed = pubkey(), added = pubkey()
            account.followingPubkeys = [kept, removed]
            account.followingHashtags = ["before"]
            try context.save()
            let journal = FollowingRecoveryJournal(directory: root)
            let capture = try await journal.capture(.init(owner: owner, rows: [LegacyFollowingRow(account)]))
            try await CloudFollowingStorage.copyInitial(capture, journal: journal, in: container)
            let store = guardian.followingStore
            store.installTestWriter(FollowingParallelCopy(directory: root, store: container))
            defer {
                store.forget(owner)
                store.installTestWriter(nil)
            }
            await logIn(account)
            guardian.didReceiveContactListThisSession = true
            let stale = try list(of: account, follows: [kept, removed], hashtags: ["before"])
            XCTAssertTrue(store.edit(account, adding: [added], removing: [removed], addTags: ["after"], removeTags: ["before"]))
            await store.waitForEdits()
            let item = try XCTUnwrap(Unpublisher.shared.queue.first { $0.nEvent.publicKey == owner })
            let request = UUID()
            var sent = [String]()
            if cut == .signing {
                Unpublisher.shared.queue.removeAll { $0.nEvent.publicKey == owner }
                store.signing[owner] = (request, item.removals)
            } else if cut == .handedOff || cut == .recorded {
                await Unpublisher.shared.dispatchProtected(item) { event in
                    sent.append(event.id)
                    if cut == .recorded { store.dispatched(event) }
                }
            }
            store.forget(owner)
            await store.waitForEdits()
            let restarted = FollowingParallelCopy(directory: root, store: container)
            store.installTestWriter(restarted)
            guardian.accountChanged(to: account)
            store.recoverInterruptedEdits([account], using: restarted)
            XCTAssertTrue(store.awaitingStartup(owner))
            XCTAssertFalse(store.canSend(item.nEvent))
            guardian.receivedNewContactList(try JSONDecoder().decode(NEvent.self, from: Data(stale.utf8)))
            XCTAssertNil(store.latest[owner])
            await store.waitForEdits()
            XCTAssertFalse(store.awaitingStartup(owner))
            XCTAssertNotNil(store.latest[owner])
            await account.finishContactListSignature(item.nEvent, owner: owner, request: request,
                                                     expectedID: item.nEvent.id, saved: item.savedEdit)
            await Unpublisher.shared.dispatchProtected(item) { sent.append($0.id) }
            XCTAssertEqual(sent, cut == .handedOff || cut == .recorded ? [item.nEvent.id] : [])
            XCTAssertNil(store.signing[owner])
            XCTAssertNil(store.reviews[owner])
            XCTAssertNil(publishedList(of: account))
            XCTAssertEqual(account.followingPubkeys, [kept, added])
            XCTAssertEqual(account.followingHashtags, ["after"])
            let state = try XCTUnwrap(FollowingRecoveryBuffer.savedHistory(owner: owner, directory: root))
            XCTAssertEqual(state.current.revision.id, item.savedEdit?.revision)
            XCTAssertEqual(state.relayGuard?.boundary != nil, cut == .recorded)
            XCTAssertEqual(state.current.publications?.count ?? 0, cut == .recorded ? 1 : 0)
            guardian.receivedNewContactList(item.nEvent)
            await store.waitForEdits()
            XCTAssertTrue(store.pendingRemovals(for: owner).people.isEmpty)
            let matched = try XCTUnwrap(FollowingRecoveryBuffer.savedHistory(owner: owner, directory: root))
            XCTAssertEqual(matched.relayGuard?.boundary?.id, item.nEvent.id)
            XCTAssertEqual(matched.current.publications?.count ?? 0, cut == .recorded ? 1 : 0)

            // Only a new tap can start another signing batch.
            XCTAssertTrue(store.edit(account, adding: [removed]))
            await store.waitForEdits()
            let next = try XCTUnwrap(Unpublisher.shared.queue.first { $0.nEvent.publicKey == owner })
            XCTAssertNotEqual(next.nEvent.id, item.nEvent.id)
            await Unpublisher.shared.dispatchProtected(next) { store.dispatched($0) }
            await store.waitForEdits()
            let updated = try XCTUnwrap(FollowingRecoveryBuffer.savedHistory(owner: owner, directory: root))
            XCTAssertEqual(updated.current.revision, matched.current.revision)
            XCTAssertEqual(updated.pending?.publications?.map(\.eventID), [next.nEvent.id])
        }
    }

    func testUnrelatedImportAllowsConsecutiveEditsButDelaysSending() async throws {
        try await withProtectedReviewAccount { account, container, root, original, _ in
            let store = guardian.followingStore
            let writer = FollowingParallelCopy(directory: root, store: container)
            store.installTestWriter(writer)
            store.recoverInterruptedEdits([account], using: writer)
            await store.waitForEdits()
            let provider = DataProvider.shared()
            let token = UUID()
            provider.simulateImport(token, active: true)
            defer { provider.simulateImport(token, active: false) }
            let removed = Set(original.prefix(2))
            for key in removed {
                XCTAssertTrue(guardian.canEditFollows(of: account))
                XCTAssertTrue(store.edit(account, removing: [key]))
                await store.waitForEdits()
            }
            let event = try XCTUnwrap(Unpublisher.shared.queuedContactList(of: account.publicKey))
            XCTAssertEqual(Set(event.pTags()), original.subtracting(removed))
            XCTAssertFalse(store.canSend(event))
            provider.simulateImport(token, active: false)
            XCTAssertTrue(store.canSend(event))
        }
    }

    func testLiveProtectedFollowBurstSavesBeforeSigningAndRechecksBeforeDispatch() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let container = NSPersistentContainer(name: "LiveEdits", managedObjectModel: DataProvider.shared().container.managedObjectModel)
        try container.persistentStoreCoordinator.addPersistentStore(ofType: NSSQLiteStoreType,
            configurationName: "Cloud", at: root.appendingPathComponent("Live.sqlite"))
        let context = container.viewContext
        context.automaticallyMergesChangesFromParent = true
        let account = try makeAccount(context: context)
        let owner = account.publicKey
        let original = Set((1...1000).map { String(format: "%064x", $0) })
        let removed = try XCTUnwrap(original.min())
        let added = pubkey(), hidden = pubkey()
        account.followingPubkeys = original
        account.privateFollowingPubkeys = [hidden]
        account.followingHashtags = ["before"]
        try context.save()
        let journal = FollowingRecoveryJournal(directory: root)
        let capture = try await journal.capture(.init(owner: owner, rows: [LegacyFollowingRow(account)]))
        try await CloudFollowingStorage.copyInitial(capture, journal: journal, in: container)
        let store = guardian.followingStore
        let writer = FollowingParallelCopy(directory: root, store: container)
        store.installTestWriter(writer)
        defer {
            store.forget(owner)
            store.installTestWriter(nil)
        }
        await logIn(account)
        guardian.didReceiveContactListThisSession = true
        XCTAssertTrue(store.followExplicitly(added, on: account))
        XCTAssertTrue(store.edit(account, removing: [added]))
        await store.waitForEdits()
        XCTAssertNil(publishedList(of: account))
        XCTAssertNil(store.signing[owner])
        XCTAssertEqual(account.followingPubkeys, original)
        XCTAssertNil(try FollowingRecoveryBuffer.savedHistory(owner: owner, directory: root))
        XCTAssertTrue(store.followExplicitly(added, on: account))
        XCTAssertEqual(getFollowState(account, pubkey: added), .following)
        XCTAssertTrue(store.edit(account, removing: [removed], addTags: ["after"], removeTags: ["before"]))
        XCTAssertEqual(account.followingPubkeys, original)
        XCTAssertNil(publishedList(of: account))
        await store.waitForEdits()
        XCTAssertTrue(alerts.isEmpty)
        let item = try XCTUnwrap(Unpublisher.shared.queue.first { $0.nEvent.publicKey == owner })
        XCTAssertFalse(item.isDue(at: item.createdAt.addingTimeInterval(0.5)))
        XCTAssertTrue(item.isDue(at: item.createdAt.addingTimeInterval(1)))
        var ordinary = item
        ordinary.type = .other
        XCTAssertFalse(ordinary.isDue(at: item.createdAt.addingTimeInterval(1)))
        let saved = try XCTUnwrap(item.savedEdit)
        let history = try XCTUnwrap(FollowingRecoveryBuffer.savedHistory(owner: owner, directory: root))
        XCTAssertEqual(history.pending?.revision.id, saved.revision)
        XCTAssertNil(history.pending?.publications)
        let expected = original.subtracting([removed]).union([added])
        XCTAssertEqual(try history.pending?.revision.unpack(), expected)
        XCTAssertEqual(account.followingPubkeys, expected)
        XCTAssertEqual(account.privateFollowingPubkeys, [hidden])
        XCTAssertEqual(Set(item.nEvent.pTags()), expected)
        XCTAssertEqual(Set(item.nEvent.tTags()), ["after"])
        XCTAssertTrue(try item.nEvent.verified(logInvalidID: false))
        XCTAssertEqual(item.removals.people, [removed])
        // A remote signer returning after a newer request cannot replace
        // the queued signature even if both requests cover the same people.
        let replacement = UUID()
        store.signing[owner] = (replacement, item.removals)
        await account.finishContactListSignature(item.nEvent, owner: owner, request: UUID(),
                                                 expectedID: item.nEvent.id, saved: saved)
        XCTAssertEqual(store.signing[owner]?.id, replacement)
        XCTAssertEqual(Unpublisher.shared.queue.first { $0.nEvent.publicKey == owner }?.cancellationId, item.cancellationId)
        store.signing[owner] = nil
        var sent = [String]()
        await Unpublisher.shared.dispatchProtected(item) { sent.append($0.id); store.dispatched($0) }
        await Unpublisher.shared.dispatchProtected(item) { sent.append($0.id) }
        XCTAssertEqual(sent, [item.nEvent.id])
        await store.waitForEdits()
        XCTAssertEqual(try FollowingRecoveryBuffer.savedHistory(owner: owner, directory: root)?.pending?.publications?.count, 1)

        XCTAssertTrue(store.edit(account, removing: [added]))
        await store.waitForEdits()
        let next = try XCTUnwrap(Unpublisher.shared.queue.first { $0.nEvent.publicKey == owner })
        XCTAssertNotNil(next.savedEdit)
        // A duplicate head can arrive even if the account's pubkeys still match.
        let duplicate = CloudFollowingList(context: context)
        duplicate.ownerPubkey = owner
        duplicate.revisionID = capture.id.uuidString
        try context.save()
        let late = UUID()
        store.signing[owner] = (late, next.removals)
        await account.finishContactListSignature(next.nEvent, owner: owner, request: late,
                                                 expectedID: next.nEvent.id, saved: next.savedEdit)
        XCTAssertNil(store.signing[owner])
        XCTAssertEqual(Unpublisher.shared.queue.first { $0.nEvent.publicKey == owner }?.cancellationId, next.cancellationId)
        await Unpublisher.shared.dispatchProtected(next) { sent.append($0.id) }
        XCTAssertEqual(sent, [item.nEvent.id])
        XCTAssertNil(publishedList(of: account))
        XCTAssertTrue(store.edit(account, adding: [added]))
        await store.waitForEdits()
        XCTAssertNil(publishedList(of: account))
        XCTAssertFalse(account.followingPubkeys.contains(added))
        XCTAssertNil(store.signing[owner])
        XCTAssertTrue(alerts.isEmpty)
        XCTAssertNil(guardian.waiting[owner]?[added])
    }

    func testOnlyFinalSignedListFromRapidLocalEditsEntersHistory() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let account = try makeAccount()
        let owner = account.publicKey
        let store = guardian.followingStore
        defer { store.forget(owner) }
        let removed = pubkey(), retained = pubkey(), added = pubkey(), hidden = pubkey()
        account.followingPubkeys = [removed, retained]
        account.privateFollowingPubkeys = [hidden]
        account.followingHashtags = ["before"]
        try testContext.save()
        await logIn(account)
        let json = try list(of: account, follows: [removed, retained], hashtags: ["before"])
        guardian.receivedNewContactList(try JSONDecoder().decode(NEvent.self, from: Data(json.utf8)))
        let base = try FollowingMigration(owner: owner, rows: [LegacyFollowingRow(account)]).prepare()
        let buffer = try await FollowingRecoveryBuffer.open(directory: root, verified: base)
        store.publicationBatches[owner] = FollowingPublicationBatch(start: .init(account))
        XCTAssertTrue(store.edit(account, adding: [added, hidden], addTags: ["after"]))
        let superseded = try XCTUnwrap(publishedList(of: account))
        XCTAssertTrue(store.edit(account, removing: [removed], removeTags: ["before"]))
        let final = try XCTUnwrap(publishedList(of: account))
        // Simulate handoff without letting either event reach the network.
        Unpublisher.shared.queue.removeAll { $0.nEvent.publicKey == owner }
        XCTAssertFalse(store.canSend(superseded))
        XCTAssertTrue(store.canSend(final))
        let batch = try XCTUnwrap(store.publicationBatches[owner])
        let row = LegacyFollowingRow(account)
        do {
            try await batch.dispatched(superseded, row: row, to: buffer)
            XCTFail("A superseded signature cannot be attributed to the final edit")
        } catch FollowingMigration.Failure.sourceChanged {}
        try await batch.dispatched(final, row: row, to: buffer)
        try await buffer.background()
        let saved = try XCTUnwrap(FollowingRecoveryBuffer.savedHistory(owner: owner, directory: root))
        XCTAssertEqual(saved.current.publications?.map(\.eventID), [final.id])
        XCTAssertEqual(saved.current.publications?.first?.edits,
                       .init(added: [added], removed: [removed], followedTags: ["after"], unfollowedTags: ["before"]))
        XCTAssertEqual(try saved.current.revision.unpack(), [retained, added])
        XCTAssertEqual(account.privateFollowingPubkeys, [hidden])
        try FollowingRecoveryHistory.validatePublications(saved.earlier + [saved.current])
        var corrupted = saved.current
        corrupted.publications = [.init(eventID: final.id, edits: .init(added: [added]))]
        XCTAssertThrowsError(try FollowingRecoveryHistory.validatePublications(saved.earlier + [corrupted]))
    }
}
#endif

extension FollowListProtectionTests {
    func testExplicitFollowOfMigratedMemberKeepsPrivateFeedAndOtherSilentContacts() async throws {
        let account = try makeAccount()
        let member = pubkey(), keep = pubkey(), hidden = pubkey()
        account.followingPubkeys = [keep]
        account.privateFollowingPubkeys = [member, hidden]
        let feed = CloudFeed(context: testContext)
        feed.id = CloudFeed.silentFollowsID(owner: account.publicKey)
        feed.accountPubkey = account.publicKey
        feed.contactPubkeys = [member]
        try testContext.save()
        await logIn(account)
        let loggedIn = LoggedInAccount(account)
        guardian.didReceiveContactListThisSession = true
        XCTAssertFalse(guardian.followingStore.edit(account, adding: [member, hidden], explicitlyFollowingMigratedKey: member))
        XCTAssertEqual(account.followingPubkeys, [keep])
        XCTAssertFalse(guardian.followingStore.edit(account, adding: [member], explicitlyFollowingMigratedKey: member))
        PrivateFollowsCoordinator.activate([member], for: account, loggedIn: loggedIn)
        defer { PrivateFollowsState.shared.replace([], owner: account.publicKey) }
        loggedIn.multiFollow([hidden, member])
        XCTAssertEqual(account.followingPubkeys, [keep])
        XCTAssertFalse(loggedIn.isFollowing(pubkey: member))
        XCTAssertFalse(loggedIn.isPrivateFollowing(pubkey: member))
        XCTAssertTrue(loggedIn.isFollowing(pubkey: hidden))
        XCTAssertEqual(getFollowState(account, pubkey: member), .unfollowed)
        XCTAssertEqual(getFollowState(account, pubkey: hidden), .privateFollowing)
        loggedIn.toggleFollow(member)
        XCTAssertEqual(account.followingPubkeys, [keep, member])
        XCTAssertEqual(account.privateFollowingPubkeys, [hidden])
        XCTAssertEqual(Set(try XCTUnwrap(publishedList(of: account)).pTags()), [keep, member])
        loggedIn.toggleFollow(member)
        XCTAssertEqual(account.followingPubkeys, [keep])
        XCTAssertEqual(feed.contactPubkeys, [member])
        XCTAssertEqual(account.privateFollowingPubkeys, [hidden])
    }

    func testFollowingButtonUnfollowsDirectlyAndNeverCreatesSilentFollows() async throws {
        let account = try makeAccount()
        let person = pubkey(), keep = pubkey(), hidden = pubkey()
        account.followingPubkeys = [person, keep]
        account.privateFollowingPubkeys = [hidden]
        account.followingHashtags = ["swift"]
        try testContext.save()
        await logIn(account)
        let loggedIn = LoggedInAccount(account)
        guardian.didReceiveContactListThisSession = true
        loggedIn.toggleFollow(person)
        XCTAssertEqual(account.followingPubkeys, [keep])
        XCTAssertEqual(account.privateFollowingPubkeys, [hidden])
        XCTAssertEqual(try XCTUnwrap(publishedList(of: account)).pTags(), [keep])
        loggedIn.toggleFollow(person)
        XCTAssertEqual(account.followingPubkeys, [person, keep])
        XCTAssertEqual(account.privateFollowingPubkeys, [hidden])
        let event = try XCTUnwrap(publishedList(of: account))
        XCTAssertEqual(Set(event.pTags()), [person, keep])
        XCTAssertEqual(event.tTags(), ["swift"])
    }
}
