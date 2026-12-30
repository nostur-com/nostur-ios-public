import CloudKit
import CoreData
import XCTest
@testable import Nostur

@MainActor
final class FollowingMigrationTests: XCTestCase {
    private let owner = String(repeating: "a", count: 64)
    private let jim = String(repeating: "b", count: 64)
    private let silent = String(repeating: "c", count: 64)
    private var container: NSPersistentContainer!
    private var context: NSManagedObjectContext!

    override func setUp() async throws {
        let model = DataProvider.shared().container.managedObjectModel
        container = NSPersistentContainer(name: "FollowingRecoveryTests", managedObjectModel: model)
        let coordinator = container.persistentStoreCoordinator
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

    func testJournalRestartsAtEveryBoundaryAndRechecksSource() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let row = account(jim)
        let unrelated = account("")
        unrelated.publicKey = silent
        try context.save()
        let input = capture([row])
        let first = try await FollowingRecoveryJournal(directory: root).capture(input)
        let retry = FollowingRecoveryJournal(directory: root)
        let resumed = try await retry.capture(input)
        XCTAssertEqual(resumed.id, first.id)
        let staged = try await retry.stage(resumed)
        let restarted = FollowingRecoveryJournal(directory: root)
        let pending = try await restarted.verifiedCopies(for: owner)
        XCTAssertTrue(pending.isEmpty)
        let verified = try await restarted.verify(first, in: container)
        XCTAssertEqual(staged, verified)
        XCTAssertEqual(try verified.unpack(), [jim])
        let again = try await FollowingRecoveryJournal(directory: root).verify(first, in: container)
        XCTAssertEqual(again, verified)

        row.followingPubkeys_ = ""
        try context.save()
        do {
            _ = try await restarted.verify(first, in: container)
            XCTFail("An old receipt must not authorize a changed list")
        } catch FollowingMigration.Failure.sourceChanged {}
        let updated = try await restarted.capture(capture([row]))
        XCTAssertNotEqual(updated.id, first.id)
        _ = try await restarted.stage(updated)
        let next = try await restarted.verify(updated, in: container)
        XCTAssertTrue(try next.unpack().isEmpty)
        let original = try await restarted.stage(first)
        XCTAssertEqual(original, verified)
        let offline = try await FollowingRecoveryJournal(directory: root).verifiedCopies(for: owner)
        XCTAssertEqual(Set(offline.map(\.id)), [verified.id, next.id])
        XCTAssertEqual(try offline.first(where: { $0.id == verified.id })?.unpack(), [jim])
    }

    func testJournalRetainsConflictsAndRejectsLateDuplicate() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = account(jim)
        try context.save()
        let journal = FollowingRecoveryJournal(directory: root)
        let initial = try await journal.capture(capture([first]))
        _ = try await journal.stage(initial)
        let duplicate = account("")
        try context.save()
        do {
            _ = try await journal.verify(initial, in: container)
            XCTFail("A duplicate arrived after staging")
        } catch FollowingMigration.Failure.sourceChanged {}
        let both = try await journal.capture(capture([first, duplicate]))
        do {
            _ = try await journal.stage(both)
            XCTFail("Conflicting rows must not create a public revision")
        } catch FollowingMigration.Failure.conflictingRows {}
        let reopened = try await FollowingRecoveryJournal(directory: root).capture(capture([duplicate, first]))
        XCTAssertEqual(reopened.id, both.id)
        XCTAssertEqual(reopened.source.rows.count, 2)
        duplicate.followingPubkeys_ = "broken"
        try context.save()
        let damaged = try await journal.capture(capture([duplicate, first]))
        XCTAssertTrue(damaged.source.rows.contains { $0.people == Data("broken".utf8) })
        do {
            _ = try await journal.stage(damaged)
            XCTFail("Invalid input must stay local")
        } catch FollowingMigration.Failure.invalidKey {}
    }

    func testJournalNeverReplacesDamagedEvidence() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let row = account(jim)
        try context.save()
        let journal = FollowingRecoveryJournal(directory: root)
        let saved = try await journal.capture(capture([row]))
        _ = try await journal.stage(saved)
        _ = try await journal.verify(saved, in: container)
        let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)
        let file = try XCTUnwrap((files?.allObjects as? [URL])?.first { $0.lastPathComponent == "public" })
        let damaged = Data([0, 1, 2])
        try damaged.write(to: file)
        do {
            _ = try await journal.verifiedCopies(for: owner)
            XCTFail("A damaged revision must not be trusted offline")
        } catch is DecodingError {}
        do {
            _ = try await journal.stage(saved)
            XCTFail("A retry must not overwrite damaged evidence")
        } catch is DecodingError {}
        XCTAssertEqual(try Data(contentsOf: file), damaged)
    }
}

