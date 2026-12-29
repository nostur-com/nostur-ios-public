import CoreData
import CryptoKit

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
        var publications: [FollowingRecoveryHistory.Publication]?
        var merge: FollowingRecoveryHistory.Merge?

        var validFormat: Bool {
            if parentID == nil { return version == 1 && day == nil && stableID == nil && publications == nil && merge == nil }
            guard day != nil else { return false }
            if merge != nil { return version == 4 && publications == nil }
            return version == (publications == nil ? 2 : 3)
        }
    }

    /// Optional retention metadata wraps the original, byte-for-byte immutable
    /// head payload. Never wrap a wrapper. The ordered IDs and exact bytes of
    /// every retained record must match before a reader can cross a gap.
    private struct Retention: Codable {
        let version: Int
        let original: Data
        let ids: [UUID] // oldest first, including the checkpoint itself
        let checksum: Data

        static func digest(ids: [UUID], data: [UUID: Data]) throws -> Data {
            var hash = SHA256()
            for id in ids {
                guard let bytes = data[id] else { throw FollowingMigration.Failure.missingSource }
                hash.update(data: Data(id.uuidString.utf8))
                hash.update(data: Data(SHA256.hash(data: bytes)))
            }
            return Data(hash.finalize())
        }

        static func decode(_ data: Data) throws -> (payload: Payload, retention: Retention?) {
            let decoder = PropertyListDecoder()
            if let payload = try? decoder.decode(Payload.self, from: data) { return (payload, nil) }
            let marker = try decoder.decode(Self.self, from: data)
            let payload = try decoder.decode(Payload.self, from: marker.original)
            guard marker.version == 5, marker.ids.count >= 2, Set(marker.ids).count == marker.ids.count,
                  marker.ids.last == payload.revision.id, marker.ids.dropLast().last == payload.parentID,
                  let stable = payload.stableID, marker.ids.dropLast().contains(stable)
            else { throw FollowingMigration.Failure.invalidRevision }
            return (payload, marker)
        }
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
        guard stored.validFormat, stored.parentID == nil,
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
        var hasCheckpoint = false
        for row in try context.fetch(history) {
            guard let id = row.revisionID.flatMap(UUID.init(uuidString:)), let entry = known[id],
                  result[id] == nil, let data = row.payload else { throw FollowingMigration.Failure.conflictingRows }
            let (payload, marker) = try Retention.decode(data)
            hasCheckpoint = hasCheckpoint || marker != nil
            guard payload.revision == entry.revision, payload.parentID == entry.parentID,
                  payload.stableID == entry.stableID, payload.publications == entry.publications,
                  payload.validFormat, payload.merge == entry.merge, entry.parentID == nil || payload.day == entry.day
            else { throw FollowingMigration.Failure.invalidRevision }
            result[id] = row
        }
        guard let id = head.revisionID.flatMap(UUID.init(uuidString:)), result[id] != nil
        else { throw FollowingMigration.Failure.conflictingRows }
        if hasCheckpoint { _ = try importedChain(owner: owner, head: id, context: context) }
        return (head, result)
    }

    private static func checkLegacy(_ current: FollowingMigration.Revision, in writer: NSManagedObjectContext) throws {
        let request = CloudAccount.fetchRequest()
        request.predicate = NSPredicate(format: "publicKey_ == %@", current.owner)
        let rows = try writer.fetch(request).map(LegacyFollowingRow.init)
        let source = FollowingMigration(owner: current.owner, rows: rows)
        guard try source.prepare(id: current.id) == current else { throw FollowingMigration.Failure.sourceChanged }
    }

    /// Append the groups finalized while offline in one save. Only the newest
    /// trusted state can match the live source. Never replay a stale branch.
    static func append(_ state: FollowingRecoveryHistory, in container: NSPersistentContainer) async throws {
        guard state.pending == nil, state.review == nil else { throw FollowingMigration.Failure.conflictingRows }
        let writer = container.newBackgroundContext()
        try await writer.perform {
            let (head, copies) = try readLineage(state, context: writer)
            let current = state.current.revision
            try checkLegacy(current, in: writer)
            let chain = state.earlier + [state.current]
            guard let start = chain.firstIndex(where: { $0.revision.id.uuidString == head.revisionID }),
                  Set(chain.prefix(start + 1).map { $0.revision.id }) == Set(copies.keys)
            else { throw FollowingMigration.Failure.conflictingRows }
            for entry in chain.dropFirst(start + 1) {
                guard entry.parentID?.uuidString == head.revisionID else { throw FollowingMigration.Failure.conflictingRows }
                let row = NSEntityDescription.insertNewObject(forEntityName: "CloudFollowingRevision", into: writer) as! CloudFollowingRevision
                row.ownerPubkey = current.owner
                row.revisionID = entry.revision.id.uuidString
                row.payload = try PropertyListEncoder().encode(Payload(version: entry.merge != nil ? 4 : (entry.publications == nil ? 2 : 3), revision: entry.revision,
                    parentID: entry.parentID, day: entry.day, stableID: entry.stableID, publications: entry.publications, merge: entry.merge))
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
            try checkLegacy(state.current.revision, in: writer)
            let id = state.current.revision.id
            let chain = try importedChain(owner: state.current.revision.owner, head: id, context: writer)
            let retained = (state.earlier + [state.current]).map(\.revision.id).filter { !obsolete.contains($0) }
            let stored = chain.reversed().map(\.revision.id)
            // A retry after the store save may already have the exact result.
            if stored == retained { return }
            guard stored == (state.earlier + [state.current]).map(\.revision.id),
                  let current = copies[id], let bytes = current.payload
            else { throw FollowingMigration.Failure.sourceChanged }
            let original = try Retention.decode(bytes).retention?.original ?? bytes
            var data = copies.compactMapValues { $0.payload }
            data[id] = original
            let marker = Retention(version: 5, original: original, ids: retained,
                                   checksum: try Retention.digest(ids: retained, data: data))
            current.payload = try PropertyListEncoder().encode(marker)
            for old in obsolete {
                guard let row = copies[old] else { throw FollowingMigration.Failure.missingSource }
                writer.delete(row)
            }
            try writer.save()
        }
        let reader = container.newBackgroundContext()
        try await reader.perform {
            try reader.setQueryGenerationFrom(.current)
            let (head, _) = try readLineage(state, context: reader)
            let current = state.current.revision
            let saved = try importedChain(owner: current.owner, head: current.id, context: reader)
            guard head.revisionID == current.id.uuidString,
                  saved.reversed().map(\.revision.id) == (state.earlier + [state.current]).map(\.revision.id).filter({ !obsolete.contains($0) })
            else { throw FollowingMigration.Failure.sourceChanged }
        }
    }
}

