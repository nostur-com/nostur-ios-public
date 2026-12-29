import CoreData

@objc(CloudFollowingList)
final class CloudFollowingList: NSManagedObject {
    @NSManaged var ownerPubkey: String?
    @NSManaged var revisionID: String?
}

@objc(CloudFollowingRevision)
final class CloudFollowingRevision: NSManagedObject {
    @NSManaged var ownerPubkey: String?
    @NSManaged var revisionID: String?
    @NSManaged var payload: Data?
}

/// The first-copy path is separate from grouped, accepted edits. Never advance an existing head from an unversioned
/// legacy snapshot. A different head requires reconciliation with its history.
enum CloudFollowingStorage {
    private struct Payload: Codable {
        let version: Int
        let revision: FollowingMigration.Revision
        var parentID: UUID?
        var day: Int?
        var stableID: UUID?
    }

    private static func checkSource(_ capture: FollowingRecoveryJournal.Capture,
                                    revision: FollowingMigration.Revision,
                                    context: NSManagedObjectContext) throws {
        let source = capture.source
        let request = CloudAccount.fetchRequest()
        request.predicate = NSPredicate(format: "publicKey_ == %@", source.owner)
        let rows = try context.fetch(request).map(LegacyFollowingRow.init)
        try source.verify(revision, expectedID: capture.id,
                          current: FollowingMigration(owner: source.owner, rows: rows))
    }

    private static func existingCopy(_ revision: FollowingMigration.Revision,
                                     context: NSManagedObjectContext, receiving: Bool = false) throws -> Bool {
        let heads = NSFetchRequest<CloudFollowingList>(entityName: "CloudFollowingList")
        heads.predicate = NSPredicate(format: "ownerPubkey == %@", revision.owner)
        let history = NSFetchRequest<CloudFollowingRevision>(entityName: "CloudFollowingRevision")
        history.predicate = NSPredicate(format: "ownerPubkey == %@ OR revisionID == %@", revision.owner, revision.id.uuidString)
        // Detect a second candidate without loading unbounded history.
        heads.fetchLimit = 2
        history.fetchLimit = 2
        let lists = try context.fetch(heads)
        let copies = try context.fetch(history)
        if copies.isEmpty && (lists.isEmpty || receiving) { return false }
        guard lists.count == 1, copies.count == 1,
              lists.first?.revisionID == revision.id.uuidString,
              copies.first?.revisionID == revision.id.uuidString,
              copies.first?.ownerPubkey == revision.owner,
              let data = copies.first?.payload else { throw FollowingMigration.Failure.conflictingRows }
        let stored = try PropertyListDecoder().decode(Payload.self, from: data)
        guard stored.version == 1, stored.parentID == nil, stored.stableID == nil,
              stored.revision == revision else { throw FollowingMigration.Failure.invalidRevision }
        return true
    }

    /// Receiving-device check for the initial copy. Never create a competing
    /// revision while waiting for the head, payload or legacy account to arrive.
    /// A match alone does not establish which device wrote these records.
    static func verifyInitialImport(owner: String, in container: NSPersistentContainer) async throws -> UUID? {
        guard owner.utf8.count == 64, isValidPubkey(owner) else { throw FollowingMigration.Failure.wrongAccount }
        let reader = container.newBackgroundContext()
        return try await reader.perform {
            try reader.setQueryGenerationFrom(.current)
            let request = NSFetchRequest<CloudFollowingList>(entityName: "CloudFollowingList")
            request.predicate = NSPredicate(format: "ownerPubkey == %@", owner)
            request.fetchLimit = 2
            let heads = try reader.fetch(request)
            guard !heads.isEmpty else { return nil }
            guard heads.count == 1 else { throw FollowingMigration.Failure.conflictingRows }
            guard let id = heads.first?.revisionID.flatMap(UUID.init(uuidString:))
            else { throw FollowingMigration.Failure.invalidRevision }

            let accounts = CloudAccount.fetchRequest()
            accounts.predicate = NSPredicate(format: "publicKey_ == %@", owner)
            let rows = try reader.fetch(accounts).map(LegacyFollowingRow.init)
            guard !rows.isEmpty else { return nil }
            let revision = try FollowingMigration(owner: owner, rows: rows).prepare(id: id)
            guard try existingCopy(revision, context: reader, receiving: true) else { return nil }
            return id
        }
    }