extension FollowingMigrationTests {
    func testCleanupPersistsOriginalRowsBeforeRemovingMatchingDuplicate() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = account(jim)
        let second = account("  " + jim + "  ")
        first.lastSeenPostCreatedAt = 500
        second.lastSeenZapCreatedAt = 100
        second.followingHashtags_ = "日本語 Swift"
        try context.save()
        let source = capture([first, second])
        let journal = FollowingRecoveryJournal(directory: directory)
        try await DuplicateAccountCleanup.run(source, journal: journal, in: container, observing: context)
        context.reset()
        let rows = try DuplicateAccountCleanup.fetch(owner, context: context)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.followingPubkeys_, jim)
        XCTAssertEqual(rows.first?.privateFollowingPubkeys_, silent)
        XCTAssertEqual(rows.first?.followingHashtags_, "Swift 日本語")
        XCTAssertEqual(rows.first?.lastSeenZapCreatedAt, 100)
        let files = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil)
        let url = try XCTUnwrap((files?.allObjects as? [URL])?.first { $0.lastPathComponent == "source" })
        let saved = try PropertyListDecoder().decode(FollowingRecoveryJournal.Capture.self, from: Data(contentsOf: url))
        XCTAssertEqual(saved.source.rows, source.rows)
        XCTAssertEqual(saved.source.rows.count, 2)
    }

    func testCleanupKeepsConflictingPrivacyAndMalformedInput() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let journal = FollowingRecoveryJournal(directory: directory)
        let first = account(jim)
        let second = account(silent)
        second.privateFollowingPubkeys_ = jim
        try context.save()
        let source = capture([first, second])
        do {
            try await DuplicateAccountCleanup.run(source, journal: journal, in: container, observing: context)
            XCTFail("Silent keys cannot be promoted by a duplicate")
        } catch FollowingMigration.Failure.conflictingRows {}
        let files = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil)
        let url = try XCTUnwrap((files?.allObjects as? [URL])?.first { $0.lastPathComponent == "source" })
        let saved = try PropertyListDecoder().decode(FollowingRecoveryJournal.Capture.self, from: Data(contentsOf: url))
        XCTAssertEqual(saved.source.rows, source.rows)
        second.followingPubkeys_ = "broken"
        try context.save()
        do {
            try await DuplicateAccountCleanup.run(capture([first, second]), journal: journal, in: container, observing: context)
            XCTFail("Malformed rows cannot be deleted")
        } catch FollowingMigration.Failure.invalidKey {}
        context.reset()
        let rows = try DuplicateAccountCleanup.fetch(owner, context: context)
        XCTAssertEqual(Set(rows.compactMap(\.followingPubkeys_)), [jim, "broken"])
    }

    func testCleanupDefersWhenCaptureFailsOrSourceChanges() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = account(jim)
        let second = account(jim)
        try context.save()
        let source = capture([first, second])
        let journal = FollowingRecoveryJournal(directory: directory)
        try Data().write(to: directory)
        do {
            try await DuplicateAccountCleanup.run(source, journal: journal, in: container, observing: context)
            XCTFail("Cleanup must fail closed when a file blocks the journal directory")
        } catch is CocoaError {}
        try FileManager.default.removeItem(at: directory)
        second.followingPubkeys_ = ""
        try context.save()
        do {
            try await DuplicateAccountCleanup.run(source, journal: journal, in: container, observing: context)
            XCTFail("A change arriving after capture invalidates cleanup")
        } catch FollowingMigration.Failure.sourceChanged {}
        context.reset()
        let rows = try DuplicateAccountCleanup.fetch(owner, context: context)
        XCTAssertEqual(Set(rows.compactMap(\.followingPubkeys_)), [jim, ""])
    }

    func testCleanupDoesNotDeleteAnAccountWithUnsavedViewEdits() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let first = account(jim)
        let second = account(jim)
        try context.save()
        let edited = try XCTUnwrap(try container.viewContext.existingObject(with: second.objectID) as? CloudAccount)
        edited.followingPubkeys_ = ""
        do {
            try await DuplicateAccountCleanup.run(capture([first, second]),
                journal: FollowingRecoveryJournal(directory: directory), in: container, observing: context)
            XCTFail("Uncommitted membership must survive duplicate cleanup")
        } catch FollowingMigration.Failure.sourceChanged {}
        XCTAssertTrue(edited.hasChanges)
        XCTAssertEqual(edited.followingPubkeys_, "")
        XCTAssertEqual(try DuplicateAccountCleanup.fetch(owner, context: context).count, 2)
    }
}