#if DEBUG
import CloudKit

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

extension CloudFollowingStorage {
    /// An assessment of a single pinned store generation. No case grants
    /// permission to sign, publish, mutate legacy rows or advance a head.
    enum StartupDecision: Equatable, Sendable {
        case waiting
        case conflict
        case current(UUID)
        case localEdits(UUID)
        case pendingReview(UUID)
        case reconcile(FollowingRecoveryHistory.Reconciliation)
        case resumeMerge(UUID)
        case resolved(UUID)
        case awaitingRelay(UUID)
        case finishLocalRestore(LegacyFollowingRow, Set<String>, Set<String>)
        case review(StartupReview)
    }

    struct StartupReview: Equatable, Sendable {
        let owner: String
        let revisionID: UUID
        let eventID: String
        let lineage: [FollowingRecoveryHistory.Entry]
        let row: LegacyFollowingRow
        let missing: Set<String>
        let hashtags: Set<String>
    }

    /// The caller supplies the account's existing local storage root. Missing
    /// per-account files are normal on a fresh install. An inaccessible root,
    /// torn capture or damaged history must never imply a fresh install.
    static func startup(owner: String, event: NEvent?, directory: URL,
                        in container: NSPersistentContainer) async throws -> StartupDecision {
        do {
            guard try directory.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true
            else { return .waiting }
            let journal = FollowingRecoveryJournal(directory: directory)
            let verified = try await journal.verifiedCopies(for: owner, startup: true)
            let history = try FollowingRecoveryBuffer.savedHistory(owner: owner, directory: directory)
            return try await assessStartup(owner: owner, event: event, verified: verified, history: history, in: container)
        } catch FollowingMigration.Failure.missingSource {
            return .waiting
        } catch is FollowingMigration.Failure {
            return .conflict
        } catch is DecodingError {
            return .conflict
        }
    }

