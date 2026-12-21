import XCTest
@testable import Nostur

final class ExploreAuthorsTests: XCTestCase {
    @MainActor
    func testStartupDefersUntilTimerFires() async {
        let startup = ExploreStartup()
        let fired = expectation(description: "Deferred startup")
        var starts = 0
        startup.schedule(after: 50_000_000) {
            starts += 1
            fired.fulfill()
        }
        await Task.yield()
        XCTAssertEqual(starts, 0)
        await fulfillment(of: [fired], timeout: 1)
        startup.begin { starts += 1 }
        XCTAssertEqual(starts, 1)
    }

    @MainActor
    func testOpeningExploreStartsImmediatelyAndCancelsTimer() async {
        let startup = ExploreStartup()
        var starts = 0
        startup.schedule(after: 20_000_000) { XCTFail("Timer restarted discovery") }
        startup.begin { starts += 1 }
        XCTAssertEqual(starts, 1)
        startup.schedule(after: 1) { XCTFail("Startup scheduled after early open") }
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(starts, 1)
    }

    @MainActor
    func testExploreCacheLoadsWhileImportContextIsOccupied() async {
        let occupied = expectation(description: "Import context occupied")
        let gate = DispatchSemaphore(value: 0)
        let importer = Task {
            await bg().perform {
                occupied.fulfill()
                _ = gate.wait(timeout: .now() + 4)
            }
        }
        await fulfillment(of: [occupied], timeout: 1)
        let loaded = expectation(description: "Independent cache read completed")
        let startup = ExploreStartup()
        let start = Date()
        startup.begin {
            Task {
                await ExploreWorker().loadCache()
                loaded.fulfill()
            }
        }
        await Task.yield()
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.5)
        await fulfillment(of: [loaded], timeout: 1)
        gate.signal()
        await importer.value
    }

    func testSeedsRoundTrip() {
        XCTAssertEqual(Set(ExploreAuthors.seeds).count, 4)
        XCTAssertEqual(ExploreAuthors.seeds.first, EXPLORER_PUBKEY)
        XCTAssertEqual(ExploreAuthors.seeds.dropFirst().map(Contact.npub), [
            "npub1n0sturny6w9zn2wwexju3m6asu7zh7jnv2jt2kx6tlmfhs7thq0qnflahe",
            "npub1995y964wmxl94crx3ksfley24szjr390skdd237ex9z7ttp5c9lqld8vtf",
            "npub1cgcwm56v5hyrrzl5ty4vq4kdud63n5u4czgycdl2r3jshzk55ufqe52ndy"
        ])
    }

    func testLatestListPerSeedAndExclusions() {
        var pool = ExploreAuthors()
        let seeds = ExploreAuthors.seeds
        pool.update(.init(timestamp: 2, id: "b", authors: ["shared", "old"]), from: seeds[0])
        pool.update(.init(timestamp: 1, id: "a", authors: ["shared", "me", "public", "private", "blocked"]), from: seeds[1])
        pool.update(.init(timestamp: 3, id: "c", authors: ["new"]), from: seeds[0])
        XCTAssertFalse(pool.update(.init(timestamp: 2, id: "a", authors: []), from: seeds[0]))
        XCTAssertFalse(pool.update(.init(timestamp: 4, id: "d", authors: ["bad"]), from: "unknown"))
        XCTAssertEqual(pool.resolve(account: "me", following: ["public", "private"], blocked: ["blocked"]).all, ["shared", "new"])
    }

    func testOnlyMissingSeedsRetryBeforeDailyRefresh() {
        let suite = UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        var pool = ExploreAuthors()
        let now = Date()
        for seed in ExploreAuthors.seeds { defaults.set(now, forKey: "explore.seedRequest." + seed) }
        pool.update(.init(timestamp: 1, id: "a", authors: ["x"]), from: EXPLORER_PUBKEY)
        XCTAssertTrue(pool.dueSeeds(now: now, defaults: defaults).isEmpty)
        XCTAssertEqual(pool.dueSeeds(now: now.addingTimeInterval(300), defaults: defaults), Array(ExploreAuthors.seeds.dropFirst()))
        XCTAssertEqual(pool.dueSeeds(now: now.addingTimeInterval(86400), defaults: defaults), ExploreAuthors.seeds)
    }

    func testTopFiveAccountIsolationAndRenewal() {
        let suite = UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let pool = ExploreAuthors()
        let now = Date()
        func resolve(_ account: String, _ days: Int, _ ranked: [String] = []) -> Set<String> {
            pool.resolve(account: account, following: ["f"], blocked: ["b"], ranked: ranked,
                         now: now.addingTimeInterval(Double(days) * 86400), defaults: defaults).all
        }
        XCTAssertEqual(resolve("me", 0, ["a", "f", "b", "me", "c", "sixth"]), ["a", "c"])
        XCTAssertTrue(resolve("other", 1).isEmpty)
        XCTAssertEqual(resolve("me", 10, ["a"]), ["a", "c"])
        XCTAssertEqual(resolve("me", 30), ["a"])
        XCTAssertTrue(resolve("me", 40).isEmpty)
    }

    @MainActor
    func testRestoreRejectsAuthorsOutsideCurrentAudience() async {
        let posts = await bg().perform {
            ["a", "b"].map { letter in
                var event = NEvent(content: "Explore restore")
                event.publicKey = String(repeating: letter, count: 64)
                event.id = event.publicKey
                let preview = createPreviewEvent(event)
                defer { bg().delete(preview) }
                return NRPost(event: preview, withFooter: false, withParents: false)
            }
        }
        let previous = AppState.shared.rawExplorePubkeys
        defer { AppState.shared.rawExplorePubkeys = previous }
        AppState.shared.rawExplorePubkeys = [posts[1].pubkey]
        let config = NXColumnConfig(id: "explore-restore", accountPubkey: EXPLORER_PUBKEY, name: "Explore")
        let restored = NXColumnViewModel().postsForRestore(posts, readingID: posts[0].id, config: config)
        XCTAssertEqual(restored.map(\.id), [posts[1].id])
    }

    func testDiscoveryAndRelayLimits() {
        let suite = UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(Dictionary(uniqueKeysWithValues: (1...500).map { (String($0), Date(timeIntervalSince1970: Double($0))) }),
                     forKey: "explore.discoveries.me")
        var pool = ExploreAuthors()
        pool.update(.init(timestamp: 1, id: "a", authors: Set((1000..<3500).map(String.init))), from: EXPLORER_PUBKEY)
        let result = pool.resolve(account: "me", following: [], blocked: [], ranked: ["latest"],
                                  now: Date(timeIntervalSince1970: 501), defaults: defaults)
        XCTAssertEqual(result.all.count, 3000)
        XCTAssertFalse(result.all.contains("1"))
        XCTAssertEqual(result.remote.count, 2000)
        XCTAssertTrue(result.remote.contains("latest"))
    }
}
