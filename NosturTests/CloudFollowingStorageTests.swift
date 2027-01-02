import CoreData
import CloudKit
import XCTest
import NostrEssentials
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

    @MainActor
    func testAutomaticMigrationResumesOnlyTheOriginalInterruptedCapture() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try open(31, at: root.appendingPathComponent("interrupted.sqlite"))
        defer { try? close(store) }
        let context = store.viewContext
        let account = NSEntityDescription.insertNewObject(forEntityName: "CloudAccount", into: context) as! CloudAccount
        let owner = String(repeating: "a", count: 64)
        account.publicKey = owner
        let raw = (1...1000).map { String(format: "%064x", $0) }.joined(separator: " ")
        account.followingPubkeys_ = raw
        try context.save()
        let journal = FollowingRecoveryJournal(directory: root)
        let capture = try await journal.capture(.init(owner: owner, rows: [LegacyFollowingRow(account)]))
        let writer = FollowingParallelCopy(directory: root, store: store)
        account.followingPubkeys_ = String(repeating: "b", count: 64)
        try context.save()
        let held = try await writer.refresh(eligible: [owner: LegacyFollowingRow(account)])
        XCTAssertEqual(held.deferred, 1)
        XCTAssertEqual(try context.count(for: NSFetchRequest<CloudFollowingList>(entityName: "CloudFollowingList")), 0)
        account.followingPubkeys_ = raw
        try context.save()
        let resumed = try await writer.refresh(eligible: [owner: LegacyFollowingRow(account)])
        XCTAssertEqual(resumed.matched, 1)
        let saved = try XCTUnwrap(FollowingRecoveryBuffer.savedHistory(owner: owner, directory: root))
        XCTAssertEqual(saved.current.revision.id, capture.id)
        XCTAssertEqual(try saved.current.revision.unpack().count, 1000)
    }

    @MainActor
    func testMigratedDeviceAcceptsVerifiedLegacyAdditionFromOtherDevice() async throws {
        try await checkSyncedAddition(published: false)
    }

    @MainActor
    func testMigratedDeviceAcceptsResignedListAfterPublishedAddition() async throws {
        try await checkSyncedAddition(published: true)
    }

    @MainActor
    func testSignedRemovalReachesDeviceStillShowingParentList() async throws {
        try await checkSignedRemovals(partial: false)
    }

    @MainActor
    func testSignedRemovalCompletesPartiallyReceivedGroup() async throws {
        try await checkSignedRemovals(partial: true)
    }

    @MainActor
    private func checkSignedRemovals(partial: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let second = root.appendingPathComponent("receiver")
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try open(31, at: root.appendingPathComponent("delayed.sqlite"))
        defer { try? close(store) }
        let keys = try Keys.newKeys()
        let owner = keys.publicKeyHex
        let people = Set((1...1000).map { String(format: "%064x", $0) })
        let context = store.viewContext
        let account = NSEntityDescription.insertNewObject(forEntityName: "CloudAccount", into: context) as! CloudAccount
        account.publicKey = owner
        account.followingPubkeys = people
        try context.save()
        let original = LegacyFollowingRow(account)
        let sender = FollowingParallelCopy(directory: root, store: store)
        let receiver = FollowingParallelCopy(directory: second, store: store)
        for writer in [sender, receiver] {
            let report = try await writer.refresh(eligible: [owner: original])
            XCTAssertEqual(report.matched, 1)
        }
        let first = try XCTUnwrap(FollowingRecoveryBuffer.savedHistory(owner: owner, directory: second))
        let removed = Set(people.sorted().prefix(3))
        let updated = people.subtracting(removed)
        if partial {
            let subset = Set(removed.sorted().prefix(2))
            account.followingPubkeys = people.subtracting(subset)
            let intermediate = LegacyFollowingRow(account)
            var previous = NEvent(content: "{}", kind: .contactList, tags: account.followingPubkeys.sorted().map { NostrTag(["p", $0]) })
            previous.createdAt = NTimestamp(timestamp: 1700000000)
            let local = try await FollowingRecoveryBuffer.open(directory: second, verified: first.current.revision)
            try await local.recordPublication(previous.sign(keys), edits: .init(removed: subset), source: .init(owner: owner, rows: [intermediate]))
            try await local.background()
        }
        account.followingPubkeys = updated
        try context.save()
        let row = LegacyFollowingRow(account)
        var change = NEvent(content: "{}", kind: .contactList, tags: updated.sorted().map { NostrTag(["p", $0]) })
        let event = try change.sign(keys)
        let buffer = try await FollowingRecoveryBuffer.open(directory: root, verified: first.current.revision)
        try await buffer.recordPublication(event, edits: .init(removed: removed), source: .init(owner: owner, rows: [row]))
        try await buffer.background()
        try await CloudFollowingStorage.append(buffer.snapshot(), in: store)
        if !partial {
            account.followingPubkeys = people
            try context.save()
        }
        let reader = FollowingParallelCopy(directory: second, store: store)
        let result = try await reader.resolveIncoming(event, row: LegacyFollowingRow(account), stillCurrent: { true })
        guard case .aligned(let id) = result else { return XCTFail("Expected signed descendant") }
        // The mirror writes a Set. Verify the actual persisted row, whose
        // serialized key order may differ from the sender's.
        context.refresh(account, mergeChanges: false)
        account.invalidateFollowingCaches()
        XCTAssertEqual(account.followingPubkeys, updated)
        try await reader.verify(id, owner: owner, row: LegacyFollowingRow(account))
        let final = try XCTUnwrap(FollowingRecoveryBuffer.savedHistory(owner: owner, directory: second))
        XCTAssertEqual(try final.current.revision.unpack(), updated)
        XCTAssertEqual(try final.earlier.last?.revision.unpack(), people)
    }

    @MainActor
    private func checkSyncedAddition(published: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let second = root.appendingPathComponent("receiver")
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try open(31, at: root.appendingPathComponent("delayed.sqlite"))
        defer { try? close(store) }
        let keys = try Keys.newKeys()
        let owner = keys.publicKeyHex
        let people = Set((1...1000).map { String(format: "%064x", $0) })
        let context = store.viewContext
        let account = NSEntityDescription.insertNewObject(forEntityName: "CloudAccount", into: context) as! CloudAccount
        account.publicKey = owner
        account.followingPubkeys = people
        try context.save()
        let original = LegacyFollowingRow(account)
        let sender = FollowingParallelCopy(directory: root, store: store)
        let receiver = FollowingParallelCopy(directory: second, store: store)
        for writer in [sender, receiver] {
            let report = try await writer.refresh(eligible: [owner: original])
            XCTAssertEqual(report.matched, 1)
        }
        let first = try XCTUnwrap(FollowingRecoveryBuffer.savedHistory(owner: owner, directory: second))
        let updated = people.union([String(format: "%064x", 1001)])
        account.followingPubkeys = updated
        try context.save()
        let row = LegacyFollowingRow(account)
        var change = NEvent(content: "{}", kind: .contactList, tags: updated.sorted().map { NostrTag(["p", $0]) })
        let event = try change.sign(keys)
        if published {
            change.content = ""
            let earlier = try change.sign(keys)
            XCTAssertNotEqual(earlier.id, event.id)
            let buffer = try await FollowingRecoveryBuffer.open(directory: root, verified: first.current.revision)
            try await buffer.recordPublication(earlier, edits: .init(added: updated.subtracting(people)),
                                               source: .init(owner: owner, rows: [row]))
            try await buffer.background()
            try await CloudFollowingStorage.append(buffer.snapshot(), in: store)
        } else {
            _ = try await sender.resolveIncoming(event, row: row, stillCurrent: { true })
            await sender.background()
        }
        let tip = try XCTUnwrap(FollowingRecoveryBuffer.savedHistory(owner: owner, directory: root)?.current)
        XCTAssertEqual(tip.publications != nil, published)
        XCTAssertEqual(tip.parentID, first.current.revision.id)
        var empty = NEvent(content: "{}", kind: .contactList, tags: [])
        let wipe = try empty.sign(keys)
        do {
            _ = try await receiver.resolveIncoming(wipe, row: row, stillCurrent: { true })
            XCTFail("A different signed list must stay held")
        } catch is FollowingMigration.Failure {}
        XCTAssertEqual(try FollowingRecoveryBuffer.savedHistory(owner: owner, directory: second)?.current.revision, first.current.revision)
        _ = try await receiver.resolveIncoming(event, row: row, stillCurrent: { true })
        try await receiver.verify(tip.revision.id, owner: owner, row: row)
        let reopened = FollowingParallelCopy(directory: second, store: store)
        let base = try await reopened.editBase(owner: owner, row: row)
        XCTAssertEqual(base, tip.revision.id)
    }

    @MainActor
    func testPreviouslyMigratedDeviceWaitsForReceiptThenAdoptsRemovalOnce() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let second = root.appendingPathComponent("receiver")
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try open(31, at: root.appendingPathComponent("delayed.sqlite"))
        defer { try? close(store) }
        let keys = try Keys.newKeys()
        let owner = keys.publicKeyHex
        let people = Set((1...1000).map { String(format: "%064x", $0) })
        let removed = Set(people.sorted().prefix(3))
        let left = people.subtracting(removed)
        let context = store.viewContext
        let account = NSEntityDescription.insertNewObject(forEntityName: "CloudAccount", into: context) as! CloudAccount
        account.publicKey = owner
        account.followingPubkeys = people
        try context.save()
        let original = LegacyFollowingRow(account)
        let sender = FollowingParallelCopy(directory: root, store: store)
        let receiver = FollowingParallelCopy(directory: second, store: store)
        for writer in [sender, receiver] {
            let report = try await writer.refresh(eligible: [owner: original])
            XCTAssertEqual(report.matched, 1)
        }
        let first = try XCTUnwrap(FollowingRecoveryBuffer.savedHistory(owner: owner, directory: second))
        var previous = NEvent(content: "{}", kind: .contactList, tags: people.sorted().map { NostrTag(["p", $0]) })
        previous.createdAt = NTimestamp(timestamp: 1700000000)
        let signed = try previous.sign(keys)
        var change = NEvent(content: "{}", kind: .contactList, tags: left.sorted().map { NostrTag(["p", $0]) })
        let event = try change.sign(keys)
        let review = try await sender.prepareReview(owner: owner, base: first.current.revision.id,
            row: original, event: event, missing: removed, choice: .remove, automaticAfter: signed)
        let revision = try await sender.commitReview(review, owner: owner)
        let row = try await sender.mirror(revision, replacing: original, silent: [])
        try await sender.verify(revision.id, owner: owner, row: row)
        try await sender.appendReviewed(owner: owner, revision: revision.id)
        // A third device authored this same unfollow with a different
        // local revision ID. It must still be able to edit after syncing.
        let third = root.appendingPathComponent("author")
        try FileManager.default.createDirectory(at: third, withIntermediateDirectories: true)
        let local = try await FollowingRecoveryBuffer.open(directory: third, verified: first.current.revision)
        try await local.recordPublication(event, edits: .init(removed: removed), source: .init(owner: owner, rows: [row]))
        try await local.background()
        let author = FollowingParallelCopy(directory: third, store: store)
        let receipt = try XCTUnwrap(context.fetch(CloudTask.fetchRequest()).first)
        let value = receipt.value
        context.delete(receipt)
        try context.save()
        do {
            _ = try await receiver.resolveIncoming(event, row: row, stillCurrent: { true })
            XCTFail("An unconfirmed change must stay held")
        } catch is FollowingMigration.Failure {}
        XCTAssertEqual(try FollowingRecoveryBuffer.savedHistory(owner: owner, directory: second)?.current.revision,
                       first.current.revision)
        do {
            _ = try await author.resolveIncoming(event, row: row, stillCurrent: { true })
            XCTFail("Matching siblings still require the receipt")
        } catch is FollowingMigration.Failure {}
        let task = NSEntityDescription.insertNewObject(forEntityName: "CloudTask", into: context) as! CloudTask
        task.accountPubkey_ = owner
        task.type = .followingRemoval
        task.value = value
        try context.save()
        let fourth = root.appendingPathComponent("grouped")
        try FileManager.default.createDirectory(at: fourth, withIntermediateDirectories: true)
        let grouped = try await FollowingRecoveryBuffer.open(directory: fourth, verified: first.current.revision)
        try await grouped.recordPublication(event, edits: .init(removed: removed), source: .init(owner: owner, rows: [row]))
        let active = FollowingParallelCopy(directory: fourth, store: store)
        let early = try await active.resolveIncoming(event, row: row, stillCurrent: { true })
        XCTAssertEqual(early, .aligned(revision.id))
        try await active.verify(revision.id, owner: owner, row: row)
        let aligned = try await author.resolveIncoming(event, row: row, stillCurrent: { true })
        XCTAssertEqual(aligned, .aligned(revision.id))
        try await author.verify(revision.id, owner: owner, row: row)
        let another = try XCTUnwrap(left.first)
        let next = try await author.stage(.init(removed: [another]), owner: owner, base: revision.id, row: row, promoting: [])
        XCTAssertEqual(try next.unpack(), left.subtracting([another]))
        let result = try await receiver.resolveIncoming(event, row: row, stillCurrent: { true })
        XCTAssertEqual(result, .aligned(revision.id))
        try await receiver.verify(revision.id, owner: owner, row: row)
        let replay = try await receiver.resolveIncoming(event, row: row, stillCurrent: { true })
        XCTAssertEqual(replay, .ordinary)
        // A delayed legacy write can restore the exact parent after the
        // removal receipt arrives. Only that parent may be repaired.
        let delayed = root.appendingPathComponent("lateRow")
        try FileManager.default.createDirectory(at: delayed, withIntermediateDirectories: true)
        let late = try await FollowingRecoveryBuffer.open(directory: delayed, verified: first.current.revision)
        try await late.recordPublication(event, edits: .init(removed: removed), source: .init(owner: owner, rows: [row]))
        try await late.background()
        let restarted = FollowingParallelCopy(directory: delayed, store: store)
        context.refresh(account, mergeChanges: false)
        account.invalidateFollowingCaches()
        account.followingPubkeys = people.union([String(format: "%064x", 1001)])
        try context.save()
        do {
            _ = try await restarted.resolveIncoming(event, row: LegacyFollowingRow(account), stillCurrent: { true })
            XCTFail("An unrelated addition must never be overwritten")
        } catch is FollowingMigration.Failure {}
        XCTAssertEqual(account.followingPubkeys.count, 1001)
        account.followingPubkeys = people
        try context.save()
        let repaired = try await restarted.resolveIncoming(event, row: LegacyFollowingRow(account), stillCurrent: { true })
        XCTAssertEqual(repaired, .aligned(revision.id))
        context.refresh(account, mergeChanges: false)
        account.invalidateFollowingCaches()
        XCTAssertEqual(account.followingPubkeys, left)
        try await restarted.verify(revision.id, owner: owner, row: LegacyFollowingRow(account))
        // A second stale CloudAccount delivery after the two devices
        // already agree must not make the removed people look followed.
        account.followingPubkeys = people
        try context.save()
        let stale = LegacyFollowingRow(account)
        do {
            _ = try await restarted.resolveIncoming(signed, row: stale, stillCurrent: { true })
            XCTFail("The pre-removal relay list cannot authorize repair")
        } catch is FollowingMigration.Failure {}
        let replayed = try await restarted.resolveIncoming(event, row: stale, stillCurrent: { true })
        XCTAssertEqual(replayed, .aligned(revision.id))
        context.refresh(account, mergeChanges: false)
        account.invalidateFollowingCaches()
        XCTAssertEqual(account.followingPubkeys, left)
        let notices = try await FollowingRemovalReceipt.notices(owner: owner, in: store)
        XCTAssertEqual(notices.count, 1)
        XCTAssertEqual(try notices.first?.receipt.removed(), removed)
        XCTAssertEqual(try context.count(for: NSFetchRequest<CloudFollowingRevision>(entityName: "CloudFollowingRevision")), 2)
    }

    @MainActor
    func testRemovalReceiptSurvivesInterruptedReviewDuplicateDeliveryAndRestart() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("removals.sqlite")
        let keys = try Keys.newKeys()
        let owner = keys.publicKeyHex
        let missing = Set((1...50).map { String(format: "%064x", $0) })
        let kept = String(repeating: "b", count: 64)
        let hidden = String(repeating: "c", count: 64)
        var list = NEvent(content: "{}", kind: .contactList, tags: [NostrTag(["p", kept])])
        let event = try list.sign(keys)
        let store = try open(31, at: url)
        let context = store.viewContext
        let account = NSEntityDescription.insertNewObject(forEntityName: "CloudAccount", into: context) as! CloudAccount
        account.publicKey = owner
        account.followingPubkeys = missing.union([kept])
        account.privateFollowingPubkeys = [hidden]
        try context.save()
        let row = LegacyFollowingRow(account)
        let journal = FollowingRecoveryJournal(directory: root)
        let capture = try await journal.capture(.init(owner: owner, rows: [row]))
        try await CloudFollowingStorage.copyInitial(capture, journal: journal, in: store)
        let writer = FollowingParallelCopy(directory: root, store: store)
        let base = try await writer.editBase(owner: owner, row: row)
        let prepared = try await writer.prepareReview(owner: owner, base: XCTUnwrap(base), row: row,
                                                      event: event, missing: missing, choice: .remove)
        _ = try await writer.commitReview(prepared, owner: owner)
        let staged = try XCTUnwrap(FollowingRecoveryBuffer.savedHistory(owner: owner, directory: root)?.mirrorIntent?.removal)
        XCTAssertEqual(try staged.removed(), missing)
        XCTAssertEqual(staged.beforeID, capture.id)
        let before = try await FollowingRemovalReceipt.notices(owner: owner, in: store)
        XCTAssertTrue(before.isEmpty)
        try close(store)

        let restarted = try open(31, at: url)
        let active = try XCTUnwrap(restarted.viewContext.fetch(CloudAccount.fetchRequest()).first)
        let repair = FollowingParallelCopy(directory: root, store: restarted)
        _ = try await repair.recoverEdit(owner: owner, row: LegacyFollowingRow(active))
        restarted.viewContext.refresh(active, mergeChanges: false)
        active.invalidateFollowingCaches()
        XCTAssertEqual(active.followingPubkeys, [kept])
        XCTAssertEqual(active.privateFollowingPubkeys, [hidden])
        let saved = try await FollowingRemovalReceipt.notices(owner: owner, in: restarted)
        XCTAssertEqual(saved, [.init(receipt: staged, isRead: false)])
        try await staged.noticeID.markRead(in: restarted)
        let view = restarted.viewContext
        let existing = try XCTUnwrap(try view.fetch(CloudTask.fetchRequest()).first { $0.type == .followingRemoval })
        let duplicate = NSEntityDescription.insertNewObject(forEntityName: "CloudTask", into: view) as! CloudTask
        duplicate.accountPubkey_ = owner
        duplicate.type = .followingRemoval
        duplicate.value = existing.value
        try view.save()
        try close(restarted)

        let reopened = try open(31, at: url)
        defer { try? close(reopened) }
        let notices = try await FollowingRemovalReceipt.notices(owner: owner, in: reopened)
        XCTAssertEqual(notices, [.init(receipt: staged, isRead: true)])
        let other = try await FollowingRemovalReceipt.notices(owner: kept, in: reopened)
        XCTAssertTrue(other.isEmpty)
    }

    @MainActor
    func testInterruptedMirrorRepairsOnlyExactPredecessorAndSurvivesSecondRestart() async throws {
        for alreadySaved in [false, true] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: root) }
            let url = root.appendingPathComponent("restart.sqlite")
            let store = try open(31, at: url)
            let context = store.viewContext
            let owner = String(repeating: "a", count: 64)
            let hidden = String(repeating: "b", count: 64)
            let added = String(repeating: "c", count: 64)
            let original = Set((1...1000).map { String(format: "%064x", $0) })
            let removed = try XCTUnwrap(original.min())
            let account = CloudAccount(entity: try XCTUnwrap(store.managedObjectModel.entitiesByName["CloudAccount"]),
                                       insertInto: context)
            account.publicKey = owner
            account.followingPubkeys = original
            account.privateFollowingPubkeys = [hidden]
            account.followingHashtags = ["before"]
            try context.save()
            let row = LegacyFollowingRow(account)
            let journal = FollowingRecoveryJournal(directory: root)
            let capture = try await journal.capture(.init(owner: owner, rows: [row]))
            try await CloudFollowingStorage.copyInitial(capture, journal: journal, in: store)
            let writer = FollowingParallelCopy(directory: root, store: store)
            let base = try await writer.editBase(owner: owner, row: row)
            let delta = FollowingRecoveryHistory.Edits(added: [added], removed: [removed],
                                                       followedTags: ["after"], unfollowedTags: ["before"])
            let tip = try await writer.stage(delta, owner: owner, base: XCTUnwrap(base), row: row, promoting: [])
            if alreadySaved { _ = try await writer.mirror(tip, replacing: row, silent: [hidden]) }
            try close(store)

            let reopened = try open(31, at: url)
            defer { try? close(reopened) }
            let view = reopened.viewContext
            let active = try XCTUnwrap(view.fetch(CloudAccount.fetchRequest()).first)
            let recovery = FollowingParallelCopy(directory: root, store: reopened)
            let before = LegacyFollowingRow(active)
            if !alreadySaved {
                active.privateFollowingPubkeys = []
                try view.save()
                do {
                    _ = try await recovery.recoverEdit(owner: owner, row: LegacyFollowingRow(active))
                    XCTFail("Overwrote an independent private edit")
                } catch is FollowingMigration.Failure {}
                XCTAssertEqual(active.followingPubkeys, original)
                active.privateFollowingPubkeys = [hidden]
                let duplicate = NSEntityDescription.insertNewObject(forEntityName: "CloudFollowingList", into: view) as! CloudFollowingList
                duplicate.ownerPubkey = owner
                duplicate.revisionID = capture.id.uuidString
                try view.save()
                do {
                    _ = try await recovery.recoverEdit(owner: owner, row: before)
                    XCTFail("Repaired despite competing heads")
                } catch is FollowingMigration.Failure {}
                view.delete(duplicate)
                try view.save()
                XCTAssertNotNil(try FollowingRecoveryBuffer.savedHistory(owner: owner, directory: root)?.mirrorIntent)
            }
            let result = try await recovery.recoverEdit(owner: owner, row: before)
            XCTAssertEqual(result?.relayGuard.edits, delta)
            view.refresh(active, mergeChanges: false)
            active.invalidateFollowingCaches()
            XCTAssertEqual(active.followingPubkeys, original.subtracting([removed]).union([added]))
            XCTAssertEqual(active.privateFollowingPubkeys, [hidden])
            XCTAssertEqual(active.followingHashtags, ["after"])
            XCTAssertEqual(result?.row, LegacyFollowingRow(active))
            let again = FollowingParallelCopy(directory: root, store: reopened)
            let second = try await again.recoverEdit(owner: owner, row: LegacyFollowingRow(active))
            XCTAssertEqual(second?.row, result?.row)
            let history = try XCTUnwrap(FollowingRecoveryBuffer.savedHistory(owner: owner, directory: root))
            XCTAssertNil(history.pending)
            XCTAssertEqual(history.current.revision, tip)
            XCTAssertNil(history.current.publications)
            XCTAssertNil(history.mirrorIntent)
            XCTAssertEqual(history.earlier.count, 1)
            XCTAssertEqual(try history.earlier.first?.revision.unpack(), original)
        }
    }

    @MainActor
    func testProtectedEditRequiresExactMirrorAndSurvivesRestartBeforeMirrorSave() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try open(31, at: root.appendingPathComponent("edit.sqlite"))
        defer { try? close(store) }
        let context = store.viewContext
        let owner = String(repeating: "a", count: 64)
        let hidden = String(repeating: "b", count: 64)
        let added = String(repeating: "c", count: 64)
        let original = Set((1...1000).map { String(format: "%064x", $0) })
        let removed = try XCTUnwrap(original.min())
        let account = CloudAccount(entity: try XCTUnwrap(store.managedObjectModel.entitiesByName["CloudAccount"]),
                                   insertInto: context)
        account.publicKey = owner
        account.followingPubkeys = original
        account.privateFollowingPubkeys = [hidden]
        account.followingHashtags = ["before"]
        try context.save()
        let row = LegacyFollowingRow(account)
        let source = FollowingMigration(owner: owner, rows: [row])
        let journal = FollowingRecoveryJournal(directory: root)
        let capture = try await journal.capture(source)
        try await CloudFollowingStorage.copyInitial(capture, journal: journal, in: store)
        let initial = try await journal.verify(capture, in: store)
        var buffer = try await FollowingRecoveryBuffer.open(directory: root, verified: initial)
        let edits = FollowingRecoveryHistory.Edits(added: [added], removed: [removed],
                                                   followedTags: ["after"], unfollowedTags: ["before"])
        func reject(_ action: () async throws -> FollowingMigration.Revision) async throws {
            do {
                _ = try await action()
                XCTFail("Unverified edit was accepted")
            } catch is FollowingMigration.Failure {}
        }
        try await reject { try await buffer.stageEdit(.init(added: [hidden]), from: initial.id, row: row, in: store) }
        let duplicate = NSEntityDescription.insertNewObject(forEntityName: "CloudFollowingList", into: context) as! CloudFollowingList
        duplicate.ownerPubkey = owner
        duplicate.revisionID = initial.id.uuidString
        try context.save()
        try await reject { try await buffer.stageEdit(edits, from: initial.id, row: row, in: store) }
        context.delete(duplicate)
        account.privateFollowingPubkeys = []
        try context.save()
        try await reject { try await buffer.stageEdit(edits, from: initial.id, row: row, in: store) }
        account.privateFollowingPubkeys = [hidden]
        try context.save()
        XCTAssertNil(try FollowingRecoveryBuffer.savedHistory(owner: owner, directory: root)?.pending)

        let staged = try await buffer.stageEdit(edits, from: initial.id, row: row, in: store)
        let expected = original.subtracting([removed]).union([added])
        XCTAssertEqual(try staged.unpack(), expected)
        XCTAssertEqual(staged.hashtags, ["after"])
        XCTAssertEqual(LegacyFollowingRow(account), row)
        XCTAssertFalse(context.hasChanges)

        // Crash after the protected save. Neither reapplying the operation
        // nor treating the stale compatibility row as ready is safe.
        buffer = try await FollowingRecoveryBuffer.open(directory: root, verified: initial)
        try await reject { try await buffer.stageEdit(edits, from: initial.id, row: row, in: store) }
        try await reject { try await buffer.verifyEditBase(staged.id, row: row, in: store) }
        let saved = try XCTUnwrap(FollowingRecoveryBuffer.savedHistory(owner: owner, directory: root))
        XCTAssertEqual(saved.pending?.revision, staged)
        XCTAssertEqual(saved.current.revision, initial)
        XCTAssertNil(saved.pending?.publications)

        account.followingPubkeys = expected
        account.followingHashtags = ["after"]
        try context.save()
        let mirrored = LegacyFollowingRow(account)
        buffer = try await FollowingRecoveryBuffer.open(directory: root, verified: initial)
        let durable = try await buffer.verifyEditBase(staged.id, row: mirrored, in: store)
        XCTAssertEqual(durable, staged)
        let later = try await buffer.stageEdit(.init(added: [removed]), from: staged.id, row: mirrored, in: store)
        XCTAssertEqual(try later.unpack(), original.union([added]))
        try await reject { try await buffer.verifyEditBase(staged.id, row: mirrored, in: store) }
        let grouped = await buffer.snapshot()
        XCTAssertTrue(grouped.earlier.isEmpty)
        XCTAssertEqual(grouped.current.revision, initial)
        XCTAssertEqual(grouped.pending?.revision, later)
        XCTAssertNil(grouped.pending?.publications)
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
        let keys = try Keys.newKeys()
        let owner = keys.publicKeyHex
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
        let awaitingPayload = try await CloudFollowingStorage.assessStartup(owner: owner, in: headOnly)
        XCTAssertEqual(awaitingPayload, .waiting)
        XCTAssertNil(awaitingPayload.protectedRead)
        let local = FollowingRecoveryHistory(verified: try capture.source.prepare(id: capture.id), at: Date())
        let delayed = try await CloudFollowingStorage.assessStartup(owner: owner, history: local, in: headOnly)
        XCTAssertEqual(delayed, .waiting)
        let target = receiver.newBackgroundContext()
        try await target.perform {
            let row = NSEntityDescription.insertNewObject(forEntityName: "CloudFollowingRevision", into: target) as! CloudFollowingRevision
            row.ownerPubkey = owner
            row.revisionID = capture.id.uuidString
            row.payload = payload
            try target.save()
        }
        for (index, incompleteStore) in [headOnly, receiver].enumerated() {
            let directory = root.appendingPathComponent("partial-\(index)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            let writer = FollowingParallelCopy(directory: directory, store: incompleteStore)
            let report = try await writer.refresh()
            XCTAssertEqual(report.deferred, 1)
            XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("FollowingRecovery-v1").path))
            XCTAssertNil(try FollowingRecoveryBuffer.savedHistory(owner: owner, directory: directory))
        }
        let partial = try await CloudFollowingStorage.verifyInitialImport(owner: owner, in: receiver)
        XCTAssertNil(partial)
        let awaitingHead = try await CloudFollowingStorage.assessStartup(owner: owner, in: receiver)
        XCTAssertEqual(awaitingHead, .waiting)
        try await target.perform {
            XCTAssertEqual(try target.count(for: NSFetchRequest<CloudFollowingList>(entityName: "CloudFollowingList")), 0)
            let head = NSEntityDescription.insertNewObject(forEntityName: "CloudFollowingList", into: target) as! CloudFollowingList
            head.ownerPubkey = owner
            head.revisionID = capture.id.uuidString
            try target.save()
        }
        let received = try await CloudFollowingStorage.verifyInitialImport(owner: owner, in: receiver)
        XCTAssertEqual(received, capture.id)
        let complete = try await CloudFollowingStorage.assessStartup(owner: owner, in: receiver)
        XCTAssertEqual(complete, .current(.init(owner: owner, revisionID: capture.id,
            people: Set(raw.split(separator: " ").map(String.init)), hashtags: ["Swift", "日本語"])))
        try await target.perform {
            let row = try XCTUnwrap(target.fetch(CloudAccount.fetchRequest()).first)
            row.followingPubkeys_ = String(raw.prefix(64))
            try target.save()
        }
        do {
            _ = try await CloudFollowingStorage.verifyInitialImport(owner: owner, in: receiver)
            XCTFail("A one-key legacy replacement cannot verify the thousand-key revision")
        } catch FollowingMigration.Failure.invalidRevision {}
        // Reopen only the receiving database. No sender receipt, expected
        // membership or journal is supplied to the startup reader.
        try close(receiver)
        let fresh = try open(31, at: root.appendingPathComponent("receiver.sqlite"))
        defer { try? close(fresh) }
        let remaining = String(raw.prefix(64))
        var list = NEvent(content: "{}", kind: .contactList, tags: [
            NostrTag(["p", remaining]), NostrTag(["t", "Swift"]), NostrTag(["t", "日本語"])
        ])
        let replacement = try list.sign(keys)
        let startup = try await CloudFollowingStorage.assessStartup(owner: owner, event: replacement, in: fresh)
        guard case .review(let review) = startup else { return XCTFail("Missing recovery review") }
        XCTAssertEqual(review.revisionID, capture.id)
        XCTAssertEqual(review.missing, Set(raw.split(separator: " ").dropFirst().map(String.init)))
        let check = fresh.newBackgroundContext()
        try await check.perform {
            let copies = try check.fetch(NSFetchRequest<CloudFollowingRevision>(entityName: "CloudFollowingRevision"))
            XCTAssertEqual(copies.compactMap(\.payload), [payload])
            let row = try XCTUnwrap(check.fetch(CloudAccount.fetchRequest()).first)
            XCTAssertEqual(row.followingPubkeys_, remaining)
            row.privateFollowingPubkeys_ = String(raw.suffix(64))
            try check.save()
        }
        let privacy = try await CloudFollowingStorage.assessStartup(owner: owner, event: replacement, in: fresh)
        XCTAssertEqual(privacy, .conflict)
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
        let heldStartup = try await CloudFollowingStorage.startup(owner: owner, event: nil, directory: root, in: container)
        XCTAssertEqual(heldStartup, .pendingReview(review))
        try await buffer.resolve(reviewID: review, at: later)
        for n in 4...6 {
            let time = tomorrow.addingTimeInterval(Double(n * 100))
            try await buffer.recordAccepted(change(n), at: time)
            try await buffer.background(at: time)
        }
        let state = await buffer.snapshot()
        XCTAssertEqual(state.current.stableID, initial.id)
        XCTAssertEqual(state.earlier.count, 4)
        let offline = try await CloudFollowingStorage.startup(owner: owner, event: nil, directory: root, in: container)
        XCTAssertEqual(offline, .localEdits(state.current.revision.id))
        XCTAssertNil(offline.protectedRead)
        try await CloudFollowingStorage.append(state, in: container)
        try await CloudFollowingStorage.append(state, in: container)
        let online = try await CloudFollowingStorage.assessStartup(owner: owner, history: state, in: container)
        XCTAssertEqual(online, .current(.init(owner: owner, revisionID: state.current.revision.id,
            people: try state.current.revision.unpack(), hashtags: Set(state.current.revision.hashtags))))
        let coldRoot = root.appendingPathComponent("cold")
        try FileManager.default.createDirectory(at: coldRoot, withIntermediateDirectories: false)
        let cold = try await CloudFollowingStorage.startup(owner: owner, event: nil, directory: coldRoot, in: container)
        XCTAssertEqual(cold, online)
        do {
            try await buffer.prune(required: [], in: container, source: .isolated { Array($0.dropLast()) })
            XCTFail("Partial export")
        } catch FollowingMigration.Failure.missingSource {}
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
        let conflict = try await CloudFollowingStorage.assessStartup(owner: owner, history: state, in: container)
        XCTAssertEqual(conflict, .conflict)
        do {
            try await buffer.prune(required: [], in: container, source: .isolated { $0 })
            XCTFail("Unknown branches must pause cleanup")
        } catch FollowingMigration.Failure.conflictingRows {}
        try await branch.perform {
            XCTAssertEqual(try branch.count(for: NSFetchRequest<CloudFollowingRevision>(entityName: "CloudFollowingRevision")), 6)
            branch.delete(try branch.existingObject(with: branchID))
            try branch.save()
        }
        try await buffer.prune(required: [], in: container, source: .isolated { $0 })
        buffer = try await FollowingRecoveryBuffer.open(directory: root, verified: state.current.revision, now: later)
        let reopened = await buffer.snapshot()
        XCTAssertEqual(reopened.earlier.count, 2)
        try await CloudFollowingStorage.append(reopened, in: container)
        let pruned = try await CloudFollowingStorage.startup(owner: owner, event: nil, directory: root, in: container)
        XCTAssertEqual(pruned, online)
        let coldAfterPruning = try await CloudFollowingStorage.startup(owner: owner, event: nil, directory: coldRoot, in: container)
        XCTAssertEqual(coldAfterPruning, online)
        let reader = container.newBackgroundContext()
        let headID = state.current.revision.id.uuidString
        let previousID = try XCTUnwrap(state.current.parentID).uuidString
        let (original, damaged, intact, previous) = try await reader.perform {
            let rows = try reader.fetch(NSFetchRequest<CloudFollowingRevision>(entityName: "CloudFollowingRevision"))
            XCTAssertEqual(Set(rows.compactMap { $0.revisionID.flatMap(UUID.init(uuidString:)) }), state.retainedIDs)
            let head = try XCTUnwrap(rows.first { $0.revisionID == headID })
            let intact = try XCTUnwrap(head.payload)
            var marker = try XCTUnwrap(PropertyListSerialization.propertyList(from: intact, format: nil) as? [String: Any])
            let original = try XCTUnwrap(marker["original"] as? Data)
            marker["checksum"] = Data(repeating: 0, count: 32)
            let damaged = try PropertyListSerialization.data(fromPropertyList: marker, format: .binary, options: 0)
            let parent = try XCTUnwrap(rows.first { $0.revisionID == previousID })
            let previous = try XCTUnwrap(parent.payload)
            reader.delete(parent)
            try reader.save()
            return (original, damaged, intact, previous)
        }
        let delayed = try await CloudFollowingStorage.startup(owner: owner, event: nil, directory: coldRoot, in: container)
        XCTAssertEqual(delayed, .waiting)
        try await reader.perform {
            let parent = NSEntityDescription.insertNewObject(forEntityName: "CloudFollowingRevision", into: reader) as! CloudFollowingRevision
            parent.ownerPubkey = owner
            parent.revisionID = previousID
            parent.payload = previous
            try reader.save()
        }
        // The same gap without a checkpoint must still wait for more records.
        let cases: [(Data, CloudFollowingStorage.StartupDecision)] = [(original, .waiting), (damaged, .conflict), (intact, online)]
        for (payload, expected) in cases {
            try await reader.perform {
                let rows = try reader.fetch(NSFetchRequest<CloudFollowingRevision>(entityName: "CloudFollowingRevision"))
                let head = try XCTUnwrap(rows.first { $0.revisionID == headID })
                head.payload = payload
                try reader.save()
            }
            let decision = try await CloudFollowingStorage.startup(owner: owner, event: nil, directory: coldRoot, in: container)
            XCTAssertEqual(decision, expected)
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

extension CloudFollowingStorageTests {
    func testStartupDistinguishesIntentionalEmptyListFromMissingAndCompetingCopies() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let container = try open(31, at: root.appendingPathComponent("startup.sqlite"))
        defer { try? close(container) }
        let owner = String(repeating: "a", count: 64)
        let person = String(repeating: "b", count: 64)
        let context = container.newBackgroundContext()
        func save(_ people: String?) async throws -> FollowingMigration {
            try await context.perform {
                let row = try context.fetch(CloudAccount.fetchRequest()).first
                    ?? (NSEntityDescription.insertNewObject(forEntityName: "CloudAccount", into: context) as! CloudAccount)
                row.publicKey = owner
                row.followingPubkeys_ = people
                try context.save()
                return FollowingMigration(owner: owner, rows: [LegacyFollowingRow(row)])
            }
        }
        let original = try await save(person)
        let journal = FollowingRecoveryJournal(directory: root)
        let capture = try await journal.capture(original)
        try await CloudFollowingStorage.copyInitial(capture, journal: journal, in: container)
        let first = try await journal.verify(capture, in: container)
        let competing = try original.prepare()
        let ambiguous = try await CloudFollowingStorage.assessStartup(owner: owner, verified: [first, competing], in: container)
        XCTAssertEqual(ambiguous, .conflict)

        var history = FollowingRecoveryHistory(verified: first, at: Date())
        let empty = try await save("").prepare()
        try history.record(empty, at: Date())
        let pending = try await CloudFollowingStorage.assessStartup(owner: owner, history: history, in: container)
        XCTAssertEqual(pending, .localEdits(empty.id))
        history.flush(at: Date(), background: true)
        try await CloudFollowingStorage.append(history, in: container)
        let accepted = try await CloudFollowingStorage.assessStartup(owner: owner, verified: [first], history: history, in: container)
        XCTAssertEqual(accepted, .current(.init(owner: owner, revisionID: empty.id, people: [], hashtags: [])))
        _ = try await save(nil)
        let unavailable = try await CloudFollowingStorage.assessStartup(owner: owner, history: history, in: container)
        XCTAssertEqual(unavailable, .waiting)
        _ = try await save(person)
        let stale = try await CloudFollowingStorage.assessStartup(owner: owner, history: history, in: container)
        XCTAssertEqual(stale, .conflict)
        try await context.perform {
            let competingHead = NSEntityDescription.insertNewObject(forEntityName: "CloudFollowingList", into: context) as! CloudFollowingList
            competingHead.ownerPubkey = owner
            competingHead.revisionID = competing.id.uuidString
            try context.save()
        }
        let duplicate = try await CloudFollowingStorage.assessStartup(owner: owner, history: history, in: container)
        XCTAssertEqual(duplicate, .conflict)
        try await context.perform {
            XCTAssertEqual(try context.count(for: NSFetchRequest<CloudFollowingList>(entityName: "CloudFollowingList")), 2)
            XCTAssertEqual(try context.count(for: NSFetchRequest<CloudFollowingRevision>(entityName: "CloudFollowingRevision")), 2)
        }
    }
}