extension FollowingMigrationTests {
    func testSilentCopyPreservesRawAccountAndListEditsAcrossRetries() async throws {
        let row = account(jim)
        let keys = Set((1...1000).map { String(format: "%064x", $0) })
        row.privateFollowingPubkeys_ = keys.sorted().joined(separator: " ")
        let namesake = CloudFeed(context: context)
        namesake.id = UUID()
        namesake.name = "Private Follows"
        namesake.accountPubkey = owner
        namesake.sharedList = true
        namesake.contactPubkeys = [jim]
        try context.save()
        let original = LegacyFollowingRow(row)
        let queued = Unpublisher.shared.queue.map { $0.nEvent.id }
        let id = CloudFeed.silentFollowsID(owner: owner)
        let result = try await SilentFollowMigration.copy(owner: owner, in: container)
        XCTAssertEqual(result, .verified(id, count: keys.count))
        let feeds = try context.fetch(CloudFeed.fetchRequest())
        XCTAssertEqual(feeds.count, 2)
        let feed = try XCTUnwrap(feeds.first(where: { $0.id == id }))
        XCTAssertTrue(feed.isSilentFollowsList)
        XCTAssertEqual(feed.name, String(localized: "Private Follows"))
        XCTAssertEqual(CloudFeed.visibleFeeds(feeds, for: jim), [namesake])
        XCTAssertEqual(CloudFeed.visibleFeeds(feeds, for: owner).count, 2)
        XCTAssertEqual(feed.accountPubkey, owner)
        XCTAssertEqual(feed.type, "pubkeys")
        XCTAssertTrue(feed.showAsTab)
        XCTAssertFalse(feed.sharedList)
        XCTAssertNil(feed.listId)
        XCTAssertEqual(feed.contactPubkeys, keys)
        XCTAssertEqual(namesake.contactPubkeys, [jim])
        feed.name = "Mine"
        feed.showAsTab = false
        feed.contactPubkeys.remove(try XCTUnwrap(keys.first))
        try context.save()
        let retry = try await SilentFollowMigration.copy(owner: owner, in: container)
        XCTAssertEqual(retry, .previouslyCopied(id))
        context.refresh(feed, mergeChanges: false)
        XCTAssertEqual(feed.name, "Mine")
        XCTAssertFalse(feed.showAsTab)
        XCTAssertEqual(feed.contactPubkeys.count, 999)
        context.delete(feed)
        try context.save()
        let deleted = try await SilentFollowMigration.copy(owner: owner, in: container)
        XCTAssertEqual(deleted, .previouslyCopied(id))
        XCTAssertEqual(try context.count(for: CloudFeed.fetchRequest()), 1)
        XCTAssertEqual(try context.count(for: CloudTask.fetchRequest()), 1)
        context.refresh(row, mergeChanges: false)
        XCTAssertEqual(LegacyFollowingRow(row), original)
        XCTAssertEqual(Unpublisher.shared.queue.map { $0.nEvent.id }, queued)
    }

