import CoreData
import SwiftUI
import XCTest
@testable import Nostur

@MainActor
final class ListMembershipRowTests: XCTestCase {
    func testCheckmarkTracksRepeatedMembershipChanges() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let context = NSManagedObjectContext(concurrencyType: .mainQueueConcurrencyType)
        context.parent = DataProvider.shared().viewContext
        let list = CloudFeed(context: context)
        list.name = "Test list"
        let pubkey = String(repeating: "a", count: 64)
        let host = UIHostingController(rootView: ListMembershipRow(list: list, pubkey: pubkey, onChange: {})
            .frame(width: 300, height: 50)
            .environment(\.theme, Theme(accent: .red)))
        let window = UIWindow(windowScene: scene)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }

        // Keep the same hosted row alive so rebuilding its parent cannot hide stale state.
        func checkmark() async throws -> Data {
            context.processPendingChanges()
            try await Task.sleep(nanoseconds: 200_000_000)
            window.layoutIfNeeded()
            let bounds = CGRect(x: host.view.bounds.midX - 150, y: host.view.bounds.midY - 25, width: 30, height: 50)
            let image = UIGraphicsImageRenderer(bounds: bounds).image { _ in
                host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
            }
            return try XCTUnwrap(image.pngData())
        }

        let empty = try await checkmark()
        list.contactPubkeys.insert(pubkey)
        let checked = try await checkmark()
        XCTAssertNotEqual(empty, checked)
        list.contactPubkeys.remove(pubkey)
        let unchecked = try await checkmark()
        XCTAssertEqual(empty, unchecked)
        list.contactPubkeys.insert(pubkey)
        let rechecked = try await checkmark()
        XCTAssertEqual(checked, rechecked)
    }
}
