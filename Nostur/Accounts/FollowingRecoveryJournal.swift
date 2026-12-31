import CoreData
import CryptoKit
import Foundation

/// Local-only migration evidence. A receipt proves equality at a particular
/// fetch, never iCloud delivery, permission to publish, or which revision wins.
actor FollowingRecoveryJournal {
    struct Capture: Codable, Sendable {
        let id: UUID
        let source: FollowingMigration
    }

    private struct Receipt: Codable { let id: UUID }

    private let root: URL

    init(directory: URL) {
        root = directory.appendingPathComponent("FollowingRecovery-v1", isDirectory: true)
    }

    // Fingerprint the full input, including raw private fields, duplicate row
    // identities and nil values. Identical retries share one immutable capture.
    private func directory(for source: FollowingMigration) throws -> URL {
        guard isValidPubkey(source.owner), source.owner.utf8.count == 64,
              !source.rows.isEmpty, source.rows.allSatisfy({ $0.owner == Data(source.owner.utf8) })
        else { throw FollowingMigration.Failure.wrongAccount }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let digest = SHA256.hash(data: try encoder.encode(source))
        return root.appendingPathComponent(source.owner, isDirectory: true)
            .appendingPathComponent(Data(digest).hexEncodedString2, isDirectory: true)
    }

    /// Write to a sibling first. Installing by hard link never overwrites a
    /// previous attempt, even if a second writer won the race.
    private func install<T: Codable>(_ value: T, at url: URL) throws -> T {
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path) {
            let temporary = url.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
            defer { try? fm.removeItem(at: temporary) }
            let data = try PropertyListEncoder().encode(value)
            #if targetEnvironment(macCatalyst)
            // macOS rejects iOS complete protection. Restrict the staged file
            // to its owner before installing it inside the app sandbox.
            try data.write(to: temporary, options: .withoutOverwriting)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temporary.path)
            #else
            try data.write(to: temporary, options: [.withoutOverwriting, .completeFileProtection])
            #endif
            do {
                try fm.linkItem(at: temporary, to: url)
            } catch CocoaError.fileWriteFileExists {
                // Always reopen and validate the winner.
            }
        }
        return try PropertyListDecoder().decode(T.self, from: Data(contentsOf: url))
    }

    /// Persist before parsing so invalid or competing legacy rows survive.
    func capture(_ source: FollowingMigration) throws -> Capture {
        let folder = try directory(for: source)
        var local = root
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
        var attributes = URLResourceValues()
        attributes.isExcludedFromBackup = true
        try local.setResourceValues(attributes)
        #if targetEnvironment(macCatalyst)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: local.path)
        #endif
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let saved = try install(Capture(id: UUID(), source: source), at: folder.appendingPathComponent("source"))
        guard saved.source.owner == source.owner, saved.source.rows == source.rows
        else { throw FollowingMigration.Failure.invalidRevision }
        return saved
    }

    func stage(_ capture: Capture) throws -> FollowingMigration.Revision {
        let folder = try directory(for: capture.source)
        let revision = try capture.source.prepare(id: capture.id)
        let saved = try install(revision, at: folder.appendingPathComponent("public"))
        guard saved == revision else { throw FollowingMigration.Failure.invalidRevision }
        return saved
    }

    /// Reopen both files and refetch *all* rows for this account, even on a
    /// previously successful run. Never infer freshness from the receipt.
    func verify(_ capture: Capture, in container: NSPersistentContainer) async throws -> FollowingMigration.Revision {
        let folder = try directory(for: capture.source)
        let decoder = PropertyListDecoder()
        let saved = try decoder.decode(Capture.self, from: Data(contentsOf: folder.appendingPathComponent("source")))
        guard saved.id == capture.id, saved.source.owner == capture.source.owner,
              saved.source.rows == capture.source.rows else { throw FollowingMigration.Failure.invalidRevision }
        let revision = try decoder.decode(FollowingMigration.Revision.self, from: Data(contentsOf: folder.appendingPathComponent("public")))
        let context = container.newBackgroundContext()
        let owner = saved.source.owner
        let current = try await context.perform {
            let request = CloudAccount.fetchRequest()
            request.predicate = NSPredicate(format: "publicKey_ == %@", owner)
            let rows = try context.fetch(request).map(LegacyFollowingRow.init)
            return FollowingMigration(owner: owner, rows: rows)
        }
        try saved.source.verify(revision, expectedID: saved.id, current: current)
        let receipt = try install(Receipt(id: saved.id), at: folder.appendingPathComponent("verified"))
        guard receipt.id == saved.id else { throw FollowingMigration.Failure.invalidRevision }
        return revision
    }

    /// Offline recovery returns every locally verified candidate, without
    /// selecting one by directory order, date or list size. Missing storage
    /// and unreadable files must not masquerade as an empty following list.
    func verifiedCopies(for owner: String, startup: Bool = false) throws -> [FollowingMigration.Revision] {
        guard owner.utf8.count == 64, isValidPubkey(owner) else { throw FollowingMigration.Failure.wrongAccount }
        let account = root.appendingPathComponent(owner, isDirectory: true)
        let folders: [URL]
        do { folders = try FileManager.default.contentsOfDirectory(at: account, includingPropertiesForKeys: nil) }
        catch CocoaError.fileReadNoSuchFile where startup { return [] }
        let decoder = PropertyListDecoder()
        var copies: [FollowingMigration.Revision] = []
        for folder in folders {
            let receipt: Receipt
            do {
                receipt = try decoder.decode(Receipt.self, from: Data(contentsOf: folder.appendingPathComponent("verified")))
            } catch CocoaError.fileReadNoSuchFile {
                // An interrupted capture may contain the only surviving copy.
                if startup { throw FollowingMigration.Failure.missingSource }
                continue
            }
            let saved = try decoder.decode(Capture.self, from: Data(contentsOf: folder.appendingPathComponent("source")))
            guard saved.source.owner == owner, saved.id == receipt.id,
                  try directory(for: saved.source).lastPathComponent == folder.lastPathComponent
            else { throw FollowingMigration.Failure.invalidRevision }
            let revision = try decoder.decode(FollowingMigration.Revision.self, from: Data(contentsOf: folder.appendingPathComponent("public")))
            try saved.source.verify(revision, expectedID: receipt.id, current: saved.source)
            copies.append(revision)
        }
        return copies
    }
}

