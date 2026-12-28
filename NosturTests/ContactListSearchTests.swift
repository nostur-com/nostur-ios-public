import CoreData
import NostrEssentials
import XCTest
@testable import Nostur

@MainActor
final class ContactListSearchTests: XCTestCase {
    private let readRelay = RelayData.new(url: "wss://read.example.invalid", read: true)
    private let writeRelay = RelayData.new(url: "wss://write.example.invalid", write: true)
    private let accountContext = NSManagedObjectContext(concurrencyType: .mainQueueConcurrencyType)
    private let guardian = FollowingGuardian()
    private var stubs: [String: StubRelay] = [:]
    private var replacedConnections: [String: Nostur.RelayConnection] = [:]
    private var previousAccount = ""

    override func setUp() async throws {
        accountContext.persistentStoreCoordinator = DataProvider.shared().container.persistentStoreCoordinator
        previousAccount = AccountsState.shared.activeAccountPublicKey
        // No test may contact a real relay
        let existing = await bg().perform { CloudRelay.fetchAll(context: bg()).map { $0.toStruct() } }
        existing.forEach { stub($0) }
        await addToSettings(readRelay)
        await addToSettings(writeRelay)
    }

    override func tearDown() async throws {
        AccountsState.shared.activeAccountPublicKey = previousAccount
        try await bg().perform {
            CloudRelay.fetchAll(context: bg()).filter { $0.url_?.hasSuffix(".example.invalid") ?? false }.forEach { bg().delete($0) }
            try bg().save()
        }
        let (stubbed, replaced) = (Array(stubs.keys), replacedConnections)
        ConnectionPool.shared.queue.sync(flags: .barrier) {
            stubbed.forEach { ConnectionPool.shared.connections[$0] = replaced[$0] }
        }
    }

    // MARK: Helpers

    private func stub(_ relay: RelayData, isNC: Bool = false) {
        let stub = StubRelay(relay, isNC: isNC, queue: ConnectionPool.shared.queue)
        stubs[relay.id] = stub
        replacedConnections[relay.id] = ConnectionPool.shared.queue.sync(flags: .barrier) {
            let replaced = ConnectionPool.shared.connections[relay.id]
            ConnectionPool.shared.connections[relay.id] = stub
            return replaced
        }
    }

    private func addToSettings(_ relay: RelayData) async {
        stub(relay)
        await bg().perform {
            let cloudRelay = CloudRelay(context: bg())
            cloudRelay.url_ = relay.url
            cloudRelay.read = relay.read
            cloudRelay.write = relay.write
        }
    }

    private func pubkey() -> String {
        (UUID().uuidString + UUID().uuidString).replacingOccurrences(of: "-", with: "").lowercased()
    }

    private func activeAccount() -> CloudAccount {
        let entity = DataProvider.shared().container.managedObjectModel.entitiesByName["CloudAccount"]!
        let account = CloudAccount(entity: entity, insertInto: accountContext)
        account.publicKey = pubkey()
        account.flagsSet = ["full_account"]
        AccountsState.shared.activeAccountPublicKey = account.publicKey
        return account
    }

    private func event(_ kind: Int, of pubkey: String, tags: String) -> String {
        "{\"id\":\"\(self.pubkey())\",\"pubkey\":\"\(pubkey)\",\"created_at\":1700000000,\"kind\":\(kind),\"tags\":\(tags),\"content\":\"\",\"sig\":\"\"}"
    }

    // The relay does not answer the next search until resume() is called
    private func pause(_ relay: RelayData) -> (asked: XCTestExpectation, resume: () -> Void) {
        let asked = expectation(description: "\(relay.url) was asked")
        var answer: (() -> Void)?
        stubs[relay.id]?.onSearch = { [weak self] id in
            self?.stubs[relay.id]?.onSearch = nil
            answer = { self?.stubs[relay.id]?.receive("[\"EOSE\",\"\(id)\"]") }
            asked.fulfill()
        }
        return (asked, { answer?() })
    }