extension CloudFollowingStorageTests {
    func testStartupCannotIgnoreInterruptedCaptureOrUnreadableHistory() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let container = try open(31, at: root.appendingPathComponent("account.sqlite"))
        defer { try? close(container) }
        let owner = String(repeating: "e", count: 64)
        let context = container.newBackgroundContext()
        let source = try await context.perform {
            let row = NSEntityDescription.insertNewObject(forEntityName: "CloudAccount", into: context) as! CloudAccount
            row.publicKey = owner
            row.followingPubkeys_ = ""
            try context.save()
            return FollowingMigration(owner: owner, rows: [LegacyFollowingRow(row)])
        }
        let journal = FollowingRecoveryJournal(directory: root)
        let capture = try await journal.capture(source)
        try await CloudFollowingStorage.copyInitial(capture, journal: journal, in: container)
        let clean = try await CloudFollowingStorage.startup(owner: owner, event: nil, directory: root, in: container)
        XCTAssertEqual(clean, .current(.init(owner: owner, revisionID: capture.id, people: [], hashtags: [])))

        let interrupted = root.appendingPathComponent("interrupted")
        _ = try await FollowingRecoveryJournal(directory: interrupted).capture(source)
        let deferred = try await CloudFollowingStorage.startup(owner: owner, event: nil, directory: interrupted, in: container)
        XCTAssertEqual(deferred, .waiting)
        let revision = try source.prepare(id: capture.id)
        _ = try await FollowingRecoveryBuffer.open(directory: root, verified: revision)
        let file = root.appendingPathComponent("FollowingEdits-v1").appendingPathComponent(owner)
        let damage = Data([1, 2, 3])
        try damage.write(to: file)
        let invalid = try await CloudFollowingStorage.startup(owner: owner, event: nil, directory: root, in: container)
        XCTAssertEqual(invalid, .conflict)
        XCTAssertEqual(try Data(contentsOf: file), damage)
    }
}

