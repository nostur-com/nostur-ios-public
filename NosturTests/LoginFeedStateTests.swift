import Combine
import CoreData
import XCTest
@testable import Nostur

@MainActor
final class LoginFeedStateTests: XCTestCase {
    private func account(in context: NSManagedObjectContext) -> CloudAccount {
        let entity = DataProvider.shared().container.managedObjectModel.entitiesByName["CloudAccount"]!
        let account = CloudAccount(entity: entity, insertInto: context)
        account.publicKey = String(repeating: "a", count: 64)
        return account
    }

    func testImportedFollowsRefreshBeforeBackgroundAccountIsReady() async {
        let context = NSManagedObjectContext(concurrencyType: .mainQueueConcurrencyType)
        let account = account(in: context)
        let releaseImport = DispatchSemaphore(value: 0)
        defer { releaseImport.signal() }
        await withCheckedContinuation { (started: CheckedContinuation<Void, Never>) in
            bg().perform {
                started.resume()
                _ = releaseImport.wait(timeout: .now() + 5)
            }
        }

        let loggedInAccount = LoggedInAccount(account)
        XCTAssertEqual(loggedInAccount.viewFollowingPublicKeys, [account.publicKey])
        XCTAssertFalse(loggedInAccount.hasLoadedFollowingList)
        // A store refresh before the relay response must not show the empty state.
        loggedInAccount.reloadFollows()
        XCTAssertFalse(loggedInAccount.hasLoadedFollowingList)
        let follows = Set((1...870).map { String(format: "%064x", $0) })
        let privateFollow = String(repeating: "b", count: 64)
        account.followingPubkeys = follows
        account.privateFollowingPubkeys = [privateFollow]

        let start = Date()
        loggedInAccount.reloadFollows()
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.1)
        let expected = follows.union([account.publicKey, privateFollow])
        XCTAssertEqual(loggedInAccount.viewFollowingPublicKeys, expected)
        XCTAssertEqual(loggedInAccount.followingPublicKeys, expected)
        loggedInAccount.finishLoadingFollowingList()
        XCTAssertTrue(loggedInAccount.hasLoadedFollowingList)

