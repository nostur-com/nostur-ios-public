import CoreData
import XCTest
@testable import Nostur

final class BackgroundFeedRefreshTests: XCTestCase {
    private let account = String(repeating: "a", count: 64)
    private let author = String(repeating: "b", count: 64)
    private var plan: BackgroundFeedRefresh { .init(account: account, since: 500, kinds: [1, 6]) }

    func testSnapshotIsScopedToSelectedFeedAndAccount() throws {
        let suite = UUID().uuidString
        let db = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { db.removePersistentDomain(forName: suite) }
        BackgroundFeedRefresh.prepare(plan, defaults: db)
        XCTAssertEqual(BackgroundFeedRefresh.pending(account: account, defaults: db), plan)
        XCTAssertNil(BackgroundFeedRefresh.pending(account: author, defaults: db))
        db.set("List", forKey: "selected_subtab")
        XCTAssertNil(BackgroundFeedRefresh.pending(account: account, defaults: db))
        db.set("Following", forKey: "selected_subtab")
        BackgroundFeedRefresh.prepare(nil, defaults: db)
        XCTAssertNil(BackgroundFeedRefresh.pending(account: account, defaults: db))
    }

    func testPartialRefreshPreservesOriginalCatchUpAcrossRelaunch() throws {
        let suite = UUID().uuidString
        let db = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { db.removePersistentDomain(forName: suite) }
        plan.begin(defaults: db)
        BackgroundFeedRefresh(account: account, since: 900, kinds: [1]).begin(defaults: db)
        BackgroundFeedRefresh.completed(account, since: 900, now: 1000, defaults: db)
        let reopened = try XCTUnwrap(UserDefaults(suiteName: suite))
        XCTAssertEqual(BackgroundFeedRefresh.floor(account, defaults: reopened), 500)
        XCTAssertNil(BackgroundFeedRefresh.floor(author, defaults: reopened))
        BackgroundFeedRefresh.completed(account, since: 500, now: 1000, defaults: reopened)
        XCTAssertNil(BackgroundFeedRefresh.floor(account, defaults: reopened))
    }

