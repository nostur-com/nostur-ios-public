import XCTest
@testable import Nostur

@MainActor
final class HiddenLiveCapsulesTests: XCTestCase {
    private let key = "hiddenLiveCapsules"
    private let service = String(repeating: "1", count: 64)
    private let host = String(repeating: "2", count: 64)
    private let account = String(repeating: "a", count: 64)
    private let otherAccount = String(repeating: "b", count: 64)
    private var suite = ""
    private var defaults: UserDefaults!

    override func setUp() async throws {
        suite = UUID().uuidString
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
    }

    private func reopen() -> HiddenLiveCapsules { HiddenLiveCapsules(defaults: defaults) }

    private func stream(_ d: String, title: String? = "Lightning Goats", host: String? = nil) -> LiveCapsule {
        LiveCapsule(id: "30311:\(service):\(d)", host: host ?? self.host, title: title)
    }

    private func liveEvent(d: String, title: String, starts: Int) async -> NRLiveEvent {
        _ = AppState.shared
        _ = AccountsState.shared
        let nEvent = NEvent(publicKey: service, kind: .custom(30311), tags: [
            NostrTag(["d", d]), NostrTag(["title", title]), NostrTag(["status", "live"]),
            NostrTag(["starts", String(starts)]), NostrTag(["p", host, "", "host"])
        ])
        return await bg().perform {
            let event = Event.fromNEvent(nEvent: nEvent, context: bg())
            event.dTag = d
            defer { bg().delete(event) }
            return NRLiveEvent(event: event)
        }
    }

    func testRepublishingWithNewStartStaysHidden() async {
        let first = await liveEvent(d: "radio", title: "The Lot Radio", starts: 1_000)
        let republished = await liveEvent(d: "radio", title: "The Lot Radio", starts: 2_000)
        XCTAssertEqual(first.capsule, LiveCapsule(id: "30311:\(service):radio", host: host, title: "The Lot Radio"))
        reopen().hide(first.capsule, account: account)
        XCTAssertTrue(reopen().contains(republished.capsule, account: account))
    }

    func testNewAddressMatchesHostAndTitleIgnoringCaseAndWhitespace() {
        reopen().hide(stream("one"), account: account)
        XCTAssertTrue(reopen().contains(stream("two"), account: account))
        XCTAssertTrue(reopen().contains(stream("two", title: "  lightning GOATS\n"), account: account))
    }

    func testOtherHostOrOtherTitleStillShows() {
        reopen().hide(stream("one"), account: account)
        XCTAssertFalse(reopen().contains(stream("two", host: otherAccount), account: account))
        XCTAssertFalse(reopen().contains(stream("two", title: "Lightning Goats 2"), account: account))
    }

    func testUntitledStreamsMatchByAddressOnly() {
        for title in [nil, "", "  \n"] as [String?] {
            reopen().hide(stream("one", title: title), account: account)
            XCTAssertTrue(reopen().contains(stream("one", title: title), account: account))
            XCTAssertFalse(reopen().contains(stream("two", title: title), account: account))
            reopen().restore(stream("one", title: title), account: account)
        }
    }

    func testUntitledStreamWithNumericAddressSuffixDoesNotHideShorterAddress() {
        reopen().hide(stream("show:123", title: nil), account: account)
        XCTAssertFalse(reopen().contains(stream("show", title: nil), account: account))
    }

    func testHiddenAddressStaysHiddenWhenTitleChanges() {
        reopen().hide(stream("one"), account: account)
        XCTAssertTrue(reopen().contains(stream("one", title: "Something else"), account: account))
        XCTAssertTrue(reopen().contains(stream("one", title: nil), account: account))
    }

    func testRestoringSiblingAddressClearsEveryMatch() {
        let hidden = reopen()
        // Hidden under different titles, so these are two separate entries.
        hidden.hide(stream("one"), account: account)
        hidden.hide(stream("two", title: "Old title"), account: account)
        hidden.hide(stream("unrelated", title: "Unrelated"), account: account)
        XCTAssertEqual(defaults.stringArray(forKey: key)?.count, 3)

        // Matches the first by host and title, the second by address.
        hidden.restore(stream("two"), account: account)
        for store in [hidden, reopen()] {
            XCTAssertFalse(store.contains(stream("one"), account: account))
            XCTAssertFalse(store.contains(stream("two"), account: account))
            XCTAssertFalse(store.contains(stream("three"), account: account))
            XCTAssertTrue(store.contains(stream("unrelated", title: "Unrelated"), account: account))
        }
    }

    func testOldEntriesMatchByAddressAndCanBeRestored() {
        for d in ["show", "a:b:c", "a:b:42", "1718063831277", ""] {
            for starts in ["", ":1719911364"] {
                defaults.set(["\(account):\(stream(d).id)\(starts)"], forKey: key)
                let hidden = reopen()
                XCTAssertTrue(hidden.contains(stream(d), account: account), d + starts)
                XCTAssertFalse(hidden.contains(stream("other"), account: account), d + starts)
                XCTAssertFalse(hidden.contains(stream(d), account: otherAccount), d + starts)
                hidden.restore(stream(d), account: account)
                XCTAssertFalse(reopen().contains(stream(d), account: account), d + starts)
                XCTAssertEqual(defaults.stringArray(forKey: key), [], d + starts)
            }
        }
        defaults.set(["\(account):\(stream("a:b").id):not-a-start"], forKey: key)
        XCTAssertFalse(reopen().contains(stream("a:b"), account: account))
    }

    func testAccountsAreSeparate() {
        let hidden = reopen()
        hidden.hide(stream("one"), account: account)
        XCTAssertFalse(hidden.contains(stream("one"), account: otherAccount))
        XCTAssertFalse(hidden.contains(stream("two"), account: otherAccount))
        hidden.hide(stream("one"), account: otherAccount)
        hidden.restore(stream("two"), account: account)
        XCTAssertFalse(reopen().contains(stream("one"), account: account))
        XCTAssertTrue(reopen().contains(stream("one"), account: otherAccount))
    }

    func testOwnStreamsMatchByAddressOnly() {
        // Hosted through a service, then signed by the account itself with someone else as host.
        for (account, host) in [(host, host), (service, otherAccount)] {
            reopen().hide(stream("one", host: host), account: account)
            XCTAssertTrue(reopen().contains(stream("one", host: host), account: account))
            XCTAssertFalse(reopen().contains(stream("two", host: host), account: account))
        }
    }

    func testKeepsNewest500Entries() {
        defaults.set((0..<500).map { "\(account):\(stream("old-\($0)").id)" }, forKey: key)
        reopen().hide(stream("new"), account: account)
        XCTAssertEqual(defaults.stringArray(forKey: key)?.count, 500)
        XCTAssertFalse(reopen().contains(stream("old-0", title: nil), account: account))
        XCTAssertTrue(reopen().contains(stream("old-1", title: nil), account: account))
        XCTAssertTrue(reopen().contains(stream("new"), account: account))
    }
}
