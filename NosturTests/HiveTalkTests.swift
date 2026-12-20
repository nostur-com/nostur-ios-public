import XCTest
@testable import Nostur

final class HiveTalkTests: XCTestCase {
    @MainActor
    func testReleaseRequiresNineTapsEvenWithYearReviewUnlocked() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: YearReviewFeature.earlyAccessKey)
        let unlock = SidebarEarlyAccess(key: HiveTalkAccess.key, defaults: defaults)
        let link = "https://honey.hivetalk.org/meet/NosturTest"
        for _ in 0..<8 { unlock.tapVersion() }
        let locked = HiveTalkAccess.release(defaults: defaults)
        XCTAssertNil(locked.room(link))
        XCTAssertEqual(locked.liveKinds, [30311])
        unlock.tapVersion()
        let access = HiveTalkAccess.release(defaults: defaults)
        XCTAssertEqual(access.room(link)?.id, "NosturTest")
        XCTAssertEqual(access.liveKinds, [30311, 30312, 30313])
        XCTAssertTrue(SidebarEarlyAccess(key: HiveTalkAccess.key, defaults: defaults).isUnlocked)
    }

    func testRoomLinks() {
        XCTAssertEqual(HiveTalk("https://honey.hivetalk.org/meet/NosturTest")?.id, "NosturTest")
        XCTAssertEqual(HiveTalk(" https://honey.hivetalk.org/meet/Testing1/?name=x#test ")?.id, "Testing1")
        for invalid in ["http://honey.hivetalk.org/meet/x", "https://honey.hivetalk.org.example.com/meet/x",
                        "https://user@honey.hivetalk.org/meet/x", "https://honey.hivetalk.org/meet/",
                        "https://honey.hivetalk.org/meet/login?room=x", "https://honey.hivetalk.org/meet/a%2Fb"] {
            XCTAssertNil(HiveTalk(invalid))
        }
    }

    @MainActor
    func testGuestAuthentication() async throws {
        let meeting = try XCTUnwrap(HiveTalk("https://honey.hivetalk.org/meet/Testing1"))
        var keys = Set<String>()
        for _ in 0..<2 {
            let request = try await meeting.request(name: "Visitor", account: nil)
            XCTAssertEqual(request.url?.absoluteString, "https://relay.hivetalk.org/api/get-token")
            XCTAssertEqual(request.httpMethod, "POST")
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
            XCTAssertEqual(body["roomName"] as? String, "Testing1")
            let attributes = try XCTUnwrap(body["attributes"] as? [String: String])
            XCTAssertEqual(attributes["guest"], "true")
            XCTAssertEqual(attributes["ephemeral"], "true")
            let event = try JSONDecoder().decode(NEvent.self, from: Data(XCTUnwrap(attributes["signed_event"]).utf8))
            XCTAssertTrue(try event.verified(logInvalidID: false))
            XCTAssertEqual(event.kind.id, 27235)
            XCTAssertEqual(event.publicKey, body["pubkey"] as? String)
            XCTAssertEqual(event.tags.first { $0.type == "u" }?.value, "https://relay.hivetalk.org/api/get-token")
            XCTAssertEqual(event.tags.first { $0.type == "method" }?.value, "POST")
            XCTAssertNotNil(event.tags.first { $0.type == "nonce" })
            keys.insert(event.publicKey)
        }
        XCTAssertEqual(keys.count, 2)
    }

    func testCredentialsRequireSecureLiveKitServer() throws {
        let response = Data(#"{"token":"example","url":"wss://example.org"}"#.utf8)
        XCTAssertEqual(try HiveTalk.decode(response, status: 200).token, "example")
        let insecure = Data(#"{"token":"example","url":"ws://example.org"}"#.utf8)
        XCTAssertThrowsError(try HiveTalk.decode(insecure, status: 200))
    }

    func testAccessDenials() {
        let temporary = Data(#"{"reason":"room_not_registered"}"#.utf8)
        let subscription = Data(#"{"reason":"subscription_required"}"#.utf8)
        XCTAssertThrowsError(try HiveTalk.decode(temporary, status: 403)) { error in
            XCTAssertEqual(error.localizedDescription, String(localized: "HiveTalk requires a permanent room for native apps. Temporary rooms can’t be joined in Nostur."))
        }
        XCTAssertThrowsError(try HiveTalk.decode(subscription, status: 402)) { error in
            XCTAssertEqual(error.localizedDescription, String(localized: "The room owner needs an active HiveTalk subscription for native access. Guests don’t need a subscription."))
        }
    }
}