/// Compatibility writer for an enrolled installation. CloudAccount stays
/// authoritative. This path has no signer, relay, restore or pruning actions.
actor FollowingParallelCopy {
    static let enrollmentKey = "followingParallelCopyEnabled"
    private let directory: URL
    private let journal: FollowingRecoveryJournal
    private let store: NSPersistentContainer
    private var buffers: [String: FollowingRecoveryBuffer] = [:]
    private var matchedOwners = Set<String>()
    #if DEBUG
    private var recoveryPause: (@Sendable () async throws -> Void)?
    func pauseRecoveryForProbe(_ pause: @escaping @Sendable () async throws -> Void) {
        recoveryPause = pause
    }
    #endif

    init(directory: URL, store: NSPersistentContainer) {
        self.directory = directory
        self.journal = FollowingRecoveryJournal(directory: directory)
        self.store = store
    }

    struct Report: Sendable {
        var matched = 0
        var missing = 0
        var deferred = 0
        var people = 0
        var hashtags = 0
    }

    func refresh(excluding held: Set<String> = []) async throws -> Report {
        let context = store.newBackgroundContext()
        let sources = try await context.perform {
            let accounts = try context.fetch(CloudAccount.fetchRequest())
            let groups = Dictionary(grouping: accounts, by: { $0.publicKey_ ?? "" })
            return groups.compactMap { owner, rows -> FollowingMigration? in
                guard owner != GUEST_ACCOUNT_PUBKEY else { return nil }
                return FollowingMigration(owner: owner, rows: rows.map(LegacyFollowingRow.init))
            }
        }
        matchedOwners.removeAll()
        var result = Report()
        for source in sources {
            try Task.checkCancellation()
            do {
                guard source.rows.count == 1, !held.contains(source.owner) else { throw FollowingMigration.Failure.conflictingRows }
                let membership = try source.membership()
                let buffer = try await open(source)
                let state = await buffer.snapshot()
                guard state.review == nil, state.pending == nil,
                      try source.prepare(id: state.current.revision.id) == state.current.revision
                else { throw FollowingMigration.Failure.sourceChanged }
                try await CloudFollowingStorage.append(state, in: store)
                matchedOwners.insert(source.owner)
                result.matched += 1
                result.people += membership.people.count
                result.hashtags += membership.hashtags.count
            } catch FollowingMigration.Failure.missingSource where source.rows.first?.people == nil {
                result.missing += 1
            } catch {
                result.deferred += 1
            }
        }
        return result
    }

    private func open(_ source: FollowingMigration) async throws -> FollowingRecoveryBuffer {
        let key = source.owner
        if let buffer = buffers[key] { return buffer }
        let base: FollowingMigration.Revision
        if let saved = try FollowingRecoveryBuffer.savedHistory(owner: key, directory: directory) {
            base = saved.current.revision
        } else if let id = try await CloudFollowingStorage.verifyInitialImport(owner: key, in: store) {
            base = try source.prepare(id: id)
        } else {
            let capture = try await journal.capture(source)
            try await CloudFollowingStorage.copyInitial(capture, journal: journal, in: store)
            base = try source.prepare(id: capture.id)
        }
        let buffer = try await FollowingRecoveryBuffer.open(directory: directory, verified: base)
        await buffer.mirrorFinalizedGroups(in: store)
        buffers[key] = buffer
        return buffer
    }

    /// The caller serializes immutable changes from the account's context.
    /// A legacy replacement alone can never authorize a removal.
    func accepted(_ source: FollowingMigration, previous: FollowingStore.Snapshot?,
                  origin: FollowingStore.Origin, at date: Date) async throws {
        guard let buffer = buffers[source.owner], origin != .cloud else { return }
        let state = await buffer.snapshot()
        let before = state.pending?.revision ?? state.current.revision
        let people = try before.unpack()
        let tags = Set(before.hashtags)
        let next = try source.membership()
        if people == next.people && tags == next.hashtags { return }
        if !people.isSubset(of: next.people) || !tags.isSubset(of: next.hashtags) {
            guard origin == .local || origin == .guardian,
                  previous?.key == source.owner, previous?.people == people, previous?.hashtags == tags
            else { throw FollowingMigration.Failure.sourceChanged }
        }
        try await buffer.recordAccepted(source, at: date)
    }

    func dispatched(_ event: NEvent, batch: FollowingPublicationBatch, row: LegacyFollowingRow) async throws {
        guard let buffer = buffers[event.publicKey] else { return }
        try await batch.dispatched(event, row: row, to: buffer)
    }

    func background() async {
        for buffer in Array(buffers.values) {
            do {
                try await buffer.background()
                try await CloudFollowingStorage.append(buffer.snapshot(), in: store)
            } catch { L.cloud.debug("Following copy deferred until the next comparison.") }
        }
    }

    func forget(_ owner: String) { buffers[owner] = nil }

    #if DEBUG
    func verifyServer() async throws -> Int {
        var count = 0
        for owner in matchedOwners {
            guard let buffer = buffers[owner] else { continue }
            let state = await buffer.snapshot()
            guard state.pending == nil, state.review == nil else { continue }
            try await CloudFollowingStorage.verifyParallelCopy(state, in: store)
            count += 1
        }
        return count
    }
    #endif
}

