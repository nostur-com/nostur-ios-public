import CoreData
import XCTest
import NostrEssentials
@testable import Nostur

@MainActor
final class NewOnboardingTrackerTests: XCTestCase {
    private var signingKeys: Keys!
    private var previousLogin: LoggedInAccount?
    private var previousOwner: String?
    private var previousReceived = false

    override func setUp() async throws {
        signingKeys = try Keys.newKeys()
        previousLogin = AccountsState.shared.loggedInAccount
        previousOwner = FollowingGuardian.shared.accountPubkey
        previousReceived = FollowingGuardian.shared.didReceiveContactListThisSession
    }

    override func tearDown() async throws {
        if AccountsState.shared.loggedInAccount?.pubkey == signingKeys.publicKeyHex {
            AccountsState.shared.loggedInAccount = previousLogin
        }
        FollowingGuardian.shared.followingStore.forget(signingKeys.publicKeyHex)
        FollowingGuardian.shared.accountPubkey = previousOwner
        FollowingGuardian.shared.didReceiveContactListThisSession = previousReceived
    }

    private func startLogin(_ tracker: NewOnboardingTracker) async throws {
        let key = signingKeys.publicKeyHex
        let account = try XCTUnwrap(CloudAccount.fetchAccount(publicKey: key, context: viewContext()))
        let login = LoggedInAccount(account, onboardingTracker: tracker)
        AccountsState.shared.loggedInAccount = login
        XCTAssertFalse(login.hasLoadedFollowingList)
        try await tracker.start(pubkey: key)
    }