    private func answer(_ relay: RelayData, _ messages: @escaping (String) -> [String]) {
        stubs[relay.id]?.onSearch = { [weak self] id in
            messages(id).forEach { self?.stubs[relay.id]?.receive($0) }
        }
    }

    // MARK: Tests

    func testAccountWithoutListCanStartOneAfterAllRelaysAnswered() async throws {
        let account = activeAccount()
        let (asked, resume) = pause(writeRelay)
        let search = Task { await guardian.searchContactList(for: account) }
        await fulfillment(of: [asked], timeout: 5)
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertFalse(guardian.canStartContactList(for: account), "The write relay did not answer yet")

        resume()
        await search.value
        XCTAssertTrue(guardian.canStartContactList(for: account))
        XCTAssertFalse(guardian.didReceiveContactListThisSession, "The user must agree first")

        let started = await guardian.startContactList(for: account)
        XCTAssertTrue(started)
        XCTAssertTrue(guardian.didReceiveContactListThisSession)
    }

    func testIncompleteAnswerDoesNotAllowNewList() async {
        let account = activeAccount()
        let incompleteAnswers: [(String) -> [String]] = [
            { ["[\"CLOSED\",\"\($0)\",\"error: try again later\"]"] },
            { ["[\"CLOSED\",\"\($0)\",\"auth-required: log in first\"]"] },
            { ["[\"EOSE\",\"\($0)\",[\"auth\"]]"] },
            { ["[\"EOSE\",\"\($0)\",[\"more\"]]"] },
            { ["[\"EVENT\",\"\($0)\",{\"kind\":3}]", "[\"EOSE\",\"\($0)\"]"] }
        ]
        for incompleteAnswer in incompleteAnswers {
            answer(writeRelay, incompleteAnswer)
            await guardian.searchContactList(for: account)
            XCTAssertFalse(guardian.canStartContactList(for: account), "\(incompleteAnswer("id"))")
            let started = await guardian.startContactList(for: account)
            XCTAssertFalse(started, "\(incompleteAnswer("id"))")
        }
        XCTAssertFalse(guardian.didReceiveContactListThisSession)

        // The relay works again, for example after a restart
        answer(writeRelay) { ["[\"EOSE\",\"\($0)\"]"] }
        await guardian.searchContactList(for: account)
        XCTAssertTrue(guardian.canStartContactList(for: account))
    }

    func testListOnWriteOnlyRelayCannotBeReplaced() async {
        let account = activeAccount()
        // Our own parser cannot read a list with an empty tag
        let list = event(3, of: account.publicKey, tags: "[[],[\"p\",\"\(pubkey())\"]]")
        answer(writeRelay) { ["[\"EVENT\",\"\($0)\",\(list)]", "[\"EOSE\",\"\($0)\"]"] }
        let imported = expectation(description: "Requests the list for the import")
        imported.assertForOverFulfill = false
        stubs[writeRelay.id]?.onListRequest = { imported.fulfill() }

        await guardian.searchContactList(for: account)
        XCTAssertFalse(guardian.canStartContactList(for: account))
        await fulfillment(of: [imported], timeout: 5)

        let started = await guardian.startContactList(for: account)
        XCTAssertFalse(started)
        XCTAssertFalse(guardian.didReceiveContactListThisSession)
    }

    func testRelayOfTheAccountThatWasNotAskedPreventsNewList() async {
        let account = activeAccount()
        let answerWithRelayList = { (tags: String) in
            let relayList = self.event(10002, of: account.publicKey, tags: tags)
            self.answer(self.readRelay) { ["[\"EVENT\",\"\($0)\",\(relayList)]", "[\"EOSE\",\"\($0)\"]"] }
        }

        answerWithRelayList("[[\"r\",\"wss://other.example.invalid\",\"write\"]]")
        await guardian.searchContactList(for: account)
        XCTAssertFalse(guardian.canStartContactList(for: account))

        answerWithRelayList("[[\"r\",\"wss://other.example.invalid\",\"read\"],[\"r\",\"wss://WRITE.example.invalid/\"]]")
        await guardian.searchContactList(for: account)
        XCTAssertTrue(guardian.canStartContactList(for: account))
    }

