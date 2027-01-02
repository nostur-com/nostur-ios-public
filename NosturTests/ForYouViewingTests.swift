import XCTest
@testable import Nostur

final class ForYouViewingTests: XCTestCase {
    func testHomeTapOnlyRefreshesAtTopWithRefreshButton() {
        XCTAssertEqual(ForYouHomeAction.tap(refreshAvailable: true, offsetY: -88, topInset: 88), .refresh)
        XCTAssertEqual(ForYouHomeAction.tap(refreshAvailable: true, offsetY: 0, topInset: 88), .scrollToTop)
        XCTAssertEqual(ForYouHomeAction.tap(refreshAvailable: false, offsetY: -88, topInset: 88), .scrollToTop)
    }

    func testVisibilityNeedsHalfOfRowOrScreen() {
        let viewport = CGRect(x: 0, y: 0, width: 320, height: 600)
        func qualifies(_ top: CGFloat, _ height: CGFloat) -> Bool {
            ForYouDwell.qualifies(row: CGRect(x: 0, y: top, width: 320, height: height), viewport: viewport)
        }
        XCTAssertFalse(qualifies(601, 200))
        XCTAssertFalse(qualifies(501, 200))
        XCTAssertTrue(qualifies(500, 200))
        XCTAssertFalse(qualifies(301, 1600))
        XCTAssertTrue(qualifies(300, 1600))
        XCTAssertFalse(qualifies(-101, 200))
    }

    func testQuickPassAndInterruptedViewingDoNotCount() {
        var dwell = ForYouDwell()
        XCTAssertTrue(dwell.sample(["a"], at: 0).isEmpty)
        XCTAssertTrue(dwell.sample(["a"], at: 0.4).isEmpty)
        XCTAssertTrue(dwell.sample([], at: 0.6).isEmpty)
        XCTAssertTrue(dwell.sample(["a"], at: 1).isEmpty)
        XCTAssertTrue(dwell.sample(["a"], at: 4).isEmpty)
        XCTAssertTrue(dwell.sample(["a", "b"], at: 4.5).isEmpty)
        XCTAssertEqual(dwell.sample(["a", "b"], at: 5), ["a"])
    }

    func testHistoryExpiresAndResetsOnlyForThisAccount() throws {
        let suite = UUID().uuidString
        let db = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { db.removePersistentDomain(forName: suite) }
        var a = ForYouHistory(account: "a", defaults: db)
        var b = ForYouHistory(account: "b", defaults: db)
        let now = Date()
        a.record(["one"], now: now)
        b.record(["two"], now: now)
        var reopened = ForYouHistory(account: "a", defaults: db)
        XCTAssertEqual(reopened.viewed(now: now), ["one"])
        XCTAssertTrue(reopened.viewed(now: now.addingTimeInterval(48 * 3600)).isEmpty)
        reopened.reset()
        XCTAssertTrue(ForYouHistory(account: "a", defaults: db).viewed().isEmpty)
        XCTAssertEqual(ForYouHistory(account: "b", defaults: db).viewed(), ["two"])
    }

    func testRefreshFiltersBeforeCappingAndLeavesOffscreenPosts() {
        let ranked = (0..<150).map(String.init)
        let next = ForYouRanking.refreshCandidates(ranked, viewed: Set(ranked.prefix(75)))
        XCTAssertEqual(next, Array(ranked.suffix(75)))
        XCTAssertEqual(ForYouRanking.refreshCandidates(ranked, viewed: ["0","2"]).prefix(3), ["1","3","4"])
    }

    func testRefreshKeepsLoadedPostsThatWereNotSeen() {
        let ranked = (0..<23).map(String.init)
        let seen = Set(["0", "1", "2"])
        XCTAssertEqual(ForYouRanking.refreshCandidates(ranked, viewed: seen), Array(ranked.dropFirst(3)))
    }

    func testOnlyMeaningfulTopChangesOfferRefresh() {
        let displayed = ["a","b","c","d","e","f"]
        let ranked = ["a","b","c","d","e","g"]
        XCTAssertTrue(ForYouRanking.readyIDs(ranked, displayed: displayed, viewed: []).isEmpty)
        XCTAssertEqual(ForYouRanking.readyIDs(ranked, displayed: displayed, viewed: ["a"]), ["b","c","d","e","g"])
    }

    func testPreparedPageRechecksViewsAtTapWithoutRecyclingViewedPosts() {
        let displayed = ["a","b","c"]
        let prepared = ForYouRanking.readyIDs(["c","b","d","a"], displayed: displayed, viewed: ["a"])
        XCTAssertEqual(prepared, ["c","b","d"])
        XCTAssertEqual(ForYouRanking.readyIDs(prepared, displayed: displayed, viewed: ["a","c"]), ["b","d"])
        XCTAssertTrue(ForYouRanking.readyIDs(prepared, displayed: displayed, viewed: Set(prepared)).isEmpty)
    }

    func testReturningToFeedDoesNotOfferAChangeBelowTheFirstRow() {
        let displayed = ["tall", "old"]
        let prepared = ["tall", "new"]
        XCTAssertTrue(ForYouRanking.readyIDs(prepared, displayed: displayed, viewed: []).isEmpty)
        XCTAssertEqual(ForYouRanking.readyIDs(prepared, displayed: displayed, viewed: ["tall"]), ["new"])
    }

    func testExpiredOrViewedLeadCannotExposeTheSameFirstRow() {
        let displayed = ["a", "b"]
        let prepared = ["new", "a", "c"]
        XCTAssertEqual(ForYouRanking.readyIDs(prepared, displayed: displayed, viewed: []), prepared)
        XCTAssertTrue(ForYouRanking.readyIDs(Array(prepared.dropFirst()), displayed: displayed, viewed: []).isEmpty)
        XCTAssertTrue(ForYouRanking.readyIDs(prepared, displayed: displayed, viewed: ["new"]).isEmpty)
    }

    func testLateViewCanRemoveOnlyMeaningfulChange() {
        let displayed = ["a","b","c","d","e","f"]
        let ranked = ["new"] + displayed
        XCTAssertEqual(ForYouRanking.readyIDs(ranked, displayed: displayed, viewed: []), ranked)
        XCTAssertTrue(ForYouRanking.readyIDs(ranked, displayed: displayed, viewed: ["new"]).isEmpty)
    }
}