    func testPrivateListRequiresExactOwnerAndPreservesConflictingCopies() throws {
        let feed = CloudFeed(context: context)
        feed.id = CloudFeed.silentFollowsID(owner: owner)
        feed.type = "pubkeys"
        feed.contactPubkeys = [jim]
        XCTAssertTrue(feed.isSilentFollowsList)
        XCTAssertFalse(feed.isVisible(to: owner))
        feed.accountPubkey = jim
        XCTAssertFalse(feed.isVisible(to: jim))
        feed.accountPubkey = owner
        feed.name = "Renamed"
        XCTAssertTrue(feed.isVisible(to: owner))
        XCTAssertFalse(feed.isVisible(to: jim))
        feed.sharedList = true
        XCTAssertFalse(feed.isVisible(to: owner))
        feed.sharedList = false
        feed.listId = "public"
        XCTAssertFalse(feed.isVisible(to: owner))
        feed.listId = nil

        let other = CloudFeed(context: context)
        other.id = feed.id
        other.accountPubkey = owner
        other.type = "pubkeys"
        other.contactPubkeys = [silent]
        try context.save()
        XCTAssertFalse(CloudFeed.reconcileDuplicates(in: context))
        XCTAssertTrue(CloudFeed.visibleFeeds([feed, other], for: owner).isEmpty)
        XCTAssertFalse(other.isDeleted)
        XCTAssertFalse(feed.isDeleted)
        XCTAssertEqual(feed.contactPubkeys, [jim])
        XCTAssertEqual(other.contactPubkeys, [silent])
    }

    func testSilentCopySkipsEmptyAndRejectsSharedOrForeignDestinations() async throws {
        let row = account(jim)
        row.privateFollowingPubkeys_ = nil
        try context.save()
        let empty = try await SilentFollowMigration.copy(owner: owner, in: container)
        XCTAssertEqual(empty, .empty)
        XCTAssertEqual(try context.count(for: CloudFeed.fetchRequest()), 0)
        XCTAssertEqual(try context.count(for: CloudTask.fetchRequest()), 0)
        row.privateFollowingPubkeys_ = silent
        let reserved = CloudFeed(context: context)
        reserved.type = "pubkeys"
        reserved.id = CloudFeed.silentFollowsID(owner: owner)
        reserved.contactPubkeys = [silent]
        for (key, shared) in [(owner, true), (jim, false)] {
            reserved.accountPubkey = key
            reserved.sharedList = shared
            try context.save()
            do {
                _ = try await SilentFollowMigration.copy(owner: owner, in: container)
                XCTFail("An unsafe destination must not be used")
            } catch FollowingMigration.Failure.privacyConflict {}
        }
        XCTAssertEqual(try context.count(for: CloudTask.fetchRequest()), 0)
        XCTAssertNotEqual(CloudFeed.silentFollowsID(owner: owner), CloudFeed.silentFollowsID(owner: jim))
    }
}