        // Simulate a Core Data merge bypassing the cached convenience setter.
        account.followingPubkeys_ = String(repeating: "c", count: 64)
        loggedInAccount.reloadFollows()
        XCTAssertEqual(loggedInAccount.viewFollowingPublicKeys,
                       [account.publicKey, privateFollow, String(repeating: "c", count: 64)])
    }

    private func activationConfig(_ name: String) -> NXColumnConfig {
        let context = NSManagedObjectContext(concurrencyType: .mainQueueConcurrencyType)
        let entity = DataProvider.shared().container.managedObjectModel.entitiesByName["CloudFeed"]!
        let feed = CloudFeed(entity: entity, insertInto: context)
        return NXColumnConfig(id: name, columnType: .following(feed),
                              accountPubkey: EXPLORER_PUBKEY, name: name)
    }

    func testQueuedActivationUsesCurrentConfiguration() async {
        let vm = ActivationTestColumn()
        vm.config = activationConfig("old")
        vm.speedTest = NXSpeedTest()
        vm.isVisible = true
        vm.config = activationConfig("current")
        try? await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(vm.initializedIDs, ["current"])
    }

    func testAppearanceDoesNotRestartAnAlreadyStartedLoad() async {
        let vm = ActivationTestColumn()
        let config = activationConfig("Following")
        vm.config = config
        vm.speedTest = NXSpeedTest()
        vm.isVisible = true
        vm.initialize(config, speedTest: vm.speedTest!)
        try? await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(vm.initializedIDs, ["Following"], "Queued activation must preserve the in-flight load")
    }

    func testOffscreenConfigReplacementPausesThePreviousLoad() {
        let vm = OffscreenInitializationTestColumn()
        vm.config = activationConfig("old")
        vm.initialize(activationConfig("replacement"), speedTest: NXSpeedTest())
        XCTAssertTrue(vm.isPaused)
        XCTAssertEqual(vm.pausedConfigID, "old", "Pause the old request before replacing its config")
        XCTAssertEqual(vm.config?.id, "replacement")
    }

    func testDeselectedLoadingFeedDoesNotStartWhileImporterIsBusy() async {
        let releaseImport = DispatchSemaphore(value: 0)
        defer { releaseImport.signal() }
        await withCheckedContinuation { (started: CheckedContinuation<Void, Never>) in
            bg().perform {
                started.resume()
                _ = releaseImport.wait(timeout: .now() + 5)
            }
        }
        let vm = ActivationTestColumn()
        vm.config = activationConfig("Following")
        vm.speedTest = NXSpeedTest()
        let start = Date()
        vm.isVisible = true
        vm.isVisible = false
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.1)
        try? await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertTrue(vm.initializedIDs.isEmpty, "A stale activation must not start a hidden feed")
        vm.isVisible = true
        try? await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(vm.initializedIDs, ["Following"], "Activation must run without waiting for the importer")
    }

    func testExploreRefreshesWhenItsContactListArrivesWithoutClearingFeedState() async throws {
        let previousPubkeys = AppState.shared.rawExplorePubkeys
        defer { AppState.shared.rawExplorePubkeys = previousPubkeys }
        AppState.shared.rawExplorePubkeys = []
        let context = NSManagedObjectContext(concurrencyType: .mainQueueConcurrencyType)
        let entity = DataProvider.shared().container.managedObjectModel.entitiesByName["CloudFeed"]!
        let feed = CloudFeed(entity: entity, insertInto: context)
        feed.id = UUID()
        feed.accountPubkey = EXPLORER_PUBKEY
        let config = NXColumnConfig(id: "Explore-login-test", columnType: .following(feed), accountPubkey: EXPLORER_PUBKEY, name: "Explore")
        let vm = ExploreRefreshTestColumn()
        vm.isVisible = true
        vm.initialize(config, speedTest: NXSpeedTest())
        defer {
            // Restoring the previous authors can trigger another refresh after the test.
            vm.onLocalRefresh = nil
            vm.isVisible = false
        }
        XCTAssertTrue(vm.didOpenDiscovery, "Explore must ask for its authors when it opens")
        vm.viewState = .timeout
        let refreshed = expectation(description: "Explore refreshes after contact list import")
        vm.onLocalRefresh = { refreshed.fulfill() }
        let expectedAuthors: Set<String> = [String(repeating: "d", count: 64)]
        AppState.shared.rawExplorePubkeys = expectedAuthors
        await fulfillment(of: [refreshed], timeout: 1.0)
        XCTAssertTrue(AppState.shared.rawExplorePubkeys == expectedAuthors,
                      "Expected only the test author after refresh, found \(AppState.shared.rawExplorePubkeys.count) authors")
        guard case .timeout = vm.viewState else {
            return XCTFail("Contact discovery must refresh incrementally without resetting the feed")
        }
    }

    func testExploreLeavesSpinnerWhenNoContactListArrives() async {
        let context = NSManagedObjectContext(concurrencyType: .mainQueueConcurrencyType)
        let entity = DataProvider.shared().container.managedObjectModel.entitiesByName["CloudFeed"]!
        let feed = CloudFeed(entity: entity, insertInto: context)
        let config = NXColumnConfig(id: "Explore-timeout-test", columnType: .following(feed), accountPubkey: EXPLORER_PUBKEY, name: "Explore")
        let vm = NXColumnViewModel()
        vm.config = config
        vm.viewState = .loading
        let finished = expectation(description: "Explore stops waiting for missing contact list")
        let subscription = vm.$viewState.dropFirst().sink { state in
            if case .timeout = state { finished.fulfill() }
        }
        vm.scheduleInitialFeedTimeout(for: config, timeoutNanoseconds: 1_000_000)
        await fulfillment(of: [finished], timeout: 1.0)
        subscription.cancel()
    }
}

private final class ActivationTestColumn: NXColumnViewModel {
    var initializedIDs: [String] = []
    // Read only by the main-actor activation task and these main-actor tests.
    nonisolated(unsafe) private var testPaused = true
    override var isPaused: Bool { testPaused }

    @MainActor
    override func initialize(_ config: NXColumnConfig, speedTest: NXSpeedTest) {
        initializedIDs.append(config.id)
        self.config = config
        self.speedTest = speedTest
        testPaused = false
    }
}

private final class ExploreRefreshTestColumn: NXColumnViewModel {
    var onLocalRefresh: (() -> Void)?
    var didOpenDiscovery = false

    // The real discovery replaces the test's authors with the ones from the simulator's database,
    // and asks real relays for more.
    @MainActor
    override func openExploreDiscovery() {
        didOpenDiscovery = true
    }

    @MainActor
    override func loadLocal(_ config: NXColumnConfig, older: Bool = false, completion: (() -> Void)? = nil) {
        onLocalRefresh?()
        completion?()
    }
}

private final class OffscreenInitializationTestColumn: NXColumnViewModel {
    nonisolated(unsafe) private var testPaused = false
    var pausedConfigID: String?
    override var isPaused: Bool { testPaused }

    @MainActor
    override func pause() {
        pausedConfigID = config?.id
        testPaused = true
    }
}
