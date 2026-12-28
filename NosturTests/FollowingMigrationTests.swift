import CloudKit
import CoreData
import XCTest
@testable import Nostur

@MainActor
final class FollowingMigrationTests: XCTestCase {
    private let owner = String(repeating: "a", count: 64)
    private let jim = String(repeating: "b", count: 64)
    private let silent = String(repeating: "c", count: 64)
    private var context: NSManagedObjectContext!

    override func setUp() async throws {
        let model = DataProvider.shared().container.managedObjectModel
        let coordinator = NSPersistentStoreCoordinator(managedObjectModel: model)
        try coordinator.addPersistentStore(ofType: NSInMemoryStoreType, configurationName: nil, at: nil)
        context = NSManagedObjectContext(concurrencyType: .mainQueueConcurrencyType)
        context.persistentStoreCoordinator = coordinator
    }

    private func account(_ keys: String?) -> CloudAccount {
        let row = NSEntityDescription.insertNewObject(forEntityName: "CloudAccount", into: context) as! CloudAccount
        row.publicKey = owner
        row.followingPubkeys_ = keys
        row.privateFollowingPubkeys_ = silent
        row.followingHashtags_ = "Swift 日本語"
        return row
    }

    private func capture(_ accounts: [CloudAccount]) -> FollowingMigration {
        FollowingMigration(owner: owner, rows: accounts.map(LegacyFollowingRow.init))
    }

    func testThousandKeysReopenOnFreshContextWithoutPublishing() async throws {
        let keys = (0..<1000).map { String(format: "%064x", $0) }
        let raw = keys.reversed().joined(separator: " ")
        let row = account(raw)
        try context.save()
        let queued = Unpublisher.shared.queue.map { $0.nEvent.id }
        let original = capture([row])
        let revision = try original.prepare()
        XCTAssertEqual(revision.packedKeys.count, 32000)
        XCTAssertEqual(try revision.unpack(), Set(keys))
        XCTAssertEqual(revision.hashtags, ["Swift", "日本語"])
        XCTAssertFalse(try revision.unpack().contains(silent))

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let sourceURL = directory.appendingPathComponent("source")
        let revisionURL = directory.appendingPathComponent(revision.id.uuidString)
        let encoder = PropertyListEncoder()
        try encoder.encode(original).write(to: sourceURL, options: .atomic)
        let restored = try PropertyListDecoder().decode(FollowingMigration.self, from: Data(contentsOf: sourceURL))
        XCTAssertEqual(try restored.prepare().packedKeys, revision.packedKeys)
        try encoder.encode(revision).write(to: revisionURL, options: .withoutOverwriting)
        let reopened = try PropertyListDecoder().decode(FollowingMigration.Revision.self, from: Data(contentsOf: revisionURL))
        let fresh = NSManagedObjectContext(concurrencyType: .mainQueueConcurrencyType)
        fresh.persistentStoreCoordinator = context.persistentStoreCoordinator
        let current = capture(try fresh.fetch(CloudAccount.fetchRequest()))
        try restored.verify(reopened, expectedID: revision.id, current: current)
        XCTAssertFalse(context.hasChanges)
        XCTAssertEqual(row.followingPubkeys_, raw)
        XCTAssertEqual(row.privateFollowingPubkeys_, silent)
        XCTAssertEqual(Unpublisher.shared.queue.map { $0.nEvent.id }, queued)

        // Local archive comparison only. No CloudKit container or network request.
        let record = CKRecord(recordType: "FollowingPrototype")
        record["owner"] = revision.owner
        record["revision"] = revision.id.uuidString
        record["hashtags"] = revision.hashtags
        record["people"] = raw
        let legacy = try NSKeyedArchiver.archivedData(withRootObject: record, requiringSecureCoding: true)
        record["people"] = revision.packedKeys
        let packed = try NSKeyedArchiver.archivedData(withRootObject: record, requiringSecureCoding: true)
        print("Following prototype archive bytes: legacy=\(legacy.count) packed=\(packed.count)")
        XCTAssertLessThan(packed.count, legacy.count)
    }

    func testConflictingRowsNeverUnionOrPromoteSilentKeys() async throws {
        let first = account(jim)
        let second = account("")
        XCTAssertThrowsError(try capture([first, second]).prepare())
        second.followingPubkeys_ = jim
        second.privateFollowingPubkeys_ = nil
        XCTAssertThrowsError(try capture([second, first]).prepare())
        second.privateFollowingPubkeys_ = silent
        second.followingHashtags_ = "日本語 Swift"
        XCTAssertEqual(try capture([second, first]).prepare().unpack(), [jim])
        first.privateFollowingPubkeys_ = jim
        XCTAssertThrowsError(try capture([first]).prepare())
        second.publicKey = silent
        XCTAssertThrowsError(try capture([second]).prepare())
    }

    func testMalformedRawDataSurvivesEvenWithWarmCache() async throws {
        let row = account(jim)
        XCTAssertEqual(row.followingPubkeys, [jim])
        let invalid = "  \(jim)  BAD  "
        row.followingPubkeys_ = invalid
        let candidate = capture([row])
        let data = try PropertyListEncoder().encode(candidate)
        let reopened = try PropertyListDecoder().decode(FollowingMigration.self, from: data)
        XCTAssertEqual(reopened.rows.first?.people, Data(invalid.utf8))
        XCTAssertThrowsError(try reopened.prepare())
        row.followingPubkeys_ = jim
        row.privateFollowingPubkeys_ = "bad"
        XCTAssertThrowsError(try capture([row]).prepare())
        row.privateFollowingPubkeys_ = silent
        row.followingHashtags_ = "foo\nbar"
        XCTAssertThrowsError(try capture([row]).prepare())
    }

    func testMissingInputIsDistinctFromAnExistingEmptyList() async throws {
        XCTAssertThrowsError(try capture([]).prepare())
        let row = account(nil)
        XCTAssertThrowsError(try capture([row]).prepare())
        row.followingPubkeys_ = "   "
        XCTAssertThrowsError(try capture([row]).prepare())
        row.followingPubkeys_ = ""
        let revision = try capture([row]).prepare()
        XCTAssertTrue(try revision.unpack().isEmpty)
        XCTAssertEqual(revision.hashtags, ["Swift", "日本語"])
    }

    func testConcurrentEditWrongOwnerOrDamagedRevisionCannotVerify() async throws {
        let row = account(jim)
        let source = capture([row])
        let revision = try source.prepare()
        let keys = revision.packedKeys
        for damaged in [Data(keys.dropLast()), keys + keys, Data(), Data(repeating: 0, count: 32)] {
            let copy = FollowingMigration.Revision(id: revision.id, owner: owner, packedKeys: damaged, hashtags: revision.hashtags)
            XCTAssertThrowsError(try source.verify(copy, expectedID: revision.id, current: source))
        }
        let wrong = FollowingMigration.Revision(id: revision.id, owner: silent, packedKeys: keys, hashtags: revision.hashtags)
        XCTAssertThrowsError(try source.verify(wrong, expectedID: revision.id, current: source))
        XCTAssertThrowsError(try source.verify(revision, expectedID: UUID(), current: source))
        row.privateFollowingPubkeys_ = nil
        XCTAssertThrowsError(try source.verify(revision, expectedID: revision.id, current: capture([row])))
        row.followingPubkeys_ = ""
        let refreshed = capture([row])
        XCTAssertTrue(try refreshed.prepare().unpack().isEmpty)
        XCTAssertEqual(try revision.unpack(), [jim])
    }
}