extension FollowingMigrationTests {
    func testLateSilentAdditionDoesNotReplayRemovedPeopleOrOverwriteEdits() async throws {
        let row = account(jim)
        try context.save()
        _ = try await SilentFollowMigration.copy(owner: owner, in: container)
        let feed = try XCTUnwrap(context.fetch(CloudFeed.fetchRequest()).first)
        let manual = String(repeating: "d", count: 64)
        let late = String(repeating: "e", count: 64)
        feed.contactPubkeys = [manual]
        feed.name = "My reading"
        feed.showAsTab = false
        row.privateFollowingPubkeys_ = silent + " " + late
        try context.save()
        let original = LegacyFollowingRow(row)
        let queued = Unpublisher.shared.queue.map { $0.nEvent.id }
        let result = try await SilentFollowMigration.copy(owner: owner, in: container)
        let id = CloudFeed.silentFollowsID(owner: owner)
        XCTAssertEqual(result, .verified(id, count: 2))
        context.refresh(feed, mergeChanges: false)
        XCTAssertEqual(feed.contactPubkeys, [manual, late])
        XCTAssertEqual(feed.name, "My reading")
        XCTAssertFalse(feed.showAsTab)
        context.refresh(row, mergeChanges: false)
        XCTAssertEqual(LegacyFollowingRow(row), original)
        XCTAssertEqual(queued, Unpublisher.shared.queue.map { $0.nEvent.id })
        feed.contactPubkeys = [manual]
        try context.save()
        let retry = try await SilentFollowMigration.copy(owner: owner, in: container)
        XCTAssertEqual(retry, .previouslyCopied(id))
        context.refresh(feed, mergeChanges: false)
        XCTAssertEqual(feed.contactPubkeys, [manual])
        XCTAssertEqual(try context.count(for: CloudTask.fetchRequest()), 1)
    }

    func testConcurrentPrivateCopiesConvergeOnlyWhenEquivalent() async throws {
        _ = account(jim)
        try context.save()
        _ = try await SilentFollowMigration.copy(owner: owner, in: container)
        let feed = try XCTUnwrap(context.fetch(CloudFeed.fetchRequest()).first)
        let marker = try XCTUnwrap(context.fetch(CloudTask.fetchRequest()).first)
        let duplicate = CloudFeed(context: context)
        duplicate.id = feed.id
        duplicate.type = feed.type
        duplicate.accountPubkey = owner
        duplicate.name = feed.name
        duplicate.createdAt = try XCTUnwrap(feed.createdAt).addingTimeInterval(60)
        duplicate.showAsTab = feed.showAsTab
        duplicate.continue = feed.continue
        duplicate.wotEnabled = feed.wotEnabled
        duplicate.contactPubkeys = [jim]
        duplicate.lastRead = ["read-on-phone"]
        let other = CloudTask(context: context)
        other.type = .silentFollowsCopied
        other.accountPubkey_ = owner
        other.value = marker.value
        other.createdAt = marker.createdAt.addingTimeInterval(60)
        try context.save()
        do {
            _ = try await SilentFollowMigration.copy(owner: owner, in: container)
            XCTFail("Divergent edits must be preserved")
        } catch FollowingMigration.Failure.conflictingRows {}
        XCTAssertEqual(try context.count(for: CloudFeed.fetchRequest()), 2)
        XCTAssertEqual(try context.count(for: CloudTask.fetchRequest()), 2)
        duplicate.contactPubkeys = [silent]
        try context.save()
        _ = try await SilentFollowMigration.copy(owner: owner, in: container)
        let fresh = container.viewContext
        let feeds = try fresh.fetch(CloudFeed.fetchRequest())
        XCTAssertEqual(feeds.map(\.objectID), [feed.objectID])
        XCTAssertEqual(feeds.first?.lastRead, ["read-on-phone"])
        XCTAssertEqual(try fresh.fetch(CloudTask.fetchRequest()).map(\.objectID), [marker.objectID])
    }