    func testChecksSignedAdvertisedWriteRelayBeforeStarting() async throws {
        let account = activeAccount()
        let keys = try Keys.newKeys()
        account.publicKey = keys.publicKeyHex
        AccountsState.shared.activeAccountPublicKey = account.publicKey
        let extra = RelayData.new(url: "wss://additional.example.invalid", read: true)
        stub(extra)
        var metadata = NEvent(content: "", kind: .relayList, tags: [NostrTag(["r", extra.url, "write"])])
        let signed = try metadata.sign(keys).eventJson()
        answer(readRelay) { ["[\"EVENT\",\"\($0)\",\(signed)]", "[\"EOSE\",\"\($0)\"]"] }
        let wasEnabled = SettingsStore.shared.enableOutboxRelays
        defer { SettingsStore.shared.enableOutboxRelays = wasEnabled }
        SettingsStore.shared.enableOutboxRelays = true
        var checks = 0
        answer(extra) { id in
            checks += 1
            return ["[\"EOSE\",\"\(id)\"]"]
        }
        await guardian.searchContactList(for: account)
        XCTAssertTrue(guardian.canStartContactList(for: account))
        XCTAssertEqual(checks, 1)
        let list = event(3, of: account.publicKey, tags: "[]")
        answer(extra) { ["[\"EVENT\",\"\($0)\",\(list)]", "[\"EOSE\",\"\($0)\"]"] }
        let started = await guardian.startContactList(for: account)
        XCTAssertFalse(started)
    }

    func testStoredEventsPreventNewList() async throws {
        let relayTag = NostrTag(["r", "wss://other.example.invalid"])
        for event in [NEvent(content: "", kind: .contactList), NEvent(content: "", kind: .relayList, tags: [relayTag])] {
            let account = activeAccount()
            var event = event
            event.publicKey = account.publicKey
            let stored = event.withId()
            await bg().perform { _ = Event.fromNEvent(nEvent: stored, context: bg()) }

            await guardian.searchContactList(for: account)
            XCTAssertFalse(guardian.canStartContactList(for: account), "\(stored.kind)")

            await bg().perform { Event.fetchReplacableEvent(Int64(stored.kind.id), pubkey: stored.publicKey, context: bg()).map(bg().delete) }
        }
    }

    func testKnownFollowsPreventNewList() async {
        let account = activeAccount()
        await guardian.searchContactList(for: account)
        XCTAssertTrue(guardian.canStartContactList(for: account))

        // For example from iCloud
        account.followingPubkeys = [pubkey()]
        XCTAssertFalse(guardian.canStartContactList(for: account))
        let started = await guardian.startContactList(for: account)
        XCTAssertFalse(started)
    }

    func testStartAsksAgainAndIncludesNewRelays() async {
        let account = activeAccount()
        await guardian.searchContactList(for: account)
        XCTAssertTrue(guardian.canStartContactList(for: account))

        // The user adds the relay that has the list
        let newRelay = RelayData.new(url: "wss://new.example.invalid", write: true)
        await addToSettings(newRelay)
        let list = event(3, of: account.publicKey, tags: "[[\"p\",\"\(pubkey())\"]]")
        answer(newRelay) { ["[\"EVENT\",\"\($0)\",\(list)]", "[\"EOSE\",\"\($0)\"]"] }

        let started = await guardian.startContactList(for: account)
        XCTAssertFalse(started)
        XCTAssertFalse(guardian.didReceiveContactListThisSession)
        XCTAssertFalse(guardian.canStartContactList(for: account))
    }

