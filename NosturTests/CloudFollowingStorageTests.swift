import CoreData
import XCTest
@testable import Nostur

final class CloudFollowingStorageTests: XCTestCase {
    // A real SQLite migration, isolated from the app stores and from iCloud.
    private func open(_ version: Int, at url: URL) throws -> NSPersistentContainer {
        let bundle = try XCTUnwrap(Bundle.main.url(forResource: "NosturCloud", withExtension: "momd"))
        let model = try XCTUnwrap(NSManagedObjectModel(contentsOf: bundle.appendingPathComponent("NosturCloud \(version).mom")))
        let container = NSPersistentContainer(name: "NosturCloud", managedObjectModel: model)
        _ = try container.persistentStoreCoordinator.addPersistentStore(
            ofType: NSSQLiteStoreType, configurationName: "Cloud", at: url,
            options: [NSMigratePersistentStoresAutomaticallyOption: true, NSInferMappingModelAutomaticallyOption: true])
        return container
    }

    private func close(_ container: NSPersistentContainer) throws {
        let coordinator = container.persistentStoreCoordinator
        for store in coordinator.persistentStores { try coordinator.remove(store) }
    }

    func testUpgradePreservesLegacyAndRetriesWithoutReplacingHistory() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("Cloud.sqlite")
        let owner = String(repeating: "a", count: 64)
        let silent = String(repeating: "b", count: 64)
        let raw = (0..<1000).map { String(format: "%064x", $0) }.joined(separator: " ")
        let old = try open(30, at: url)
        let seed = old.newBackgroundContext()
        try await seed.perform {
            let row = NSEntityDescription.insertNewObject(forEntityName: "CloudAccount", into: seed) as! CloudAccount
            row.publicKey = owner
            row.followingPubkeys_ = raw
            row.privateFollowingPubkeys_ = silent
            row.followingHashtags_ = "Nostur 日本語"
            try seed.save()
        }
        try close(old)

        let upgraded = try open(31, at: url)
        let read = upgraded.newBackgroundContext()
        let input = try await read.perform {
            let rows = try read.fetch(CloudAccount.fetchRequest())
            let row = try XCTUnwrap(rows.first)
            XCTAssertEqual(row.followingPubkeys_, raw)
            XCTAssertEqual(row.privateFollowingPubkeys_, silent)
            XCTAssertEqual(row.followingHashtags_, "Nostur 日本語")
            return FollowingMigration(owner: owner, rows: rows.map(LegacyFollowingRow.init))
        }
        let journal = FollowingRecoveryJournal(directory: root)
        let first = try await journal.capture(input)
        try await CloudFollowingStorage.copyInitial(first, journal: journal, in: upgraded)
        try close(upgraded)