    func testMissingPrivateListAndCorruptReceiptDeferLateAddition() async throws {
        let row = account(jim)
        try context.save()
        _ = try await SilentFollowMigration.copy(owner: owner, in: container)
        let feed = try XCTUnwrap(context.fetch(CloudFeed.fetchRequest()).first)
        let marker = try XCTUnwrap(context.fetch(CloudTask.fetchRequest()).first)
        let intact = marker.value
        marker.value = String(intact.dropLast(4))
        row.privateFollowingPubkeys_ = silent + " " + String(repeating: "d", count: 64)
        try context.save()
        do {
            _ = try await SilentFollowMigration.copy(owner: owner, in: container)
            XCTFail("Corrupt receipts must not replay old members")
        } catch FollowingMigration.Failure.invalidRevision {}
        context.refresh(feed, mergeChanges: false)
        XCTAssertEqual(feed.contactPubkeys, [silent])
        marker.value = intact
        context.delete(feed)
        try context.save()
        do {
            _ = try await SilentFollowMigration.copy(owner: owner, in: container)
            XCTFail("A missing list must not be recreated")
        } catch FollowingMigration.Failure.sourceChanged {}
        XCTAssertEqual(try context.count(for: CloudFeed.fetchRequest()), 0)
        context.refresh(marker, mergeChanges: false)
        XCTAssertEqual(marker.value, intact)
    }
}

extension FollowingMigrationTests {
    func testMigrationNoticeUsesVerifiedCountAndCurrentPrivateFeed() async throws {
        let notice = FollowingNoticeID.privateFollows(owner: owner)
        let request = CloudTask.fetchRequest()
        request.predicate = notice.migrationPredicate
        let row = account(jim)
        row.privateFollowingPubkeys_ = nil
        try context.save()
        _ = try await SilentFollowMigration.copy(owner: owner, in: container)
        XCTAssertNil(notice.unreadReceipt(try context.fetch(request)))

        row.privateFollowingPubkeys_ = silent + " " + String(repeating: "d", count: 64)
        try context.save()
        _ = try await SilentFollowMigration.copy(owner: owner, in: container)
        let tasks = try context.fetch(request)
        let value = try XCTUnwrap(notice.unreadReceipt(tasks))
        XCTAssertNil(FollowingNoticeID.privateFollows(owner: jim).unreadReceipt(tasks))
        let feed = try XCTUnwrap(context.fetch(CloudFeed.fetchRequest()).first)
        feed.name = "Renamed"
        feed.showAsTab = false
        feed.contactPubkeys = [silent]
        try context.save()
        let count = await SilentFollowMigration.copiedCount(value: value, owner: owner)
        XCTAssertEqual(count, 2)
        let copied = await SilentFollowMigration.wasCopied(silent, owner: owner, value: value)
        let unrelated = await SilentFollowMigration.wasCopied(jim, owner: owner, value: value)
        let otherOwner = await SilentFollowMigration.wasCopied(silent, owner: jim, value: value)
        XCTAssertTrue(copied)
        XCTAssertFalse(unrelated)
        XCTAssertFalse(otherOwner)
        let wrongOwner = await SilentFollowMigration.copiedCount(value: value, owner: jim)
        XCTAssertNil(wrongOwner)
        let damaged = await SilentFollowMigration.copiedCount(value: String(value.dropLast()), owner: owner)
        XCTAssertNil(damaged)
        XCTAssertEqual(PrivateFollowsLookup.resolve([feed], owner: owner)?.name, "Renamed")
        XCTAssertNil(PrivateFollowsLookup.resolve([feed], owner: jim))
        XCTAssertNil(PrivateFollowsLookup.resolve([feed, feed], owner: owner))
        feed.sharedList = true
        XCTAssertNil(PrivateFollowsLookup.resolve([feed], owner: owner))
        feed.sharedList = false
        context.delete(feed)
        XCTAssertNil(PrivateFollowsLookup.resolve([feed], owner: owner))
        try context.save()
        XCTAssertNil(PrivateFollowsLookup.resolve(try context.fetch(CloudFeed.fetchRequest()), owner: owner))
    }