    func testChangeWhileRelaysAnswerPreventsNewList() async {
        let changes: [(CloudAccount) -> Void] = [
            { _ in _ = self.activeAccount() },
            { $0.followingPubkeys = [self.pubkey()] },
            { _ in self.guardian.didReceiveContactListThisSession = true } // The list arrived
        ]
        for (index, change) in changes.enumerated() {
            guardian.didReceiveContactListThisSession = false
            let account = activeAccount()
            await guardian.searchContactList(for: account)
            let (asked, resume) = pause(writeRelay)
            let start = Task { await guardian.startContactList(for: account) }
            await fulfillment(of: [asked], timeout: 5)
            change(account)
            resume()
            let started = await start.value
            XCTAssertFalse(started, "Change \(index)")
        }
    }

    func testResultOfOneAccountDoesNotCountForAnother() async {
        let first = activeAccount()
        await guardian.searchContactList(for: first)
        XCTAssertTrue(guardian.canStartContactList(for: first))

        let second = activeAccount()
        XCTAssertFalse(guardian.canStartContactList(for: second))
        let started = await guardian.startContactList(for: first)
        XCTAssertFalse(started, "The first account is not active")
    }

    func testChangeOfFollowsWaitsUntilUserAgreesToStartList() async throws {
        let account = activeAccount()
        guardian.accountPubkey = account.publicKey
        var changes = 0
        var alerts: [ContactListAlert] = []
        var alertShown: XCTestExpectation?
        guardian.showAlert = {
            alerts.append($0)
            alertShown?.fulfill()
        }

        // The first try starts the search
        let (asked, resume) = pause(writeRelay)
        guardian.changeFollows(of: account) { changes += 1 }
        guard case .notLoaded = alerts.last else { return XCTFail("The write relay did not answer yet") }
        await fulfillment(of: [asked], timeout: 5)
        resume()
        let deadline = Date().addingTimeInterval(5)
        while !guardian.canStartContactList(for: account), Date() < deadline { try await Task.sleep(nanoseconds: 50_000_000) }

        guardian.changeFollows(of: account) { changes += 1 }
        guard case .startNewList(let agree) = alerts.last else { return XCTFail("The user must agree first") }
        XCTAssertEqual(changes, 0)

        // A relay does not answer the second search
        answer(writeRelay) { ["[\"CLOSED\",\"\($0)\",\"error: try again later\"]"] }
        alertShown = expectation(description: "The user knows that nothing changed")
        agree()
        await fulfillment(of: [alertShown!], timeout: 5)
        guard case .notLoaded = alerts.last else { return XCTFail("Wrong alert") }
        XCTAssertEqual(changes, 0)
        XCTAssertFalse(guardian.canPublishContactList(for: account))

        answer(writeRelay) { ["[\"EOSE\",\"\($0)\"]"] }
        let changed = expectation(description: "The change runs")
        guard case .startNewList(let agreeAgain) = await question(for: account, change: { changed.fulfill() }) else { return XCTFail("The user must agree first") }
        agreeAgain()
        await fulfillment(of: [changed], timeout: 5)
        XCTAssertTrue(guardian.canPublishContactList(for: account))
    }

    // Asks the relays, and then returns the alert that the next change of follows shows
    private func question(for account: CloudAccount, change: @escaping @MainActor () -> Void) async -> ContactListAlert? {
        await guardian.searchContactList(for: account)
        var alert: ContactListAlert?
        guardian.showAlert = { alert = $0 }
        guardian.changeFollows(of: account, change)
        return alert
    }