        let reopened = try open(31, at: url)
        try await CloudFollowingStorage.copyInitial(first, journal: journal, in: reopened)
        let edit = reopened.newBackgroundContext()
        let changed = try await edit.perform {
            let row = try XCTUnwrap(edit.fetch(CloudAccount.fetchRequest()).first)
            XCTAssertEqual(row.followingPubkeys_, raw)
            XCTAssertEqual(row.privateFollowingPubkeys_, silent)
            XCTAssertEqual(row.followingHashtags_, "Nostur 日本語")
            row.followingPubkeys_ = ""
            try edit.save()
            return FollowingMigration(owner: owner, rows: [LegacyFollowingRow(row)])
        }
        let next = try await journal.capture(changed)
        do {
            try await CloudFollowingStorage.copyInitial(next, journal: journal, in: reopened)
            XCTFail("An unversioned change cannot overwrite the first revision")
        } catch FollowingMigration.Failure.conflictingRows {}
        let check = reopened.newBackgroundContext()
        try await check.perform {
            let lists = try check.fetch(NSFetchRequest<CloudFollowingList>(entityName: "CloudFollowingList"))
            let copies = try check.fetch(NSFetchRequest<CloudFollowingRevision>(entityName: "CloudFollowingRevision"))
            XCTAssertEqual(lists.map(\.revisionID), [first.id.uuidString])
            XCTAssertEqual(copies.map(\.revisionID), [first.id.uuidString])
            let payload = try XCTUnwrap(copies.first?.payload)
            XCTAssertNil(payload.range(of: Data(silent.utf8)))
            XCTAssertNil(payload.range(of: Data(repeating: 0xbb, count: 32)))
        }
        try close(reopened)
    }

    func testIndependentReaderWaitsForBothRecordsAndRejectsLegacyDrift() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let sender = try open(31, at: root.appendingPathComponent("sender.sqlite"))
        let receiver = try open(31, at: root.appendingPathComponent("receiver.sqlite"))
        defer { try? close(sender); try? close(receiver) }
        let owner = String(repeating: "a", count: 64)
        let raw = (0..<1000).map { String(format: "%064x", $0) }.joined(separator: " ")
        func seed(_ store: NSPersistentContainer) async throws -> FollowingMigration {
            let context = store.newBackgroundContext()
            return try await context.perform {
                let row = NSEntityDescription.insertNewObject(forEntityName: "CloudAccount", into: context) as! CloudAccount
                row.publicKey = owner
                row.followingPubkeys_ = raw
                row.followingHashtags_ = "Swift 日本語"
                try context.save()
                return FollowingMigration(owner: owner, rows: [LegacyFollowingRow(row)])
            }
        }
        let journal = FollowingRecoveryJournal(directory: root)
        let capture = try await journal.capture(seed(sender))
        try await CloudFollowingStorage.copyInitial(capture, journal: journal, in: sender)
        let source = sender.newBackgroundContext()
        let payload = try await source.perform {
            try XCTUnwrap(source.fetch(NSFetchRequest<CloudFollowingRevision>(entityName: "CloudFollowingRevision")).first?.payload)
        }
        _ = try await seed(receiver)
        // A second receiver sees the opposite delivery order.
        let headOnly = try open(31, at: root.appendingPathComponent("headOnly.sqlite"))
        defer { try? close(headOnly) }
        _ = try await seed(headOnly)
        let incomplete = headOnly.newBackgroundContext()
        try await incomplete.perform {
            let head = NSEntityDescription.insertNewObject(forEntityName: "CloudFollowingList", into: incomplete) as! CloudFollowingList
            head.ownerPubkey = owner
            head.revisionID = capture.id.uuidString
            try incomplete.save()
        }
        let missingPayload = try await CloudFollowingStorage.verifyInitialImport(owner: owner, in: headOnly)
        XCTAssertNil(missingPayload)
        let target = receiver.newBackgroundContext()
        try await target.perform {
            let row = NSEntityDescription.insertNewObject(forEntityName: "CloudFollowingRevision", into: target) as! CloudFollowingRevision
            row.ownerPubkey = owner
            row.revisionID = capture.id.uuidString
            row.payload = payload
            try target.save()
        }
        let partial = try await CloudFollowingStorage.verifyInitialImport(owner: owner, in: receiver)
        XCTAssertNil(partial)
        try await target.perform {
            XCTAssertEqual(try target.count(for: NSFetchRequest<CloudFollowingList>(entityName: "CloudFollowingList")), 0)
            let head = NSEntityDescription.insertNewObject(forEntityName: "CloudFollowingList", into: target) as! CloudFollowingList
            head.ownerPubkey = owner
            head.revisionID = capture.id.uuidString
            try target.save()
        }
        let received = try await CloudFollowingStorage.verifyInitialImport(owner: owner, in: receiver)
        XCTAssertEqual(received, capture.id)
        try await target.perform {
            let row = try XCTUnwrap(target.fetch(CloudAccount.fetchRequest()).first)
            row.followingPubkeys_ = String(raw.prefix(64))
            try target.save()
        }
        do {
            _ = try await CloudFollowingStorage.verifyInitialImport(owner: owner, in: receiver)
            XCTFail("A one-key legacy replacement cannot verify the thousand-key revision")
        } catch FollowingMigration.Failure.invalidRevision {}
        let check = receiver.newBackgroundContext()
        try await check.perform {
            let copies = try check.fetch(NSFetchRequest<CloudFollowingRevision>(entityName: "CloudFollowingRevision"))
            XCTAssertEqual(copies.compactMap(\.payload), [payload])
            XCTAssertEqual(try check.fetch(CloudAccount.fetchRequest()).first?.followingPubkeys_, String(raw.prefix(64)))
        }
    }

    func testGroupedEditsSurviveRestartAndOnlyPruneConfirmedHistory() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let container = try open(31, at: root.appendingPathComponent("Cloud.sqlite"))
        defer { try? close(container) }
        let owner = String(repeating: "a", count: 64)
        let context = container.newBackgroundContext()
        func change(_ n: Int) async throws -> FollowingMigration {
            try await context.perform {
                let row = try context.fetch(CloudAccount.fetchRequest()).first
                    ?? (NSEntityDescription.insertNewObject(forEntityName: "CloudAccount", into: context) as! CloudAccount)
                row.publicKey = owner
                row.followingPubkeys_ = String(format: "%064x", n)
                try context.save()
                return FollowingMigration(owner: owner, rows: [LegacyFollowingRow(row)])
            }
        }
        let journal = FollowingRecoveryJournal(directory: root)
        let source = try await change(1)
        let capture = try await journal.capture(source)
        try await CloudFollowingStorage.copyInitial(capture, journal: journal, in: container)
        let initial = try await journal.verify(capture, in: container)
        let start = Date(timeIntervalSince1970: 86400)
        let tomorrow = start.addingTimeInterval(86400)
        var buffer = try await FollowingRecoveryBuffer.open(directory: root, verified: initial, now: start)
        try await buffer.recordAccepted(change(2), at: tomorrow)
        try await buffer.recordAccepted(change(3), at: tomorrow.addingTimeInterval(30))
        let review = UUID()
        try await buffer.protect(reviewID: review)
        let later = tomorrow.addingTimeInterval(100)
        buffer = try await FollowingRecoveryBuffer.open(directory: root, verified: initial, now: later)
        let held = await buffer.snapshot()
        XCTAssertEqual(held.review?.id, review)
        XCTAssertEqual(held.current.revision, initial)
        XCTAssertEqual(held.review?.protected.packedKeys, Data(repeating: 0, count: 31) + Data([3]))
        try await buffer.resolve(reviewID: review, at: later)
        for n in 4...6 {
            let time = tomorrow.addingTimeInterval(Double(n * 100))
            try await buffer.recordAccepted(change(n), at: time)
            try await buffer.background(at: time)
        }
        let state = await buffer.snapshot()
        XCTAssertEqual(state.current.stableID, initial.id)
        XCTAssertEqual(state.earlier.count, 4)
        try await CloudFollowingStorage.append(state, in: container)
        try await CloudFollowingStorage.append(state, in: container)
        let confirmed = Set(state.earlier.map { $0.revision.id }).union([state.current.revision.id])
        try await buffer.prune(confirmed: confirmed.subtracting([state.current.revision.id]), required: [], in: container)
        let before = await buffer.snapshot()
        XCTAssertEqual(before.earlier.count, 4)
        let branch = container.newBackgroundContext()
        let branchID = try await branch.perform {
            let competing = NSEntityDescription.insertNewObject(forEntityName: "CloudFollowingRevision", into: branch) as! CloudFollowingRevision
            competing.ownerPubkey = owner
            competing.revisionID = UUID().uuidString
            try branch.save()
            return competing.objectID
        }
        do {
            try await buffer.prune(confirmed: confirmed, required: [], in: container)
            XCTFail("Unknown branches must pause cleanup")
        } catch FollowingMigration.Failure.conflictingRows {}
        try await branch.perform {
            XCTAssertEqual(try branch.count(for: NSFetchRequest<CloudFollowingRevision>(entityName: "CloudFollowingRevision")), 6)
            branch.delete(try branch.existingObject(with: branchID))
            try branch.save()
        }
        try await buffer.prune(confirmed: confirmed, required: [], in: container)
        buffer = try await FollowingRecoveryBuffer.open(directory: root, verified: state.current.revision, now: later)
        let reopened = await buffer.snapshot()
        XCTAssertEqual(reopened.earlier.count, 2)
        try await CloudFollowingStorage.append(reopened, in: container)
        let reader = container.newBackgroundContext()
        try await reader.perform {
            let rows = try reader.fetch(NSFetchRequest<CloudFollowingRevision>(entityName: "CloudFollowingRevision"))
            XCTAssertEqual(Set(rows.compactMap { $0.revisionID.flatMap(UUID.init(uuidString:)) }), state.retainedIDs)
        }
    }
}