extension FollowingParallelCopy {
    /// Only a genuinely unmigrated account may use the compatibility path.
    /// A partial import, damaged history or duplicate must never downgrade it.
    func editBase(owner: String, row: LegacyFollowingRow, reviewing: Bool = false) async throws -> UUID? {
        if let buffer = buffers[owner] {
            let state = await buffer.snapshot()
            return state.pending?.revision.id ?? state.current.revision.id
        }
        let history: FollowingRecoveryHistory
        if let saved = try FollowingRecoveryBuffer.savedHistory(owner: owner, directory: directory) {
            history = saved
        } else {
            let context = store.newBackgroundContext()
            let hasRecords = try await context.perform {
                for entity in ["CloudFollowingList", "CloudFollowingRevision"] {
                    let request = NSFetchRequest<NSManagedObject>(entityName: entity)
                    request.predicate = NSPredicate(format: "ownerPubkey == %@", owner)
                    request.fetchLimit = 1
                    if try context.count(for: request) > 0 { return true }
                }
                return false
            }
            if !hasRecords, try await journal.verifiedCopies(for: owner, startup: true).isEmpty { return nil }
            switch try await CloudFollowingStorage.startup(
                owner: owner, event: nil, directory: directory, expectedRow: row, in: store
            ) {
            case .current(let read):
                history = try await CloudFollowingStorage.editHistory(owner: owner, head: read.revisionID, in: store)
            case .membershipMismatch where reviewing:
                // Guardian may already have merged additions from the signed list.
                // This opens the chain only. The decision must verify the union.
                history = try await CloudFollowingStorage.reviewHistory(owner: owner, row: row, in: store)
            default: throw FollowingMigration.Failure.conflictingRows
            }
        }
        let buffer = try await FollowingRecoveryBuffer.open(directory: directory, seed: history, now: Date())
        await buffer.mirrorFinalizedGroups(in: store)
        buffers[owner] = buffer
        let state = await buffer.snapshot()
        return state.pending?.revision.id ?? state.current.revision.id
    }