extension CloudFollowingStorageTests {
    func testIndependentSignedEditsReconcileAcrossReopenedStoresWithoutWriting() async throws {
        try await independentEdits(apply: false)
    }

    #if DEBUG
    func testMergeRechecksEvidenceAndAdvancesOnlyOnce() async throws {
        try await independentEdits(apply: true)
    }

    func testRestartAfterMergedStoreSaveFinishesOnlyTheLocalHistory() async throws {
        try await independentEdits(apply: true, interrupt: true)
    }
    #endif

    func testLiveWriterReconcilesIndependentBranchesAndHoldsStaleParent() async throws {
        try await independentEdits(apply: false, live: true)
    }

    private func independentEdits(apply: Bool, interrupt: Bool = false, live: Bool = false) async throws {
        typealias History = FollowingRecoveryHistory
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let lhs = root.appendingPathComponent("left")
        let rhs = root.appendingPathComponent("right")
        for dir in [lhs, rhs] { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
        defer { try? FileManager.default.removeItem(at: root) }
        let keys = try Keys.newKeys()
        let owner = keys.publicKeyHex
        let a = String(repeating: "1", count: 64), b = String(repeating: "2", count: 64)
        let c = String(repeating: "3", count: 64), d = String(repeating: "4", count: 64)
        let silent = String(repeating: "5", count: 64)
        let url = root.appendingPathComponent("shared.sqlite")
        let store = try open(31, at: url)
        func save(_ container: NSPersistentContainer, _ people: Set<String>, _ tags: Set<String>,
                  hidden: String) async throws -> FollowingMigration {
            let context = container.newBackgroundContext()
            return try await context.perform {
                let row = try context.fetch(CloudAccount.fetchRequest()).first
                    ?? (NSEntityDescription.insertNewObject(forEntityName: "CloudAccount", into: context) as! CloudAccount)
                row.publicKey = owner
                row.followingPubkeys = people
                row.followingHashtags = tags
                row.privateFollowingPubkeys = [hidden]
                try context.save()
                return FollowingMigration(owner: owner, rows: [LegacyFollowingRow(row)])
            }
        }
        func signed(_ source: FollowingMigration, _ timestamp: Int) throws -> NEvent {
            let contents = try source.membership()
            var event = NEvent(content: "{}", kind: .contactList, tags:
                contents.people.sorted().map { NostrTag(["p", $0]) } + contents.hashtags.sorted().map { NostrTag(["t", $0]) })
            event.createdAt = NTimestamp(timestamp: timestamp)
            return try event.sign(keys)
        }
        let original = try await save(store, [a, b], ["one", "two"], hidden: silent)
        let journal = FollowingRecoveryJournal(directory: lhs)
        let capture = try await journal.capture(original)
        try await CloudFollowingStorage.copyInitial(capture, journal: journal, in: store)
        let base = try original.prepare(id: capture.id)
        let time = Date()
        let left = try await FollowingRecoveryBuffer.open(directory: lhs, verified: base, now: time)
        let right = try await FollowingRecoveryBuffer.open(directory: rhs, verified: base, now: time)
        let leftRow = try await save(store, [b, c], ["two", "three"], hidden: silent)
        let leftEvent = try signed(leftRow, 100)
        let leftEdit = History.Edits(added: [c], removed: [a], followedTags: ["three"], unfollowedTags: ["one"])
        do {
            try await left.recordPublication(leftEvent, edits: .init(added: [c]), source: leftRow, at: time)
            XCTFail("No authorization for the missing follow or hashtag")
        } catch FollowingMigration.Failure.sourceChanged {}
        try await left.recordPublication(leftEvent, edits: leftEdit, source: leftRow, at: time)
        try await left.recordPublication(leftEvent, edits: leftEdit, source: leftRow, at: time)
        try await left.background(at: time)
        let local = await left.snapshot()
        XCTAssertEqual(local.current.publications?.map(\.eventID), [leftEvent.id])

        let rightRow = try await save(store, [a, d], ["one", "four"], hidden: silent)
        let rightEvent = try signed(rightRow, 200)
        try await right.recordPublication(rightEvent, edits: .init(added: [d], removed: [b],
            followedTags: ["four"], unfollowedTags: ["two"]), source: rightRow, at: time)
        try await right.background(at: time)
        let remote = await right.snapshot()
        try await CloudFollowingStorage.append(remote, in: store)
        try close(store)
        let reopened = try open(31, at: url)
        defer { try? close(reopened) }
        let decision = try await CloudFollowingStorage.startup(owner: owner, event: rightEvent, directory: lhs, in: reopened)
        guard case .reconcile(let proposal) = decision else { return XCTFail("Expected independent edits") }
        XCTAssertEqual(proposal.base, base.id)
        XCTAssertEqual(proposal.local, local.current.revision.id)
        XCTAssertEqual(proposal.remote, remote.current.revision.id)
        XCTAssertEqual(proposal.people, [c, d])
        XCTAssertEqual(proposal.hashtags, ["three", "four"])
        let mirror = try remote.reconcile(with: local.earlier + [local.current], legacy: leftRow.membership(), event: leftEvent)
        XCTAssertEqual(mirror.people, proposal.people)
        XCTAssertEqual(mirror.hashtags, proposal.hashtags)
        let verify = reopened.newBackgroundContext()
        try await verify.perform {
            let account = try XCTUnwrap(verify.fetch(CloudAccount.fetchRequest()).first)
            XCTAssertEqual(account.followingPubkeys, [a, d])
            XCTAssertEqual(account.privateFollowingPubkeys, [silent])
            let head = try XCTUnwrap(verify.fetch(NSFetchRequest<CloudFollowingList>(entityName: "CloudFollowingList")).first)
            XCTAssertEqual(head.revisionID, remote.current.revision.id.uuidString)
            XCTAssertEqual(try verify.count(for: NSFetchRequest<CloudFollowingRevision>(entityName: "CloudFollowingRevision")), 2)
        }

        if live {
            let writer = FollowingParallelCopy(directory: lhs, store: reopened)
            let row = try XCTUnwrap(rightRow.rows.first)
            let behind = root.appendingPathComponent("behind")
            try FileManager.default.createDirectory(at: behind, withIntermediateDirectories: true)
            _ = try await FollowingRecoveryBuffer.open(directory: behind, verified: base)
            let follower = FollowingParallelCopy(directory: behind, store: reopened)
            let advanced = try await follower.resolveIncoming(rightEvent, row: row) { true }
            switch advanced {
            case .aligned(let id), .alignedSigned(let id, _, _):
                XCTAssertEqual(id, remote.current.revision.id)
            default:
                XCTFail("Expected signed descendant")
            }
            let unrelated = try signed(rightRow, 210)
            for candidate in [unrelated, rightEvent] {
                do {
                    _ = try await writer.resolveIncoming(candidate, row: row) { candidate.id != rightEvent.id }
                    XCTFail("Unbound or superseded event changed history")
                } catch is FollowingMigration.Failure {}
            }
            // The signed remote list is applied immediately. The notice is
            // only so the user can correct anyone afterwards.
            let applied = try await writer.resolveIncoming(rightEvent, row: row) { true }
            switch applied {
            case .aligned(let id), .alignedSigned(let id, _, _):
                XCTAssertEqual(id, remote.current.revision.id)
            default:
                XCTFail("Expected the signed list to apply")
            }
            try await verify.perform {
                verify.reset()
                let account = try XCTUnwrap(verify.fetch(CloudAccount.fetchRequest()).first)
                XCTAssertEqual(account.followingPubkeys, [a, d])
                XCTAssertEqual(account.followingHashtags, ["one", "four"])
                XCTAssertEqual(account.privateFollowingPubkeys, [silent])
            }
            try await writer.verify(remote.current.revision.id, owner: owner, row: try XCTUnwrap(rightRow.rows.first))
            return
        }

        #if DEBUG
        if apply {
            // Even a private-only edit outside the proposed public list
            // invalidates consent to apply the earlier assessment.
            _ = try await save(reopened, [a, d], ["one", "four"], hidden: String(repeating: "6", count: 64))
            do {
                _ = try await left.apply(proposal, event: rightEvent, in: reopened)
                XCTFail("Private edit crossed the save boundary")
            } catch FollowingMigration.Failure.sourceChanged {}
            _ = try await save(reopened, [a, d], ["one", "four"], hidden: silent)
            do {
                _ = try await left.apply(proposal, event: leftEvent, in: reopened)
                XCTFail("Event changed after proposal")
            } catch FollowingMigration.Failure.sourceChanged {}
            let competing = reopened.newBackgroundContext()
            try await competing.perform {
                let extra = NSEntityDescription.insertNewObject(forEntityName: "CloudFollowingList", into: competing) as! CloudFollowingList
                extra.ownerPubkey = owner
                extra.revisionID = base.id.uuidString
                try competing.save()
            }
            do {
                _ = try await left.apply(proposal, event: rightEvent, in: reopened)
                XCTFail("Concurrent first migration must defer")
            } catch FollowingMigration.Failure.conflictingRows {}
            try await competing.perform {
                let heads = try competing.fetch(NSFetchRequest<CloudFollowingList>(entityName: "CloudFollowingList"))
                competing.delete(try XCTUnwrap(heads.first(where: { $0.revisionID == base.id.uuidString })))
                try competing.save()
                XCTAssertEqual(try competing.count(for: NSFetchRequest<CloudFollowingRevision>(entityName: "CloudFollowingRevision")), 2)
            }
            let id: UUID
            if interrupt {
                id = try await CloudFollowingStorage.commitMerge(proposal, local: local, event: rightEvent, in: reopened)
                try close(reopened)
                let restarted = try open(31, at: url)
                defer { try? close(restarted) }
                let pending = try await CloudFollowingStorage.startup(owner: owner, event: rightEvent, directory: lhs, in: restarted)
                XCTAssertEqual(pending, .resumeMerge(id))
                let retry = try await FollowingRecoveryBuffer.open(directory: lhs, verified: local.current.revision)
                try await retry.resumeMerge(id: id, in: restarted)
                try await retry.resumeMerge(id: id, in: restarted)
                let result = try await CloudFollowingStorage.startup(owner: owner, event: rightEvent, directory: lhs, in: restarted)
                XCTAssertEqual(result, .awaitingRelay(id))
                let reader = restarted.newBackgroundContext()
                try await reader.perform {
                    XCTAssertEqual(try reader.count(for: NSFetchRequest<CloudFollowingRevision>(entityName: "CloudFollowingRevision")), 3)
                }
            } else {
                id = try await left.apply(proposal, event: rightEvent, in: reopened)
                do {
                    _ = try await left.apply(proposal, event: rightEvent, in: reopened)
                    XCTFail("Consumed proposal must never create another revision")
                } catch is FollowingMigration.Failure {}
                let reader = reopened.newBackgroundContext()
                let result = try await reader.perform {
                    let account = try XCTUnwrap(reader.fetch(CloudAccount.fetchRequest()).first)
                    XCTAssertEqual(account.followingPubkeys, [c, d])
                    XCTAssertEqual(account.followingHashtags, ["three", "four"])
                    XCTAssertEqual(account.privateFollowingPubkeys, [silent])
                    let revisions = try reader.fetch(NSFetchRequest<CloudFollowingRevision>(entityName: "CloudFollowingRevision"))
                    XCTAssertEqual(revisions.count, 3)
                    for revision in revisions {
                        let bytes = try XCTUnwrap(revision.payload)
                        XCTAssertNil(bytes.range(of: Data(silent.utf8)))
                        XCTAssertNil(bytes.range(of: Data(repeating: 0x55, count: 32)))
                    }
                    return FollowingMigration(owner: owner, rows: [LegacyFollowingRow(account)])
                }
                let merged = try signed(result, 400)
                let cold = try await CloudFollowingStorage.assessStartup(owner: owner, event: merged, in: reopened)
                XCTAssertEqual(cold, .current(.init(owner: owner, revisionID: id, people: [c, d], hashtags: ["three", "four"])))
                let warm = try await CloudFollowingStorage.startup(owner: owner, event: merged, directory: lhs, in: reopened)
                XCTAssertEqual(warm, cold)
                let otherDevice = try await CloudFollowingStorage.startup(owner: owner, event: merged, directory: rhs, in: reopened)
                XCTAssertEqual(otherDevice, .resumeMerge(id))
                try await FollowingRecoveryBuffer.resumeMerge(id: id, owner: owner, directory: rhs, in: reopened)
                let caughtUp = try await CloudFollowingStorage.startup(owner: owner, event: merged, directory: rhs, in: reopened)
                XCTAssertEqual(caughtUp, cold)
                // A former writer cannot undo the second device's catch-up.
                do {
                    try await right.protect(reviewID: UUID())
                    XCTFail("Stale actor replaced the merge")
                } catch FollowingMigration.Failure.sourceChanged {}
            }
            let saved = try XCTUnwrap(FollowingRecoveryBuffer.savedHistory(owner: owner, directory: lhs))
            XCTAssertEqual(saved.current.revision.id, id)
            XCTAssertEqual(saved.current.parentID, remote.current.revision.id)
            XCTAssertEqual(saved.current.merge?.local, local.current.revision.id)
            XCTAssertEqual(saved.current.merge?.eventID, rightEvent.id)
            XCTAssertEqual(try saved.current.revision.unpack(), [c, d])
            return
        }
        #endif

        // A replay of a valid list from outside these edits is not a trusted tip.
        let other = try signed(rightRow, 300)
        let unexpected = try await CloudFollowingStorage.startup(owner: owner, event: other, directory: lhs, in: reopened)
        XCTAssertEqual(unexpected, .conflict)
        _ = try await save(reopened, [a, d], ["one", "four"], hidden: c)
        let privateConflict = try await CloudFollowingStorage.startup(owner: owner, event: rightEvent, directory: lhs, in: reopened)
        XCTAssertEqual(privateConflict, .conflict)

        // Re-add b on the left after removing it. The net membership is
        // unchanged but the explicit edit conflicts with the right removal.
        var reversed = local
        let reduced = try await save(reopened, [c], ["two", "three"], hidden: silent)
        try reversed.recordPublication(signed(reduced, 400), edits: .init(removed: [b]), source: reduced, at: time)
        try reversed.recordPublication(signed(leftRow, 500), edits: .init(added: [b]), source: leftRow, at: time)
        reversed.flush(at: time, background: true)
        XCTAssertEqual(reversed.current.publications?.count, 2)
        var receiver = local
        let resigned = try signed(leftRow, 600)
        XCTAssertThrowsError(try receiver.advance(to: reversed, event: resigned, receipts: []))
        XCTAssertEqual(receiver.current, local.current)
        XCTAssertThrowsError(try reversed.reconcile(with: remote.earlier + [remote.current], legacy: leftRow.membership(), event: rightEvent))

        var oldClient = History(verified: base, at: time)
        try oldClient.record(rightRow.prepare(), at: time)
        oldClient.flush(at: time, background: true)
        XCTAssertThrowsError(try local.reconcile(with: oldClient.earlier + [oldClient.current], legacy: leftRow.membership(), event: leftEvent))
        let independent = History(verified: try original.prepare(), at: time)
        XCTAssertThrowsError(try independent.reconcile(with: remote.earlier + [remote.current], legacy: rightRow.membership(), event: rightEvent))
    }
}

#if DEBUG
extension CloudFollowingStorageTests {
    func testCompetingExportsKeepBothChildrenAndBlockWritesForEitherHead() async throws {
        try await checkCompetingExports()
    }

