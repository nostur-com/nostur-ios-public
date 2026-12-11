import XCTest
@testable import Nostur

@MainActor
final class OtherAccountNotificationBadgeTests: XCTestCase {
    func testReadClearsOnlyItsCategoryAndRejectsStaleRecounts() {
        var badge = OtherAccountNotifications.BadgeState()
        let oldRevision = badge.revision
        badge.apply([.mentions: 3, .reactions: 2, .followers: 1], revision: oldRevision)

        let mentions = badge.beginRead(.mentions)
        XCTAssertEqual(badge.total, 3)
        let followers = badge.beginRead(.followers)
        XCTAssertEqual(badge.total, 2)

        badge.finishRead(mentions)
        badge.apply([.mentions: 3, .reactions: 2, .followers: 1], revision: badge.revision)
        XCTAssertEqual(badge.total, 2, "A recount cannot restore unread counts while either read is pending")

        badge.finishRead(followers)
        badge.apply([.mentions: 3, .reactions: 2, .followers: 1], revision: oldRevision)
        XCTAssertEqual(badge.total, 2, "A recount started before clearing must be discarded")

        badge.apply([.mentions: 1, .reactions: 2], revision: badge.revision)
        XCTAssertEqual(badge.total, 3, "A fresh recount can show newly arrived notifications")
    }
}
