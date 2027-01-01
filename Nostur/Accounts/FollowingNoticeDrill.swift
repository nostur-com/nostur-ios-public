#if DEBUG
import UIKit
import CloudKit
import CoreData
import CryptoKit
import NostrEssentials

extension FollowingSyncTestApp {
    // Separate mirrored cache. The legacy row lives only in Legacy.sqlite.
    // The test key signs locally and never enters a keychain or a relay queue.
    @MainActor
    func noticeDrill(_ run: UUID, mode: CloudFollowingStorage.ProbeMode, directory: URL,
                     store: NSPersistentCloudKitContainer, db: CKDatabase, report: (String) -> Void) async throws {
        typealias Storage = CloudFollowingStorage
        typealias Failure = FollowingMigration.Failure
        let key = try Keys(privateKeyHex: Data(SHA256.hash(data: Data(("notice-only-" + run.uuidString).utf8))).hexEncodedString2)
        let owner = key.publicKeyHex
        let fixture = Storage.fixture(run)
        let tags: Set<String> = ["swift", "日本語"]
        let all = try fixture.unpack()
        let root = try FollowingMigration.pack(owner: owner, id: run, people: all, hashtags: tags)
        let removed = Set(all.sorted().prefix(3))
        let left = all.subtracting(removed)
        let silent: Set<String> = [String(repeating: "b", count: 64)]
        let writer = FollowingParallelCopy(directory: directory, store: store)
        let mac = ProcessInfo.processInfo.isMacCatalystApp
        guard mac == (mode != .read) else { throw Failure.wrongAccount }
        #if !targetEnvironment(macCatalyst)
        UIApplication.shared.isIdleTimerDisabled = true
        defer { UIApplication.shared.isIdleTimerDisabled = false }
        #endif

        func signed(_ people: Set<String>, _ time: Int) throws -> NEvent {
            var event = NEvent(content: "{}", kind: .contactList, tags:
                people.sorted().map { NostrTag(["p", $0]) } + tags.sorted().map { NostrTag(["t", $0]) })
            event.createdAt = NTimestamp(timestamp: time)
            return try event.sign(key)
        }
        let removal = try signed(left, 1700000001)
        let restored = try signed(all, 1700000002)
        func attach(_ history: FollowingRecoveryHistory) async throws -> LegacyFollowingRow {
            try await Storage.attachProbeLegacy(history, directory: directory, in: store)
            let context = store.newBackgroundContext()
            return try await context.perform {
                let request = CloudAccount.fetchRequest()
                request.predicate = NSPredicate(format: "publicKey_ == %@", owner)
                let rows = try context.fetch(request)
                guard rows.count == 1, let row = rows.first,
                      row.objectID.persistentStore?.url == directory.appendingPathComponent("Legacy.sqlite"),
                      row.privateFollowingPubkeys == silent else { throw Failure.conflictingRows }
                return LegacyFollowingRow(row)
            }
        }
        func records(delete expected: Set<NSManagedObjectID>? = nil) async throws -> ([NSManagedObjectID], UUID?) {
            let context = store.newBackgroundContext()
            return try await context.perform {
                var objects = [NSManagedObject]()
                var head: UUID?
                for name in ["CloudFollowingList", "CloudFollowingRevision", "CloudTask"] {
                    let request = NSFetchRequest<NSManagedObject>(entityName: name)
                    request.predicate = name == "CloudTask"
                        ? NSPredicate(format: "accountPubkey_ == %@ AND type_ IN %@", owner,
                            [CloudTask.CloudTaskType.followingRemoval.rawValue, CloudTask.CloudTaskType.followingNoticeRead.rawValue])
                        : NSPredicate(format: "ownerPubkey == %@", owner)
                    let rows = try context.fetch(request)
                    if name == "CloudFollowingList" {
                        guard rows.count <= 1 else { throw Failure.conflictingRows }
                        head = (rows.first as? CloudFollowingList)?.revisionID.flatMap(UUID.init(uuidString:))
                    }
                    objects += rows
                }
                let ids = objects.map(\.objectID)
                if let expected {
                    guard Set(ids) == expected, !expected.isEmpty else { throw Failure.sourceChanged }
                    objects.forEach(context.delete)
                    try context.save()
                }
                return (ids, head)
            }
        }
        if mode == .write, try await records().0.isEmpty {
            report("Creating local 1000-person account")
            let row = try await attach(.init(verified: root, at: Date()))
            let journal = FollowingRecoveryJournal(directory: directory)
            let capture = try await journal.capture(.init(owner: owner, rows: [row]))
            try await Storage.copyInitial(capture, journal: journal, in: store)
            report("Checking signed removal against protected list")
            guard let base = try await writer.editBase(owner: owner, row: row) else { throw Failure.missingSource }
            let decision = try await writer.prepareReview(owner: owner, base: base, row: row, event: removal,
                missing: removed, choice: .remove, automaticAfter: signed(all, 1700000000))
            let revision = try await writer.commitReview(decision, owner: owner)
            let mirrored = try await writer.mirror(revision, replacing: row, silent: silent)
            try await writer.verify(revision.id, owner: owner, row: mirrored)
            try await writer.appendReviewed(owner: owner, revision: revision.id)
            report("Saved 997 follows and an unread notice for 3")
        }
        var didRestore = false
        for attempt in 0..<900 {
            let (ids, head) = try await records()
            if attempt.isMultiple(of: 10) { report("Synced rows \(ids.count) · \(attempt * 2)s") }
            if !mac && didRestore && ids.isEmpty { report("iPhone confirmed deletion"); return }
            if let head, ids.count >= 4,
               let history = try? await Storage.editHistory(owner: owner, head: head, in: store),
               history.earlier.first?.revision.packedKeys == root.packedKeys,
               Set(history.current.revision.hashtags) == tags {
                let notices = try await FollowingRemovalReceipt.notices(owner: owner, in: store)
                if let group = try FollowingRemovalGroup.detail(owner: owner, eventIDs: [removal.id], notices: notices),
                   Set(group.people) == removed, notices.count == 1, notices.first?.receipt.automaticAt != nil {
                    if !mac && !didRestore && history.earlier.count == 1 && history.current.revision.packedKeys == (try? FollowingMigration.pack(owner: owner, id: head, people: left, hashtags: tags).packedKeys) {
                        report("iPhone verified 997 follows and detail for 3 · unread \(group.unread.count)")
                        if !group.unread.isEmpty { try await FollowingNoticeID.markRead(group.unread, in: store) }
                        let row = try await attach(history)
                        let start = FollowingStore.Snapshot(key: owner, people: left, silent: silent, hashtags: tags)
                        let missing = group.missing(from: start)
                        guard missing == removed, try await writer.validates(group),
                              try await writer.editBase(owner: owner, row: row) == head else { throw Failure.sourceChanged }
                        let revision = try await writer.stage(.init(added: missing), owner: owner, base: head, row: row, promoting: [])
                        let mirror = try await writer.mirror(revision, replacing: row, silent: silent)
                        try await writer.verify(revision.id, owner: owner, row: mirror)
                        guard try revision.unpack() == all, try restored.verified(logInvalidID: false) else { throw Failure.invalidRevision }
                        var batch = FollowingPublicationBatch(start: start)
                        batch.record(from: start, to: .init(key: owner, people: all, silent: silent, hashtags: tags))
                        try await writer.dispatched(restored, batch: batch, row: mirror)
                        await writer.background()
                        didRestore = true
                        report("iPhone marked read and signed 1000 follows locally")
                    }
                    if ids.count == 6, group.unread.isEmpty, history.earlier.count == 2,
                       try history.earlier[1].revision.unpack() == left, try history.current.revision.unpack() == all,
                       history.current.publications?.first?.eventID == restored.id {
                        if !mac {
                            if !didRestore { report("iPhone verified recovered list"); didRestore = true }
                        } else {
                            let mapping = store.recordIDs(for: ids)
                            let cloud = Array(mapping.values)
                            guard cloud.count == 6 else { throw Failure.missingSource }
                            let confirmed = try await db.records(for: cloud)
                            guard cloud.allSatisfy({ id in
                                guard case .success(let record) = confirmed[id] else { return false }
                                return record["CD_ownerPubkey"] as? String == owner || record["CD_accountPubkey_"] as? String == owner
                            }) else { report("Waiting for all 6 server records"); try await Task.sleep(nanoseconds: 3000000000); continue }
                            report("Mac verified read marker, 1000 restored follows, 2 hashtags and signed edit")
                            let file = directory.appendingPathComponent("notice-ids")
                            try NSKeyedArchiver.archivedData(withRootObject: cloud, requiringSecureCoding: true).write(to: file)
                            _ = try await records(delete: Set(ids))
                            report("Deleted 6 disposable rows · verifying server")
                            break
                        }
                    }
                }
            }
            try await Task.sleep(nanoseconds: 2000000000)
        }
        if mac, let data = try? Data(contentsOf: directory.appendingPathComponent("notice-ids")),
           let cloud = try NSKeyedUnarchiver.unarchivedArrayOfObjects(ofClass: CKRecord.ID.self, from: data), cloud.count == 6 {
            for _ in 0..<150 {
                let results = try await db.records(for: cloud)
                if cloud.allSatisfy({ id in
                    guard case .failure(let error) = results[id] else { return false }
                    return (error as? CKError)?.code == .unknownItem
                }) { report("CloudKit confirmed all 6 deleted"); return }
                try await Task.sleep(nanoseconds: 2000000000)
            }
        }
        report("Timed out")
    }
}
#endif