    func testCompetingExportsRequireReviewWithEitherDeviceSelected() async throws {
        for selected in [0, 1] { try await checkCompetingExports(selected: selected) }
    }

    @MainActor
    private func checkReviewedGuardianMerge(_ event: NEvent, writer: FollowingParallelCopy,
                                              in store: NSPersistentContainer) async throws {
        let guardian = FollowingGuardian.shared
        let follows = guardian.followingStore
        let owner = event.publicKey
        // The singleton schedules an initial account fetch on first use.
        // Register the fixture only after startup recovery has drained.
        let accounts = AccountsState.shared
        store.viewContext.automaticallyMergesChangesFromParent = true
        let account = try XCTUnwrap(store.viewContext.fetch(CloudAccount.fetchRequest()).first)
        follows.installTestWriter(writer)
        follows.recoverInterruptedEdits([account], using: writer)
        await follows.waitForEdits()
        let previousAccounts = accounts.accounts
        let previousKey = guardian.accountPubkey
        let received = guardian.didReceiveContactListThisSession
        let oldAlert = guardian.showAlert
        accounts.accounts = [account]
        guardian.accountPubkey = owner
        guardian.didReceiveContactListThisSession = false
        guardian.showAlert = { _ in XCTFail("Compatible edits must not ask the user to choose a list") }
        defer {
            follows.forget(owner)
            follows.installTestWriter(nil)
            guardian.showAlert = oldAlert
            guardian.accountPubkey = previousKey
            guardian.didReceiveContactListThisSession = received
            AccountsState.shared.accounts = previousAccounts
        }
        XCTAssertFalse(follows.awaitingStartup(owner))
        XCTAssertTrue(AccountsState.shared.accounts.first === account)
        XCTAssertTrue(account.isFullAccount)
        guardian.receivedNewContactList(event)
        XCTAssertTrue(follows.holdingList(owner))
        await follows.waitForEdits()
        let proposal = try XCTUnwrap(guardian.changeReviews[owner])
        XCTAssertTrue(follows.holdingList(owner))
        XCTAssertFalse(guardian.canPublishContactList(for: account))
        XCTAssertTrue(follows.acceptChanges(proposal, on: account))
        await follows.waitForEdits()
        XCTAssertNil(guardian.changeReviews[owner])
        XCTAssertFalse(follows.holdingList(owner))
        XCTAssertTrue(AccountsState.shared.accounts.first === account)
        XCTAssertTrue(guardian.didReceiveContactListThisSession)
        XCTAssertTrue(guardian.canPublishContactList(for: account))
        XCTAssertNil(follows.reviews[owner])
        XCTAssertNil(follows.signing[owner])
        XCTAssertNil(Unpublisher.shared.queuedContactList(of: owner))
        XCTAssertEqual(follows.latest[owner]?.id, event.id)
        XCTAssertEqual(account.followingPubkeys.count, 999)
        XCTAssertEqual(account.followingHashtags, ["new", "日本語"])
    }