    /// Walk back to the root or the newest verified retention checkpoint.
    /// Older checkpoints are immutable inputs to the newer one. Their former
    /// ancestors can have been legitimately removed in later rotations.
    private static func importedChain(owner: String, head: UUID, context: NSManagedObjectContext) throws
        -> [History.Entry] {
        let request = NSFetchRequest<CloudFollowingRevision>(entityName: "CloudFollowingRevision")
        request.predicate = NSPredicate(format: "ownerPubkey == %@", owner)
        var records = [UUID: History.Entry]()
        var markers = [UUID: Retention]()
        var bytes = [UUID: Data]()
        for row in try context.fetch(request) {
            guard let data = row.payload else { throw FollowingMigration.Failure.missingSource }
            let (payload, marker) = try Retention.decode(data)
            let copy = payload.revision
            guard copy.owner == owner, copy.id.uuidString == row.revisionID, records[copy.id] == nil,
                  payload.validFormat else { throw FollowingMigration.Failure.invalidRevision }
            records[copy.id] = History.Entry(revision: copy, parentID: payload.parentID,
                day: payload.day ?? 0, stableID: payload.stableID, publications: payload.publications, merge: payload.merge)
            markers[copy.id] = marker
            bytes[copy.id] = data
        }
        var result = [History.Entry]()
        var next: UUID? = head
        var checkpointCount = 0
        while let id = next {
            if let marker = markers[id] {
                bytes[id] = marker.original
                guard try Retention.digest(ids: marker.ids, data: bytes) == marker.checksum else {
                    throw FollowingMigration.Failure.invalidRevision
                }
                for retained in marker.ids.reversed() {
                    guard let entry = records.removeValue(forKey: retained) else { throw FollowingMigration.Failure.missingSource }
                    result.append(entry)
                }
                checkpointCount = marker.ids.count
                break
            }
            guard let entry = records.removeValue(forKey: id) else { throw FollowingMigration.Failure.missingSource }
            if let stable = entry.stableID, records[stable] == nil { throw FollowingMigration.Failure.missingSource }
            result.append(entry)
            next = entry.parentID
        }
        guard records.isEmpty else { throw FollowingMigration.Failure.conflictingRows }
        let ordered = Array(result.reversed())
        try History.validatePublications(ordered, afterCheckpoint: checkpointCount)
        try History.validateMerges(ordered, afterCheckpoint: checkpointCount)
        return result
    }