    func appendReviewed(owner: String, revision: UUID) async throws {
        guard let buffer = buffers[owner] else { throw FollowingMigration.Failure.missingSource }
        let state = await buffer.snapshot()
        guard state.current.revision.id == revision, state.mirrorIntent == nil else {
            throw FollowingMigration.Failure.sourceChanged
        }
        try await CloudFollowingStorage.append(state, in: store)
    }

    func prepareReview(owner: String, base: UUID, row: LegacyFollowingRow, event: NEvent?,
                       missing: Set<String>, choice: FollowingRecoveryHistory.Resolution.Choice) async throws
        -> FollowingRecoveryBuffer.PreparedReview {
        guard let buffer = buffers[owner] else { throw FollowingMigration.Failure.missingSource }
        return try await buffer.prepareReview(base: base, row: row, event: event, missing: missing,
                                              choice: choice, in: store)
    }

    func commitReview(_ decision: FollowingRecoveryBuffer.PreparedReview, owner: String) async throws -> FollowingMigration.Revision {
        guard let buffer = buffers[owner] else { throw FollowingMigration.Failure.missingSource }
        return try await buffer.commitReview(decision)
    }

    func stage(_ edits: FollowingRecoveryHistory.Edits, owner: String, base: UUID,
               row: LegacyFollowingRow, promoting: Set<String>, targetSilent: Set<String>? = nil) async throws -> FollowingMigration.Revision {
        guard let buffer = buffers[owner] else { throw FollowingMigration.Failure.missingSource }
        return try await buffer.stageEdit(edits, from: base, row: row, in: store, promoting: promoting, targetSilent: targetSilent)
    }

