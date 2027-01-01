import XCTest
import UserNotifications
@testable import Nostur

final class HiveTalkActivityTests: XCTestCase {
    let owner = String(repeating: "a", count: 64)
    let now = Date(timeIntervalSince1970: 10000)
    var room: NEvent {
        NEvent(publicKey: owner, kind: .interactiveRoom, tags: [
            NostrTag(["d", "stable-id"]), NostrTag(["room", "NosturTest"]),
            NostrTag(["service", "https://honey.hivetalk.org/meet/NosturTest"]),
            NostrTag(["status", "open"])
        ])
    }

    func meeting(_ status: String, start: Int = 9900, updated: Int = 9999) -> NEvent {
        NEvent(publicKey: owner, createdAt: NTimestamp(timestamp: updated), kind: .roomMeeting, tags: [
            NostrTag(["d", "event"]), NostrTag(["a", "30312:\(owner):stable-id"]),
            NostrTag(["status", status]), NostrTag(["title", "Test meeting"]),
            NostrTag(["starts", String(start)]), NostrTag(["current_participants", "200"])
        ])
    }

    func resolve(_ events: [NEvent], count: Int? = 1) -> [HiveTalkActivity] {
        let occupancy = count.map { [HiveTalkActivity.Occupancy(name: "NosturTest", numParticipants: $0,
                                                               status: "open", sid: "session", room_kind: "permanent")] } ?? []
        return HiveTalkActivity.resolve(events: events, occupancy: occupancy, authors: [owner], now: now)
    }

    func testOpenOrAdvertisedLiveCannotReplaceOccupancy() {
        for count: Int? in [nil, 0, -1] {
            XCTAssertTrue(resolve([room, meeting("live")], count: count).isEmpty)
        }
        XCTAssertEqual(resolve([room]).first?.state, .live(1))
        XCTAssertTrue(resolve([room], count: 0).isEmpty)
    }

    func testMeetingUsesParentAddressAndActualCount() throws {
        let rows = resolve([room, meeting("live"), room], count: 3)
        XCTAssertEqual(rows.count, 1)
        let row = try XCTUnwrap(rows.first)
        XCTAssertEqual(row.title, "Test meeting")
        XCTAssertEqual(row.room.id, "NosturTest")
        XCTAssertEqual(row.state, .live(3))
    }

    func testFutureMeetingIsScheduledEvenWhenEmpty() {
        let scheduled = meeting("planned", start: 12000)
        XCTAssertEqual(resolve([room, scheduled], count: nil).map(\.state), [.scheduled(Date(timeIntervalSince1970: 12000))])
        XCTAssertTrue(resolve([room, meeting("planned")], count: nil).isEmpty)
        XCTAssertTrue(resolve([room, scheduled, meeting("ended", updated: 10000)], count: nil).isEmpty)
    }

    func testStaleOrEndedMeetingDoesNotLabelAnOccupiedRoom() {
        var ended = meeting("live")
        ended.tags.append(NostrTag(["ends", "9999"]))
        for event in [ended, meeting("live", updated: 5000), meeting("ended")] {
            XCTAssertEqual(resolve([room, event]).first?.title, "NosturTest")
        }
    }

    func testUnrelatedPrivateAndUnfollowedRoomsAreHidden() {
        var other = room
        other.publicKey = "unfollowed"
        XCTAssertTrue(resolve([other]).isEmpty)
        var hidden = room
        hidden.tags.removeLast()
        hidden.tags.append(NostrTag(["status", "private"]))
        XCTAssertTrue(resolve([hidden]).isEmpty)
        var unrelated = meeting("live")
        unrelated.tags.removeAll { $0.type == "a" }
        unrelated.tags.append(NostrTag(["a", "30312:\(owner):another"]))
        XCTAssertEqual(resolve([room, unrelated]).first?.title, "NosturTest")
    }

    func testReminderUsesMeetingIdentityAndNativeLink() throws {
        let activity = try XCTUnwrap(resolve([room, meeting("planned", start: 12000)], count: nil).first)
        let start = Date(timeIntervalSince1970: 12000)
        let reminder = HiveTalkReminder(activity: activity, start: start)
        let request = try XCTUnwrap(reminder.request(now: now))
        XCTAssertEqual(request.content.title, "Test meeting")
        XCTAssertEqual(request.content.userInfo["tapDestination"] as? String, "HiveTalk")
        let link = try XCTUnwrap(request.content.userInfo["room"] as? String)
        XCTAssertEqual(HiveTalk(link), activity.room)
        let trigger = try XCTUnwrap(request.trigger as? UNCalendarNotificationTrigger)
        XCTAssertEqual(Calendar(identifier: .gregorian).date(from: trigger.dateComponents), start.addingTimeInterval(-300))
        let late = try XCTUnwrap(reminder.request(now: start.addingTimeInterval(-120)))
        let lateTrigger = try XCTUnwrap(late.trigger as? UNCalendarNotificationTrigger)
        XCTAssertEqual(Calendar(identifier: .gregorian).date(from: lateTrigger.dateComponents), start)
        XCTAssertEqual(request.identifier, late.identifier)
        XCTAssertNil(reminder.request(now: start))
    }

    @MainActor
    func testHiddenCapsulesSurviveRestartAndRestorePerAccount() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let planned = try XCTUnwrap(resolve([room, meeting("planned", start: 12000)], count: nil).first)
        let live = try XCTUnwrap(resolve([room, meeting("live")]).first)
        let hidden = HiddenLiveCapsules(defaults: defaults)
        hidden.hide(LiveCapsule(id: planned.capsuleID), account: "a")
        XCTAssertEqual(defaults.stringArray(forKey: "hiddenLiveCapsules"), ["a:\(planned.capsuleID)"])
        let reopened = HiddenLiveCapsules(defaults: defaults)
        XCTAssertTrue(reopened.contains(LiveCapsule(id: live.capsuleID), account: "a"))
        XCTAssertFalse(reopened.contains(LiveCapsule(id: live.capsuleID), account: "b"))
        XCTAssertFalse(reopened.contains(LiveCapsule(id: live.capsuleID + ":1"), account: "a"))
        reopened.restore(LiveCapsule(id: live.capsuleID), account: "a")
        XCTAssertFalse(HiddenLiveCapsules(defaults: defaults).contains(LiveCapsule(id: planned.capsuleID), account: "a"))
    }

    func testKindRoundTrip() throws {
        for event in [room, meeting("live")] {
            let data = try JSONEncoder().encode(event)
            XCTAssertEqual(try JSONDecoder().decode(NEvent.self, from: data).kind, event.kind)
        }
    }
}