    private func checkCompetingExports(selected: Int? = nil) async throws {
        typealias Storage = CloudFollowingStorage
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let run = UUID(), keys = try Keys.newKeys()
        let owner = keys.publicKeyHex
        let receipt = Storage.ProbeReceipt(owner: owner, revisionID: run)
        let base = Storage.fixture(run, receipt: receipt)
        let people = try base.unpack(), removed = Array(people.sorted().prefix(2))
        let added = String(repeating: "c", count: 64)
        let store = try open(31, at: folder.appendingPathComponent("fork.sqlite"))
        defer { try? close(store) }
        _ = try await Storage.probe(run, receipt: receipt, migrated: base, mode: .write, in: store)
        let context = store.newBackgroundContext()
        var children = [FollowingRecoveryHistory.Entry]()
        var events = [NEvent](), directories = [URL]()
        for mac in [true, false] {
            let branch = mac ? people.subtracting([removed[0]]).union([added]) : people.subtracting([removed[1]])
            let tags: Set<String> = mac ? ["日本語"] : ["Swift", "new", "日本語"]
            let dir = folder.appendingPathComponent(mac ? "mac" : "phone")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
            // Use an independent store to generate each device's real payload.
            let source = try open(31, at: dir.appendingPathComponent("source.sqlite"))
            _ = try await Storage.probe(run, receipt: receipt, migrated: base, mode: .write, in: source)
            let writer = source.newBackgroundContext()
            let row = try await writer.perform {
                let account = CloudAccount(context: writer)
                account.publicKey = owner
                account.followingPubkeys = branch
                account.followingHashtags = tags
                try writer.save()
                return LegacyFollowingRow(account)
            }
            var event = NEvent(content: "{}", kind: .contactList, tags:
                branch.sorted().map { NostrTag(["p", $0]) } + tags.sorted().map { NostrTag(["t", $0]) })
            let signed = try event.sign(keys)
            let edits: FollowingRecoveryHistory.Edits = mac
                ? .init(added: [added], removed: [removed[0]], unfollowedTags: ["Swift"])
                : .init(removed: [removed[1]], followedTags: ["new"])
            let buffer = try await FollowingRecoveryBuffer.open(directory: dir, verified: base)
            try await buffer.recordPublication(signed, edits: edits, source: .init(owner: owner, rows: [row]))
            try await buffer.background()
            let state = await buffer.snapshot()
            children.append(state.current)
            events.append(signed)
            directories.append(dir)
            try await Storage.append(state, in: source)
            let bytes = try await writer.perform {
                try XCTUnwrap(writer.fetch(NSFetchRequest<CloudFollowingRevision>(entityName: "CloudFollowingRevision"))
                    .first { $0.revisionID == state.current.revision.id.uuidString }?.payload)
            }
            try close(source)
            try await context.perform {
                let copy = CloudFollowingRevision(context: context)
                copy.ownerPubkey = owner
                copy.revisionID = state.current.revision.id.uuidString
                copy.payload = bytes
                try context.save()
            }
        }
        if let selected {
            let other = 1 - selected
            let primary = children[selected], secondary = children[other]
            let hidden = String(repeating: "b", count: 64)
            let row = try await context.perform {
                let list = try XCTUnwrap(context.fetch(NSFetchRequest<CloudFollowingList>(entityName: "CloudFollowingList")).first)
                list.revisionID = primary.revision.id.uuidString
                let account = CloudAccount(context: context)
                account.publicKey = owner
                account.flagsSet = ["full_account"]
                account.followingPubkeys = try primary.revision.unpack()
                account.followingHashtags = Set(primary.revision.hashtags)
                account.privateFollowingPubkeys = [hidden]
                try context.save()
                return LegacyFollowingRow(account)
            }
            let winner = FollowingParallelCopy(directory: directories[selected], store: store)
            let displaced = FollowingParallelCopy(directory: directories[other], store: store)
            for device in [winner, displaced] {
                let trigger = try await device.hasCompetingHistory(owner: owner)
                XCTAssertTrue(trigger)
            }
            do {
                _ = try await winner.resolveIncoming(events[other], row: row) { true }
                XCTFail("The selected writer must not race the displaced writer")
            } catch FollowingMigration.Failure.conflictingRows {}
            let event = events[0]
            do {
                _ = try await displaced.resolveIncoming(event, row: row) { false }
                XCTFail("Superseded check committed a merge")
            } catch FollowingMigration.Failure.sourceChanged {}
            var unsigned = event
            unsigned.signature = nil
            do {
                _ = try await displaced.resolveIncoming(unsigned, row: row) { true }
                XCTFail("Unsigned input committed a merge")
            } catch is FollowingMigration.Failure {}
            if selected == 0 {
                let liveWriter = FollowingParallelCopy(directory: directories[other], store: store)
                try await checkReviewedGuardianMerge(event, writer: liveWriter, in: store)
            }
            let original = try await context.perform {
                context.reset()
                return LegacyFollowingRow(try XCTUnwrap(context.fetch(CloudAccount.fetchRequest()).first))
            }
            var result = try await displaced.resolveIncoming(event, row: original) { true }
            if selected != 0 {
                guard case .reviewChanges(let proposal) = result else { return XCTFail("Expected review") }
                result = try await displaced.resolveIncoming(event, row: original, approved: proposal) { true }
            }
            guard case .combined(let read) = result else { return XCTFail("Expected reviewed result") }
            XCTAssertEqual(read.people, people.subtracting(removed).union([added]))
            XCTAssertEqual(read.hashtags, ["new", "日本語"])
            let updated = try await context.perform {
                context.reset()
                let account = try XCTUnwrap(context.fetch(CloudAccount.fetchRequest()).first)
                XCTAssertEqual(account.followingPubkeys, read.people)
                XCTAssertEqual(account.privateFollowingPubkeys, [hidden])
                XCTAssertEqual(account.followingHashtags, read.hashtags)
                return LegacyFollowingRow(account)
            }
            let resumed = try await winner.resolveIncoming(events[1], row: updated) { true }
            XCTAssertEqual(resumed, result)
            let fresh = folder.appendingPathComponent("fresh")
            try FileManager.default.createDirectory(at: fresh, withIntermediateDirectories: false)
            for dir in directories + [fresh] {
                let writer = FollowingParallelCopy(directory: dir, store: store)
                for parent in events {
                    let replay = try await writer.resolveIncoming(parent, row: updated) { true }
                    XCTAssertEqual(replay, result)
                }
                let baseID = try await writer.editBase(owner: owner, row: updated)
                XCTAssertEqual(baseID, read.revisionID)
                try await writer.verify(read.revisionID, owner: owner, row: updated)
            }
            let reopened = try await Storage.editHistory(owner: owner, head: read.revisionID, in: store)
            XCTAssertEqual(reopened.current.merge?.local, secondary.revision.id)
            XCTAssertEqual(reopened.current.parentID, primary.revision.id)
            XCTAssertEqual(reopened.current.merge?.exportedChildDigest?.count, 32)
            let proof = try await Storage.exportMerge(run, owner: owner, head: read.revisionID, in: store)
            XCTAssertEqual(proof.payloads.count, 4)
            for device in children {
                let received = try await Storage.competingReceipt(run, owner: owner, local: device, in: store)
                XCTAssertEqual(received?.digest, proof.digest)
            }
            let replica = try open(31, at: folder.appendingPathComponent("replica.sqlite"))
            defer { try? close(replica) }
            _ = try await Storage.mergeProbe(run, owner: owner, head: proof.head, digest: proof.digest, write: proof, in: replica)
            do {
                _ = try await Storage.mergeProbe(run, owner: owner, head: proof.head, digest: "wrong", cleanup: true, in: replica)
                XCTFail("Unverified cleanup of a five-record history")
            } catch FollowingMigration.Failure.invalidRevision {}
            let verified = try await Storage.mergeProbe(run, owner: owner, head: proof.head, digest: proof.digest, in: replica)
            XCTAssertEqual(verified, .verified)
            let deleted = try await Storage.mergeProbe(run, owner: owner, head: proof.head, digest: proof.digest, cleanup: true, in: replica)
            XCTAssertEqual(deleted, .removed)
            let empty = try await Storage.mergeProbe(run, owner: owner, head: proof.head, digest: proof.digest, in: replica)
            XCTAssertEqual(empty, .absent)
            if selected == 1 {
                let next = String(repeating: "d", count: 64)
                let edit = try await winner.stage(.init(added: [next]), owner: owner, base: read.revisionID,
                                                  row: updated, promoting: [])
                let mirrored = try await winner.mirror(edit, replacing: updated, silent: [hidden])
                try await winner.verify(edit.id, owner: owner, row: mirrored)
                var matching = NEvent(content: "{}", kind: .contactList, tags:
                    read.people.union([next]).sorted().map { NostrTag(["p", $0]) } +
                    read.hashtags.sorted().map { NostrTag(["t", $0]) })
                try await winner.observedMatchingList(matching.sign(keys))
                await winner.background()
                let later = try await Storage.editHistory(owner: owner, head: edit.id, in: store)
                XCTAssertEqual(try later.current.revision.unpack(), read.people.union([next]))
                XCTAssertEqual(later.current.parentID, read.revisionID)
                // A late parent cannot undo the next edit, even on a new install.
                let cold = folder.appendingPathComponent("after-edit")
                try FileManager.default.createDirectory(at: cold, withIntermediateDirectories: false)
                var replacement = NEvent(content: "different", kind: .contactList, tags: events[0].tags)
                let unrelated = try replacement.sign(keys)
                for dir in [directories[selected], cold] {
                    let reader = FollowingParallelCopy(directory: dir, store: store)
                    for parent in events {
                        let replay = try await reader.resolveIncoming(parent, row: mirrored) { true }
                        guard case .combined(let current) = replay else { return XCTFail("Stale parent reached Guardian") }
                        XCTAssertEqual(current.revisionID, edit.id)
                        XCTAssertEqual(current.people, read.people.union([next]))
                        XCTAssertEqual(current.hashtags, read.hashtags)
                    }
                    let candidate = try await reader.resolveIncoming(unrelated, row: mirrored) { true }
                    XCTAssertEqual(candidate, .ordinary)
                }
                let late = try await context.perform {
                    context.reset()
                    let account = try XCTUnwrap(context.fetch(CloudAccount.fetchRequest()).first)
                    account.followingPubkeys = try primary.revision.unpack()
                    account.followingHashtags = Set(primary.revision.hashtags)
                    try context.save()
                    return LegacyFollowingRow(account)
                }
                for dir in [directories[selected], cold] {
                    let reader = FollowingParallelCopy(directory: dir, store: store)
                    do {
                        _ = try await reader.resolveIncoming(events[selected], row: late) { true }
                        XCTFail("Stale compatibility row authorized a parent replay")
                    } catch FollowingMigration.Failure.conflictingRows {}
                }
                let retained = try await Storage.editHistory(owner: owner, head: edit.id, in: store)
                XCTAssertEqual(retained.current, later.current)
                return
            }
            try await context.perform {
                context.reset()
                let records = try context.fetch(NSFetchRequest<CloudFollowingRevision>(entityName: "CloudFollowingRevision"))
                XCTAssertEqual(records.count, 4)
                let side = try XCTUnwrap(records.first { $0.revisionID == secondary.revision.id.uuidString })
                context.delete(side)
                try context.save()
            }
            do {
                try await winner.verify(read.revisionID, owner: owner, row: updated)
                XCTFail("Lost evidence must stop publication")
            } catch FollowingMigration.Failure.conflictingRows {}
            return
        }
        for child in children {
            let head = child.revision.id
            try await context.perform {
                let list = try XCTUnwrap(context.fetch(NSFetchRequest<CloudFollowingList>(entityName: "CloudFollowingList")).first)
                list.revisionID = head.uuidString
                try context.save()
            }
            let proof = try await Storage.competingReceipt(run, owner: owner, local: child, in: store)
            let digest = try XCTUnwrap(proof?.digest)
            do {
                _ = try await Storage.editHistory(owner: owner, head: head, in: store)
                XCTFail("An unexplained sibling cannot be ignored")
            } catch FollowingMigration.Failure.conflictingRows {}
            do {
                _ = try await Storage.mergeProbe(run, owner: owner, head: head, digest: "wrong", cleanup: true, in: store)
                XCTFail("Wrong receipt authorized cleanup")
            } catch FollowingMigration.Failure.invalidRevision {}
            let cleanup = child == children.last
            let result = try await Storage.mergeProbe(run, owner: owner, head: head, digest: digest, cleanup: cleanup, in: store)
            XCTAssertEqual(result, cleanup ? .removed : .verified)
        }
    }

    func testMergedProbeRoundTripAndScopedCleanup() async throws {
        try await checkProbeRoundTrip(retention: false)
    }

    func testRetentionProbeRoundTripAndScopedCleanup() async throws {
        try await checkProbeRoundTrip(retention: true)
    }