    private func checkLogin(_ follows: Set<String>) async throws {
        let login = try XCTUnwrap(AccountsState.shared.loggedInAccount)
        let deadline = Date().addingTimeInterval(3)
        while !login.hasLoadedFollowingList, Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(login.hasLoadedFollowingList)
        XCTAssertEqual(login.account.followingPubkeys, follows)
        XCTAssertEqual(login.viewFollowingPublicKeys, follows.union([login.pubkey]))
        XCTAssertEqual(login.followingPublicKeys, login.viewFollowingPublicKeys)
        XCTAssertFalse(FollowingGuardian.shared.canPublishContactList(for: login.account))
        XCTAssertNil(Unpublisher.shared.queuedContactList(of: login.pubkey))
        // The view snapshot updates before Guardian's asynchronous save.
        // Verify persistence independently without forcing a save in the test.
        let owner = login.pubkey
        let saveDeadline = Date().addingTimeInterval(5)
        var stored: Set<String>?
        repeat {
            let reader = DataProvider.shared().container.newBackgroundContext()
            stored = try await reader.perform {
                try CloudAccount.fetchAccount(publicKey: owner, context: reader)?.followingPubkeys
            }
            if stored == follows { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        } while Date() < saveDeadline
        XCTAssertEqual(stored, follows)
        AccountsState.shared.loggedInAccount = previousLogin
    }

    private final class Requests {
        private let lock = NSLock()
        private var stored: [String] = []
        func append(_ message: String) { lock.withLock { stored.append(message) } }
        var messages: [String] { lock.withLock { stored } }
    }

    private func pubkey() -> String {
        (UUID().uuidString + UUID().uuidString).replacingOccurrences(of: "-", with: "").lowercased()
    }

    private func seedAccount(_ pubkey: String, withProfile: Bool) async throws {
        try await bg().perform {
            let account = CloudAccount(context: bg())
            account.publicKey = pubkey
            account.createdAt = .now
            if withProfile {
                let profile = NEvent(publicKey: pubkey, content: "{\"name\":\"Onboarding regression\"}", kind: .setMetadata)
                _ = Event.fromNEvent(nEvent: profile, context: bg())
            }
            try bg().save()
        }
    }

    private func removeAccount(_ pubkey: String, follows: Set<String>, tracker: NewOnboardingTracker) async throws {
        tracker.abort(pubkey: pubkey)
        try await bg().perform {
            if let account = try? CloudAccount.fetchAccount(publicKey: pubkey, context: bg()) { bg().delete(account) }
            let events = Event.fetchRequest()
            events.predicate = NSPredicate(format: "pubkey == %@", pubkey)
            try bg().fetch(events).forEach { bg().delete($0) }
            Contact.fetchByPubkeys(Array(follows), context: bg()).forEach { bg().delete($0) }
            try bg().save()
        }
    }

    private func importFollows(_ follows: Set<String>, pubkey: String, subscriptionID: String) async throws {
        var unsigned = NEvent(publicKey: pubkey, content: "", kind: .contactList,
                              tags: follows.map { NostrTag(["p", $0]) })
        let event = try unsigned.sign(signingKeys)
        try await bg().perform {
            _ = Event.fromNEvent(nEvent: event, context: bg())
            try bg().save()
            Importer.shared.importedMessagesFromSubscriptionIds.send([subscriptionID])
        }
    }

    func testCachedProfileStillRequestsAndImportsFollows() async throws {
        let key = signingKeys.publicKeyHex
        let follows = Set((0..<870).map { _ in pubkey() })
        try await seedAccount(key, withProfile: true)
        let requests = Requests()
        let imported = expectation(description: "Follow-list import starts fetching followed profiles")
        let tracker = NewOnboardingTracker { message in
            requests.append(message)
            if message.contains("FPoF-") { imported.fulfill() }
        }
        try await startLogin(tracker)
        let request = try XCTUnwrap(requests.messages.first { $0.contains("FPF-") })
        let parts = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(request.utf8)) as? [Any])
        let subscriptionID = try XCTUnwrap(parts[1] as? String)
        let filters = parts.dropFirst(2).compactMap { $0 as? [String: Any] }
        XCTAssertTrue(filters.contains { ($0["kinds"] as? [Int]) == [3] })
        try await importFollows(follows, pubkey: key, subscriptionID: subscriptionID)
        await fulfillment(of: [imported], timeout: 2)
        try await checkLogin(follows)
        try await removeAccount(key, follows: follows, tracker: tracker)
    }

    func testDelayedGuestPrefetchCannotReplaceRealLogin() async throws {
        let key = signingKeys.publicKeyHex
        let follows: Set<String> = [pubkey()]
        try await seedAccount(key, withProfile: false)
        let requests = Requests()
        let imported = expectation(description: "Real login still receives its follow list")
        let tracker = NewOnboardingTracker { message in
            requests.append(message)
            if message.contains("FPoF-") { imported.fulfill() }
        }
        try await startLogin(tracker)
        let request = try XCTUnwrap(requests.messages.first { $0.contains("FPF-") })
        let parts = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(request.utf8)) as? [Any])
        let subscriptionID = try XCTUnwrap(parts[1] as? String)
        try await tracker.start(pubkey: GUEST_ACCOUNT_PUBKEY)
        tracker.abort(pubkey: GUEST_ACCOUNT_PUBKEY)
        XCTAssertFalse(requests.messages.contains { $0.contains(GUEST_ACCOUNT_PUBKEY) })
        try await importFollows(follows, pubkey: key, subscriptionID: subscriptionID)
        await fulfillment(of: [imported], timeout: 2)
        try await checkLogin(follows)
        try await removeAccount(key, follows: follows, tracker: tracker)
    }

    func testFollowListArrivingAfterFirstProfileResponseIsStillImported() async throws {
        let key = signingKeys.publicKeyHex
        let follows: Set<String> = [pubkey()]
        try await seedAccount(key, withProfile: false)
        let requests = Requests()
        let imported = expectation(description: "Late follow list is processed after profile response")
        let tracker = NewOnboardingTracker { message in
            requests.append(message)
            if message.contains("FPoF-") { imported.fulfill() }
        }
        try await startLogin(tracker)
        let request = try XCTUnwrap(requests.messages.first { $0.contains("FPF-") })
        let parts = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(request.utf8)) as? [Any])
        let subscriptionID = try XCTUnwrap(parts[1] as? String)
        try await bg().perform {
            let profile = NEvent(publicKey: key, content: "{\"name\":\"Profile arrived first\"}", kind: .setMetadata)
            _ = Event.fromNEvent(nEvent: profile, context: bg())
            try bg().save()
            Importer.shared.importedMessagesFromSubscriptionIds.send([subscriptionID])
        }
        // Let ReqTask consume its first debounced response before kind 3 arrives.
        try await Task.sleep(nanoseconds: 250_000_000)
        try await importFollows(follows, pubkey: key, subscriptionID: subscriptionID)
        await fulfillment(of: [imported], timeout: 2)
        try await checkLogin(follows)
        try await removeAccount(key, follows: follows, tracker: tracker)
    }

    func testMissingFollowListIsRequestedAgainAndImported() async throws {
        let key = signingKeys.publicKeyHex
        let follows: Set<String> = [pubkey()]
        try await seedAccount(key, withProfile: true)
        let retried = expectation(description: "Retries the missing follow list with a kind 3-only request")
        let imported = expectation(description: "Imports the follow list returned by the retry")
        let requests = Requests()
        let tracker = NewOnboardingTracker(followingListRetryInterval: 0.3) { message in
            requests.append(message)
            if requests.messages.count == 2 && message.contains("FPF-") {
                retried.fulfill()
            }
            if message.contains("FPoF-") {
                imported.fulfill()
            }
        }
        try await startLogin(tracker)
        await fulfillment(of: [retried], timeout: 2)
        let retry = try XCTUnwrap(requests.messages.last)
        let parts = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(retry.utf8)) as? [Any])
        let subscriptionID = try XCTUnwrap(parts[1] as? String)
        XCTAssertEqual(parts.count, 3)
        XCTAssertEqual((parts[2] as? [String: Any])?["kinds"] as? [Int], [3])
        try await importFollows(follows, pubkey: key, subscriptionID: subscriptionID)
        await fulfillment(of: [imported], timeout: 2)
        try await checkLogin(follows)
        try await removeAccount(key, follows: follows, tracker: tracker)
    }

    func testOfflineLoginKeepsMissingListUnverifiedUntilSignedEmptyListArrives() async throws {
        let key = signingKeys.publicKeyHex
        try await seedAccount(key, withProfile: true)
        let requests = Requests()
        let tracker = NewOnboardingTracker(followingListRetryInterval: 0.2) { requests.append($0) }
        try await startLogin(tracker)
        let login = try XCTUnwrap(AccountsState.shared.loggedInAccount)
        let deadline = Date().addingTimeInterval(3)
        while !login.hasFailedLoadingFollowingList, Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(login.hasFailedLoadingFollowingList)
        XCTAssertFalse(login.hasLoadedFollowingList)
        XCTAssertNil(login.account.followingPubkeys_)
        XCTAssertFalse(FollowingGuardian.shared.canPublishContactList(for: login.account))
        XCTAssertNil(Unpublisher.shared.queuedContactList(of: key))

        let prior = requests.messages.count
        login.loadFollowingList(retrying: true)
        let retryDeadline = Date().addingTimeInterval(2)
        while requests.messages.count == prior, Date() < retryDeadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        let request = try XCTUnwrap(requests.messages.dropFirst(prior).first { $0.contains("FPF-") })
        let parts = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(request.utf8)) as? [Any])
        try await importFollows([], pubkey: key, subscriptionID: XCTUnwrap(parts[1] as? String))
        try await checkLogin([])
        XCTAssertFalse(login.hasFailedLoadingFollowingList)
        try await removeAccount(key, follows: [], tracker: tracker)
    }

    func testStartingLoginDoesNotBlockMainActorWhileImporterIsHeld() async throws {
        let key = pubkey()
        try await seedAccount(key, withProfile: true)
        let tracker = NewOnboardingTracker(sendRequest: { _ in })
        let releaseImport = DispatchSemaphore(value: 0)
        await withCheckedContinuation { (started: CheckedContinuation<Void, Never>) in
            bg().perform {
                started.resume()
                _ = releaseImport.wait(timeout: .now() + 3)
            }
        }
        defer { releaseImport.signal() }
        let start = Task { @MainActor in try await tracker.start(pubkey: key) }
        let responsive = expectation(description: "UI work runs while onboarding awaits importer")
        Task { @MainActor in responsive.fulfill() }
        await fulfillment(of: [responsive], timeout: 0.5)
        releaseImport.signal()
        try await start.value
        try await removeAccount(key, follows: [], tracker: tracker)
    }
}