    private static func insertInitial(_ revision: FollowingMigration.Revision, context writer: NSManagedObjectContext) throws {
        if try existingCopy(revision, context: writer) { return }
        let payload = try PropertyListEncoder().encode(Payload(version: 1, revision: revision))
        let history = NSEntityDescription.insertNewObject(forEntityName: "CloudFollowingRevision", into: writer) as! CloudFollowingRevision
        history.ownerPubkey = revision.owner
        history.revisionID = revision.id.uuidString
        history.payload = payload
        let head = NSEntityDescription.insertNewObject(forEntityName: "CloudFollowingList", into: writer) as! CloudFollowingList
        head.ownerPubkey = revision.owner
        head.revisionID = revision.id.uuidString
        try writer.save()
    }

    /// Reopen a known initial revision independently of the legacy row.
    /// No implicit selection between branches, and no authority to publish.
    static func initialRecoveryCopy(owner: String, id: UUID, in container: NSPersistentContainer) async throws -> FollowingMigration.Revision {
        guard isValidPubkey(owner) else { throw FollowingMigration.Failure.wrongAccount }
        let context = container.newBackgroundContext()
        return try await context.perform {
            try context.setQueryGenerationFrom(.current)
            let request = NSFetchRequest<CloudFollowingRevision>(entityName: "CloudFollowingRevision")
            request.predicate = NSPredicate(format: "ownerPubkey == %@ AND revisionID == %@", owner, id.uuidString)
            request.fetchLimit = 1
            guard let data = try context.fetch(request).first?.payload else { throw FollowingMigration.Failure.missingSource }
            let copy = try PropertyListDecoder().decode(Payload.self, from: data).revision
            guard copy.owner == owner, copy.id == id, try existingCopy(copy, context: context)
            else { throw FollowingMigration.Failure.invalidRevision }
            _ = try copy.unpack()
            return copy
        }
    }

    /// The caller supplies a model 31 store. No startup hook until mixed-version
    /// imports and the independent-device restore have been verified.
    static func copyInitial(_ capture: FollowingRecoveryJournal.Capture, journal: FollowingRecoveryJournal,
                            in container: NSPersistentContainer) async throws {
        _ = try await journal.stage(capture)
        let revision = try await journal.verify(capture, in: container)
        let writer = container.newBackgroundContext()
        try await writer.perform {
            guard let model = writer.persistentStoreCoordinator?.managedObjectModel,
                  model.entitiesByName["CloudFollowingList"] != nil,
                  model.entitiesByName["CloudFollowingRevision"] != nil else {
                throw FollowingMigration.Failure.invalidRevision
            }
            try checkSource(capture, revision: revision, context: writer)
            try insertInitial(revision, context: writer)
        }
        let reader = container.newBackgroundContext()
        try await reader.perform {
            try checkSource(capture, revision: revision, context: reader)
            guard try existingCopy(revision, context: reader) else { throw FollowingMigration.Failure.invalidRevision }
        }
    }
}

extension CloudFollowingStorage {
    private typealias History = FollowingRecoveryHistory

    /// Unknown revisions include possible offline branches. Refuse to move
    /// the head or collect anything until those branches are reconciled.
    private static func readLineage(_ state: History, context: NSManagedObjectContext) throws
        -> (CloudFollowingList, [UUID: CloudFollowingRevision]) {
        let owner = state.current.revision.owner
        let heads = NSFetchRequest<CloudFollowingList>(entityName: "CloudFollowingList")
        heads.predicate = NSPredicate(format: "ownerPubkey == %@", owner)
        heads.fetchLimit = 2
        let lists = try context.fetch(heads)
        guard lists.count == 1, let head = lists.first else { throw FollowingMigration.Failure.conflictingRows }
        let history = NSFetchRequest<CloudFollowingRevision>(entityName: "CloudFollowingRevision")
        history.predicate = heads.predicate
        var known = [UUID: History.Entry]()
        for entry in state.earlier + [state.current] {
            guard entry.revision.owner == owner, known.updateValue(entry, forKey: entry.revision.id) == nil
            else { throw FollowingMigration.Failure.invalidRevision }
        }
        var result = [UUID: CloudFollowingRevision]()
        for row in try context.fetch(history) {
            guard let id = row.revisionID.flatMap(UUID.init(uuidString:)), let entry = known[id],
                  result[id] == nil, let data = row.payload else { throw FollowingMigration.Failure.conflictingRows }
            let payload = try PropertyListDecoder().decode(Payload.self, from: data)
            guard payload.revision == entry.revision, payload.parentID == entry.parentID,
                  payload.stableID == entry.stableID,
                  entry.parentID == nil ? payload.version == 1 : (payload.version == 2 && payload.day == entry.day)
            else { throw FollowingMigration.Failure.invalidRevision }
            result[id] = row
        }
        guard let id = head.revisionID.flatMap(UUID.init(uuidString:)), result[id] != nil
        else { throw FollowingMigration.Failure.conflictingRows }
        return (head, result)
    }

