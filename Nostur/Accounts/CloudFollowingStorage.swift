import CoreData
import CloudKit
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
        // Old rows may arrive before their deletions. Account for only
        // these exact bytes, without keeping any obsolete membership.
        let retiring: [UUID: Data]?
        let checksum: Data

        static func digest(ids: [UUID], data: [UUID: Data], retiring: [UUID: Data]? = nil) throws -> Data {
            var hash = SHA256()
            for id in ids {
                guard let bytes = data[id] else { throw FollowingMigration.Failure.missingSource }
                hash.update(data: Data(id.uuidString.utf8))
                hash.update(data: Data(SHA256.hash(data: bytes)))
            }
            if let retiring {
                hash.update(data: Data("retiring".utf8))
                for (id, digest) in retiring.sorted(by: { $0.key.uuidString < $1.key.uuidString }) {
                    hash.update(data: Data(id.uuidString.utf8))
                    hash.update(data: digest)
                }
            }
            return Data(hash.finalize())
        }

        static func decode(_ data: Data) throws -> (payload: Payload, retention: Retention?) {
            let decoder = PropertyListDecoder()
            if let payload = try? decoder.decode(Payload.self, from: data) { return (payload, nil) }
            let marker = try decoder.decode(Self.self, from: data)
            let payload = try decoder.decode(Payload.self, from: marker.original)
            guard marker.version == (marker.retiring == nil ? 5 : 6),
                  marker.retiring?.allSatisfy({ !marker.ids.contains($0.key) && $0.value.count == 32 }) ?? true,
                  marker.ids.count >= 2, Set(marker.ids).count == marker.ids.count,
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

    static let revisionSaved = Notification.Name("FollowingRevisionSaved")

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
        NotificationCenter.default.post(name: revisionSaved, object: writer.persistentStoreCoordinator)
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
    typealias History = FollowingRecoveryHistory

    // Every alias must still have its own unchanged head and original
    // payload. Never pick between repeated IDs or two edited branches.
    private static func primary(_ lists: [CloudFollowingList], aliases: Set<UUID>) throws -> CloudFollowingList {
        var remaining = aliases
        var selected: CloudFollowingList?
        for list in lists {
            guard let id = list.revisionID.flatMap(UUID.init(uuidString:)) else { throw FollowingMigration.Failure.invalidRevision }
            if remaining.remove(id) != nil { continue }
            guard !aliases.contains(id), selected == nil else { throw FollowingMigration.Failure.conflictingRows }
            selected = list
        }
        guard remaining.isEmpty, let selected else { throw FollowingMigration.Failure.conflictingRows }
        return selected
    }

    /// This is stricter than compareRoots. Require one physical head per
    /// distinct original, the complete chain and signed agreement at its tip.
    static func certifiedRoots(owner: String, row: LegacyFollowingRow, event: NEvent,
                               verified: [FollowingMigration.Revision], in store: NSPersistentContainer) async throws -> History? {
        let context = store.newBackgroundContext()
        return try await context.perform {
            try context.setQueryGenerationFrom(.current)
            let heads = NSFetchRequest<CloudFollowingList>(entityName: "CloudFollowingList")
            heads.predicate = NSPredicate(format: "ownerPubkey == %@", owner)
            let lists = try context.fetch(heads)
            guard lists.count > 1 else { return nil }
            let accounts = CloudAccount.fetchRequest()
            accounts.predicate = NSPredicate(format: "publicKey_ == %@", owner)
            guard try context.fetch(accounts).map(LegacyFollowingRow.init) == [row],
                  event.kind == .contactList, event.publicKey == owner, try event.verified(logInvalidID: false)
            else { throw FollowingMigration.Failure.sourceChanged }
            let request = NSFetchRequest<CloudFollowingRevision>(entityName: "CloudFollowingRevision")
            request.predicate = heads.predicate
            var roots = [UUID: FollowingMigration.Revision]()
            for record in try context.fetch(request) {
                guard let data = record.payload else { throw FollowingMigration.Failure.missingSource }
                let (payload, marker) = try Retention.decode(data)
                let copy = payload.revision
                guard marker == nil, payload.validFormat, copy.owner == owner, record.revisionID == copy.id.uuidString
                else { throw FollowingMigration.Failure.invalidRevision }
                if payload.parentID == nil {
                    guard roots.updateValue(copy, forKey: copy.id) == nil else { throw FollowingMigration.Failure.conflictingRows }
                }
            }
            guard roots.count == lists.count, let base = roots.values.min(by: { $0.id.uuidString < $1.id.uuidString }),
                  roots.values.allSatisfy({ $0.packedKeys == base.packedKeys && $0.hashtags == base.hashtags }),
                  verified.allSatisfy({ roots[$0.id] == $0 })
            else { throw FollowingMigration.Failure.conflictingRows }
            let aliases = Set(roots.keys).subtracting([base.id])
            let head = try primary(lists, aliases: aliases)
            guard let id = head.revisionID.flatMap(UUID.init(uuidString:)) else { throw FollowingMigration.Failure.invalidRevision }
            let chain = try importedChain(owner: owner, head: id, context: context, excluding: aliases)
            let source = FollowingMigration(owner: owner, rows: [row])
            let legacy = try source.membership()
            guard chain.dropLast().allSatisfy({ $0.publications?.isEmpty == false }),
                  chain.last?.revision == base, try chain.first?.revision == source.prepare(id: id),
                  Set(event.pTags()) == legacy.people, Set(event.tTags()) == legacy.hashtags,
                  try base.unpack().isDisjoint(with: legacy.silent)
            else { throw FollowingMigration.Failure.sourceChanged }
            var state = try History(imported: Array(chain.reversed()))
            state.rootAliases = aliases
            return state
        }
    }

    /// Unknown revisions include possible offline branches. Refuse to move
    /// the head or collect anything until those branches are reconciled.
    private static func readLineage(_ state: History, context: NSManagedObjectContext) throws
        -> (CloudFollowingList, [UUID: CloudFollowingRevision]) {
        let owner = state.current.revision.owner
        let heads = NSFetchRequest<CloudFollowingList>(entityName: "CloudFollowingList")
        heads.predicate = NSPredicate(format: "ownerPubkey == %@", owner)
        var aliases = state.rootAliases ?? []
        let head = try primary(context.fetch(heads), aliases: aliases)
        let history = NSFetchRequest<CloudFollowingRevision>(entityName: "CloudFollowingRevision")
        history.predicate = heads.predicate
        var known = [UUID: History.Entry]()
        for entry in state.earlier + [state.current] {
            guard entry.revision.owner == owner, known.updateValue(entry, forKey: entry.revision.id) == nil
            else { throw FollowingMigration.Failure.invalidRevision }
        }
        let hasExportedChild = known.values.contains { $0.merge?.exportedChildDigest != nil }
        var result = [UUID: CloudFollowingRevision]()
        var hasCheckpoint = false
        for row in try context.fetch(history) {
            if let id = row.revisionID.flatMap(UUID.init(uuidString:)), aliases.remove(id) != nil {
                guard let data = row.payload, let payload = try? PropertyListDecoder().decode(Payload.self, from: data),
                      payload.validFormat, payload.parentID == nil, payload.revision.id == id,
                      state.recognizesRoot(payload.revision) else { throw FollowingMigration.Failure.invalidRevision }
                continue
            }
            // importedChain below checks every off-chain record against
            // the merge that retained it, including duplicates and gaps.
            if hasExportedChild, let id = row.revisionID.flatMap(UUID.init(uuidString:)), known[id] == nil { continue }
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
        guard aliases.isEmpty, let id = head.revisionID.flatMap(UUID.init(uuidString:)), result[id] != nil
        else { throw FollowingMigration.Failure.conflictingRows }
        if hasCheckpoint || hasExportedChild { _ = try importedChain(owner: owner, head: id, context: context) }
        return (head, result)
    }

    static func protectedHeadCount(owner: String, in container: NSPersistentContainer) async throws -> Int {
        let context = container.newBackgroundContext()
        return try await context.perform {
            let heads = NSFetchRequest<CloudFollowingList>(entityName: "CloudFollowingList")
            heads.predicate = NSPredicate(format: "ownerPubkey == %@", owner)
            return try context.count(for: heads)
        }
    }

    static func leftoverRevisionsAreSuperseded(owner: String, history: History, allowed: Set<String>? = nil,
                                               in container: NSPersistentContainer) async throws -> Bool {
        let context = container.newBackgroundContext()
        return try await context.perform {
            try supersededExtras(owner: owner, history: history, allowed: allowed, context: context)
        }
    }

    // Older lists can be larger or smaller than the current one. A mixed
    // leftover, with people on both sides, is a competing branch.
    private static func supersededExtras(owner: String, history: History, allowed: Set<String>? = nil,
                                         context: NSManagedObjectContext) throws -> Bool {
        let known = Set((history.earlier + [history.current]).map { $0.revision.id })
        let current = try allowed ?? (history.pending?.revision ?? history.current.revision).unpack()
        let request = NSFetchRequest<CloudFollowingRevision>(entityName: "CloudFollowingRevision")
        request.predicate = NSPredicate(format: "ownerPubkey == %@", owner)
        for row in try context.fetch(request) {
            guard let id = row.revisionID.flatMap(UUID.init(uuidString:)), !known.contains(id) else { continue }
            guard let data = row.payload else { return false }
            guard let decoded = try? Retention.decode(data) else { return false }
            let payload = decoded.0
            guard payload.revision.owner == owner, let extra = try? payload.revision.unpack() else { return false }
            if !extra.isSubset(of: current) && !current.isSubset(of: extra) { return false }
        }
        return true
    }

    static func mergeEvidenceIsPresent(_ history: History, in container: NSPersistentContainer) async throws -> Bool {
        let context = container.newBackgroundContext()
        return try await context.perform {
            try mergeEvidencePresent(history, context: context)
        }
    }

    private static func mergeEvidencePresent(_ history: History, context: NSManagedObjectContext) throws -> Bool {
        let owner = history.current.revision.owner
        var required = Set((history.earlier + [history.current]).map { $0.revision.id })
        for entry in history.earlier + [history.current] {
            if let side = entry.merge?.local { required.insert(side) }
        }
        let request = NSFetchRequest<CloudFollowingRevision>(entityName: "CloudFollowingRevision")
        request.predicate = NSPredicate(format: "ownerPubkey == %@", owner)
        let present = Set(try context.fetch(request).compactMap { $0.revisionID.flatMap(UUID.init(uuidString:)) })
        return required.isSubset(of: present)
    }

    private static func presentKnownCopies(_ history: History, context: NSManagedObjectContext) throws
        -> [UUID: CloudFollowingRevision] {
        let owner = history.current.revision.owner
        let known = Set((history.earlier + [history.current]).map { $0.revision.id })
        let request = NSFetchRequest<CloudFollowingRevision>(entityName: "CloudFollowingRevision")
        request.predicate = NSPredicate(format: "ownerPubkey == %@", owner)
        var result = [UUID: CloudFollowingRevision]()
        for row in try context.fetch(request) {
            guard let id = row.revisionID.flatMap(UUID.init(uuidString:)), known.contains(id) else { continue }
            guard result[id] == nil else { throw FollowingMigration.Failure.conflictingRows }
            result[id] = row
        }
        return result
    }

    /// A delayed head may lag finalized local groups, but the complete
    /// prefix up to that head must still be the one we verified.
    static func checkMirrorLineage(_ state: FollowingRecoveryHistory, in context: NSManagedObjectContext) throws {
        let (head, copies) = try readLineage(state, context: context)
        let chain = state.earlier + [state.current]
        guard let index = chain.firstIndex(where: { $0.revision.id.uuidString == head.revisionID }),
              Set(chain.prefix(index + 1).map({ $0.revision.id })) == Set(copies.keys)
        else { throw FollowingMigration.Failure.conflictingRows }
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
            if writer.hasChanges {
                try writer.save()
                NotificationCenter.default.post(name: revisionSaved, object: writer.persistentStoreCoordinator)
            }
        }
        let reader = container.newBackgroundContext()
        try await reader.perform {
            try reader.setQueryGenerationFrom(.current)
            let (head, copies) = try readLineage(state, context: reader)
            try checkLegacy(state.current.revision, in: reader)
            guard head.revisionID == state.current.revision.id.uuidString,
                  copies.count == state.earlier.count + 1 else { throw FollowingMigration.Failure.invalidRevision }
        }
    }

    enum RetentionSource: Sendable {
        case privateCloud
        #if DEBUG
        // Only for a non-mirrored SQLite fixture. Never synthesize an
        // acknowledgement for a CloudKit-backed store.
        case isolated(@Sendable ([CKRecord]) async throws -> [CKRecord])
        #endif
    }

    fileprivate struct ExpectedRecord: Equatable, Sendable {
        let owner: String
        let revision: UUID
        let payload: Data?
        var type: String { payload == nil ? "CD_CloudFollowingList" : "CD_CloudFollowingRevision" }

        func matches(_ record: CKRecord) -> Bool {
            record.recordType == type && record["CD_ownerPubkey"] as? String == owner &&
                record["CD_revisionID"] as? String == revision.uuidString &&
                (payload == nil || record["CD_payload"] as? Data == payload)
        }
    }

    struct ConfirmedPrune: Sendable {
        fileprivate let records: [NSManagedObjectID: ExpectedRecord]
        fileprivate let obsolete: Set<UUID>
        fileprivate let kept: [UUID]

        // A retry after SQLite committed can also finish trimming the local
        // file for revisions already absent from the verified checkpoint.
        var confirmedIDs: Set<UUID> { Set(kept).union(obsolete) }
    }

    private static func snapshot(_ head: CloudFollowingList, copies: [UUID: CloudFollowingRevision],
                                 current: FollowingMigration.Revision) throws -> [NSManagedObjectID: ExpectedRecord] {
        guard head.revisionID == current.id.uuidString else { throw FollowingMigration.Failure.sourceChanged }
        var result = [head.objectID: ExpectedRecord(owner: current.owner, revision: current.id, payload: nil)]
        for (id, row) in copies {
            guard let data = row.payload else { throw FollowingMigration.Failure.missingSource }
            result[row.objectID] = ExpectedRecord(owner: current.owner, revision: id, payload: data)
        }
        return result
    }

    /// Save only the checkpoint. A retry reuses its exact binary representation.
    /// No context or actor reservation is held across the server round trip.
    static func confirmPrune(_ state: FollowingRecoveryHistory, required: Set<UUID>,
                             in container: NSPersistentContainer, source: RetentionSource) async throws -> ConfirmedPrune? {
        // The current retention receipt covers linear ancestors only.
        guard !(state.earlier + [state.current]).contains(where: { $0.merge?.exportedChildDigest != nil }) else { return nil }
        let all = (state.earlier + [state.current]).map(\.revision.id)
        let obsolete = state.pruningCandidates(required: required)
        guard !obsolete.isEmpty else { return nil }
        guard state.retainedIDs.isSubset(of: all) else { throw FollowingMigration.Failure.missingSource }
        switch source {
        case .privateCloud:
            guard container is NSPersistentCloudKitContainer else { throw FollowingMigration.Failure.missingSource }
        #if DEBUG
        case .isolated:
            guard !(container is NSPersistentCloudKitContainer),
                  container.persistentStoreDescriptions.allSatisfy({ $0.cloudKitContainerOptions == nil })
            else { throw FollowingMigration.Failure.sourceChanged }
        #endif
        }
        let kept = all.filter { !obsolete.contains($0) }
        let current = state.current.revision
        let writer = container.newBackgroundContext()
        let expected = try await writer.perform {
            let (head, copies) = try readLineage(state, context: writer)
            try checkLegacy(current, in: writer)
            guard head.revisionID == current.id.uuidString, Set(kept).isSubset(of: copies.keys),
                  let row = copies[current.id], let bytes = row.payload else { throw FollowingMigration.Failure.sourceChanged }
            let chain = try importedChain(owner: current.owner, head: current.id, context: writer)
            let stored = chain.reversed().map(\.revision.id)
            if stored != kept {
                // A previous attempt can still have old rows awaiting export.
                // Only compact the trusted local order, never an unknown branch.
                let present = Set(stored)
                guard Set(all) == Set(copies.keys), stored == all.filter({ present.contains($0) })
                else { throw FollowingMigration.Failure.sourceChanged }
                let original = try Retention.decode(bytes).retention?.original ?? bytes
                var data = copies.compactMapValues { $0.payload }
                data[current.id] = original
                let retiring = data.filter { obsolete.contains($0.key) }.mapValues { Data(SHA256.hash(data: $0)) }
                let marker = Retention(version: 6, original: original, ids: kept, retiring: retiring,
                    checksum: try Retention.digest(ids: kept, data: data, retiring: retiring))
                row.payload = try PropertyListEncoder().encode(marker)
                try writer.save()
            }
            return try snapshot(head, copies: copies, current: current)
        }
        try Task.checkCancellation()
        try await verifyPrivateRecords(expected, kept: Set(kept), source: source, in: container)
        try Task.checkCancellation()
        return ConfirmedPrune(records: expected, obsolete: obsolete, kept: kept)
    }

    private static func verifyPrivateRecords(_ expected: [NSManagedObjectID: ExpectedRecord], kept: Set<UUID>,
                                             source: RetentionSource, in container: NSPersistentContainer) async throws {
        let objects = Array(expected.keys)
        let mapping: [NSManagedObjectID: CKRecord.ID]
        switch source {
        case .privateCloud:
            guard let cloud = container as? NSPersistentCloudKitContainer else { throw FollowingMigration.Failure.missingSource }
            mapping = cloud.recordIDs(for: objects)
        #if DEBUG
        case .isolated:
            mapping = Dictionary(uniqueKeysWithValues: objects.map { ($0, CKRecord.ID(recordName: $0.uriRepresentation().absoluteString)) })
        #endif
        }
        guard mapping.count == objects.count, Set(mapping.values).count == objects.count
        else { throw FollowingMigration.Failure.missingSource }
        // Keep the head in the final request. Include obsolete rows too so
        // unexported history cannot be silently discarded during a backlog.
        // Read older batches first. Verify the list and the retained
        // revisions together in the final request whenever they fit.
        let ordered = objects.filter { expected[$0].map { kept.contains($0.revision) } == true } +
            objects.filter { expected[$0].map { !kept.contains($0.revision) } == true }
        for start in stride(from: ((ordered.count - 1) / 100) * 100, through: 0, by: -100) {
            try Task.checkCancellation()
            var batch = [CKRecord.ID: ExpectedRecord]()
            for object in ordered[start...].prefix(100) {
                guard let id = mapping[object], let value = expected[object] else { throw FollowingMigration.Failure.missingSource }
                batch[id] = value
            }
            let records: [CKRecord]
            switch source {
            case .privateCloud:
                let database = CKContainer(identifier: "iCloud.com.nostur.data").privateCloudDatabase
                let fetched = try await database.records(for: Array(batch.keys))
                records = try fetched.values.map { try $0.get() }
            #if DEBUG
            case .isolated(let fetch):
                records = try await fetch(batch.map { id, value in
                    let record = CKRecord(recordType: value.type, recordID: id)
                    record["CD_ownerPubkey"] = value.owner
                    record["CD_revisionID"] = value.revision.uuidString
                    if let data = value.payload { record["CD_payload"] = data }
                    return record
                })
            #endif
            }
            for record in records {
                guard let value = batch.removeValue(forKey: record.recordID), value.matches(record)
                else { throw FollowingMigration.Failure.sourceChanged }
            }
            guard batch.isEmpty else { throw FollowingMigration.Failure.missingSource }
        }
    }

    static func finishPrune(_ proof: ConfirmedPrune, state: FollowingRecoveryHistory,
                            in container: NSPersistentContainer) async throws {
        let current = state.current.revision
        let writer = container.newBackgroundContext()
        try await writer.perform {
            let (head, copies) = try readLineage(state, context: writer)
            try checkLegacy(current, in: writer)
            guard try snapshot(head, copies: copies, current: current) == proof.records,
                  try importedChain(owner: current.owner, head: current.id, context: writer)
                    .reversed().map(\.revision.id) == proof.kept else { throw FollowingMigration.Failure.sourceChanged }
            try Task.checkCancellation()
            for (id, row) in copies where proof.obsolete.contains(id) { writer.delete(row) }
            if writer.hasChanges { try writer.save() }
        }
        let reader = container.newBackgroundContext()
        try await reader.perform {
            try reader.setQueryGenerationFrom(.current)
            let (head, copies) = try readLineage(state, context: reader)
            guard head.revisionID == current.id.uuidString, Set(copies.keys) == Set(proof.kept),
                  try importedChain(owner: current.owner, head: current.id, context: reader)
                    .reversed().map(\.revision.id) == proof.kept else { throw FollowingMigration.Failure.sourceChanged }
        }
    }
}