    /// Pass the latest accepted event and any durable local evidence. A fresh
    /// installation can inspect an unambiguous chain without a receipt.
    static func assessStartup(owner: String, event: NEvent? = nil,
                              verified: [FollowingMigration.Revision] = [],
                              history: FollowingRecoveryHistory? = nil,
                              in container: NSPersistentContainer) async throws -> StartupDecision {
        guard owner.utf8.count == 64, isValidPubkey(owner) else { return .conflict }
        let context = container.newBackgroundContext()
        return try await context.perform {
            try context.setQueryGenerationFrom(.current)
            do {
                let accounts = CloudAccount.fetchRequest()
                accounts.predicate = NSPredicate(format: "publicKey_ == %@", owner)
                accounts.fetchLimit = 2
                let rows = try context.fetch(accounts).map(LegacyFollowingRow.init)
                guard let row = rows.first else { return .waiting }
                guard rows.count == 1 else { return .conflict }
                let legacy = try FollowingMigration(owner: owner, rows: rows).membership()
                let heads = NSFetchRequest<CloudFollowingList>(entityName: "CloudFollowingList")
                heads.predicate = NSPredicate(format: "ownerPubkey == %@", owner)
                heads.fetchLimit = 2
                let lists = try context.fetch(heads)
                guard let head = lists.first else { return .waiting }
                guard lists.count == 1, let id = head.revisionID.flatMap(UUID.init(uuidString:))
                else { return .conflict }

                let request = NSFetchRequest<CloudFollowingRevision>(entityName: "CloudFollowingRevision")
                request.predicate = NSPredicate(format: "ownerPubkey == %@ AND revisionID == %@", owner, id.uuidString)
                request.fetchLimit = 1
                guard try context.fetch(request).first?.payload != nil else { return .waiting }

                let trusted: FollowingMigration.Revision
                let lineage: [History.Entry]
                let earlier: [FollowingMigration.Revision]
                var offline = false
                if let history {
                    let chain = history.earlier + [history.current]
                    guard history.current.revision.owner == owner,
                          verified.allSatisfy({ copy in
                              if let entry = chain.first(where: { $0.revision.id == copy.id }) { return entry.revision == copy }
                              return copy.owner == owner && history.initialID == copy.id
                          }) else { return .conflict }
                    guard let index = chain.firstIndex(where: { $0.revision.id == id }) else {
                        guard history.pending == nil, history.review == nil else { return .conflict }
                        let remote = try importedChain(owner: owner, head: id, context: context)
                        if let tip = remote.first, history.isParent(of: Array(remote.reversed())),
                           try tip.revision.unpack() == legacy.people, tip.revision.hashtags == legacy.hashtags.sorted() {
                            return .resumeMerge(tip.revision.id)
                        }
                        guard let event else { return .waiting }
                        return .reconcile(try history.reconcile(with: Array(remote.reversed()), legacy: legacy, event: event))
                    }
                    let (_, copies) = try readLineage(history, context: context)
                    let expected = Set(chain.prefix(index + 1).map { $0.revision.id })
                    guard Set(copies.keys).isSubset(of: expected) else { return .conflict }
                    guard copies.count == expected.count else { return .waiting }
                    for i in chain.indices where i > index {
                        guard chain[i].parentID == chain[i - 1].revision.id else { return .conflict }
                    }
                    if let review = history.review {
                        guard let binding = review.eventID, let event else { return .pendingReview(review.id) }
                        guard event.id == binding, review.protected == history.current.revision,
                              history.pending == nil, id == review.protected.id else { return .conflict }
                    }
                    lineage = chain
                    earlier = history.earlier.map(\.revision) + verified
                    trusted = history.pending?.revision ?? history.current.revision
                    offline = history.pending != nil || history.current.revision.id != id
                } else {
                    let chain = try importedChain(owner: owner, head: id, context: context)
                    lineage = Array(chain.reversed())
                    guard let copy = chain.first?.revision,
                          verified.allSatisfy({ copy in chain.contains { $0.revision == copy } }) else { return .conflict }
                    if chain.count == 1, try !existingCopy(copy, context: context) { return .conflict }
                    earlier = chain.dropFirst().map(\.revision)
                    trusted = copy
                }

                let people = try trusted.unpack()
                let tags = Set(trusted.hashtags)
                guard trusted.owner == owner, people.isDisjoint(with: legacy.silent),
                      trusted.hashtags == tags.sorted(),
                      tags.allSatisfy({ !$0.isEmpty && $0.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil })
                else { return .conflict }
                if let event {
                    guard event.kind == .contactList, event.publicKey == owner,
                          (try? event.verified(logInvalidID: false)) == true else { return .conflict }
                    let matchesRow = Set(event.pTags()) == legacy.people && Set(event.tTags()) == legacy.hashtags
                    if let merge = lineage.last?.merge, trusted.id == id, merge.eventID == event.id,
                       !matchesRow, legacy.people == people, legacy.hashtags == tags { return .awaitingRelay(id) }
                    if let resolution = history?.resolution, resolution.revisionID == trusted.id,
                       history?.review == nil {
                        if legacy.people == people && legacy.hashtags == tags && matchesRow {
                            return .resolved(trusted.id)
                        }
                        if event.id == resolution.eventID, resolution.choice != .remove {
                            if legacy.people == people && legacy.hashtags == tags { return .awaitingRelay(trusted.id) }
                            // The process may have stopped between the atomic decision and the legacy save.
                            if matchesRow, legacy.people.isSubset(of: people), legacy.hashtags.isSubset(of: tags) {
                                return .finishLocalRestore(row, people, tags)
                            }
                        }
                    }
                    guard matchesRow else { return .conflict }
                }
                if legacy.people == people && legacy.hashtags == tags {
                    return offline ? .localEdits(trusted.id) : .current(id)
                }
                // A stale legacy row must never resurrect an accepted removal.
                guard !offline else { return .conflict }
                let additions = legacy.people.subtracting(people)
                let addedTags = legacy.hashtags.subtracting(tags)
                for previous in earlier {
                    guard try previous.unpack().isDisjoint(with: additions),
                          addedTags.isDisjoint(with: previous.hashtags) else { return .conflict }
                }
                guard let event else { return .waiting }
                let missing = people.subtracting(legacy.people)
                guard !missing.isEmpty else { return .conflict }
                return .review(.init(owner: owner, revisionID: id, eventID: event.id, lineage: lineage, row: row,
                                     missing: missing, hashtags: tags.subtracting(legacy.hashtags)))
            } catch FollowingMigration.Failure.missingSource {
                return .waiting
            } catch is FollowingMigration.Failure {
                return .conflict
            } catch is DecodingError {
                return .conflict
            }
        }
    }
}