    /// Append the groups finalized while offline in one save. Only the newest
    /// trusted state can match the live source. Never replay a stale branch.
    static func append(_ state: FollowingRecoveryHistory, in container: NSPersistentContainer) async throws {
        guard state.pending == nil, state.review == nil else { throw FollowingMigration.Failure.conflictingRows }
        let writer = container.newBackgroundContext()
        try await writer.perform {
            let (head, copies) = try readLineage(state, context: writer)
            let current = state.current.revision
            let request = CloudAccount.fetchRequest()
            request.predicate = NSPredicate(format: "publicKey_ == %@", current.owner)
            let rows = try writer.fetch(request).map(LegacyFollowingRow.init)
            let source = FollowingMigration(owner: current.owner, rows: rows)
            guard try source.prepare(id: current.id) == current else { throw FollowingMigration.Failure.sourceChanged }
            let chain = state.earlier + [state.current]
            guard let start = chain.firstIndex(where: { $0.revision.id.uuidString == head.revisionID }),
                  Set(chain.prefix(start + 1).map { $0.revision.id }) == Set(copies.keys)
            else { throw FollowingMigration.Failure.conflictingRows }
            for entry in chain.dropFirst(start + 1) {
                guard entry.parentID?.uuidString == head.revisionID else { throw FollowingMigration.Failure.conflictingRows }
                let row = NSEntityDescription.insertNewObject(forEntityName: "CloudFollowingRevision", into: writer) as! CloudFollowingRevision
                row.ownerPubkey = current.owner
                row.revisionID = entry.revision.id.uuidString
                row.payload = try PropertyListEncoder().encode(Payload(version: 2, revision: entry.revision,
                    parentID: entry.parentID, day: entry.day, stableID: entry.stableID))
                head.revisionID = row.revisionID
            }
            if writer.hasChanges { try writer.save() }
        }
        let reader = container.newBackgroundContext()
        try await reader.perform {
            let (head, copies) = try readLineage(state, context: reader)
            guard head.revisionID == state.current.revision.id.uuidString,
                  copies.count == state.earlier.count + 1 else { throw FollowingMigration.Failure.invalidRevision }
        }
    }

    /// Only call with independently confirmed server evidence. A plain Core
    /// Data save, account flag, or successful export notification is insufficient.
    static func prune(_ state: FollowingRecoveryHistory, confirmed: Set<UUID>, required: Set<UUID>,
                      in container: NSPersistentContainer) async throws {
        let obsolete = state.removableIDs(confirmed: confirmed, required: required)
        guard !obsolete.isEmpty else { return }
        let writer = container.newBackgroundContext()
        try await writer.perform {
            let (head, copies) = try readLineage(state, context: writer)
            guard head.revisionID == state.current.revision.id.uuidString,
                  state.retainedIDs.isSubset(of: copies.keys) else { throw FollowingMigration.Failure.conflictingRows }
            for id in obsolete {
                if let row = copies[id] { writer.delete(row) }
            }
            if writer.hasChanges { try writer.save() }
        }
    }
}

#if DEBUG
import CloudKit
import CryptoKit

extension CloudFollowingStorage {
    enum ProbeMode: String { case write, read, cleanup }
    enum ProbeStatus: String { case absent, waiting, verified, removed }

    /// The receipt carries only the disposable public identity and the
    /// migration's random revision ID. Never accept caller-supplied membership.
    struct ProbeReceipt: Sendable {
        let owner: String
        let revisionID: UUID
    }

    /// Both devices derive the same synthetic membership independently.
    static func fixture(_ run: UUID, receipt: ProbeReceipt? = nil) -> FollowingMigration.Revision {
        let prefix = "nostur-following-probe-v1-" + run.uuidString
        func key(_ suffix: String) -> Data { Data(SHA256.hash(data: Data((prefix + suffix).utf8))) }
        let keys = (0..<1000).map { key("-\($0)") }.sorted { $0.lexicographicallyPrecedes($1) }
        return .init(id: receipt?.revisionID ?? run, owner: receipt?.owner ?? key("-owner").hexEncodedString2,
                     packedKeys: keys.reduce(into: Data()) { $0.append($1) }, hashtags: ["Swift", "日本語"])
    }