    private func checkProbeRoundTrip(retention: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let run = UUID()
        let (owner, head, source) = try await FollowingRecoveryDrill.merge(run, directory: root, retention: retention)
        let bundle = try await CloudFollowingStorage.exportMerge(run, owner: owner, head: head, in: source)
        try close(source)
        let url = root.appendingPathComponent("receiver.sqlite")
        let writer = try open(31, at: url)
        _ = try await CloudFollowingStorage.mergeProbe(run, owner: owner, head: head, digest: bundle.digest, write: bundle, in: writer)
        try close(writer)
        let reader = try open(31, at: url)
        defer { try? close(reader) }
        do {
            _ = try await CloudFollowingStorage.mergeProbe(run, owner: owner, head: head, digest: "wrong", cleanup: true, in: reader)
            XCTFail("Unverified cleanup")
        } catch FollowingMigration.Failure.invalidRevision {}
        let verified = try await CloudFollowingStorage.mergeProbe(run, owner: owner, head: head, digest: bundle.digest, in: reader)
        XCTAssertEqual(verified, .verified)
        let deleted = try await CloudFollowingStorage.mergeProbe(run, owner: owner, head: head, digest: bundle.digest, cleanup: true, in: reader)
        XCTAssertEqual(deleted, .removed)
        let empty = try await CloudFollowingStorage.mergeProbe(run, owner: owner, head: head, digest: bundle.digest, in: reader)
        XCTAssertEqual(empty, .absent)
    }
}
#endif

extension CloudFollowingStorageTests {
    func testFreshRecoveryAfterTwoDailyRotationsAndInterruptedCleanup() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let fresh = root.appendingPathComponent("receiver")
        try FileManager.default.createDirectory(at: fresh, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try open(31, at: root.appendingPathComponent("history.sqlite"))
        defer { try? close(store) }
        let keys = try Keys.newKeys()
        let owner = keys.publicKeyHex
        let people = Set((1...1000).map { String(format: "%064x", $0) })
        let silent = String(repeating: "d", count: 64)
        let newcomer = String(repeating: "e", count: 64)
        func change(_ list: Set<String>, _ tag: String) async throws -> FollowingMigration {
            let context = store.newBackgroundContext()
            return try await context.perform {
                let row = try context.fetch(CloudAccount.fetchRequest()).first
                    ?? (NSEntityDescription.insertNewObject(forEntityName: "CloudAccount", into: context) as! CloudAccount)
                row.publicKey = owner
                row.followingPubkeys = list
                row.privateFollowingPubkeys = [silent]
                row.followingHashtags = [tag]
                try context.save()
                return FollowingMigration(owner: owner, rows: [LegacyFollowingRow(row)])
            }
        }
        let journal = FollowingRecoveryJournal(directory: root)
        let capture = try await journal.capture(change(people, "base"))
        try await CloudFollowingStorage.copyInitial(capture, journal: journal, in: store)
        let base = try await journal.verify(capture, in: store)
        let start = Date(timeIntervalSince1970: 86400)
        var buffer = try await FollowingRecoveryBuffer.open(directory: root, verified: base, now: start)
        for day in 1...2 {
            for n in 1...3 {
                let time = start.addingTimeInterval(Double(day * 86400 + n * 120))
                try await buffer.recordAccepted(change(people, "day\(day)x\(n)"), at: time)
                try await buffer.background(at: time)
            }
            let state = await buffer.snapshot()
            try await CloudFollowingStorage.append(state, in: store)
            if day == 1 {
                _ = try await change([newcomer], "new")
                do {
                    try await buffer.prune(required: [], in: store, source: .isolated { $0 })
                    XCTFail("An arriving wipe must block cleanup")
                } catch FollowingMigration.Failure.sourceChanged {}
                _ = try await change(people, "day1x3")
                // Interrupt after the SQLite save but before local history is rewritten.
                let result = try await CloudFollowingStorage.confirmPrune(state, required: [], in: store, source: .isolated { $0 })
                try await CloudFollowingStorage.finishPrune(XCTUnwrap(result), state: state, in: store)
                buffer = try await FollowingRecoveryBuffer.open(directory: root, verified: state.current.revision)
            } else {
                try await buffer.prune(required: [base.id], in: store, source: .isolated { $0 })
                let pinned = await buffer.snapshot()
                XCTAssertEqual(pinned.earlier.count, 3)
                XCTAssertEqual(pinned.earlier.first?.revision.id, base.id)
            }
            try await buffer.prune(required: [], in: store, source: .isolated { $0 })
            let trimmed = await buffer.snapshot()
            XCTAssertEqual(trimmed.earlier.count, 2)
            let cold = try await CloudFollowingStorage.startup(owner: owner, event: nil, directory: fresh, in: store)
            XCTAssertEqual(cold, .current(.init(owner: owner, revisionID: state.current.revision.id,
                people: try state.current.revision.unpack(), hashtags: Set(state.current.revision.hashtags))))
        }
        let final = await buffer.snapshot()
        XCTAssertNotNil(final.earlier.first?.parentID)
        _ = try await change([newcomer], "new")
        var wipe = NEvent(content: "{}", kind: .contactList, tags: [NostrTag(["p", newcomer]), NostrTag(["t", "new"])])
        let event = try wipe.sign(keys)
        let decision = try await CloudFollowingStorage.startup(owner: owner, event: event, directory: fresh, in: store)
        guard case .review(let review) = decision else { return XCTFail("Missing review") }
        XCTAssertEqual(review.missing, people)
        XCTAssertEqual(review.hashtags, ["day2x3"])
        let held = try await FollowingRecoveryBuffer.hold(review, directory: fresh)
        let restart = try await CloudFollowingStorage.startup(owner: owner, event: event, directory: fresh, in: store)
        XCTAssertEqual(restart, decision)
        try await held.accept(review, choice: .restore)
        let restored = try await CloudFollowingStorage.startup(owner: owner, event: event, directory: fresh, in: store)
        guard case .finishLocalRestore(_, let list, let tags) = restored else { return XCTFail("Missing restore") }
        XCTAssertEqual(list, people.union([newcomer]))
        XCTAssertEqual(tags, ["new", "day2x3"])
    }
}

#if DEBUG
extension CloudFollowingStorageTests {
    func testPruneRequiresExactServerRecordsAndUnchangedLocalState() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let cold = root.appendingPathComponent("reader")
        try FileManager.default.createDirectory(at: cold, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try open(31, at: root.appendingPathComponent("proof.sqlite"))
        defer { try? close(store) }
        let owner = String(repeating: "a", count: 64)
        let context = store.newBackgroundContext()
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
        let capture = try await journal.capture(change(1))
        try await CloudFollowingStorage.copyInitial(capture, journal: journal, in: store)
        let initial = try await journal.verify(capture, in: store)
        let buffer = try await FollowingRecoveryBuffer.open(directory: root, verified: initial)
        let start = Date(timeIntervalSince1970: 86400 * 40000)
        for n in 2...5 {
            let time = start.addingTimeInterval(Double(n * 120))
            try await buffer.recordAccepted(change(n), at: time)
            try await buffer.background(at: time)
        }
        let state = await buffer.snapshot()
        try await CloudFollowingStorage.append(state, in: store)
        let head = state.current.revision.id
        func payloads() async throws -> [String: Data] {
            let reader = store.newBackgroundContext()
            return try await reader.perform {
                let rows = try reader.fetch(NSFetchRequest<CloudFollowingRevision>(entityName: "CloudFollowingRevision"))
                return Dictionary(uniqueKeysWithValues: try rows.map { (try XCTUnwrap($0.revisionID), try XCTUnwrap($0.payload)) })
            }
        }
        let original = try await payloads()
        XCTAssertEqual(original.count, 5)
        do {
            try await buffer.prune(required: [], in: store, source: .isolated { _ in throw URLError(.notConnectedToInternet) })
            XCTFail("Offline pruning")
        } catch is URLError {}
        let staged = try await payloads()
        XCTAssertEqual(staged.count, 5)
        XCTAssertNotEqual(staged[head.uuidString], original[head.uuidString])
        let waiting = try await CloudFollowingStorage.startup(owner: owner, event: nil, directory: cold, in: store)
        XCTAssertEqual(waiting, .current(.init(owner: owner, revisionID: head,
            people: try state.current.revision.unpack(), hashtags: Set(state.current.revision.hashtags))))
        let retry = try await FollowingRecoveryBuffer.open(directory: root, verified: state.current.revision)
        for fault in 0...5 {
            do {
                try await retry.prune(required: [], in: store, source: .isolated { rows in
                    XCTAssertEqual(rows.count, 6)
                    let list = try XCTUnwrap(rows.first { $0.recordType == "CD_CloudFollowingList" })
                    let marker = try XCTUnwrap(rows.first {
                        $0.recordType == "CD_CloudFollowingRevision" && $0["CD_revisionID"] as? String == head.uuidString
                    })
                    switch fault {
                    case 0: marker["CD_payload"] = original[head.uuidString]
                    case 1: list["CD_revisionID"] = UUID().uuidString
                    case 2: marker["CD_ownerPubkey"] = String(repeating: "f", count: 64)
                    case 3: return rows + [list]
                    case 4: return rows.filter { $0.recordID != list.recordID }
                    default: return rows.filter { $0["CD_revisionID"] as? String != initial.id.uuidString }
                    }
                    return rows
                })
                XCTFail("Unverified cleanup for fault \(fault)")
            } catch FollowingMigration.Failure.sourceChanged {} catch FollowingMigration.Failure.missingSource {}
            let remaining = try await payloads()
            XCTAssertEqual(remaining, staged)
        }
        let review = UUID()
        do {
            try await retry.prune(required: [], in: store, source: .isolated { records in
                try await retry.protect(reviewID: review)
                return records
            })
            XCTFail("A new wipe review must invalidate the in-flight response")
        } catch FollowingMigration.Failure.sourceChanged {}
        let held = await retry.snapshot()
        XCTAssertEqual(held.review?.id, review)
        XCTAssertEqual(held.earlier.count, 4)
        try await retry.resolve(reviewID: review)
        let proof = try await CloudFollowingStorage.confirmPrune(state, required: [], in: store, source: .isolated { $0 })
        _ = try await change(6)
        do {
            try await CloudFollowingStorage.finishPrune(XCTUnwrap(proof), state: state, in: store)
            XCTFail("The legacy account changed during server verification")
        } catch FollowingMigration.Failure.sourceChanged {}
        let unchanged = try await payloads()
        XCTAssertEqual(unchanged, staged)
        _ = try await change(5)
        let writer = FollowingParallelCopy(directory: root, store: store)
        let row = try await change(5).rows[0]
        let report = try await writer.refresh(eligible: [owner: row])
        XCTAssertEqual(report.matched, 1)
        @MainActor final class Eligibility {
            var allowed = true
        }
        let eligibility = await Eligibility()
        do {
            try await writer.maintainHistory(owner: owner, row: row, source: .isolated { $0 }) {
                defer { eligibility.allowed = false }
                return eligibility.allowed
            }
            XCTFail("A pending Guardian review must stop deletion after server confirmation")
        } catch FollowingMigration.Failure.sourceChanged {}
        let preserved = try await payloads()
        XCTAssertEqual(preserved, staged)
        try await writer.maintainHistory(owner: owner, row: row, source: .isolated { Array($0.reversed()) }) { true }
        let saved = try await payloads()
        XCTAssertEqual(Set(saved.keys), Set(state.retainedIDs.map(\.uuidString)))
        XCTAssertEqual(saved[head.uuidString], staged[head.uuidString])
        let reopened = try await FollowingRecoveryBuffer.open(directory: root, verified: state.current.revision)
        let final = await reopened.snapshot()
        XCTAssertEqual(final.earlier.count, 2)
    }
}
#endif

#if DEBUG
extension CloudFollowingStorageTests {
    func testDisposablePruneStagesSevenRecordsWithoutMirroringLegacyAccount() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let run = UUID()
        let (owner, head, local) = try await FollowingRecoveryDrill.merge(run, directory: root, retention: true, beforeFinalPrune: true)
        let state = try XCTUnwrap(FollowingRecoveryBuffer.savedHistory(owner: owner, directory: root))
        let url = root.appendingPathComponent("mirror.sqlite")
        let writer = try open(31, at: url)
        try await CloudFollowingStorage.seedPruneProbe(run, state: state, from: local, in: writer)
        try close(local)
        try await CloudFollowingStorage.attachProbeLegacy(state, directory: root, in: writer)
        let staged = try await CloudFollowingStorage.confirmPrune(state, required: [], in: writer, source: .isolated { records in
            XCTAssertEqual(records.count, 7)
            return records
        })
        XCTAssertNotNil(staged)
        try close(writer)
        let restarted = try open(31, at: url)
        let context = restarted.newBackgroundContext()
        try await context.perform {
            XCTAssertEqual(try context.count(for: CloudAccount.fetchRequest()), 0)
            XCTAssertEqual(try context.count(for: NSFetchRequest<CloudFollowingRevision>(entityName: "CloudFollowingRevision")), 6)
        }
        try await CloudFollowingStorage.attachProbeLegacy(state, directory: root, in: restarted)
        let buffer = try await FollowingRecoveryBuffer.open(directory: root, verified: state.current.revision)
        try await buffer.prune(required: [], in: restarted, source: .isolated { $0 })
        let result = try await CloudFollowingStorage.exportMerge(run, owner: owner, head: head, in: restarted)
        try close(restarted)
        let reader = try open(31, at: url)
        defer { try? close(reader) }
        let verified = try await CloudFollowingStorage.mergeProbe(run, owner: owner, head: head, digest: result.digest, in: reader)
        XCTAssertEqual(verified, .verified)
    }
}
#endif