    func testRemoteSignerCannotReplaceTheListOfAnotherAccount() async throws {
        let (signer, session, other) = (try Keys.newKeys(), try Keys.newKeys(), try Keys.newKeys())
        let account = activeAccount()
        account.publicKey = signer.publicKeyHex
        account.ncRemoteSignerPubkey = signer.publicKeyHex
        account.isNC = true
        account.followingPubkeys = [pubkey()]
        NIP46SecretManager.shared.storeSecret(session, account: account)
        defer {
            NIP46SecretManager.shared.deleteSecret(account: account)
            RemoteSignerManager.shared.account = nil
        }
        try XCTSkipIf(account.privateKey == nil, "The keychain does not work in this test host")

        let signerRelay = RelayData.new(url: "wss://signer.example.invalid", read: true, write: true)
        stub(signerRelay, isNC: true)
        let queuedLists = {
            // Remove them at once, so that the app never sends them
            defer { Unpublisher.shared.queue.removeAll { [signer.publicKeyHex, other.publicKeyHex].contains($0.nEvent.publicKey) } }
            return Unpublisher.shared.queue.filter { $0.type == .contactList }.map(\.nEvent.publicKey)
        }

        let lateAddition = pubkey()
        for (keys, expected, stale, addDuringSigning) in [
            (signer, [signer.publicKeyHex], false, false),
            (other, [], false, false),
            (signer, [signer.publicKeyHex], false, true),
            (signer, [], true, false)
        ] {
            let answered = expectation(description: "The signer answered")
            answered.expectedFulfillmentCount = addDuringSigning ? 2 : 1
            stubs[signerRelay.id]?.onEvent = { request in
                guard let command = Keys.decryptDirectMessageContent44(withPrivateKey: signer.privateKeyHex, pubkey: session.publicKeyHex, content: request.content),
                      let signRequest = try? JSONDecoder().decode(NCRequest.self, from: Data(command.utf8)),
                      var event = try? JSONDecoder().decode(NEvent.self, from: Data(signRequest.params[0].utf8)),
                      let signed = try? event.sign(keys),
                      let response = try? JSONEncoder().encode(NCResponse(id: signRequest.id, result: signed.eventJson())),
                      let content = Keys.encryptDirectMessageContent44(withPrivatekey: signer.privateKeyHex, pubkey: session.publicKeyHex, content: String(decoding: response, as: UTF8.self))
                else { return XCTFail("Could not read the request") }
                var answer = NEvent(content: content, kind: .ncMessage)
                answer.publicKey = signer.publicKeyHex
                if stale { account.followingPubkeys = [] }
                if addDuringSigning { account.followingPubkeys.insert(lateAddition) }
                sendNotification(.receivedMessage, NXRelayMessage(relays: signerRelay.url, type: .EVENT, message: "", event: answer))
                DispatchQueue.main.async { answered.fulfill() }
            }
            account.publishNewContactList(restoring: true) // The list of this account did not load
            await fulfillment(of: [answered], timeout: 5)
            let deadline = Date().addingTimeInterval(2)
            while FollowingGuardian.shared.followingStore.signing[account.publicKey] != nil, Date() < deadline {
                try await Task.sleep(nanoseconds: 20_000_000)
            }
            XCTAssertNil(FollowingGuardian.shared.followingStore.signing[account.publicKey])
            if addDuringSigning {
                let latest = try XCTUnwrap(Unpublisher.shared.queuedContactList(of: account.publicKey))
                XCTAssertEqual(Set(latest.pTags()), account.followingPubkeys)
                XCTAssertTrue(latest.pTags().contains(lateAddition))
            }
            XCTAssertEqual(queuedLists(), expected)
        }
    }
}

// Answers without a socket. By default it has no events.
private final class StubRelay: Nostur.RelayConnection {
    var onSearch: ((String) -> Void)?
    var onListRequest: (() -> Void)?
    var onEvent: ((NEvent) -> Void)?

    override func connect(andSend: String? = nil, forceConnectionAttempt: Bool = false, reason: String = #function) {}

    override func sendMessage(_ text: String, subscriptionId: String? = nil, bypassQueue: Bool = false) {
        DispatchQueue.main.async { [self] in
            if let subscriptionId, subscriptionId.hasPrefix("year-") {
                if let onSearch { onSearch(subscriptionId) } else { receive("[\"EOSE\",\"\(subscriptionId)\"]") }
            }
            else if text.contains("[\"REQ\", \"AC-") {
                onListRequest?()
            }
            else if let onEvent, let message = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [Any], message.first as? String == "EVENT",
                    let data = try? JSONSerialization.data(withJSONObject: message[1]), let event = try? JSONDecoder().decode(NEvent.self, from: data) {
                onEvent(event)
            }
        }
    }

    func receive(_ text: String) {
        MessageParser.shared.socketReceivedMessage(text: text, relayUrl: url, client: self)
    }
}