    /// Look up only the two mirrored IDs for this run. No database scans.
    static func probeRecordIDs(_ run: UUID, receipt: ProbeReceipt? = nil, in container: NSPersistentCloudKitContainer) async throws -> [CKRecord.ID] {
        let expected = fixture(run, receipt: receipt)
        let context = container.newBackgroundContext()
        let ids = try await context.perform {
            guard try existingCopy(expected, context: context) else { throw FollowingMigration.Failure.missingSource }
            return try ["CloudFollowingList", "CloudFollowingRevision"].map { name in
                let request = NSFetchRequest<NSManagedObjectID>(entityName: name)
                request.resultType = .managedObjectIDResultType
                request.predicate = NSPredicate(format: "ownerPubkey == %@ AND revisionID == %@", expected.owner, expected.id.uuidString)
                guard let id = try context.fetch(request).first else { throw FollowingMigration.Failure.missingSource }
                return id
            }
        }
        let mapping = container.recordIDs(for: ids)
        guard mapping.count == 2 else { throw FollowingMigration.Failure.missingSource }
        return ids.compactMap { mapping[$0] }
    }

    static func serverMatches(_ run: UUID, receipt: ProbeReceipt? = nil, ids: [CKRecord.ID], database: CKDatabase, deleted: Bool) async throws -> Bool {
        guard ids.count == 2 else { throw FollowingMigration.Failure.missingSource }
        let expected = fixture(run, receipt: receipt)
        let records = try await database.records(for: ids)
        for (index, id) in ids.enumerated() {
            guard let result = records[id] else { return false }
            switch result {
            case .failure(let error):
                if deleted, (error as? CKError)?.code == .unknownItem { continue }
                throw error
            case .success(let record):
                guard !deleted else { return false }
                guard record.recordType == (index == 0 ? "CD_CloudFollowingList" : "CD_CloudFollowingRevision"),
                      record["CD_revisionID"] as? String == expected.id.uuidString,
                      record["CD_ownerPubkey"] as? String == expected.owner else {
                    throw FollowingMigration.Failure.invalidRevision
                }
                if index == 1 {
                    guard let data = record["CD_payload"] as? Data else { throw FollowingMigration.Failure.invalidRevision }
                    let payload = try PropertyListDecoder().decode(Payload.self, from: data)
                    guard payload.version == 1, payload.revision == expected, payload.parentID == nil,
                          payload.stableID == nil else { throw FollowingMigration.Failure.invalidRevision }
                }
            }
        }
        return true
    }

    static func probe(_ run: UUID, receipt: ProbeReceipt? = nil, migrated: FollowingMigration.Revision? = nil, mode: ProbeMode, in container: NSPersistentContainer) async throws -> ProbeStatus {
        let revision = fixture(run, receipt: receipt)
        let context = container.newBackgroundContext()
        try await context.perform {
            let accounts = CloudAccount.fetchRequest()
            accounts.predicate = NSPredicate(format: "publicKey_ == %@", revision.owner)
            guard try context.count(for: accounts) == 0 else { throw FollowingMigration.Failure.conflictingRows }
            if mode == .write {
                if (receipt != nil || migrated != nil), migrated != revision { throw FollowingMigration.Failure.invalidRevision }
                try insertInitial(migrated ?? revision, context: context)
            }
        }
        let reader = container.newBackgroundContext()
        return try await reader.perform {
            try reader.setQueryGenerationFrom(.current)
            // Either half of the pair may arrive first. Never write on a read.
            let heads = NSFetchRequest<CloudFollowingList>(entityName: "CloudFollowingList")
            let copies = NSFetchRequest<CloudFollowingRevision>(entityName: "CloudFollowingRevision")
            heads.predicate = NSPredicate(format: "ownerPubkey == %@", revision.owner)
            copies.predicate = heads.predicate
            let head = try reader.fetch(heads).first
            let copy = try reader.fetch(copies).first
            if head == nil && copy == nil { return .absent }
            guard let head, let copy else { return .waiting }
            guard try existingCopy(revision, context: reader) else { return .waiting }
            if mode == .cleanup {
                reader.delete(head)
                reader.delete(copy)
                try reader.save()
                return .removed
            }
            return .verified
        }
    }
}
#endif