extension CloudFollowingStorageTests {
    func testParallelCopyMirrorsAcceptedEditsAndDefersLegacyWipe() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try open(31, at: root.appendingPathComponent("parallel.sqlite"))
        defer { try? close(store) }
        let keys = try Keys.newKeys()
        let owner = keys.publicKeyHex
        let people = Set((1...1000).map { String(format: "%064x", $0) })
        let hidden = String(repeating: "b", count: 64)
        let added = String(repeating: "c", count: 64)
        let context = store.newBackgroundContext()
        func save(_ members: Set<String>, _ tag: String) async throws -> (FollowingStore.Snapshot, LegacyFollowingRow) {
            try await context.perform {
                let request = CloudAccount.fetchRequest()
                request.predicate = NSPredicate(format: "publicKey_ == %@", owner)
                let account = try context.fetch(request).first
                    ?? (NSEntityDescription.insertNewObject(forEntityName: "CloudAccount", into: context) as! CloudAccount)
                account.publicKey = owner
                account.followingPubkeys = members
                account.privateFollowingPubkeys = [hidden]
                account.followingHashtags = [tag]
                try context.save()
                return (FollowingStore.Snapshot(account), LegacyFollowingRow(account))
            }
        }
        let original = try await save(people, "original")
        try await context.perform {
            for n in 1...2 {
                let row = NSEntityDescription.insertNewObject(forEntityName: "CloudAccount", into: context) as! CloudAccount
                row.publicKey = String(repeating: String(n), count: 64)
                row.followingPubkeys_ = n == 1 ? nil : "invalid"
            }
            try context.save()
        }
        let copy = FollowingParallelCopy(directory: root, store: store)
        let first = try await copy.refresh()
        XCTAssertEqual(first.matched, 1)
        XCTAssertEqual(first.people, 1000)
        XCTAssertEqual(first.missing, 1)
        XCTAssertEqual(first.deferred, 1)
        let unchanged = try await copy.refresh()
        XCTAssertEqual(unchanged.matched, 1)
        let updated = people.subtracting([try XCTUnwrap(people.min())]).union([added])
        let edit = try await save(updated, "new")
        let source = FollowingMigration(owner: owner, rows: [edit.1])
        try await copy.accepted(source, previous: original.0, origin: .local, at: Date())
        var batch = FollowingPublicationBatch(start: original.0)
        batch.record(from: original.0, to: edit.0)
        var event = NEvent(content: "{}", kind: .contactList, tags: updated.sorted().map { NostrTag(["p", $0]) } + [NostrTag(["t", "new"])])
        let signed = try event.sign(keys)
        try await copy.dispatched(signed, batch: batch, row: edit.1)
        await copy.background()
        let saved = try XCTUnwrap(FollowingRecoveryBuffer.savedHistory(owner: owner, directory: root))
        XCTAssertEqual(saved.earlier.count, 1)
        XCTAssertEqual(saved.current.publications?.first?.eventID, signed.id)
        XCTAssertEqual(try saved.current.revision.unpack(), updated)
        XCTAssertEqual(saved.current.revision.hashtags, ["new"])
        let reopened = FollowingParallelCopy(directory: root, store: store)
        let matched = try await reopened.refresh()
        XCTAssertEqual(matched.matched, 1)
        // A second device joining after multiple revisions must reuse the
        // existing chain without inserting another root or losing hashtags.
        let second = root.appendingPathComponent("second")
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
        let receiver = FollowingParallelCopy(directory: second, store: store)
        let imported = try await receiver.refresh(eligible: [owner: edit.1])
        XCTAssertEqual(imported.matched, 1)
        let received = try XCTUnwrap(FollowingRecoveryBuffer.savedHistory(owner: owner, directory: second))
        XCTAssertEqual(received.current.revision, saved.current.revision)
        XCTAssertEqual(received.earlier.map(\.revision), saved.earlier.map(\.revision))
        let wipe = try await save([added], "new")
        let replacement = FollowingMigration(owner: owner, rows: [wipe.1])
        try await reopened.accepted(replacement, previous: edit.0, origin: .cloud, at: Date())
        let after = try await reopened.refresh()
        XCTAssertEqual(after.matched, 0)
        XCTAssertEqual(after.deferred, 2)
        let reader = store.newBackgroundContext()
        try await reader.perform {
            let heads = try reader.fetch(NSFetchRequest<CloudFollowingList>(entityName: "CloudFollowingList"))
            XCTAssertEqual(heads.compactMap(\.revisionID), [saved.current.revision.id.uuidString])
            XCTAssertEqual(try reader.count(for: NSFetchRequest<CloudFollowingRevision>(entityName: "CloudFollowingRevision")), 2)
            let row = try XCTUnwrap(reader.fetch(CloudAccount.fetchRequest()).first { $0.publicKey == owner })
            XCTAssertEqual(LegacyFollowingRow(row), wipe.1)
        }
    }
}

extension CloudFollowingStorageTests {
    func testProtectedReadRejectsAccountSwitchPrivacyOverlapAndLateWipe() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = try open(31, at: directory.appendingPathComponent("read.sqlite"))
        defer { try? close(store) }
        let owner = String(repeating: "a", count: 64)
        let hidden = String(repeating: "b", count: 64)
        let stranger = String(repeating: "c", count: 64)
        let people = Set((1...1000).map { String(format: "%064x", $0) })
        let context = store.newBackgroundContext()
        let input = try await context.perform {
            let row = CloudAccount(context: context)
            row.publicKey = owner
            row.followingPubkeys = people
            row.privateFollowingPubkeys = [hidden]
            row.followingHashtags = ["swift", "日本語"]
            try context.save()
            return FollowingMigration(owner: owner, rows: [LegacyFollowingRow(row)])
        }
        let journal = FollowingRecoveryJournal(directory: directory)
        let capture = try await journal.capture(input)
        try await CloudFollowingStorage.copyInitial(capture, journal: journal, in: store)
        let decision = try await CloudFollowingStorage.startup(owner: owner, event: nil, directory: directory, in: store)
        let read = try XCTUnwrap(decision.protectedRead)
        XCTAssertEqual(read.revisionID, capture.id)
        XCTAssertEqual(read.people, people)
        XCTAssertEqual(read.hashtags, ["swift", "日本語"])
        try await context.perform {
            let row = try XCTUnwrap(context.fetch(CloudAccount.fetchRequest()).first)
            XCTAssertTrue(read.matches(.init(row)))
            row.publicKey = stranger
            XCTAssertFalse(read.matches(.init(row)))
            row.publicKey = owner
            row.privateFollowingPubkeys = [try XCTUnwrap(people.first)]
            XCTAssertFalse(read.matches(.init(row)))
            row.privateFollowingPubkeys = [hidden]
            row.followingHashtags = ["swift"]
            XCTAssertFalse(read.matches(.init(row)))
            row.followingHashtags = read.hashtags
            row.followingPubkeys = [stranger]
            XCTAssertFalse(read.matches(.init(row)))
            try context.save()
        }
        let changed = try await CloudFollowingStorage.startup(owner: owner, event: nil, directory: directory, in: store)
        XCTAssertNil(changed.protectedRead)
        XCTAssertEqual(read.people, people)
        let retained = try await CloudFollowingStorage.initialRecoveryCopy(owner: owner, id: capture.id, in: store)
        XCTAssertEqual(try retained.unpack(), people)
    }
}

extension CloudFollowingStorageTests {
    func testOfflineFirstCopiesConvergeForReadingOnly() async throws {
        try await exchangeFirstCopies(replacement: false)
    }

    func testOfflineFirstCopyCannotReplaceThousandFollowsWithOne() async throws {
        try await exchangeFirstCopies(replacement: true)
    }

    func testSignedMatchingOriginalsChooseOneWriterAndKeepBothRecoveryCopies() async throws {
        try await exchangeFirstCopies(replacement: false, writable: true)
    }

    private func exchangeFirstCopies(replacement: Bool, writable: Bool = false) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let keys = try Keys.newKeys()
        let owner = keys.publicKeyHex
        let other = String(repeating: "b", count: 64)
        let people = Set((1...1000).map { String(format: "%064x", $0) })
        let tags: Set<String> = ["swift", "日本語"]
        struct Copy {
            let id: UUID
            let bytes: Data
        }
        func seed(_ folder: URL, members: Set<String>) async throws -> Copy {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let store = try open(31, at: folder.appendingPathComponent("device.sqlite"))
            defer { try? close(store) }
            let context = store.newBackgroundContext()
            let source = try await context.perform {
                let row = CloudAccount(context: context)
                row.publicKey = owner
                row.followingPubkeys = members
                row.followingHashtags = tags
                try context.save()
                return FollowingMigration(owner: owner, rows: [LegacyFollowingRow(row)])
            }
            let journal = FollowingRecoveryJournal(directory: folder)
            let capture = try await journal.capture(source)
            try await CloudFollowingStorage.copyInitial(capture, journal: journal, in: store)
            return try await context.perform {
                let request = NSFetchRequest<CloudFollowingRevision>(entityName: "CloudFollowingRevision")
                return Copy(id: capture.id, bytes: try XCTUnwrap(context.fetch(request).first?.payload))
            }
        }

        func deliver(_ copy: Copy, head: Bool, to store: NSPersistentContainer) async throws {
            let context = store.newBackgroundContext()
            try await context.perform {
                if head {
                    let row = CloudFollowingList(context: context)
                    row.ownerPubkey = owner
                    row.revisionID = copy.id.uuidString
                } else {
                    let row = CloudFollowingRevision(context: context)
                    row.ownerPubkey = owner
                    row.revisionID = copy.id.uuidString
                    row.payload = copy.bytes
                }
                try context.save()
            }
        }
        let mac = root.appendingPathComponent("mac")
        let phone = root.appendingPathComponent("phone")
        let a = try await seed(mac, members: people)
        let b = try await seed(phone, members: replacement ? [other] : people)
        XCTAssertNotEqual(a.id, b.id)
        let canonical = a.id.uuidString < b.id.uuidString ? a.id : b.id
        for (folder, incoming, headFirst) in [(mac, b, true), (phone, a, false)] {
            let url = folder.appendingPathComponent("device.sqlite")
            do {
                let store = try open(31, at: url)
                defer { try? close(store) }
                try await deliver(incoming, head: headFirst, to: store)
                let partial = try await CloudFollowingStorage.startup(owner: owner, event: nil, directory: folder, in: store)
                XCTAssertNil(partial.protectedRead)
            }
            // Restart with half an import, then replay both records.
            let store = try open(31, at: url)
            defer { try? close(store) }
            let interrupted = try await CloudFollowingStorage.startup(owner: owner, event: nil, directory: folder, in: store)
            XCTAssertNil(interrupted.protectedRead)
            try await deliver(incoming, head: !headFirst, to: store)
            let complete = try await CloudFollowingStorage.startup(owner: owner, event: nil, directory: folder, in: store)
            if writable {
                let reader = store.newBackgroundContext()
                let row = try await reader.perform {
                    LegacyFollowingRow(try XCTUnwrap(reader.fetch(CloudAccount.fetchRequest()).first))
                }
                let original = try FollowingMigration(owner: owner, rows: [row]).prepare(id: headFirst ? a.id : b.id)
                _ = try await FollowingRecoveryBuffer.open(directory: folder, verified: original)
                let writer = FollowingParallelCopy(directory: folder, store: store)
                var event = NEvent(content: "{}", kind: .contactList, tags:
                    people.sorted().map { NostrTag(["p", $0]) } + tags.sorted().map { NostrTag(["t", $0]) })
                let signed = try event.sign(keys)
                event.signature = nil
                do {
                    _ = try await writer.resolveIncoming(event, row: row) { true }
                    XCTFail("Unsigned list authorized a writer")
                } catch {}
                let aligned = try await writer.resolveIncoming(signed, row: row) { true }
                XCTAssertEqual(aligned, .aligned(canonical))
                let revision = try await writer.stage(.init(added: [other]), owner: owner, base: canonical,
                                                      row: row, promoting: [])
                let result = try await writer.mirror(revision, replacing: row, silent: [])
                try await writer.verify(revision.id, owner: owner, row: result)
                await writer.background()
                let restarted = FollowingParallelCopy(directory: folder, store: store)
                let current = try await restarted.editBase(owner: owner, row: result)
                XCTAssertEqual(current, revision.id)
                try await restarted.verify(revision.id, owner: owner, row: result)
                try await reader.perform {
                    reader.reset()
                    let records = try reader.fetch(NSFetchRequest<CloudFollowingRevision>(entityName: "CloudFollowingRevision"))
                    XCTAssertEqual(records.count, 3)
                    XCTAssertTrue(Set([a.bytes, b.bytes]).isSubset(of: Set(records.compactMap(\.payload))))
                    let heads = try reader.fetch(NSFetchRequest<CloudFollowingList>(entityName: "CloudFollowingList"))
                    let alias = canonical == a.id ? b.id : a.id
                    XCTAssertEqual(Set(heads.compactMap(\.revisionID)), [alias.uuidString, revision.id.uuidString])
                    let old = try XCTUnwrap(records.first { $0.revisionID == alias.uuidString })
                    old.payload = Data([0])
                    try reader.save()
                }
                do {
                    try await restarted.verify(revision.id, owner: owner, row: result)
                    XCTFail("Changed alias authorized another write")
                } catch is FollowingMigration.Failure {}
                continue
            }
            try await deliver(incoming, head: true, to: store)
            try await deliver(incoming, head: false, to: store)
            let replay = try await CloudFollowingStorage.startup(owner: owner, event: nil, directory: folder, in: store)
            XCTAssertEqual(complete, replay)
            if replacement {
                XCTAssertEqual(replay, .conflict)
            } else {
                XCTAssertEqual(replay, .equivalentRoots(.init(owner: owner, revisionID: canonical,
                                                             people: people, hashtags: tags),
                                                        aliases: Set([a.id, b.id]).subtracting([canonical])))
            }
            let context = store.newBackgroundContext()
            try await context.perform {
                let request = NSFetchRequest<CloudFollowingRevision>(entityName: "CloudFollowingRevision")
                let records = try context.fetch(request)
                XCTAssertEqual(records.count, 3)
                XCTAssertEqual(Set(records.compactMap(\.payload)), [a.bytes, b.bytes])
                let row = try XCTUnwrap(context.fetch(CloudAccount.fetchRequest()).first)
                XCTAssertEqual(row.followingPubkeys, replacement && !headFirst ? [other] : people)
                if let read = replay.protectedRead {
                    // Simulate changes between the pinned read and consuming its result.
                    row.publicKey = other
                    XCTAssertFalse(read.matches(.init(row)))
                    row.publicKey = owner
                    row.followingHashtags = ["changed"]
                    XCTAssertFalse(read.matches(.init(row)))
                    try context.save()
                }
            }
            let changed = try await CloudFollowingStorage.startup(owner: owner, event: nil, directory: folder, in: store)
            XCTAssertNil(changed.protectedRead)
        }
    }
}

