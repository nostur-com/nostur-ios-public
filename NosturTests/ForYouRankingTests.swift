import XCTest
@testable import Nostur

final class ForYouRankingTests: XCTestCase {
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    func testPreloadRequiresRecentLocalUseOfThisAccount() throws {
        let suite = UUID().uuidString
        let db = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { db.removePersistentDomain(forName: suite) }
        XCTAssertFalse(ForYouUsage.recent(account: "a", now: now, defaults: db))
        ForYouUsage.record(account: "a", now: now, defaults: db)
        XCTAssertTrue(ForYouUsage.recent(account: "a", now: now.addingTimeInterval(6 * 86400), defaults: db))
        XCTAssertFalse(ForYouUsage.recent(account: "b", now: now, defaults: db))
        XCTAssertFalse(ForYouUsage.recent(account: "a", now: now.addingTimeInterval(7 * 86400), defaults: db))
        XCTAssertFalse(ForYouUsage.recent(account: "a", now: now.addingTimeInterval(-1), defaults: db))
    }

    func testIncrementalFetchOverlapsByFiveMinutesAndNeverExceedsWindow() {
        let cutoff = Int(now.timeIntervalSince1970) - 12 * 3600
        for previous in [nil, now.addingTimeInterval(-24 * 3600), now.addingTimeInterval(1)] {
            XCTAssertEqual(ForYouSnapshot.since(hours: 12, lastFullFetch: previous, now: now), cutoff)
        }
        XCTAssertEqual(ForYouSnapshot.since(hours: 12, lastFullFetch: now.addingTimeInterval(-600), now: now),
                       Int(now.timeIntervalSince1970) - 900)
    }

    func testDuplicateInteractionsCountOnceAndTiesAreStable() {
        var ranking = ForYouRanking()
        for id in ["b", "b", "b", "a", "c", "", "30023:other:article"] {
            ranking.add(post: id, by: "one")
        }
        ranking.add(post: "c", by: "two")
        XCTAssertEqual(ranking.ordered, ["c", "a", "b"])
    }

    func testRankedSnapshotIsScopedToWindowAccountAndFollows() throws {
        let suite = UUID().uuidString
        let db = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { db.removePersistentDomain(forName: suite) }
        let audience = ForYouSnapshot.fingerprint(["b", "a"])
        let saved = ForYouSnapshot(hours: 12, audience: audience, ids: ["second", "first"],
                                   rankedAt: now, lastFullFetch: now.addingTimeInterval(-2000))
        saved.save(account: "alice", defaults: db)
        let reopened = try XCTUnwrap(UserDefaults(suiteName: suite))
        XCTAssertEqual(ForYouSnapshot.read(account: "alice", hours: 12, audience: ForYouSnapshot.fingerprint(["a","b"]), defaults: reopened), saved)
        XCTAssertNil(ForYouSnapshot.read(account: "bob", hours: 12, audience: audience, defaults: reopened))
        XCTAssertNil(ForYouSnapshot.read(account: "alice", hours: 24, audience: audience, defaults: reopened))
        XCTAssertNil(ForYouSnapshot.read(account: "alice", hours: 12, audience: ForYouSnapshot.fingerprint(["a"]), defaults: reopened))
        XCTAssertFalse(ForYouUsage.recent(account: "alice", now: now, defaults: db))
    }

    func testRankingChangesWaitForExplicitRefreshWhileReading() {
        let ids = ["a","b"]
        let reordered = ["b","a"]
        XCTAssertEqual(ForYouRanking.presentation(displayed: ids, ranked: ids, speculative: false, explicit: false), .unchanged)
        XCTAssertEqual(ForYouRanking.presentation(displayed: ids, ranked: reordered, speculative: false, explicit: false), .prepare)
        XCTAssertEqual(ForYouRanking.presentation(displayed: ids, ranked: reordered, speculative: false, explicit: true), .show)
        XCTAssertEqual(ForYouRanking.presentation(displayed: [], ranked: ids, speculative: true, explicit: false), .prepare)
        XCTAssertEqual(ForYouRanking.presentation(displayed: [], ranked: ids, speculative: false, explicit: false), .show)
    }

    func testRepeatedBackgroundRunsPreserveDisplayedPageAndFullCursor() {
        let audience = ForYouSnapshot.fingerprint(["a"])
        let original = ForYouSnapshot(hours: 12, audience: audience, ids: ["reading"], rankedAt: now, lastFullFetch: now)
        let first = ForYouSnapshot.backgroundPage(hours: 12, audience: audience, ids: ["first"],
                                                   now: now.addingTimeInterval(700), previous: original)
        let second = ForYouSnapshot.backgroundPage(hours: 12, audience: audience, ids: ["next"],
                                                    now: now.addingTimeInterval(1400), previous: first)
        XCTAssertEqual(second.displayed, ["reading"])
        XCTAssertEqual(second.ids, ["next"])
        XCTAssertEqual(second.lastFullFetch, now)
        XCTAssertFalse(second.isFresh(at: second.rankedAt, preloading: false))
        let changed = ForYouSnapshot.backgroundPage(hours: 2, audience: audience, ids: ["other"],
                                                     now: now.addingTimeInterval(2100), previous: second)
        XCTAssertNil(changed.displayed)
        XCTAssertNil(changed.lastFullFetch)
    }

    func testPreloadDoesNotReplaceFullRefresh() {
        let full = ForYouSnapshot(hours: 12, audience: Data(), ids: ["a"], rankedAt: now, lastFullFetch: now)
        XCTAssertTrue(full.isFresh(at: now.addingTimeInterval(600), preloading: false))
        XCTAssertFalse(full.isFresh(at: now.addingTimeInterval(601), preloading: false))
        var partial = full
        partial.limited = true
        XCTAssertTrue(partial.isFresh(at: now, preloading: true))
        XCTAssertFalse(partial.isFresh(at: now, preloading: false))
    }

    @MainActor
    func testLocalRankingDoesNotBlockNavigationWhenImporterIsBusy() async {
        let started = expectation(description: "Importer occupied")
        let gate = DispatchSemaphore(value: 0)
        let importer = Task {
            await bg().perform {
                started.fulfill()
                _ = gate.wait(timeout: .now() + 4)
            }
        }
        await fulfillment(of: [started], timeout: 1)
        let start = Date()
        let read = Task { await ForYouRanking.rankedIDs(follows: ["test-author"], since: 0, day: nil) }
        await Task.yield()
        let responsive = await Task { @MainActor in true }.value
        XCTAssertTrue(responsive)
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.5)
        gate.signal()
        await importer.value
        _ = await read.value
    }
}