#if DEBUG
extension CloudFollowingStorage {
    /// Only disposable, local stores. Use Core Data's default error merge
    /// policy so an intervening write cannot be overwritten by this save.
    static func commitMerge(_ proposal: FollowingRecoveryHistory.Reconciliation,
                            local: FollowingRecoveryHistory, event: NEvent,
                            in container: NSPersistentContainer) async throws -> UUID {
        guard !(container is NSPersistentCloudKitContainer) else { throw FollowingMigration.Failure.invalidRevision }
        let context = container.newBackgroundContext()
        return try await context.perform {
            let (row, head, chain) = try mergeInputs(owner: proposal.owner, context: context)
            let legacy = try FollowingMigration(owner: proposal.owner, rows: [LegacyFollowingRow(row)]).membership()
            guard try local.reconcile(with: chain, legacy: legacy, event: event) == proposal,
                  let parent = chain.last, parent.revision.id == proposal.remote
            else { throw FollowingMigration.Failure.sourceChanged }
            row.followingPubkeys = proposal.people
            row.followingHashtags = proposal.hashtags
            let source = FollowingMigration(owner: proposal.owner, rows: [LegacyFollowingRow(row)])
            let revision = try source.prepare()
            guard try source.membership().silent == proposal.source.silent,
                  try revision.unpack() == proposal.people, revision.hashtags == proposal.hashtags.sorted()
            else { throw FollowingMigration.Failure.privacyConflict }
            let day = max(parent.day, Int(Date().timeIntervalSince1970 / 86400))
            let stable = day > parent.day ? parent.revision.id : (parent.stableID ?? parent.revision.id)
            let merged = History.Entry(revision: revision, parentID: proposal.remote, day: day,
                                       stableID: stable, merge: proposal.evidence)
            try History.validateMerges(chain + [merged], afterCheckpoint: chain.count)
            let record = NSEntityDescription.insertNewObject(forEntityName: "CloudFollowingRevision",
                                                             into: context) as! CloudFollowingRevision
            record.ownerPubkey = proposal.owner
            record.revisionID = revision.id.uuidString
            record.payload = try PropertyListEncoder().encode(Payload(version: 4, revision: revision,
                parentID: proposal.remote, day: day, stableID: stable, merge: proposal.evidence))
            head.revisionID = record.revisionID
            try context.save()
            return revision.id
        }
    }