#if DEBUG
extension CloudFollowingStorageTests {
    func testReadComparisonNeverCreatesAMissingStore() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        do {
            _ = try await CloudFollowingStorage.compareLocalReads(directory: root)
            XCTFail("Expected a missing store")
        } catch FollowingMigration.Failure.missingSource {}
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }

    func testReadComparisonSeparatesDuplicatesMissingAndConflictingAccountsWithoutRepair() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("NosturCloud.sqlite")
        let person = String(repeating: "a", count: 64)
        let hidden = String(repeating: "b", count: 64)
        let owners = (1...8).map { String(format: "%064x", $0) }
        let store = try open(31, at: url)
        let context = store.newBackgroundContext()
        let sources = try await context.perform {
            let accounts = (owners + [GUEST_ACCOUNT_PUBKEY]).map { key in
                let account = CloudAccount(context: context)
                account.publicKey = key
                account.followingPubkeys = key == owners[0] ? [] : [person]
                if key == owners[7] { account.followingPubkeys_ = nil }
                account.privateFollowingPubkeys = [hidden]
                account.followingHashtags = ["swift"]
                return account
            }
            try context.save()
            return accounts.map { FollowingMigration(owner: $0.publicKey, rows: [LegacyFollowingRow($0)]) }
        }
        let journal = FollowingRecoveryJournal(directory: root)
        for source in sources.prefix(6) {
            let capture = try await journal.capture(source)
            try await CloudFollowingStorage.copyInitial(capture, journal: journal, in: store)
        }
        let pending = try await context.perform {
            let rows = try context.fetch(CloudAccount.fetchRequest())
            let byKey = Dictionary(uniqueKeysWithValues: rows.map { ($0.publicKey, $0) })
            let heads = try context.fetch(NSFetchRequest<CloudFollowingList>(entityName: "CloudFollowingList"))
            let duplicate = CloudFollowingList(context: context)
            duplicate.ownerPubkey = owners[1]
            duplicate.revisionID = try XCTUnwrap(heads.first { $0.ownerPubkey == owners[1] }?.revisionID)
            byKey[owners[2]]?.followingPubkeys = [owners[0]]
            byKey[owners[3]]?.followingHashtags = ["other"]
            byKey[owners[4]]?.privateFollowingPubkeys = [person]
            let edited = try XCTUnwrap(byKey[owners[5]])
            edited.followingPubkeys = [person, owners[0]]
            try context.save()
            return (FollowingMigration(owner: edited.publicKey, rows: [LegacyFollowingRow(edited)]),
                    try XCTUnwrap(heads.first { $0.ownerPubkey == owners[5] }?.revisionID.flatMap(UUID.init(uuidString:))))
        }
        let buffer = try await FollowingRecoveryBuffer.open(directory: root, verified: sources[5].prepare(id: pending.1))
        try await buffer.recordAccepted(pending.0)
        try close(store)
        let expected = CloudFollowingStorage.ReadComparison(matched: 1, duplicates: 1, missingLegacy: 1, waiting: 1,
                                                            different: 2, conflicts: 1, pending: 1)
        for _ in 0..<2 {
            let report = try await CloudFollowingStorage.compareLocalReads(directory: root)
            XCTAssertEqual(report, expected)
        }
        let reopened = try open(31, at: url)
        defer { try? close(reopened) }
        let reader = reopened.newBackgroundContext()
        try await reader.perform {
            XCTAssertEqual(try reader.count(for: NSFetchRequest<CloudFollowingList>(entityName: "CloudFollowingList")), 7)
            XCTAssertEqual(try reader.count(for: NSFetchRequest<CloudFollowingRevision>(entityName: "CloudFollowingRevision")), 6)
            let rows = try reader.fetch(CloudAccount.fetchRequest())
            XCTAssertEqual(rows.count, 9)
            XCTAssertNil(rows.first { $0.publicKey == owners[7] }?.followingPubkeys_)
            XCTAssertEqual(rows.first { $0.publicKey == owners[2] }?.followingPubkeys, [owners[0]])
            XCTAssertEqual(rows.first { $0.publicKey == owners[3] }?.followingHashtags, ["other"])
        }
        XCTAssertNotNil(try FollowingRecoveryBuffer.savedHistory(owner: owners[5], directory: root)?.pending)
    }
}
#endif

#if DEBUG
extension CloudFollowingStorageTests {
    func testFreshReaderWaitsAcrossRestartsInBothDeliveryOrders() async throws {
        typealias Storage = CloudFollowingStorage
        for first in [Storage.Arrival.head, .revision] {
            let run = UUID()
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(run.uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: directory) }
            let second: Storage.Arrival = first == .head ? .revision : .head
            for stage in [Storage.Arrival.account, .restart, first, .restart] {
                let report = try await Storage.coldRead(run, arrival: stage, directory: directory)
                XCTAssertEqual(report, .init(waiting: 1))
            }
            for stage in [second, .restart, .restart] {
                let report = try await Storage.coldRead(run, arrival: stage, directory: directory)
                XCTAssertEqual(report, .init(matched: 1))
            }
            for name in ["FollowingEdits-v1", "FollowingRecovery-v1"] {
                XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent(name).path))
            }
            // Preserve SQLite's WAL and shared memory when simulating the
            // separate CloudKit cache. The main database alone is incomplete.
            for suffix in ["", "-wal", "-shm"] {
                let source = directory.appendingPathComponent("NosturCloud.sqlite" + suffix)
                if FileManager.default.fileExists(atPath: source.path) {
                    try FileManager.default.moveItem(at: source, to: directory.appendingPathComponent("Probe.sqlite" + suffix))
                }
            }
            let restored = try await Storage.compareLocalReads(directory: directory, probeCache: true)
            XCTAssertEqual(restored, .init(matched: 1))
        }
    }
}
#endif

#if DEBUG
extension CloudFollowingStorageTests {
    @MainActor
    func testProtectedReadsFollowAccountSwitchAndWaitForEditedRevision() async throws {
        typealias Storage = CloudFollowingStorage
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try open(31, at: root.appendingPathComponent("switch.sqlite"))
        defer { try? close(store) }
        let context = store.viewContext
        let entity = try XCTUnwrap(store.managedObjectModel.entitiesByName["CloudAccount"])
        let first = CloudAccount(entity: entity, insertInto: context)
        let second = CloudAccount(entity: entity, insertInto: context)
        let owner = String(repeating: "a", count: 64)
        let other = String(repeating: "b", count: 64)
        first.publicKey = owner
        second.publicKey = other
        let original = Set((1...1000).map { String(format: "%064x", $0) })
        first.followingPubkeys = original
        second.followingPubkeys = [owner]
        try context.save()
        let journal = FollowingRecoveryJournal(directory: root)
        let cache = FollowingReadCache.shared
        defer { cache.replace([:]) }
        func read(_ active: String) async throws -> Storage.ReadComparison? {
            try await FollowingLiveComparison.evaluate(directory: root, container: store, cache: cache) {
                Storage.ReadInput([first, second], active: active)
            }
        }

        let source = FollowingMigration(owner: owner, rows: [LegacyFollowingRow(first)])
        let capture = try await journal.capture(source)
        try await Storage.copyInitial(capture, journal: journal, in: store)
        let baseline = try await read(owner)
        XCTAssertEqual(baseline, .init(activeMatched: true, matched: 1, waiting: 1))
        let switched = try await read(other)
        XCTAssertEqual(switched, .init(matched: 1, waiting: 1))
        XCTAssertNil(second.followingMembership.revisionID)
        XCTAssertEqual(second.followingMembership.people, [owner])
        let delayed = try await journal.capture(FollowingMigration(owner: other, rows: [LegacyFollowingRow(second)]))
        try await Storage.copyInitial(delayed, journal: journal, in: store)
        let delivered = try await read(other)
        XCTAssertEqual(delivered, .init(activeMatched: true, matched: 2))
        XCTAssertEqual(second.followingMembership.revisionID, delayed.id)
        XCTAssertEqual(first.followingMembership.revisionID, capture.id)

        // Same count, different people. Never keep displaying the removed key.
        let initial = try await journal.verify(capture, in: store)
        let buffer = try await FollowingRecoveryBuffer.open(directory: root, verified: initial)
        let edited = original.subtracting([String(format: "%064x", 1)]).union([other])
        first.followingPubkeys = edited
        XCTAssertNil(first.followingMembership.revisionID)
        XCTAssertEqual(first.followingMembership.people, edited)
        try context.save()
        try await buffer.recordAccepted(FollowingMigration(owner: owner, rows: [LegacyFollowingRow(first)]))
        let grouped = try await read(owner)
        XCTAssertEqual(grouped, .init(matched: 1, pending: 1))
        try await buffer.background()
        let offline = try await read(owner)
        XCTAssertEqual(offline, grouped)
        XCTAssertNil(first.followingMembership.revisionID)
        XCTAssertEqual(second.followingMembership.revisionID, delayed.id)
        let state = await buffer.snapshot()
        try await Storage.append(state, in: store)
        let caughtUp = try await read(owner)
        XCTAssertEqual(caughtUp, .init(activeMatched: true, matched: 2))
        let background = store.newBackgroundContext()
        try await background.perform {
            let row = try XCTUnwrap(CloudAccount.fetchAccount(publicKey: owner, context: background))
            XCTAssertEqual(row.followingMembership.revisionID, state.current.revision.id)
            XCTAssertEqual(row.followingMembership.people, edited)
        }
    }

    @MainActor
    func testLiveComparisonUsesAppSnapshotAndDiscardsStaleResults() async throws {
        typealias Storage = CloudFollowingStorage
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try open(31, at: root.appendingPathComponent("live.sqlite"))
        defer { try? close(store) }
        let context = store.viewContext
        let owner = String(repeating: "a", count: 64)
        let other = String(repeating: "b", count: 64)
        let person = String(repeating: "c", count: 64)
        let entity = try XCTUnwrap(store.managedObjectModel.entitiesByName["CloudAccount"])
        let account = CloudAccount(entity: entity, insertInto: context)
        account.publicKey = owner
        account.followingPubkeys = [person]
        account.followingHashtags = ["swift"]
        let missing = CloudAccount(entity: entity, insertInto: context)
        missing.publicKey = other
        missing.followingPubkeys_ = nil
        try context.save()
        let journal = FollowingRecoveryJournal(directory: root)
        let source = FollowingMigration(owner: owner, rows: [LegacyFollowingRow(account)])
        let capture = try await journal.capture(source)
        try await Storage.copyInitial(capture, journal: journal, in: store)
        let rows = [account, missing]
        let cache = FollowingReadCache()
        func read() async throws -> Storage.ReadComparison? {
            try await FollowingLiveComparison.evaluate(directory: root, container: store, cache: cache) {
                Storage.ReadInput(rows, active: owner)
            }
        }
        let baseline = try await read()
        XCTAssertEqual(baseline, .init(activeMatched: true, matched: 1, missingLegacy: 1))
        XCTAssertEqual(cache.resolve(account).revisionID, capture.id)
        XCTAssertNil(cache.resolve(missing).revisionID)
        let background = store.newBackgroundContext()
        try await background.perform {
            let row = try XCTUnwrap(CloudAccount.fetchAccount(publicKey: owner, context: background))
            let value = cache.resolve(row)
            XCTAssertEqual(value.revisionID, capture.id)
            XCTAssertEqual(value.people, row.toStruct().followingPubkeys)
            XCTAssertEqual(value.hashtags, row.toStruct().followingHashtags)
            XCTAssertEqual(value.feedAuthors, [person, owner])
        }
        // Imported fields bypass the convenience setters, including the
        // private overlap check. Rollback must also restore both caches.
        account.followingPubkeys_ = other
        XCTAssertNil(cache.resolve(account).revisionID)
        XCTAssertEqual(cache.resolve(account).people, [other])
        account.followingPubkeys_ = person
        account.privateFollowingPubkeys = [other]
        XCTAssertEqual(cache.resolve(account).revisionID, capture.id)
        account.privateFollowingPubkeys_ = person
        XCTAssertNil(cache.resolve(account).revisionID)
        XCTAssertEqual(account.privateFollowingPubkeys, [person])
        context.rollback()
        XCTAssertTrue(account.privateFollowingPubkeys.isEmpty)
        XCTAssertEqual(cache.resolve(account).revisionID, capture.id)

        let original = Storage.ReadInput(rows, active: owner)
        // The view context has newer edits than SQLite. Comparing only the
        // two persisted rows would incorrectly report a match.
        account.followingPubkeys = [other]
        XCTAssertNil(cache.resolve(account).revisionID)
        XCTAssertEqual(cache.resolve(account).people, [other])
        let edited = try await read()
        XCTAssertEqual(edited, .init(missingLegacy: 1, different: 1))
        XCTAssertEqual(account.followingPubkeys, [other])
        XCTAssertTrue(context.hasChanges)
        let unsaved = Storage.ReadInput(rows, active: owner)
        context.rollback()
        let switched = Storage.ReadInput(rows, active: other)
        for replacement in [unsaved, switched, nil] {
            var calls = 0
            let stale = try await FollowingLiveComparison.evaluate(directory: root, container: store, cache: cache) {
                calls += 1
                return calls == 1 ? original : replacement
            }
            XCTAssertNil(stale)
            XCTAssertNil(cache.resolve(account).revisionID)
        }
        let stable = try await read()
        XCTAssertEqual(stable, baseline)
        XCTAssertEqual(cache.resolve(account).revisionID, capture.id)
        XCTAssertFalse(context.hasChanges)
        XCTAssertNil(try FollowingRecoveryBuffer.savedHistory(owner: owner, directory: root))
    }

    @MainActor
    func testSignedListAppliesWhenCloudHistoryHasLeftoverRevision() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let second = root.appendingPathComponent("receiver")
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try open(31, at: root.appendingPathComponent("leftover.sqlite"))
        defer { try? close(store) }
        let keys = try Keys.newKeys()
        let owner = keys.publicKeyHex
        let people = Set((1...20).map { String(format: "%064x", $0) })
        let added = String(format: "%064x", 21)
        let context = store.viewContext
        let account = NSEntityDescription.insertNewObject(forEntityName: "CloudAccount", into: context) as! CloudAccount
        account.publicKey = owner
        account.followingPubkeys = people
        try context.save()
        let original = LegacyFollowingRow(account)
        let receiver = FollowingParallelCopy(directory: second, store: store)
        let report = try await receiver.refresh(eligible: [owner: original])
        XCTAssertEqual(report.matched, 1)
        let first = try XCTUnwrap(FollowingRecoveryBuffer.savedHistory(owner: owner, directory: second))
        let leftover = NSEntityDescription.insertNewObject(forEntityName: "CloudFollowingRevision", into: context) as! CloudFollowingRevision
        leftover.ownerPubkey = owner
        leftover.revisionID = UUID().uuidString
        leftover.payload = try context.fetch(NSFetchRequest<CloudFollowingRevision>(entityName: "CloudFollowingRevision")).first?.payload
        try context.save()
        do {
            _ = try await CloudFollowingStorage.reviewHistory(owner: owner, row: original, in: store)
            XCTFail("Leftover revision should make cloud review fail")
        } catch is FollowingMigration.Failure {}
        var same = NEvent(content: "{}", kind: .contactList, tags: people.sorted().map { NostrTag(["p", $0]) })
        let current = try same.sign(keys)
        let ordinary = try await receiver.resolveIncoming(current, row: original, stillCurrent: { true })
        guard case .ordinary = ordinary else { return XCTFail("Matching signed list should clear the hold") }
        let updated = people.union([added])
        account.followingPubkeys = updated
        try context.save()
        let row = LegacyFollowingRow(account)
        var change = NEvent(content: "{}", kind: .contactList, tags: updated.sorted().map { NostrTag(["p", $0]) })
        let event = try change.sign(keys)
        let aligned: FollowingParallelCopy.Incoming
        do { aligned = try await receiver.resolveIncoming(event, row: row, stillCurrent: { true }) }
        catch { return XCTFail("Signed addition failed: \(error)") }
        guard case .aligned = aligned else { return XCTFail("Signed addition should advance local history, got \(aligned)") }
        let saved = try XCTUnwrap(FollowingRecoveryBuffer.savedHistory(owner: owner, directory: second))
        XCTAssertEqual(try (saved.pending?.revision ?? saved.current.revision).unpack(), updated)
        XCTAssertEqual(try first.current.revision.unpack(), people)
        var empty = NEvent(content: "{}", kind: .contactList, tags: [])
        let wipe = try empty.sign(keys)
        account.followingPubkeys = []
        try context.save()
        do {
            _ = try await receiver.resolveIncoming(wipe, row: LegacyFollowingRow(account), stillCurrent: { true })
            XCTFail("A wipe must stay held")
        } catch is FollowingMigration.Failure {}
    }
}
#endif