    /// Compare the raw row again on the writing context. Its default error
    /// merge policy rejects a concurrent save instead of overwriting it.
    func mirror(_ revision: FollowingMigration.Revision, replacing row: LegacyFollowingRow,
                silent: Set<String>) async throws -> LegacyFollowingRow {
        guard let buffer = buffers[revision.owner] else { throw FollowingMigration.Failure.missingSource }
        let state = await buffer.snapshot()
        let copies = try await journal.verifiedCopies(for: revision.owner, startup: true)
        let chain = state.earlier + [state.current]
        guard copies.allSatisfy({ copy in
            if let entry = chain.first(where: { $0.revision.id == copy.id }) { return entry.revision == copy }
            return copy.owner == revision.owner && state.initialID == copy.id
        }), let saved = try FollowingRecoveryBuffer.savedHistory(owner: revision.owner, directory: directory),
              saved.mirrorIntent == state.mirrorIntent, saved.review == nil,
              (saved.pending?.revision ?? saved.current.revision) == revision,
              state.review == nil, (state.pending?.revision ?? state.current.revision) == revision,
              state.mirrorIntent == .init(before: row, target: revision.id, silent: silent)
        else { throw FollowingMigration.Failure.sourceChanged }
        let context = store.newBackgroundContext()
        return try await context.perform {
            try context.setQueryGenerationFrom(.current)
            try CloudFollowingStorage.checkMirrorLineage(state, in: context)
            let request = CloudAccount.fetchRequest()
            request.predicate = NSPredicate(format: "publicKey_ == %@", revision.owner)
            request.fetchLimit = 2
            let rows = try context.fetch(request)
            guard rows.count == 1, let account = rows.first, LegacyFollowingRow(account) == row else {
                throw FollowingMigration.Failure.sourceChanged
            }
            let people = try revision.unpack()
            guard people.isDisjoint(with: silent) else { throw FollowingMigration.Failure.privacyConflict }
            if account.followingPubkeys != people { account.followingPubkeys = people }
            if account.followingHashtags != Set(revision.hashtags) { account.followingHashtags = Set(revision.hashtags) }
            if account.privateFollowingPubkeys != silent { account.privateFollowingPubkeys = silent }
            try context.save()
            return LegacyFollowingRow(account)
        }
    }

    struct Recovery: Sendable {
        let row: LegacyFollowingRow
        let relayGuard: FollowingRecoveryHistory.RelayGuard
    }

    /// No signing or relay work. A completed save is only verified, never
    /// replayed. A changed row must be reconciled separately.
    func recoverEdit(owner: String, row: LegacyFollowingRow) async throws -> Recovery? {
        guard let saved = try FollowingRecoveryBuffer.savedHistory(owner: owner, directory: directory),
              saved.mirrorIntent != nil || saved.relayGuard != nil else { return nil }
        // A completed handoff can be superseded by later cloud changes.
        // Its local ordering guard only belongs to the matching tip.
        if saved.mirrorIntent == nil, saved.relayGuard?.boundary != nil {
            let tip = saved.pending?.revision ?? saved.current.revision
            guard saved.review == nil, try FollowingMigration(owner: owner, rows: [row]).prepare(id: tip.id) == tip
            else { return nil }
            if saved.pending == nil, let relayGuard = saved.relayGuard {
                return Recovery(row: row, relayGuard: relayGuard)
            }
        }
        guard saved.review == nil, let relayGuard = saved.relayGuard,
              let id = try await editBase(owner: owner, row: row),
              let buffer = buffers[owner] else { throw FollowingMigration.Failure.conflictingRows }
        let state = await buffer.snapshot()
        let tip = state.pending?.revision ?? state.current.revision
        guard id == tip.id, tip == (saved.pending?.revision ?? saved.current.revision),
              saved.mirrorIntent == state.mirrorIntent, saved.relayGuard == state.relayGuard
        else { throw FollowingMigration.Failure.sourceChanged }
        var result = row
        if let intent = saved.mirrorIntent, row == intent.before {
            #if DEBUG
            if let pause = recoveryPause {
                recoveryPause = nil
                try await pause()
            }
            #endif
            result = try await mirror(tip, replacing: row, silent: intent.silent)
        }
        try await verify(id, owner: owner, row: result)
        // The original signing batch is gone. Close its group so the next
        // deliberate edit can prove its own delta from this exact revision.
        if state.pending != nil { try await buffer.background() }
        let finalized = await buffer.snapshot()
        guard finalized.current.revision == tip, finalized.pending == nil, finalized.mirrorIntent == nil
        else { throw FollowingMigration.Failure.sourceChanged }
        try await CloudFollowingStorage.append(finalized, in: store)
        return Recovery(row: result, relayGuard: relayGuard)
    }

    func observedMatchingList(_ event: NEvent) async throws {
        try await buffers[event.publicKey]?.observedMatchingList(event)
    }

    func verify(_ revision: UUID, owner: String, row: LegacyFollowingRow) async throws {
        guard let buffer = buffers[owner] else { throw FollowingMigration.Failure.missingSource }
        _ = try await buffer.verifyEditBase(revision, row: row, in: store)
    }
}