#if DEBUG
extension CloudFollowingStorageTests {
    func testSyncProbeIsScopedAndDoesNotTouchAccounts() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let container = try open(31, at: root.appendingPathComponent("probe.sqlite"))
        defer { try? close(container) }
        let run = UUID(), other = UUID()
        let context = container.newBackgroundContext()
        try await context.perform {
            let row = NSEntityDescription.insertNewObject(forEntityName: "CloudAccount", into: context) as! CloudAccount
            row.publicKey = String(repeating: "a", count: 64)
            row.followingPubkeys_ = String(repeating: "b", count: 64)
            try context.save()
        }
        let fixture = CloudFollowingStorage.fixture(run)
        XCTAssertEqual(try fixture.unpack().count, 1000)
        let empty = try await CloudFollowingStorage.probe(run, mode: .read, in: container)
        XCTAssertEqual(empty, .absent)
        for id in [run, run, other] {
            let result = try await CloudFollowingStorage.probe(id, mode: .write, in: container)
            XCTAssertEqual(result, .verified)
        }
        let deleted = try await CloudFollowingStorage.probe(run, mode: .cleanup, in: container)
        XCTAssertEqual(deleted, .removed)
        let removed = try await CloudFollowingStorage.probe(run, mode: .read, in: container)
        XCTAssertEqual(removed, .absent)
        let kept = try await CloudFollowingStorage.probe(other, mode: .read, in: container)
        XCTAssertEqual(kept, .verified)
        try await context.perform {
            context.reset()
            let accounts = try context.fetch(CloudAccount.fetchRequest())
            XCTAssertEqual(accounts.map(\.followingPubkeys_), [String(repeating: "b", count: 64)])
            let row = try XCTUnwrap(context.fetch(NSFetchRequest<CloudFollowingRevision>(entityName: "CloudFollowingRevision")).first)
            row.payload = Data([1, 2, 3])
            try context.save()
        }
        do {
            _ = try await CloudFollowingStorage.probe(other, mode: .cleanup, in: container)
            XCTFail("Cleanup cannot remove a mismatched copy")
        } catch is DecodingError {}
        try await context.perform {
            XCTAssertEqual(try context.count(for: NSFetchRequest<CloudFollowingRevision>(entityName: "CloudFollowingRevision")), 1)
        }
    }
}
#endif