    func testReadMigrationNoticeStaysReadAfterRestartDuplicatesAndLateAdditions() async throws {
        let row = account(jim)
        try context.save()
        _ = try await SilentFollowMigration.copy(owner: owner, in: container)
        let notice = FollowingNoticeID.privateFollows(owner: owner)
        let other = FollowingNoticeID.privateFollows(owner: jim)
        let request = CloudTask.fetchRequest()
        request.predicate = notice.migrationPredicate
        let original = try XCTUnwrap(context.fetch(request).first)
        try await other.markRead(in: container)
        let duplicate = CloudTask(context: context)
        duplicate.accountPubkey_ = owner
        duplicate.type = .silentFollowsCopied
        duplicate.value = original.value
        duplicate.createdAt = original.createdAt.addingTimeInterval(60)
        try context.save()
        XCTAssertEqual(notice.unreadReceipt(try context.fetch(request)), original.value)
        duplicate.value = "conflicting"
        XCTAssertNil(notice.unreadReceipt(try context.fetch(request)))
        duplicate.value = original.value
        try context.save()
        try await notice.markRead(in: container)
        try await notice.markRead(in: container)
        let tasks = try context.fetch(request)
        XCTAssertEqual(tasks.filter { $0.type == .followingNoticeRead }.count, 1)
        XCTAssertNil(notice.unreadReceipt(tasks))
        XCTAssertNil(notice.unreadReceipt(tasks.reversed()))
        row.privateFollowingPubkeys_ = silent + " " + String(repeating: "d", count: 64)
        try context.save()
        _ = try await SilentFollowMigration.copy(owner: owner, in: container)
        let reopened = try container.viewContext.fetch(request)
        XCTAssertEqual(reopened.count, 2)
        XCTAssertNil(FollowingNoticeID.privateFollows(owner: owner).unreadReceipt(reopened))
        XCTAssertEqual(try container.viewContext.count(for: CloudFeed.fetchRequest()), 1)
    }
}

extension FollowingMigrationTests {
    func testVerifiedActivationKeepsGuardianEvidenceAndUpdatesMountedMembership() async throws {
        let row = account(jim)
        let late = String(repeating: "d", count: 64)
        try context.save()
        let original = LegacyFollowingRow(row)
        let queued = Unpublisher.shared.queue.map { $0.nEvent.id }
        var mounted = NXFollowMembership(.init(row))
        XCTAssertEqual(mounted.authors, [owner, jim, silent])
        defer { PrivateFollowsState.shared.replace([], owner: owner) }
        _ = try await SilentFollowMigration.copy(owner: owner, in: container)
        let copied = try await SilentFollowMigration.verifiedMembers(owner: owner, in: container)
        XCTAssertEqual(copied, [silent])
        PrivateFollowsCoordinator.activate(copied, for: row, loggedIn: nil)
        XCTAssertTrue(mounted.update(.init(row), at: 100, hasRows: true))
        XCTAssertFalse(mounted.accepts(silent, createdAt: 101))
        XCTAssertEqual(mounted.authors, [owner, jim])
        XCTAssertEqual(row.toStruct().privateFollowingPubkeys, [])
        XCTAssertEqual(row.toStruct().followingPubkeys, [jim])
        XCTAssertEqual(FollowingStore.Snapshot(row).silent, [silent])
        XCTAssertEqual(LegacyFollowingRow(row), original)
        XCTAssertEqual(getFollowState(row, pubkey: silent), .unfollowed)
        XCTAssertEqual(PrivateFollowsState.shared.pending([silent], owner: jim), [silent])
        XCTAssertFalse(context.hasChanges)
        row.privateFollowingPubkeys = [silent, late]
        try context.save()
        XCTAssertEqual(row.pendingSilentFollows, [late])
        XCTAssertEqual(row.toStruct().privateFollowingPubkeys, [late])
        _ = try await SilentFollowMigration.copy(owner: owner, in: container)
        let both = try await SilentFollowMigration.verifiedMembers(owner: owner, in: container)
        PrivateFollowsCoordinator.activate(both, for: row, loggedIn: nil)
        XCTAssertTrue(row.pendingSilentFollows.isEmpty)
        XCTAssertEqual(row.privateFollowingPubkeys, [late, silent])
        XCTAssertEqual(Unpublisher.shared.queue.map { $0.nEvent.id }, queued)
    }

