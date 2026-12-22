import CoreData
import XCTest
import UIKit
@testable import Nostur

final class BackgroundPreparationTests: XCTestCase {
    private func key(_ n: Int) -> String { String(format: "%064x", n) }

    @MainActor private func store() throws -> NSManagedObjectContext {
        let coordinator = NSPersistentStoreCoordinator(managedObjectModel: DataProvider.shared().container.managedObjectModel)
        try coordinator.addPersistentStore(ofType: NSInMemoryStoreType, configurationName: nil, at: nil)
        let context = NSManagedObjectContext(concurrencyType: .mainQueueConcurrencyType)
        context.persistentStoreCoordinator = coordinator
        return context
    }

    @MainActor func testReferencesAndProfilesAreDeduplicatedAndScoped() async throws {
        let context = try store()
        let post = Event(context: context)
        post.id = key(1)
        post.pubkey = key(2)
        post.replyToId = key(3)
        post.replyToRootId = key(4)
        post.firstQuoteId = key(5)
        post.tagsSerialized = String(data: try JSONSerialization.data(withJSONObject: [
            ["q", key(5)], ["p", key(6)], ["p", key(7)], ["p", "bad"]
        ]), encoding: .utf8)
        let parent = Event(context: context)
        parent.id = key(3)
        parent.pubkey = key(8)
        let contact = Contact(context: context)
        contact.pubkey = key(8)
        contact.metadata_created_at = 1
        let stub = Contact(context: context)
        stub.pubkey = post.pubkey
        stub.metadata_created_at = 0
        let missing = BackgroundPostContext.inspect([post], blocked: [key(6)], context: context)
        XCTAssertEqual(missing.events, [key(4),key(5)])
        XCTAssertEqual(missing.profiles, [key(2),key(7)])
        XCTAssertEqual(missing.filters.count, 2)
        XCTAssertEqual(missing.ready, 0)
        XCTAssertTrue(BackgroundPostContext.inspect([post], blocked: [post.pubkey], context: context).filters.isEmpty)
        for id in missing.events {
            let item = Event(context: context)
            item.id = id
            item.pubkey = parent.pubkey
        }
        stub.metadata_created_at = 2
        let ready = BackgroundPostContext.inspect([post], blocked: [key(6),key(7)], context: context)
        XCTAssertTrue(ready.filters.isEmpty)
        XCTAssertEqual(ready.ready, 1)
    }

    @MainActor func testCapsAndPrioritizesFirstRows() async throws {
        let context = try store()
        let posts = (1...35).map { index -> Event in
            let post = Event(context: context)
            post.id = key(index)
            post.pubkey = key(index + 100)
            post.firstQuoteId = key(index + 200)
            post.replyToId = key(index + 300)
            post.tagsSerialized = "[[\"p\",\"\(key(index + 400))\"]]"
            return post
        }
        let missing = BackgroundPostContext.inspect(posts, blocked: [], context: context)
        XCTAssertEqual(missing.total, 20)
        XCTAssertEqual(missing.events.count, 30)
        XCTAssertEqual(missing.profiles.count, 24)
        XCTAssertTrue(missing.events.contains(key(201)))
        XCTAssertFalse(missing.events.contains(key(235)))
        XCTAssertTrue(missing.profiles.contains(key(120)))
    }

    @MainActor func testBackgroundRankingRequiresEnabledFeedAndRecentAccountVisit() async throws {
        let name = UUID().uuidString
        let db = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { db.removePersistentDomain(forName: name) }
        XCTAssertFalse(BackgroundPreparation.forYouEnabled(account: "me", defaults: db))
        ForYouUsage.record(account: "me", defaults: db)
        XCTAssertEqual(BackgroundPreparation.forYouEnabled(account: "me", defaults: db), UIDevice.current.userInterfaceIdiom == .phone)
        XCTAssertFalse(BackgroundPreparation.forYouEnabled(account: "other", defaults: db))
        db.set(false, forKey: "enable_hot_feed")
        XCTAssertFalse(BackgroundPreparation.forYouEnabled(account: "me", defaults: db))
    }

    func testOnlyExplicitStaticSameHostPreviewsAreUsed() {
        let original = "https://images.example/post.jpg"
        let thumb = "https://images.example/small.jpg"
        func tag(_ value: String, _ extra: String? = nil) -> FastTag {
            ("imeta", "url " + original, "thumb " + value, extra, nil, nil, nil, nil, nil, nil)
        }
        XCTAssertEqual(feedThumbnail(tag(thumb))?.absoluteString, thumb)
        XCTAssertEqual(galleryItemFromIMetaFastTag(tag(thumb))?.thumbnail?.absoluteString, thumb)
        for url in [original, original + "#preview", "https://other.example/x.jpg", "http://images.example/t.jpg",
                    "https://images.example/t.gif", "https://images.example/t.mp4"] {
            XCTAssertNil(feedThumbnail(tag(url)))
        }
        XCTAssertNil(feedThumbnail(tag(thumb, "m video/mp4")))
        XCTAssertNil(feedThumbnail(tag(thumb, "decryption-key private")))
    }
}