    private static func mergeInputs(owner: String, context: NSManagedObjectContext) throws
        -> (CloudAccount, CloudFollowingList, [History.Entry]) {
        let accounts = CloudAccount.fetchRequest()
        accounts.predicate = NSPredicate(format: "publicKey_ == %@", owner)
        accounts.fetchLimit = 2
        let rows = try context.fetch(accounts)
        let request = NSFetchRequest<CloudFollowingList>(entityName: "CloudFollowingList")
        request.predicate = NSPredicate(format: "ownerPubkey == %@", owner)
        request.fetchLimit = 2
        let heads = try context.fetch(request)
        guard rows.count == 1, let row = rows.first, heads.count == 1, let head = heads.first,
              let id = head.revisionID.flatMap(UUID.init(uuidString:))
        else { throw FollowingMigration.Failure.conflictingRows }
        let chain = try importedChain(owner: owner, head: id, context: context)
        return (row, head, Array(chain.reversed()))
    }

    /// Reopen independently after the SQLite save. The checksummed file
    /// advances only if the unmodified local branch is a parent of this result.
    static func mergedHistory(id: UUID, local: FollowingRecoveryHistory,
                              in container: NSPersistentContainer) async throws -> FollowingRecoveryHistory {
        guard !(container is NSPersistentCloudKitContainer) else { throw FollowingMigration.Failure.invalidRevision }
        let context = container.newBackgroundContext()
        return try await context.perform {
            try context.setQueryGenerationFrom(.current)
            let owner = local.current.revision.owner
            let (row, _, chain) = try mergeInputs(owner: owner, context: context)
            let expected = try FollowingMigration(owner: owner, rows: [LegacyFollowingRow(row)]).prepare(id: id)
            guard let tip = chain.last, tip.revision == expected, local.isParent(of: chain)
            else { throw FollowingMigration.Failure.sourceChanged }
            return try History(imported: chain)
        }
    }
}
#endif

#if DEBUG
extension CloudFollowingStorage {
    /// Transfer only the three public payloads and the head. The reader
    /// derives the expected sets independently from the random test ID.
    struct MergeProbe: Sendable {
        let owner: String
        let head: UUID
        let payloads: [String: Data]

        var digest: String {
            var hash = SHA256()
            hash.update(data: Data((owner + head.uuidString).utf8))
            for id in payloads.keys.sorted() {
                hash.update(data: Data(id.utf8))
                if let data = payloads[id] { hash.update(data: Data(SHA256.hash(data: data))) }
            }
            return Data(hash.finalize()).hexEncodedString2
        }