    func testOutOfOrderReceiptWaitsForListAndHonorsDeliberateEditsAndDeletion() async throws {
        let row = account(jim)
        try context.save()
        _ = try await SilentFollowMigration.copy(owner: owner, in: container)
        let feed = try XCTUnwrap(context.fetch(CloudFeed.fetchRequest()).first)
        feed.contactPubkeys = []
        try context.save()
        let partial = try await SilentFollowMigration.verifiedMembers(owner: owner, in: container)
        XCTAssertTrue(partial.isEmpty)
        feed.markUserEdited()
        try context.save()
        let edited = try await SilentFollowMigration.verifiedMembers(owner: owner, in: container)
        XCTAssertEqual(edited, [silent])
        context.delete(feed)
        try context.save()
        let missing = try await SilentFollowMigration.verifiedMembers(owner: owner, in: container)
        XCTAssertTrue(missing.isEmpty)
        let restored = CloudFeed(context: context)
        restored.id = CloudFeed.silentFollowsID(owner: owner)
        restored.accountPubkey = owner
        restored.type = "pubkeys"
        restored.contactPubkeys = [silent]
        try context.save()
        SilentFollowMigration.recordDeletion(of: restored, in: context)
        context.delete(restored)
        let late = String(repeating: "d", count: 64)
        row.privateFollowingPubkeys = [silent, late]
        try context.save()
        _ = try await SilentFollowMigration.copy(owner: owner, in: container)
        let deleted = try await SilentFollowMigration.verifiedMembers(owner: owner, in: container)
        XCTAssertEqual(deleted, [silent])
        XCTAssertEqual(try context.count(for: CloudFeed.fetchRequest()), 0)
        XCTAssertEqual(row.privateFollowingPubkeys, [silent, late])
    }
}

extension FollowingMigrationTests {
    func testAutomaticPreparationWaitsForActivationAndUnsavedEdits() async throws {
        let row = account(jim)
        try context.save()
        let current = try XCTUnwrap(try container.viewContext.existingObject(with: row.objectID) as? CloudAccount)
        let inactive = await PrivateFollowsCoordinator.prepare(owner: owner, active: false, in: container)
        XCTAssertEqual(inactive, [])
        XCTAssertEqual(try context.count(for: CloudFeed.fetchRequest()), 0)
        current.privateFollowingPubkeys = []
        let pending = await PrivateFollowsCoordinator.prepare(owner: owner, active: true, in: container)
        XCTAssertEqual(pending, [])
        XCTAssertEqual(try context.count(for: CloudFeed.fetchRequest()), 0)
        container.viewContext.rollback()
        let first = await PrivateFollowsCoordinator.prepare(owner: owner, active: true, in: container)
        XCTAssertEqual(first, [silent])
        let repeated = await PrivateFollowsCoordinator.prepare(owner: owner, active: true, in: container)
        let otherColumn = await PrivateFollowsCoordinator.prepare(owner: owner, active: false, in: container)
        XCTAssertEqual(repeated, first)
        XCTAssertEqual(otherColumn, first)
        XCTAssertEqual(try context.count(for: CloudFeed.fetchRequest()), 1)
        XCTAssertEqual(try context.count(for: CloudTask.fetchRequest()), 1)
        XCTAssertEqual(row.privateFollowingPubkeys, [silent])
        XCTAssertEqual(row.followingPubkeys, [jim])
    }
}