#if DEBUG
extension CloudFollowingStorageTests {
    func testDisposableAccountMigrationWipeAndIndependentRecovery() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let writer = root.appendingPathComponent("writer")
        let reader = root.appendingPathComponent("reader")
        for folder in [writer, reader] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        defer { try? FileManager.default.removeItem(at: root) }
        let mirrored = try open(31, at: root.appendingPathComponent("mirror.sqlite"))
        defer { try? close(mirrored) }
        let run = UUID()
        let copy = try await FollowingRecoveryDrill.migrate(run, directory: writer)
        let receipt = CloudFollowingStorage.ProbeReceipt(owner: copy.owner, revisionID: copy.id)
        let uploaded = try await CloudFollowingStorage.probe(run, receipt: receipt, migrated: copy, mode: .write, in: mirrored)
        XCTAssertEqual(uploaded, .verified)
        try FileManager.default.removeItem(at: writer)
        try await FollowingRecoveryDrill.restoreOnReceiver(run, receipt: receipt, from: mirrored, directory: reader)
        let context = mirrored.newBackgroundContext()
        try await context.perform {
            XCTAssertEqual(try context.count(for: CloudAccount.fetchRequest()), 0)
            XCTAssertEqual(try context.count(for: NSFetchRequest<CloudFollowingRevision>(entityName: "CloudFollowingRevision")), 1)
        }
        let removed = try await CloudFollowingStorage.probe(run, receipt: receipt, mode: .cleanup, in: mirrored)
        XCTAssertEqual(removed, .removed)
    }
}
#endif
