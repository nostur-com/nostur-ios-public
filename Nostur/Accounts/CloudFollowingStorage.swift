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
