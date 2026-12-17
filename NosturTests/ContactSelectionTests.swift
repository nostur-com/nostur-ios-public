import NavigationBackport
import SwiftUI
import XCTest
@testable import Nostur

@MainActor
final class ContactSelectionTests: XCTestCase {
    func testHitAcrossContactRow() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let contact = NRContact.instance(of: String(repeating: "a", count: 64))
        let required = NRContact.instance(of: String(repeating: "b", count: 64))
        var selected: Set<NRContact> = [required]
        var excluded: Set<NRContact> = [contact]
        let host = UIHostingController(rootView: NBNavigationStack {
            ContactsToggleSheet(requiredP: required.pubkey, available: [required, contact],
                                selected: Binding(get: { selected }, set: { selected = $0 }),
                                unselected: Binding(get: { excluded }, set: { excluded = $0 }))
        }.nbUseNavigationStack(.never).frame(width: 600, height: 500))
        let window = UIWindow(windowScene: scene)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        window.layoutIfNeeded()
        try await Task.sleep(nanoseconds: 300_000_000)

        func findButton(in view: UIView, named name: String) -> UIButton? {
            if let button = view as? UIButton, button.accessibilityLabel == name { return button }
            for child in view.subviews {
                if let button = findButton(in: child, named: name) { return button }
            }
            return nil
        }

        let locked = try XCTUnwrap(findButton(in: window, named: required.anyName))
        XCTAssertFalse(locked.isEnabled)
        let button = try XCTUnwrap(findButton(in: window, named: contact.anyName))
        let rect = button.convert(button.bounds, to: window)
        XCTAssertGreaterThanOrEqual(rect.width, 575)
        XCTAssertGreaterThanOrEqual(rect.height, 68)
        for point in [
            CGPoint(x: rect.maxX - 3, y: rect.minY + 3),
            CGPoint(x: rect.maxX - 3, y: rect.midY),
            CGPoint(x: rect.midX, y: rect.maxY - 3),
            CGPoint(x: rect.minX + 100, y: rect.midY),
            CGPoint(x: rect.minX + 50, y: rect.midY),
            CGPoint(x: rect.minX + 12, y: rect.midY)
        ] {
            let hit = try XCTUnwrap(window.hitTest(point, with: nil) as? UIButton, "Missed at \(point), row \(rect)")
            XCTAssertTrue(hit === button)
            let wasSelected = selected.contains(contact)
            hit.sendActions(for: .touchUpInside)
            XCTAssertEqual(selected.contains(contact), !wasSelected)
            XCTAssertEqual(excluded.contains(contact), wasSelected)
            XCTAssertTrue(selected.contains(required))
        }
    }
}