        fileprivate func validate(_ run: UUID) throws {
            let base = try CloudFollowingStorage.fixture(run).unpack()
            let removed = Array(base.sorted().prefix(2))
            let added = String(repeating: "c", count: 64)
            guard payloads.count == 3, owner.utf8.count == 64, isValidPubkey(owner),
                  let data = payloads[head.uuidString] else { throw FollowingMigration.Failure.invalidRevision }
            let decoder = PropertyListDecoder()
            if let marker = try Retention.decode(data).retention {
                guard marker.ids.count == 3, Set(marker.ids.map(\.uuidString)) == Set(payloads.keys),
                      marker.ids.first == (try Retention.decode(data)).payload.stableID
                else { throw FollowingMigration.Failure.invalidRevision }
                var bytes = [UUID: Data]()
                for (i, id) in marker.ids.enumerated() {
                    guard let raw = payloads[id.uuidString] else { throw FollowingMigration.Failure.missingSource }
                    let (copy, checkpoint) = try Retention.decode(raw)
                    guard copy.validFormat, copy.version == 2, copy.revision.owner == owner, copy.revision.id == id,
                          copy.day == [2, 3, 3][i], (checkpoint != nil) == (i != 1),
                          try copy.revision.unpack() == base,
                          copy.revision.hashtags == [["day1x3", "day2x2", "day2x3"][i], "日本語"],
                          i == 2 || !marker.ids.contains(copy.parentID ?? id)
                    else { throw FollowingMigration.Failure.invalidRevision }
                    bytes[id] = id == head ? marker.original : raw
                }
                guard try Retention.digest(ids: marker.ids, data: bytes) == marker.checksum
                else { throw FollowingMigration.Failure.invalidRevision }
                return
            }
            let result = try decoder.decode(Payload.self, from: data)
            guard result.version == 4, result.validFormat, result.revision.owner == owner, result.revision.id == head,
                  let merge = result.merge, let parent = result.parentID,
                  let original = payloads[merge.base.uuidString], let branch = payloads[parent.uuidString],
                  try result.revision.unpack() == base.subtracting(removed).union([added]),
                  result.revision.hashtags == ["new", "日本語"] else { throw FollowingMigration.Failure.invalidRevision }
            let root = try decoder.decode(Payload.self, from: original)
            let other = try decoder.decode(Payload.self, from: branch)
            let expected = CloudFollowingStorage.fixture(run, receipt: .init(owner: owner, revisionID: merge.base))
            guard root.validFormat, root.version == 1, root.revision == expected,
                  other.validFormat, other.version == 3, other.parentID == merge.base,
                  other.revision.id == parent, other.revision.owner == owner,
                  try other.revision.unpack() == base.subtracting([removed[1]]),
                  other.revision.hashtags == ["Swift", "new", "日本語"],
                  other.publications?.count == 1, merge.publications.count == 1,
                  merge.publications.first?.edits == .init(added: [added], removed: [removed[0]], unfollowedTags: ["Swift"]),
                  other.publications?.first?.edits == .init(removed: [removed[1]], followedTags: ["new"])
            else { throw FollowingMigration.Failure.invalidRevision }
        }
    }

    private static func probeRows(owner: String, context: NSManagedObjectContext)
        throws -> ([CloudFollowingList], [CloudFollowingRevision]) {
        let heads = NSFetchRequest<CloudFollowingList>(entityName: "CloudFollowingList")
        heads.predicate = NSPredicate(format: "ownerPubkey == %@", owner)
        let records = NSFetchRequest<CloudFollowingRevision>(entityName: "CloudFollowingRevision")
        records.predicate = heads.predicate
        let lists = try context.fetch(heads)
        let revisions = try context.fetch(records)
        guard lists.count <= 1, revisions.count <= 3 else { throw FollowingMigration.Failure.conflictingRows }
        return (lists, revisions)
    }

    static func exportMerge(_ run: UUID, owner: String, head: UUID, in store: NSPersistentContainer) async throws -> MergeProbe {
        let context = store.newBackgroundContext()
        return try await context.perform {
            let (_, _, chain) = try mergeInputs(owner: owner, context: context)
            guard chain.last?.revision.id == head else { throw FollowingMigration.Failure.sourceChanged }
            let (_, revisions) = try probeRows(owner: owner, context: context)
            var bytes = [String: Data]()
            for row in revisions {
                guard let id = row.revisionID, let data = row.payload else { throw FollowingMigration.Failure.invalidRevision }
                bytes[id] = data
            }
            let probe = MergeProbe(owner: owner, head: head, payloads: bytes)
            try probe.validate(run)
            return probe
        }
    }