#if DEBUG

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
    /// Immutable public membership from the same store generation as the
    /// validated head. Never construct this from a relay or a legacy fallback.
    struct ProtectedRead: Equatable, Sendable {
        let owner: String
        let revisionID: UUID
        let people: Set<String>
        let hashtags: Set<String>

        func matches(_ snapshot: FollowingStore.Snapshot) -> Bool {
            owner == snapshot.key && people == snapshot.people && hashtags == snapshot.hashtags
                && people.isDisjoint(with: snapshot.silent)
        }
    }

    /// An assessment of a single pinned store generation. No case grants
    /// permission to sign, publish, mutate legacy rows or advance a head.
    enum StartupDecision: Equatable, Sendable {
        case waiting
        case conflict
        case membershipMismatch
        case current(ProtectedRead)
        // A signed parent matched an already verified two-export merge.
        case combined(ProtectedRead)
        // Matching offline migrations agree on membership, not on a writable head.
        case equivalentRoots(ProtectedRead, aliases: Set<UUID>)
        case localEdits(UUID)
        case pendingReview(UUID)
        case reconcile(FollowingRecoveryHistory.Reconciliation)
        case resumeMerge(UUID)
        // A durable choice matching the signed event can finish Guardian's
        // review before the protected head has caught up on this device.
        case resolved(ProtectedRead, pendingSync: Bool)
        case awaitingRelay(UUID)
        case finishLocalRestore(LegacyFollowingRow, Set<String>, Set<String>)
        case review(StartupReview)

        var protectedRead: ProtectedRead? {
            switch self {
            case .current(let read), .equivalentRoots(let read, _), .resolved(let read, pendingSync: false): return read
            default: return nil
            }
        }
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
                        expectedRow: LegacyFollowingRow? = nil, in container: NSPersistentContainer) async throws -> StartupDecision {
        do {
            guard try directory.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true
            else { return .waiting }
            let journal = FollowingRecoveryJournal(directory: directory)
            let verified = try await journal.verifiedCopies(for: owner, startup: true)
            let history = try FollowingRecoveryBuffer.savedHistory(owner: owner, directory: directory)
            return try await assessStartup(owner: owner, event: event, verified: verified, history: history, expectedRow: expectedRow, in: container)
        } catch FollowingMigration.Failure.missingSource {
            return .waiting
        } catch is FollowingMigration.Failure {
            return .conflict
        } catch is DecodingError {
            return .conflict
        }
    }

    /// Adopt a verified imported chain without creating a second migration root.
    static func editHistory(owner: String, head: UUID, in store: NSPersistentContainer) async throws -> FollowingRecoveryHistory {
        let context = store.newBackgroundContext()
        return try await context.perform {
            try context.setQueryGenerationFrom(.current)
            let entries = try importedChain(owner: owner, head: head, context: context)
            return try FollowingRecoveryHistory(imported: Array(entries.reversed()))
        }
    }

    private static func mergeInputs(owner: String, context: NSManagedObjectContext, sibling: History.Entry? = nil) throws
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
        let chain = try importedChain(owner: owner, head: id, context: context, sibling: sibling)
        return (row, head, Array(chain.reversed()))
    }

    static func reviewHistory(owner: String, row: LegacyFollowingRow, in store: NSPersistentContainer) async throws -> FollowingRecoveryHistory {
        let context = store.newBackgroundContext()
        return try await context.perform {
            try context.setQueryGenerationFrom(.current)
            let (account, _, chain) = try mergeInputs(owner: owner, context: context)
            guard LegacyFollowingRow(account) == row else { throw FollowingMigration.Failure.sourceChanged }
            return try FollowingRecoveryHistory(imported: chain)
        }
    }

    // Bind the proposal to the exact exported child at assessment and
    // again in the saving context. A disappearing child is not an offline edit.
    private static func proposeMerge(local: History, chain: [History.Entry],
                                     legacy: FollowingMigration.Membership, event: NEvent,
                                     context: NSManagedObjectContext) throws -> History.Reconciliation {
        var proposal = try local.reconcile(with: chain, legacy: legacy, event: event)
        guard proposal.local != proposal.base else { return proposal }
        let request = NSFetchRequest<CloudFollowingRevision>(entityName: "CloudFollowingRevision")
        request.predicate = NSPredicate(format: "ownerPubkey == %@ AND revisionID == %@",
                                        proposal.owner, proposal.local.uuidString)
        if let data = try context.fetch(request).first?.payload {
            guard local.current.parentID == proposal.base, chain.last?.parentID == proposal.base,
                  local.current.publications == proposal.evidence.publications else { throw FollowingMigration.Failure.sourceChanged }
            proposal.evidence.exportedChildDigest = Data(SHA256.hash(data: data))
        }
        return proposal
    }

    /// Walk back to the root or the newest verified retention checkpoint.
    /// Older checkpoints are immutable inputs to the newer one. Their former
    /// ancestors can have been legitimately removed in later rotations.
    private static func importedChain(owner: String, head: UUID, context: NSManagedObjectContext, excluding aliases: Set<UUID> = [],
                                      sibling: History.Entry? = nil) throws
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
        for alias in aliases { records.removeValue(forKey: alias) }
        var result = [History.Entry]()
        var next: UUID? = head
        var checkpointCount = 0
        while let id = next {
            if let marker = markers[id] {
                bytes[id] = marker.original
                guard try Retention.digest(ids: marker.ids, data: bytes, retiring: marker.retiring) == marker.checksum else {
                    throw FollowingMigration.Failure.invalidRevision
                }
                for retained in marker.ids.reversed() {
                    guard let entry = records.removeValue(forKey: retained) else { throw FollowingMigration.Failure.missingSource }
                    result.append(entry)
                }
                for (retired, hash) in marker.retiring ?? [:] where records[retired] != nil {
                    guard let data = bytes[retired], Data(SHA256.hash(data: data)) == hash
                    else { throw FollowingMigration.Failure.conflictingRows }
                    records.removeValue(forKey: retired)
                }
                checkpointCount = marker.ids.count
                break
            }
            guard let entry = records.removeValue(forKey: id) else { throw FollowingMigration.Failure.missingSource }
            if let stable = entry.stableID, records[stable] == nil { throw FollowingMigration.Failure.missingSource }
            result.append(entry)
            next = entry.parentID
        }
        // A completed merge owns exactly one immutable secondary child.
        // Never skip arbitrary orphan records or infer approval from a UUID.
        for entry in result {
            guard let merge = entry.merge, let digest = merge.exportedChildDigest else { continue }
            guard let side = records.removeValue(forKey: merge.local), markers[merge.local] == nil,
                  side.parentID == merge.base, side.publications == merge.publications,
                  let data = bytes[merge.local], digest == Data(SHA256.hash(data: data)),
                  let base = result.first(where: { $0.revision.id == merge.base }),
                  result.contains(where: { $0.revision.id == entry.parentID && $0.parentID == merge.base })
            else { throw FollowingMigration.Failure.conflictingRows }
            try History.validatePublications([base, side], afterCheckpoint: 1)
        }
        // Only the device holding the displaced tip may propose a merge.
        // Its own file must match that entire exported child. The device
        // holding the selected head waits instead of creating a second merge.
        if let sibling, let side = records.removeValue(forKey: sibling.revision.id) {
            guard side == sibling, let parent = side.parentID, parent == result.first?.parentID,
                  result.first?.publications?.isEmpty == false, side.publications?.isEmpty == false,
                  markers[side.revision.id] == nil, result.dropFirst().first?.revision.id == parent
            else { throw FollowingMigration.Failure.conflictingRows }
        }
        guard records.isEmpty else { throw FollowingMigration.Failure.conflictingRows }
        let ordered = Array(result.reversed())
        try History.validatePublications(ordered, afterCheckpoint: checkpointCount)
        try History.validateMerges(ordered, afterCheckpoint: checkpointCount)
        return result
    }

    /// Compare complete first copies only. Never coalesce edited branches or
    /// discard either device's recovery evidence. The ID is a stable read
    /// identity, not a choice of which record to advance.
    private static func compareRoots(_ heads: [CloudFollowingList], source: FollowingMigration,
                                     legacy: FollowingMigration.Membership, event: NEvent?,
                                     verified: [FollowingMigration.Revision], history: History?,
                                     context: NSManagedObjectContext) throws -> StartupDecision {
        let ids = Set(try heads.map { head -> UUID in
            guard let id = head.revisionID.flatMap(UUID.init(uuidString:)) else {
                throw FollowingMigration.Failure.invalidRevision
            }
            return id
        })
        guard let first = ids.min(by: { $0.uuidString < $1.uuidString }) else { return .waiting }
        let baseline = try source.prepare(id: first)
        func matches(_ copy: FollowingMigration.Revision) -> Bool {
            ids.contains(copy.id) && copy.owner == baseline.owner &&
                copy.packedKeys == baseline.packedKeys && copy.hashtags == baseline.hashtags
        }
        guard verified.allSatisfy(matches) else { return .conflict }
        if let history {
            guard history.pending == nil, history.review == nil, history.resolution == nil,
                  history.earlier.isEmpty, history.initialID == history.current.revision.id,
                  history.current.parentID == nil, matches(history.current.revision) else { return .conflict }
        }
        if let event {
            guard event.kind == .contactList, event.publicKey == source.owner,
                  (try? event.verified(logInvalidID: false)) == true,
                  Set(event.pTags()) == legacy.people, Set(event.tTags()) == legacy.hashtags else { return .conflict }
        }
        let request = NSFetchRequest<CloudFollowingRevision>(entityName: "CloudFollowingRevision")
        request.predicate = NSPredicate(format: "ownerPubkey == %@", source.owner)
        var originals = [UUID: Data]()
        var canonical: FollowingMigration.Revision?
        for row in try context.fetch(request) {
            guard let data = row.payload else { return .waiting }
            let payload = try PropertyListDecoder().decode(Payload.self, from: data)
            guard payload.validFormat, payload.parentID == nil,
                  row.revisionID == payload.revision.id.uuidString, matches(payload.revision) else { return .conflict }
            let id = payload.revision.id
            if let previous = originals[id], previous != data { return .conflict }
            originals[id] = data
            if id == first { canonical = payload.revision }
        }
        guard originals.count == ids.count, let canonical else { return .waiting }
        return .equivalentRoots(.init(owner: source.owner, revisionID: first,
                                      people: try canonical.unpack(), hashtags: Set(canonical.hashtags)),
                                aliases: ids.subtracting([first]))
    }

    /// Pass the latest accepted event and any durable local evidence. A fresh
    /// installation can inspect an unambiguous chain without a receipt.
    static func assessStartup(owner: String, event: NEvent? = nil,
                              verified: [FollowingMigration.Revision] = [],
                              history: FollowingRecoveryHistory? = nil,
                              expectedRow: LegacyFollowingRow? = nil,
                              in container: NSPersistentContainer) async throws -> StartupDecision {
        guard owner.utf8.count == 64, isValidPubkey(owner) else { return .conflict }
        let context = container.newBackgroundContext()
        return try await context.perform {
            #if DEBUG
            // Core Data writes Z_METADATA when pinning a query generation.
            // Only the standalone comparison runs without writers or mirroring.
            if !(container is ComparisonContainer) {
                try context.setQueryGenerationFrom(.current)
            }
            #else
            try context.setQueryGenerationFrom(.current)
            #endif
            do {
                let accounts = CloudAccount.fetchRequest()
                accounts.predicate = NSPredicate(format: "publicKey_ == %@", owner)
                accounts.fetchLimit = 2
                let rows = try context.fetch(accounts).map(LegacyFollowingRow.init)
                guard let row = rows.first else { return .waiting }
                if let expectedRow, row != expectedRow { return .conflict }
                guard rows.count == 1 else { return .conflict }
                let source = FollowingMigration(owner: owner, rows: rows)
                let legacy = try source.membership()
                let heads = NSFetchRequest<CloudFollowingList>(entityName: "CloudFollowingList")
                heads.predicate = NSPredicate(format: "ownerPubkey == %@", owner)
                let lists = try context.fetch(heads)
                guard !lists.isEmpty else { return .waiting }
                if lists.count > 1, history?.rootAliases == nil {
                    return try compareRoots(lists, source: source, legacy: legacy, event: event,
                                            verified: verified, history: history, context: context)
                }
                let head = try primary(lists, aliases: history?.rootAliases ?? [])
                guard let id = head.revisionID.flatMap(UUID.init(uuidString:))
                else { return .conflict }

                let request = NSFetchRequest<CloudFollowingRevision>(entityName: "CloudFollowingRevision")
                request.predicate = NSPredicate(format: "ownerPubkey == %@ AND revisionID == %@", owner, id.uuidString)
                request.fetchLimit = 2
                let revisions = try context.fetch(request)
                guard revisions.first?.payload != nil else { return .waiting }
                if revisions.count > 1 {
                    return try compareRoots(lists, source: source, legacy: legacy, event: event,
                                            verified: verified, history: history, context: context)
                }

                let trusted: FollowingMigration.Revision
                let lineage: [History.Entry]
                var earlier: [FollowingMigration.Revision]
                var offline = false
                if let history {
                    let chain = history.earlier + [history.current]
                    guard history.current.revision.owner == owner,
                          verified.allSatisfy({ copy in
                              if let entry = chain.first(where: { $0.revision.id == copy.id }) { return entry.revision == copy }
                              return history.recognizesRoot(copy)
                          }) else { return .conflict }
                    guard let index = chain.firstIndex(where: { $0.revision.id == id }) else {
                        guard history.pending == nil, history.review == nil, history.mirrorIntent == nil, history.rootAliases == nil else { return .conflict }
                        let remote = try importedChain(owner: owner, head: id, context: context, sibling: history.current)
                        if let tip = remote.first, history.isParent(of: Array(remote.reversed())),
                           try tip.revision.unpack() == legacy.people, tip.revision.hashtags == legacy.hashtags.sorted() {
                            return .resumeMerge(tip.revision.id)
                        }
                        guard let event else { return .waiting }
                        return .reconcile(try proposeMerge(local: history, chain: Array(remote.reversed()),
                                                           legacy: legacy, event: event, context: context))
                    }
                    let copies: [UUID: CloudFollowingRevision]
                    do {
                        copies = try readLineage(history, context: context).1
                    } catch {
                        guard lists.count == 1,
                              try supersededExtras(owner: owner, history: history, context: context),
                              try mergeEvidencePresent(history, context: context)
                        else { return .conflict }
                        copies = try presentKnownCopies(history, context: context)
                    }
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
                let read = ProtectedRead(owner: trusted.owner, revisionID: trusted.id, people: people, hashtags: tags)
                if let event {
                    guard event.kind == .contactList, event.publicKey == owner,
                          (try? event.verified(logInvalidID: false)) == true else { return .conflict }
                    let matchesRow = Set(event.pTags()) == legacy.people && Set(event.tTags()) == legacy.hashtags
                    if let merge = History.parentMerge(of: event.id, in: lineage), trusted.id == id {
                        // A delayed compatibility row can match the stale event.
                        // Wait for the mirror instead of proposing its removals.
                        let aligned = legacy.people == people && legacy.hashtags == tags
                        if (merge.exportedChildDigest != nil || merge.reviewed == true) && !aligned { return .conflict }
                        // Both exported approvals are durable. The parent is
                        // ordering evidence only, never a new removal request.
                        if !matchesRow && aligned {
                            if merge.exportedChildDigest != nil || merge.reviewed == true { return .combined(read) }
                            return .awaitingRelay(id)
                        }
                    }
                    if let resolution = history?.resolution, resolution.revisionID == trusted.id,
                       history?.review == nil {
                        if legacy.people == people && legacy.hashtags == tags && matchesRow {
                            return .resolved(read, pendingSync: offline)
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
                    return offline ? .localEdits(trusted.id) : .current(read)
                }
                // A stale legacy row must never resurrect an accepted removal.
                if offline {
                    // A second legacy edit can arrive during an open group.
                    // Only classify it here. The live writer requires signed
                    // agreement and routes missing people through Guardian.
                    guard event == nil, let history, let pending = history.pending,
                          history.current.revision.id == id, pending.publications == nil,
                          history.mirrorIntent == nil, history.relayGuard == nil
                    else { return .conflict }
                    earlier.append(history.current.revision)
                }
                let additions = legacy.people.subtracting(people)
                let addedTags = legacy.hashtags.subtracting(tags)
                for previous in earlier {
                    guard try previous.unpack().isDisjoint(with: additions),
                          addedTags.isDisjoint(with: previous.hashtags) else { return .conflict }
                }
                guard let event else { return .membershipMismatch }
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

extension CloudFollowingStorage {
    #if DEBUG
    private final class ComparisonContainer: NSPersistentContainer, @unchecked Sendable {}
    #endif

    struct ReadComparison: Equatable, Sendable {
        var activeMatched = false
        var matched = 0
        var duplicates = 0
        var missingLegacy = 0
        var waiting = 0
        var different = 0
        var conflicts = 0
        var pending = 0
        var unreadable = 0
    }

    struct ReadInput: Equatable, Sendable {
        let active: String?
        let accounts: [String: [FollowingStore.Snapshot?]]

        // Capture the same getters used by the app on the rows' own context.
        init(_ rows: [CloudAccount], active: String? = nil) {
            self.active = active
            let eligible = rows.filter { !$0.isDeleted && $0.publicKey_ != GUEST_ACCOUNT_PUBKEY }
            accounts = Dictionary(grouping: eligible, by: \.publicKey).mapValues { rows in
                rows.map { $0.followingPubkeys_ == nil ? nil : FollowingStore.Snapshot($0) }
            }
        }
    }

    #if DEBUG
    /// Inspect only the existing on-device mirror. Starting the normal app
    /// or the parallel writer here could repair the very drift we want to see.
    static func compareLocalReads(directory: URL, probeCache: Bool = false) async throws -> ReadComparison {
        let url = directory.appendingPathComponent(probeCache ? "Probe.sqlite" : "NosturCloud.sqlite")
        guard FileManager.default.fileExists(atPath: url.path) else { throw FollowingMigration.Failure.missingSource }
        let container = ComparisonContainer(name: "NosturCloud")
        let coordinator = container.persistentStoreCoordinator
        let store = try coordinator.addPersistentStore(ofType: NSSQLiteStoreType, configurationName: "Cloud",
            at: url,
            options: [NSReadOnlyPersistentStoreOption: true, NSMigratePersistentStoresAutomaticallyOption: false,
                      NSInferMappingModelAutomaticallyOption: false])
        defer { try? coordinator.remove(store) }
        let context = container.newBackgroundContext()
        let input = try await context.perform {
            ReadInput(try context.fetch(CloudAccount.fetchRequest()))
        }
        return try await compareReads(input, directory: directory, in: container).report
    }

    #endif

    static func compareReads(_ input: ReadInput, directory: URL,
                             in container: NSPersistentContainer) async throws
        -> (report: ReadComparison, verified: [String: ProtectedRead]) {
        var report = ReadComparison()
        var verified = [String: ProtectedRead]()
        for (owner, snapshots) in input.accounts {
            try Task.checkCancellation()
            guard snapshots.count == 1 else {
                report.conflicts += 1
                continue
            }
            guard let snapshot = snapshots[0] else {
                report.missingLegacy += 1
                continue
            }
            do {
                let decision = try await startup(owner: owner, event: nil, directory: directory, in: container)
                switch decision {
                case .current(let read), .equivalentRoots(let read, _):
                    guard read.matches(snapshot) else { report.different += 1; continue }
                    if case .equivalentRoots = decision { report.duplicates += 1 }
                    else {
                        verified[owner] = read
                        report.matched += 1
                        if owner == input.active { report.activeMatched = true }
                    }
                case .waiting: report.waiting += 1
                case .membershipMismatch: report.different += 1
                case .conflict: report.conflicts += 1
                default: report.pending += 1
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                report.unreadable += 1
            }
        }
        return (report, verified)
    }

}

#if DEBUG
extension CloudFollowingStorage {
    /// Simulate separate import transactions across process launches, without
    /// creating any journal, editor state, or CloudKit mirroring delegate.
    enum Arrival: String { case account, head, revision, restart }

    static func coldRead(_ run: UUID, arrival: Arrival, directory: URL) async throws -> ReadComparison {
        let url = directory.appendingPathComponent("NosturCloud.sqlite")
        guard FileManager.default.fileExists(atPath: url.path) == (arrival != .account) else {
            throw FollowingMigration.Failure.sourceChanged
        }
        let expected = fixture(run)
        let container = NSPersistentContainer(name: "NosturCloud")
        let coordinator = container.persistentStoreCoordinator
        let store = try coordinator.addPersistentStore(ofType: NSSQLiteStoreType, configurationName: "Cloud", at: url)
        let context = container.newBackgroundContext()
        try await context.perform {
            switch arrival {
            case .account:
                let account = CloudAccount(context: context)
                account.publicKey = expected.owner
                account.followingPubkeys = try expected.unpack()
                account.followingHashtags = Set(expected.hashtags)
            case .head:
                let head = CloudFollowingList(context: context)
                head.ownerPubkey = expected.owner
                head.revisionID = expected.id.uuidString
            case .revision:
                let revision = CloudFollowingRevision(context: context)
                revision.ownerPubkey = expected.owner
                revision.revisionID = expected.id.uuidString
                revision.payload = try PropertyListEncoder().encode(Payload(version: 1, revision: expected))
            case .restart: return
            }
            try context.save()
        }
        let decision = try await startup(owner: expected.owner, event: nil, directory: directory, in: container)
        try coordinator.remove(store)
        let report = try await compareLocalReads(directory: directory)
        switch decision {
        case .waiting where report == ReadComparison(waiting: 1): break
        case .current(let read) where report == ReadComparison(matched: 1):
            guard read.owner == expected.owner, read.revisionID == expected.id,
                  read.people == (try expected.unpack()), read.hashtags == Set(expected.hashtags)
            else { throw FollowingMigration.Failure.invalidRevision }
        default: throw FollowingMigration.Failure.conflictingRows
        }
        return report
    }

}
#endif

extension CloudFollowingStorage {
    /// Keep the default error merge policy. A competing write must fail.
    static func commitMerge(_ proposal: FollowingRecoveryHistory.Reconciliation,
                            local: FollowingRecoveryHistory, event: NEvent,
                            in container: NSPersistentContainer, expectedRow: LegacyFollowingRow? = nil) async throws -> UUID {
        guard local.mirrorIntent == nil, local.rootAliases == nil,
              expectedRow != nil || !(container is NSPersistentCloudKitContainer) else { throw FollowingMigration.Failure.invalidRevision }
        let context = container.newBackgroundContext()
        return try await context.perform {
            try context.setQueryGenerationFrom(.current)
            let (row, head, chain) = try mergeInputs(owner: proposal.owner, context: context, sibling: local.current)
            if let expectedRow, LegacyFollowingRow(row) != expectedRow { throw FollowingMigration.Failure.sourceChanged }
            let legacy = try FollowingMigration(owner: proposal.owner, rows: [LegacyFollowingRow(row)]).membership()
            guard try proposeMerge(local: local, chain: chain, legacy: legacy, event: event, context: context) == proposal,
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
            var evidence = proposal.evidence
            if expectedRow != nil { evidence.reviewed = true }
            let merged = History.Entry(revision: revision, parentID: proposal.remote, day: day,
                                       stableID: stable, merge: evidence)
            try History.validateMerges(chain + [merged], afterCheckpoint: chain.count)
            let record = NSEntityDescription.insertNewObject(forEntityName: "CloudFollowingRevision",
                                                             into: context) as! CloudFollowingRevision
            record.ownerPubkey = proposal.owner
            record.revisionID = revision.id.uuidString
            record.payload = try PropertyListEncoder().encode(Payload(version: 4, revision: revision,
                parentID: proposal.remote, day: day, stableID: stable, merge: evidence))
            head.revisionID = record.revisionID
            try context.save()
            return revision.id
        }
    }

    /// Reopen independently after the SQLite save. The checksummed file
    /// advances only if the unmodified local branch is a parent of this result.
    static func mergedHistory(id: UUID, local: FollowingRecoveryHistory,
                              in container: NSPersistentContainer) async throws -> FollowingRecoveryHistory {
        guard local.mirrorIntent == nil, local.rootAliases == nil else { throw FollowingMigration.Failure.sourceChanged }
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

        // Two independent children are deliberately not a linear history.
        // Match both exact operations and replay each against this run's root.
        fileprivate func validateFork(_ run: UUID) throws {
            let decoder = PropertyListDecoder()
            let expected = CloudFollowingStorage.fixture(run, receipt: .init(owner: owner, revisionID: run))
            guard head != run, payloads.count == 3, payloads[head.uuidString] != nil,
                  let data = payloads[run.uuidString] else { throw FollowingMigration.Failure.invalidRevision }
            let root = try decoder.decode(Payload.self, from: data)
            guard root.validFormat, root.version == 1, root.revision == expected else {
                throw FollowingMigration.Failure.invalidRevision
            }
            let removed = Array(try expected.unpack().sorted().prefix(2))
            var operations: [History.Edits] = [
                .init(added: [String(repeating: "c", count: 64)], removed: [removed[0]], unfollowedTags: ["Swift"]),
                .init(removed: [removed[1]], followedTags: ["new"])
            ]
            var events = Set<String>()
            for (id, bytes) in payloads where id != run.uuidString {
                let child = try decoder.decode(Payload.self, from: bytes)
                guard child.validFormat, child.version == 3, child.parentID == run, child.revision.id.uuidString == id,
                      child.revision.owner == owner, let day = child.day, child.publications?.count == 1,
                      let publication = child.publications?.first, events.insert(publication.eventID).inserted,
                      let index = operations.firstIndex(of: publication.edits) else { throw FollowingMigration.Failure.invalidRevision }
                operations.remove(at: index)
                try History.validatePublications([
                    .init(revision: expected, parentID: nil, day: 0, stableID: nil),
                    .init(revision: child.revision, parentID: run, day: day, stableID: child.stableID,
                          publications: child.publications)
                ])
            }
            guard operations.isEmpty else { throw FollowingMigration.Failure.invalidRevision }
        }

        fileprivate func validate(_ run: UUID) throws {
            let base = try CloudFollowingStorage.fixture(run).unpack()
            let removed = Array(base.sorted().prefix(2))
            let added = String(repeating: "c", count: 64)
            guard [3, 4].contains(payloads.count), owner.utf8.count == 64, isValidPubkey(owner),
                  let data = payloads[head.uuidString] else { throw FollowingMigration.Failure.invalidRevision }
            let decoder = PropertyListDecoder()
            if payloads.count == 4 {
                // Both approved children survive as independent records.
                let merged = try decoder.decode(Payload.self, from: data)
                guard merged.validFormat, merged.version == 4, merged.revision.id == head,
                      merged.revision.owner == owner, let primary = merged.parentID,
                      let evidence = merged.merge, evidence.base == run,
                      evidence.local != primary, let side = payloads[evidence.local.uuidString],
                      evidence.exportedChildDigest == Data(SHA256.hash(data: side)),
                      let parent = payloads[primary.uuidString],
                      try merged.revision.unpack() == base.subtracting(removed).union([added]),
                      merged.revision.hashtags == ["new", "日本語"] else { throw FollowingMigration.Failure.invalidRevision }
                let fork = MergeProbe(owner: owner, head: primary, payloads: payloads.filter { $0.key != head.uuidString })
                try fork.validateFork(run)
                let other = try decoder.decode(Payload.self, from: side)
                let selected = try decoder.decode(Payload.self, from: parent)
                guard evidence.publications == other.publications,
                      evidence.eventID == other.publications?.last?.eventID || evidence.eventID == selected.publications?.last?.eventID
                else { throw FollowingMigration.Failure.invalidRevision }
                return
            }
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
                guard try Retention.digest(ids: marker.ids, data: bytes, retiring: marker.retiring) == marker.checksum
                else { throw FollowingMigration.Failure.invalidRevision }
                return
            }
            let result = try decoder.decode(Payload.self, from: data)
            if result.version == 3 { return try validateFork(run) }
            if result.version == 2 {
                guard result.validFormat, result.revision.owner == owner, result.revision.id == head,
                      let parent = result.parentID, let branch = payloads[parent.uuidString],
                      try result.revision.unpack() == base.subtracting([removed[0]]).union([added]),
                      result.revision.hashtags == ["recovered", "日本語"] else { throw FollowingMigration.Failure.invalidRevision }
                let first = try decoder.decode(Payload.self, from: branch)
                guard first.validFormat, first.version == 2, first.revision.owner == owner, first.revision.id == parent,
                      try first.revision.unpack() == base.subtracting([removed[0]]), first.revision.hashtags == ["日本語"],
                      let initial = first.parentID, let bytes = payloads[initial.uuidString]
                else { throw FollowingMigration.Failure.invalidRevision }
                let root = try decoder.decode(Payload.self, from: bytes)
                guard root.validFormat, root.version == 1,
                      root.revision == CloudFollowingStorage.fixture(run, receipt: .init(owner: owner, revisionID: initial))
                else { throw FollowingMigration.Failure.invalidRevision }
                return
            }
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
        guard lists.count <= 1, revisions.count <= 4 else { throw FollowingMigration.Failure.conflictingRows }
        return (lists, revisions)
    }

    static func competingReceipt(_ run: UUID, owner: String, local: History.Entry,
                                 in store: NSPersistentContainer) async throws -> MergeProbe? {
        let context = store.newBackgroundContext()
        return try await context.perform {
            try context.setQueryGenerationFrom(.current)
            let (lists, rows) = try probeRows(owner: owner, context: context)
            guard [3, 4].contains(rows.count), let head = lists.first?.revisionID.flatMap(UUID.init(uuidString:)), head != run
            else { return nil }
            var bytes = [String: Data]()
            for row in rows {
                guard let id = row.revisionID, let data = row.payload, bytes.updateValue(data, forKey: id) == nil
                else { throw FollowingMigration.Failure.invalidRevision }
            }
            let proof = MergeProbe(owner: owner, head: head, payloads: bytes)
            guard let tip = bytes[head.uuidString] else { return nil }
            let version = try PropertyListDecoder().decode(Payload.self, from: tip).version
            guard (rows.count == 3 && version == 3) || (rows.count == 4 && version == 4) else { return nil }
            try proof.validate(run)
            guard let data = bytes[local.revision.id.uuidString] else { throw FollowingMigration.Failure.missingSource }
            let child = try PropertyListDecoder().decode(Payload.self, from: data)
            guard child.revision == local.revision, child.publications == local.publications,
                  child.day == local.day, child.stableID == local.stableID else { throw FollowingMigration.Failure.sourceChanged }
            return proof
        }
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
            guard let list = lists.first, [3, 4].contains(revisions.count) else { return .waiting }
            guard list.revisionID == head.uuidString else { throw FollowingMigration.Failure.sourceChanged }
            var bytes = [String: Data]()
            for row in revisions {
                guard let id = row.revisionID, let data = row.payload else { return .waiting }
                bytes[id] = data
            }
            let probe = MergeProbe(owner: owner, head: head, payloads: bytes)
            guard probe.digest == digest else { throw FollowingMigration.Failure.invalidRevision }
            try probe.validate(run)
            // Only the exact competing-export fixture has two siblings.
            guard let data = bytes[head.uuidString] else { throw FollowingMigration.Failure.missingSource }
            if try Retention.decode(data).payload.version != 3 {
                _ = try importedChain(owner: owner, head: head, context: context)
            }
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
            guard lists.count == 1, [3, 4].contains(rows.count) else { throw FollowingMigration.Failure.missingSource }
            return lists.map(\.objectID) + rows.map(\.objectID)
        }
        let mapping = store.recordIDs(for: objects)
        let ids = objects.compactMap { mapping[$0] }
        guard Set(ids).count == objects.count else { throw FollowingMigration.Failure.missingSource }
        return ids
    }

    static func verifyServerMerge(_ run: UUID, owner: String, head: UUID, digest: String,
                                  ids: [CKRecord.ID], database: CKDatabase, deleted: Bool) async throws -> Bool {
        guard [4, 5].contains(ids.count), Set(ids).count == ids.count else { throw FollowingMigration.Failure.missingSource }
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
                    guard payloads.updateValue(data, forKey: revision) == nil else { throw FollowingMigration.Failure.invalidRevision }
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

#if DEBUG
extension CloudFollowingStorage {
    /// Public test identity and hashes only. Record order is head, kept, retiring.
    struct PruneReceipt: Codable, Sendable {
        let owner: String
        let head: UUID
        let zone: String
        let names: [String]
        let full: String
        let retained: String

        var ids: [CKRecord.ID] {
            let zoneID = CKRecordZone.ID(zoneName: zone, ownerName: CKCurrentUserDefaultName)
            return names.map { CKRecord.ID(recordName: $0, zoneID: zoneID) }
        }

        func check(_ run: UUID, database: CKDatabase) async throws -> Int {
            let keys = ids
            guard keys.count == 7, Set(keys).count == 7 else { throw FollowingMigration.Failure.invalidRevision }
            let fetched = try await database.records(for: keys)
            var bytes = [String: Data]()
            var present = Set<Int>()
            for (index, key) in keys.enumerated() {
                guard let result = fetched[key] else { throw FollowingMigration.Failure.missingSource }
                switch result {
                case .failure(let error):
                    guard (error as? CKError)?.code == .unknownItem else { throw error }
                case .success(let record):
                    guard record.recordID == key, record["CD_ownerPubkey"] as? String == owner,
                          record.recordType == (index == 0 ? "CD_CloudFollowingList" : "CD_CloudFollowingRevision"),
                          let id = record["CD_revisionID"] as? String else { throw FollowingMigration.Failure.invalidRevision }
                    if index == 0 {
                        guard id == head.uuidString else { throw FollowingMigration.Failure.sourceChanged }
                    } else {
                        guard let data = record["CD_payload"] as? Data, bytes.updateValue(data, forKey: id) == nil
                        else { throw FollowingMigration.Failure.invalidRevision }
                    }
                    present.insert(index)
                }
            }
            if present.isEmpty { return 0 }
            guard present == Set(0..<7) || present == Set(0..<4) else { return -1 }
            try validate(run, bytes: bytes)
            return present.count
        }

        func validate(_ run: UUID, bytes: [String: Data]) throws {
            let bundle = MergeProbe(owner: owner, head: head, payloads: bytes)
            guard let raw = bytes[head.uuidString], let marker = try Retention.decode(raw).retention,
                  let retiring = marker.retiring, retiring.count == 3,
                  bundle.digest == (bytes.count == 6 ? full : retained) else { throw FollowingMigration.Failure.sourceChanged }
            if bytes.count == 6 {
                for (id, hash) in retiring {
                    guard let data = bytes[id.uuidString], Data(SHA256.hash(data: data)) == hash
                    else { throw FollowingMigration.Failure.invalidRevision }
                }
            }
            let kept = Set(marker.ids.map(\.uuidString))
            let result = MergeProbe(owner: owner, head: head, payloads: bytes.filter { kept.contains($0.key) })
            guard result.digest == retained else { throw FollowingMigration.Failure.invalidRevision }
            try result.validate(run)
        }
    }

    /// The legacy row is created in an independent local database. Attach
    /// without mirroring. Query generations need writable SQLite metadata.
    static func attachProbeLegacy(_ state: FollowingRecoveryHistory, directory: URL,
                                  in store: NSPersistentContainer) async throws {
        let url = directory.appendingPathComponent("Legacy.sqlite")
        let current = state.current.revision
        if !FileManager.default.fileExists(atPath: url.path) {
            let local = NSPersistentContainer(name: "NosturCloud", managedObjectModel: store.managedObjectModel)
            let coordinator = local.persistentStoreCoordinator
            let disk = try coordinator.addPersistentStore(ofType: NSSQLiteStoreType, configurationName: "Cloud", at: url)
            let context = local.newBackgroundContext()
            try await context.perform {
                let row = NSEntityDescription.insertNewObject(forEntityName: "CloudAccount", into: context) as! CloudAccount
                row.publicKey = current.owner
                row.followingPubkeys = try current.unpack()
                row.followingHashtags = Set(current.hashtags)
                row.privateFollowingPubkeys = [String(repeating: "b", count: 64)]
                try context.save()
            }
            try coordinator.remove(disk)
        }
        _ = try store.persistentStoreCoordinator.addPersistentStore(ofType: NSSQLiteStoreType,
            configurationName: "Cloud", at: url)
    }

    static func seedPruneProbe(_ run: UUID, state: FollowingRecoveryHistory, from local: NSPersistentContainer,
                               in store: NSPersistentContainer) async throws {
        let current = state.current.revision
        let original = try fixture(run).unpack()
        let reader = local.newBackgroundContext()
        let payloads = try await reader.perform {
            let (head, rows) = try readLineage(state, context: reader)
            guard head.revisionID == current.id.uuidString, rows.count == 6, state.retainedIDs.count == 3,
                  state.pruningCandidates(required: []).count == 3 else { throw FollowingMigration.Failure.invalidRevision }
            for entry in state.earlier + [state.current] {
                guard try entry.revision.unpack() == original else { throw FollowingMigration.Failure.privacyConflict }
            }
            return rows.compactMapValues { $0.payload }
        }
        let writer = store.newBackgroundContext()
        try await writer.perform {
            let (lists, rows) = try probeRows(owner: current.owner, context: writer)
            let accounts = CloudAccount.fetchRequest()
            accounts.predicate = NSPredicate(format: "publicKey_ == %@", current.owner)
            guard lists.isEmpty, rows.isEmpty, try writer.count(for: accounts) == 0,
                  store.persistentStoreCoordinator.persistentStores.count == 1 else { throw FollowingMigration.Failure.conflictingRows }
            let list = NSEntityDescription.insertNewObject(forEntityName: "CloudFollowingList", into: writer) as! CloudFollowingList
            list.ownerPubkey = current.owner
            list.revisionID = current.id.uuidString
            for (id, data) in payloads {
                let row = NSEntityDescription.insertNewObject(forEntityName: "CloudFollowingRevision", into: writer) as! CloudFollowingRevision
                row.ownerPubkey = current.owner
                row.revisionID = id.uuidString
                row.payload = data
            }
            try writer.save()
        }
    }

    static func pruneReceipt(_ run: UUID, proof: ConfirmedPrune, state: FollowingRecoveryHistory,
                             in store: NSPersistentCloudKitContainer) throws -> PruneReceipt {
        let current = state.current.revision
        let rows = proof.records.sorted { a, b in
            func rank(_ row: ExpectedRecord) -> Int {
                row.payload == nil ? 0 : (proof.obsolete.contains(row.revision) ? 2 : 1)
            }
            return rank(a.value) < rank(b.value)
        }
        let mapping = store.recordIDs(for: rows.map(\.key))
        let ids = rows.compactMap { mapping[$0.key] }
        guard ids.count == 7, Set(ids).count == 7, let zone = ids.first?.zoneID,
              ids.allSatisfy({ $0.zoneID == zone }) else { throw FollowingMigration.Failure.missingSource }
        var bytes = [String: Data]()
        for (_, row) in rows { bytes[row.revision.uuidString] = row.payload }
        let kept = Set(proof.kept.map(\.uuidString))
        let receipt = PruneReceipt(owner: current.owner, head: current.id, zone: zone.zoneName,
            names: ids.map(\.recordName), full: MergeProbe(owner: current.owner, head: current.id, payloads: bytes).digest,
            retained: MergeProbe(owner: current.owner, head: current.id, payloads: bytes.filter { kept.contains($0.key) }).digest)
        try receipt.validate(run, bytes: bytes)
        return receipt
    }
}
#endif

#if DEBUG
extension CloudFollowingStorage {
    static func localPruneCount(_ run: UUID, receipt: PruneReceipt, in store: NSPersistentContainer) async throws -> Int {
        let context = store.newBackgroundContext()
        return try await context.perform {
            try context.setQueryGenerationFrom(.current)
            let lists = NSFetchRequest<CloudFollowingList>(entityName: "CloudFollowingList")
            lists.predicate = NSPredicate(format: "ownerPubkey == %@", receipt.owner)
            let rows = NSFetchRequest<CloudFollowingRevision>(entityName: "CloudFollowingRevision")
            rows.predicate = lists.predicate
            let heads = try context.fetch(lists)
            let copies = try context.fetch(rows)
            if heads.isEmpty && copies.isEmpty { return 0 }
            guard heads.count == 1, heads.first?.revisionID == receipt.head.uuidString,
                  copies.count == 6 || copies.count == 3 else { return -1 }
            var bytes = [String: Data]()
            for row in copies {
                guard let id = row.revisionID, let data = row.payload, bytes.updateValue(data, forKey: id) == nil else { return -1 }
            }
            guard MergeProbe(owner: receipt.owner, head: receipt.head, payloads: bytes).digest ==
                    (copies.count == 6 ? receipt.full : receipt.retained) else { return -1 }
            try receipt.validate(run, bytes: bytes)
            let chain = try importedChain(owner: receipt.owner, head: receipt.head, context: context)
            guard chain.count == 3 else { throw FollowingMigration.Failure.invalidRevision }
            return 1 + copies.count
        }
    }
}
#endif

#if DEBUG
extension CloudFollowingStorage {
    static func verifyParallelCopy(_ state: FollowingRecoveryHistory, in container: NSPersistentContainer) async throws {
        let context = container.newBackgroundContext()
        let expected = try await context.perform {
            try context.setQueryGenerationFrom(.current)
            let (head, rows) = try readLineage(state, context: context)
            try checkLegacy(state.current.revision, in: context)
            guard rows.count == state.earlier.count + 1 else { throw FollowingMigration.Failure.missingSource }
            return try snapshot(head, copies: rows, current: state.current.revision)
        }
        try await verifyPrivateRecords(expected, kept: state.retainedIDs, source: .privateCloud, in: container)
    }
}
#endif