    func testRequestBudgetTimeWindowAndAuthorScope() throws {
        for count in [1, 2] {
            let text = try XCTUnwrap(plan.request(authors: [author], relayCount: count, now: 100000, id: "BG-FOLLOW-test"))
            let array = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [Any])
            XCTAssertEqual(array.count, 3)
            let filter = try XCTUnwrap(array.last as? [String: Any])
            XCTAssertEqual(filter["since"] as? Int, 13600)
            XCTAssertEqual(filter["until"] as? Int, 100000)
            XCTAssertEqual(filter["limit"] as? Int, 100 / count)
            XCTAssertEqual(Set(try XCTUnwrap(filter["authors"] as? [String])), [author, account])
            XCTAssertEqual(Set(try XCTUnwrap(filter["kinds"] as? [Int])), [1, 6])
        }
        XCTAssertNil(plan.request(authors: [], relayCount: 1, now: 1000, id: "test"))
        XCTAssertNil(plan.request(authors: [author], relayCount: 0, now: 1000, id: "test"))
    }

    func testOnlyTwoAllowedReadRelays() {
        let relays = [RelayData.new(url: "wss://a.example", write: true),
                      .new(url: "wss://b.example", read: true, excludedPubkeys: [account]),
                      .new(url: "wss://c.example", read: true),
                      .new(url: "wss://d.example", read: true),
                      .new(url: "wss://e.example", read: true)]
        XCTAssertEqual(BackgroundFeedRefresh.targets(relays, account: account), [relays[2], relays[3]])
    }

    func testOnlySelectedListCanPrepareAndCatchUpIsIndependent() throws {
        let suite = UUID().uuidString
        let db = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { db.removePersistentDomain(forName: suite) }
        var first = plan
        first.list = .init(id: UUID(), subscriptionID: "List-first")
        var second = plan
        second.list = .init(id: UUID(), subscriptionID: "List-second")
        db.set("List", forKey: "selected_subtab")
        db.set("List-first", forKey: "selected_listId")
        for candidate in [first, second, plan] { BackgroundFeedRefresh.prepare(candidate, defaults: db) }
        XCTAssertEqual(BackgroundFeedRefresh.pending(account: account, defaults: db), first)
        XCTAssertNil(BackgroundFeedRefresh.pending(account: author, defaults: db))
        db.set("List-second", forKey: "selected_listId")
        XCTAssertNil(BackgroundFeedRefresh.pending(account: account, defaults: db))
        BackgroundFeedRefresh.prepare(second, defaults: db)
        XCTAssertEqual(BackgroundFeedRefresh.pending(account: account, defaults: db), second)
        db.set("Following", forKey: "selected_subtab")
        XCTAssertNil(BackgroundFeedRefresh.pending(account: account, defaults: db))
        for candidate in [first, second, plan] { candidate.begin(defaults: db) }
        BackgroundFeedRefresh.completed(first.scope, since: 500, now: 1000, defaults: db)
        XCTAssertNil(BackgroundFeedRefresh.floor(first.scope, defaults: db))
        XCTAssertEqual(BackgroundFeedRefresh.floor(second.scope, defaults: db), 500)
        XCTAssertEqual(BackgroundFeedRefresh.floor(plan.scope, defaults: db), 500)
    }

    @MainActor
    func testListUsesCurrentMembersWithoutAddingAccountOrFollowing() async throws {
        let coordinator = NSPersistentStoreCoordinator(managedObjectModel: DataProvider.shared().container.managedObjectModel)
        try coordinator.addPersistentStore(ofType: NSInMemoryStoreType, configurationName: nil, at: nil)
        let context = NSManagedObjectContext(concurrencyType: .mainQueueConcurrencyType)
        context.persistentStoreCoordinator = coordinator
        let feed = CloudFeed(context: context)
        let id = UUID()
        feed.id = id
        feed.type = "pubkeys"
        feed.showAsTab = true
        feed.kinds = [1, 6, 1111, 1244]
        feed.repliesEnabled = false
        feed.contactPubkeys = [author]
        var list = plan
        list.list = .init(id: id, subscriptionID: feed.subscriptionId)
        let members = await list.listAuthors(in: context)
        XCTAssertEqual(members, [author])
        let text = try XCTUnwrap(list.request(authors: try XCTUnwrap(members), relayCount: 2, now: 1000, id: "test"))
        let array = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [Any])
        let filter = try XCTUnwrap(array.last as? [String: Any])
        XCTAssertEqual(filter["authors"] as? [String], [author])
        XCTAssertEqual(filter["limit"] as? Int, 50)
        let replacement = String(repeating: "c", count: 64)
        feed.contactPubkeys = [replacement]
        let updated = await list.listAuthors(in: context)
        XCTAssertEqual(updated, [replacement])
        feed.contactPubkeys = []
        let empty = await list.listAuthors(in: context)
        XCTAssertNil(empty)
        feed.contactPubkeys = [author]
        feed.type = "relays"
        let unsupported = await list.listAuthors(in: context)
        XCTAssertNil(unsupported)
        feed.type = "pubkeys"
        feed.accountPubkey = author
        let reserved = CloudFeed.silentFollowsID(owner: author)
        feed.id = reserved
        list.list = .init(id: reserved, subscriptionID: feed.subscriptionId)
        let foreign = await list.listAuthors(in: context)
        XCTAssertNil(foreign)
        var owned = BackgroundFeedRefresh(account: author, since: 500, kinds: list.kinds)
        owned.list = list.list
        let ownMembers = await owned.listAuthors(in: context)
        XCTAssertEqual(ownMembers, [author])
        context.delete(feed)
        let deleted = await owned.listAuthors(in: context)
        XCTAssertNil(deleted)
    }
}