    static func mergeProbe(_ run: UUID, owner: String, head: UUID, digest: String,
                           write: MergeProbe? = nil, cleanup: Bool = false,
                           in store: NSPersistentContainer) async throws -> ProbeStatus {
        let context = store.newBackgroundContext()
        return try await context.perform {
            let accounts = CloudAccount.fetchRequest()
            accounts.predicate = NSPredicate(format: "publicKey_ == %@", owner)
            guard try context.count(for: accounts) == 0 else { throw FollowingMigration.Failure.conflictingRows }
            let (lists, revisions) = try probeRows(owner: owner, context: context)
            if let write {
                guard !cleanup, lists.isEmpty, revisions.isEmpty, write.owner == owner,
                      write.head == head, write.digest == digest else { throw FollowingMigration.Failure.conflictingRows }
                try write.validate(run)
                let list = NSEntityDescription.insertNewObject(forEntityName: "CloudFollowingList", into: context) as! CloudFollowingList
                list.ownerPubkey = owner
                list.revisionID = head.uuidString
                for (id, data) in write.payloads {
                    let row = NSEntityDescription.insertNewObject(forEntityName: "CloudFollowingRevision", into: context) as! CloudFollowingRevision
                    row.ownerPubkey = owner
                    row.revisionID = id
                    row.payload = data
                }
                try context.save()
                return .waiting
            }
            if lists.isEmpty && revisions.isEmpty { return .absent }
            guard let list = lists.first, revisions.count == 3 else { return .waiting }
            guard list.revisionID == head.uuidString else { throw FollowingMigration.Failure.sourceChanged }
            var bytes = [String: Data]()
            for row in revisions {
                guard let id = row.revisionID, let data = row.payload else { return .waiting }
                bytes[id] = data
            }
            let probe = MergeProbe(owner: owner, head: head, payloads: bytes)
            guard probe.digest == digest else { throw FollowingMigration.Failure.invalidRevision }
            try probe.validate(run)
            _ = try importedChain(owner: owner, head: head, context: context)
            guard cleanup else { return .verified }
            context.delete(list)
            revisions.forEach(context.delete)
            try context.save()
            return .removed
        }
    }
}
#endif

#if DEBUG
extension CloudFollowingStorage {
    static func mergeRecordIDs(owner: String, in store: NSPersistentCloudKitContainer) async throws -> [CKRecord.ID] {
        let context = store.newBackgroundContext()
        let objects = try await context.perform {
            let (lists, rows) = try probeRows(owner: owner, context: context)
            guard lists.count == 1, rows.count == 3 else { throw FollowingMigration.Failure.missingSource }
            return lists.map(\.objectID) + rows.map(\.objectID)
        }
        let mapping = store.recordIDs(for: objects)
        let ids = objects.compactMap { mapping[$0] }
        guard Set(ids).count == 4 else { throw FollowingMigration.Failure.missingSource }
        return ids
    }

    static func verifyServerMerge(_ run: UUID, owner: String, head: UUID, digest: String,
                                  ids: [CKRecord.ID], database: CKDatabase, deleted: Bool) async throws -> Bool {
        guard ids.count == 4 else { throw FollowingMigration.Failure.missingSource }
        let records = try await database.records(for: ids)
        var payloads = [String: Data]()
        for (index, id) in ids.enumerated() {
            guard let result = records[id] else { return false }
            switch result {
            case .failure(let error):
                if deleted, (error as? CKError)?.code == .unknownItem { continue }
                throw error
            case .success(let record):
                guard !deleted else { return false }
                guard record.recordType == (index == 0 ? "CD_CloudFollowingList" : "CD_CloudFollowingRevision"),
                      record["CD_ownerPubkey"] as? String == owner,
                      let revision = record["CD_revisionID"] as? String else { throw FollowingMigration.Failure.invalidRevision }
                if index == 0 {
                    guard revision == head.uuidString else { throw FollowingMigration.Failure.sourceChanged }
                } else {
                    guard let data = record["CD_payload"] as? Data else { throw FollowingMigration.Failure.invalidRevision }
                    payloads[revision] = data
                }
            }
        }
        if deleted { return true }
        let proof = MergeProbe(owner: owner, head: head, payloads: payloads)
        try proof.validate(run)
        return proof.digest == digest
    }
}
#endif
