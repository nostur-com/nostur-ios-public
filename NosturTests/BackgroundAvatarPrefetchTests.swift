import CoreData
import Nuke
import UIKit
import XCTest
@testable import Nostur

final class BackgroundAvatarPrefetchTests: XCTestCase {
    @MainActor
    func testThumbnailReopensOfflineUsingOnlyItsOwnURL() async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        let cache = try DataCache(path: path)
        let pipeline = ImagePipeline {
            $0.dataCache = cache
            $0.dataCachePolicy = .storeOriginalData
        }
        let url = try XCTUnwrap(URL(string: "https://example.org/thumb.png"))
        let thumb = ImageRequest(url: url)
        let original = ImageRequest(url: URL(string: "https://example.org/full.png")!)
        let data = UIGraphicsImageRenderer(size: CGSize(width: 60, height: 40)).pngData { _ in }
        XCTAssertFalse(BackgroundAvatarPrefetch.store(Data(count: 200_001), for: thumb, pipeline: pipeline, thumbnail: true))
        XCTAssertTrue(BackgroundAvatarPrefetch.store(data, for: thumb, pipeline: pipeline, thumbnail: true))
        XCTAssertFalse(pipeline.cache.containsData(for: original))
        XCTAssertNil(pipeline.cache.cachedImage(for: thumb, caches: .memory))
        await Task.detached { cache.flush() }.value
        let reopened = try DataCache(path: path)
        let offline = ImagePipeline {
            $0.dataCache = reopened
            $0.dataCachePolicy = .storeOriginalData
            $0.dataLoader = OfflineAvatarLoader()
        }
        let image = try await offline.image(for: ImageRequest(url: url, options: [.returnCacheDataDontLoad]))
        XCTAssertGreaterThan(image.size.width, 0)
    }

    func testSessionForbidsCellularAndMeteredFallback() {
        let config = BackgroundAvatarPrefetch.configuration()
        XCTAssertFalse(config.allowsCellularAccess)
        XCTAssertFalse(config.allowsExpensiveNetworkAccess)
        XCTAssertFalse(config.allowsConstrainedNetworkAccess)
        XCTAssertFalse(config.waitsForConnectivity)
        XCTAssertNil(config.urlCache)
        XCTAssertNil(config.httpCookieStorage)
    }

    @MainActor
    func testDiskOnlyBytesServeFeedResizeAfterReopeningCache() async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: path) }
        let cache = try DataCache(path: path)
        let pipeline = ImagePipeline {
            $0.dataCache = cache
            $0.dataCachePolicy = .automatic
            $0.imageCache = ImageCache()
        }
        let url = try XCTUnwrap(URL(string: "https://example.org/avatar.png?v=3"))
        var feed = pfpImageRequestFor(url)
        feed.options.remove(.returnCacheDataDontLoad)
        let missing = BackgroundAvatarPrefetch.missingOriginals([feed, feed], pipeline: pipeline)
        XCTAssertEqual(missing.count, 1)
        let original = try XCTUnwrap(missing.first)
        let data = UIGraphicsImageRenderer(size: CGSize(width: 120, height: 80)).pngData { context in
            UIColor.blue.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 120, height: 80))
        }
        XCTAssertFalse(BackgroundAvatarPrefetch.store(data, for: feed, pipeline: pipeline))
        XCTAssertFalse(BackgroundAvatarPrefetch.store(Data("invalid".utf8), for: original, pipeline: pipeline))
        XCTAssertTrue(BackgroundAvatarPrefetch.store(data, for: original, pipeline: pipeline))
        XCTAssertNil(pipeline.cache.cachedImage(for: feed, caches: .memory))
        XCTAssertNil(pipeline.cache.cachedImage(for: original, caches: .memory))
        XCTAssertFalse(pipeline.cache.containsData(for: feed))
        XCTAssertTrue(BackgroundAvatarPrefetch.missingOriginals([feed], pipeline: pipeline).isEmpty)
        await Task.detached { cache.flush() }.value
        let reopened = try DataCache(path: path)
        let offline = ImagePipeline {
            $0.dataCache = reopened
            $0.dataCachePolicy = .automatic
            $0.imageCache = ImageCache()
            $0.dataLoader = OfflineAvatarLoader()
        }
        let image = try await offline.image(for: feed)
        XCTAssertEqual(image.size.width, image.size.height)
        XCTAssertEqual(image.size.width, 50, accuracy: 1)
    }

    @MainActor
    func testCandidatesRespectFeedOrderBlocksRepliesAndOverlap() async throws {
        let coordinator = NSPersistentStoreCoordinator(managedObjectModel: DataProvider.shared().container.managedObjectModel)
        try coordinator.addPersistentStore(ofType: NSInMemoryStoreType, configurationName: nil, at: nil)
        let context = NSManagedObjectContext(concurrencyType: .mainQueueConcurrencyType)
        context.persistentStoreCoordinator = coordinator
        for index in 0...6 {
            let post = Event(context: context)
            post.kind = 1
            post.flags = ""
            post.created_at = Int64(800 + index)
            post.pubkey = "author-\(index)"
            if index == 2 { post.replyToId = "parent" }
            let contact = Contact(context: context)
            contact.pubkey = post.pubkey
            contact.picture = "https://example.org/\(index).png"
        }
        let block = CloudBlocked(context: context)
        block.type_ = CloudBlocked.BlockType.contact.rawValue
        block.pubkey_ = "author-3"
        let authors = Set((0...5).map { "author-\($0)" })
        var plan = BackgroundFeedRefresh(account: "me", since: 500, kinds: [1], remember: true, includeReplies: false)
        let first = await BackgroundAvatarPrefetch.pictures(plan: plan, authors: authors, until: 804, context: context)
        XCTAssertEqual(first.map(\.0), ["author-1", "author-4"])
        plan.remember = false
        plan.includeReplies = true
        let latest = await BackgroundAvatarPrefetch.pictures(plan: plan, authors: authors, until: 900, context: context)
        XCTAssertEqual(latest.map(\.0), ["author-5", "author-4", "author-2", "author-1"])
    }
}

private final class OfflineAvatarLoader: DataLoading, Cancellable, @unchecked Sendable {
    func loadData(with request: URLRequest, didReceiveData: @escaping (Data, URLResponse) -> Void,
                  completion: @escaping (Error?) -> Void) -> any Cancellable {
        XCTFail("Feed requested a network download for a prefetched avatar")
        completion(URLError(.notConnectedToInternet))
        return self
    }
    func cancel() {}
}
