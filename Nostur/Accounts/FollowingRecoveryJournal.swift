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

    // A restart may finish the exact same capture. Another capture can
    // contain the only surviving copy of a different list.
    func initialCapture(_ source: FollowingMigration) throws -> Capture {
        let expected = try directory(for: source)
        do {
            let folders = try FileManager.default.contentsOfDirectory(at: expected.deletingLastPathComponent(),
                                                                      includingPropertiesForKeys: nil)
            guard folders.allSatisfy({ $0.lastPathComponent == expected.lastPathComponent }) else {
                throw FollowingMigration.Failure.conflictingRows
            }
        } catch CocoaError.fileReadNoSuchFile { }
        return try capture(source)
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

/// Keep the compatibility row intact during migration. Only a verified
/// protected revision can authorize subsequent edits.
actor FollowingParallelCopy {
    private let directory: URL
    private let journal: FollowingRecoveryJournal
    private let store: NSPersistentContainer
    private var buffers: [String: FollowingRecoveryBuffer] = [:]
    private var matchedOwners = Set<String>()
    #if DEBUG
    private var recoveryPause: (@Sendable () async throws -> Void)?
    private(set) var lastHoldReason: String?
    func pauseRecoveryForProbe(_ pause: @escaping @Sendable () async throws -> Void) {
        recoveryPause = pause
    }
    private func noteHold(_ reason: String) { lastHoldReason = reason }
    #else
    private func noteHold(_ reason: String) {}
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

    func refresh(eligible: [String: LegacyFollowingRow]? = nil) async throws -> Report {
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
                guard source.rows.count == 1,
                      eligible == nil || eligible?[source.owner] == source.rows[0] else { throw FollowingMigration.Failure.conflictingRows }
                let membership = try source.membership()
                let buffer = try await open(source)
                let state = await buffer.snapshot()
                guard state.review == nil, state.pending == nil, state.mirrorIntent == nil,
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
        if let saved = try FollowingRecoveryBuffer.savedHistory(owner: key, directory: directory) {
            return try await openForResolution(saved)
        }
        // Never start a new journal while either half of a remote copy is
        // present. A receiving device can already have several revisions.
        if try await hasProtectedRecords(key) {
            guard case .current(let read) = try await CloudFollowingStorage.startup(
                owner: key, event: nil, directory: directory, expectedRow: source.rows[0], in: store
            ) else { throw FollowingMigration.Failure.conflictingRows }
            let chain = try await CloudFollowingStorage.editHistory(owner: key, head: read.revisionID, in: store)
            guard try source.prepare(id: read.revisionID) == chain.current.revision else {
                throw FollowingMigration.Failure.sourceChanged
            }
            return try await openForResolution(chain)
        }
        let capture = try await journal.initialCapture(source)
        try await CloudFollowingStorage.copyInitial(capture, journal: journal, in: store)
        return try await openForResolution(.init(verified: source.prepare(id: capture.id), at: Date()))
    }

    private func hasProtectedRecords(_ owner: String) async throws -> Bool {
        let context = store.newBackgroundContext()
        return try await context.perform {
            for entity in ["CloudFollowingList", "CloudFollowingRevision"] {
                let request = NSFetchRequest<NSManagedObject>(entityName: entity)
                request.predicate = NSPredicate(format: "ownerPubkey == %@", owner)
                request.fetchLimit = 1
                if try context.count(for: request) > 0 { return true }
            }
            return false
        }
    }

    // Server verification must never occupy the queue used for user edits.
    func maintainHistory(owner: String, row: LegacyFollowingRow,
                         source: CloudFollowingStorage.RetentionSource = .privateCloud,
                         eligible: @escaping @MainActor @Sendable () -> Bool) async throws {
        guard let buffer = buffers[owner] else { return }
        let state = await buffer.snapshot()
        guard state.rootAliases == nil, state.mirrorIntent == nil,
              state.relayGuard == nil || state.relayGuard?.boundary != nil,
              !state.pruningCandidates(required: []).isEmpty,
              try FollowingMigration(owner: owner, rows: [row]).prepare(id: state.current.revision.id) == state.current.revision
        else { return }
        // Receipts contain the keys for Refollow all. During the cumulative
        // wipe window we also need the intervening revisions to replay edits.
        let context = store.newBackgroundContext()
        let recent = try await context.perform {
            try FollowingRemovalReceipt.recentLosses(owner: owner, now: Date(), history: state, in: context)
        }
        guard recent.people.isEmpty, await eligible(), buffers[owner] === buffer else { return }
        try await buffer.prune(required: [], in: store, source: source, expected: state.current.revision.id,
                               eligible: eligible)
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
        guard let buffer = buffers[event.publicKey] else { throw FollowingMigration.Failure.missingSource }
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
    // A cheap trigger only. The writer must still verify the complete
    // lineage, account and signed event before advancing anything.
    func hasCompetingHistory(owner: String) async throws -> Bool {
        guard let local = try FollowingRecoveryBuffer.savedHistory(owner: owner, directory: directory),
              local.pending == nil, local.review == nil,
              local.mirrorIntent == nil, local.rootAliases == nil else { return false }
        let entries = local.earlier + [local.current]
        let ids = entries.map { $0.revision.id.uuidString } + entries.compactMap { entry -> String? in
            guard let merge = entry.merge, merge.exportedChildDigest != nil else { return nil }
            return merge.local.uuidString
        }
        let context = store.newBackgroundContext()
        return try await context.perform {
            let request = NSFetchRequest<CloudFollowingRevision>(entityName: "CloudFollowingRevision")
            request.predicate = NSPredicate(format: "ownerPubkey == %@ AND NOT (revisionID IN %@)", owner, ids)
            request.fetchLimit = 1
            return try context.count(for: request) > 0
        }
    }

    enum Incoming: Equatable, Sendable {
        case ordinary
        case aligned(UUID)
        case combined(CloudFollowingStorage.ProtectedRead)
        case reviewChanges(FollowingRecoveryHistory.Reconciliation)
        case legacyReview(missing: Set<String>, hashtags: Set<String>)
        case awaitingRelay(UUID)
        case alignedSigned(UUID, added: Set<String>, removed: Set<String>)
    }

    // Older builds update CloudAccount without advancing the protected head.
    // Only an exact live list can corroborate additions and hashtag changes. A signature
    // is never approval to remove anyone or evidence that this device published.
    private func reconcileLegacy(_ event: NEvent, row: LegacyFollowingRow, head: UUID,
                                 saved: FollowingRecoveryHistory?,
                                 stillCurrent: @MainActor @Sendable () -> Bool) async throws -> Incoming {
        let owner = event.publicKey
        let source = FollowingMigration(owner: owner, rows: [row])
        let members = try source.membership()
        guard event.kind == .contactList, try event.verified(logInvalidID: false),
              Set(event.pTags()) == members.people, Set(event.tTags()) == members.hashtags,
              saved?.pending?.publications == nil, saved?.mirrorIntent == nil, saved?.review == nil,
              saved?.relayGuard?.boundary?.precedesOrMatches(event) ?? (saved?.relayGuard == nil)
        else { noteHold(Set(event.pTags()) == members.people ? "legacyGuard" : "legacyRow"); throw FollowingMigration.Failure.sourceChanged }
        let imported = try await CloudFollowingStorage.reviewHistory(owner: owner, row: row, in: store)
        let tip = imported.current.revision
        guard tip.id == head, saved == nil || saved?.current.revision == tip,
              FollowingRecoveryHistory.parentMerge(of: event.id, in: imported.earlier + [imported.current]) == nil,
              await stillCurrent() else { noteHold("legacyHead"); throw FollowingMigration.Failure.conflictingRows }
        let base = saved?.pending?.revision ?? tip
        let missing = try base.unpack().subtracting(members.people)
        let tags = Set(base.hashtags).subtracting(members.hashtags)
        if !missing.isEmpty { return .legacyReview(missing: missing, hashtags: tags) }
        let buffer = try await openForResolution(saved ?? imported)
        guard await stillCurrent() else { noteHold("legacyStale"); throw FollowingMigration.Failure.sourceChanged }
        let id = try await buffer.acceptLegacyMembership(source, from: base, event: event)
        try await verify(id, owner: owner, row: row)
        return .aligned(id)
    }

    /// Check only a signed kind 3 from the normal importer. A missing branch
    /// stays pending. This writer never asks a signer or contacts a relay.
    func resolveIncoming(_ event: NEvent, row: LegacyFollowingRow, cached: Bool = false,
                         approved: FollowingRecoveryHistory.Reconciliation? = nil,
                         acceptSigned: Bool = false,
                         stillCurrent: @MainActor @Sendable () -> Bool) async throws -> Incoming {
        let owner = event.publicKey
        #if DEBUG
        lastHoldReason = nil
        #endif
        if let approved {
            guard approved.owner == owner, approved.evidence.eventID == event.id,
                  try FollowingMigration(owner: owner, rows: [row]).membership() == approved.source
            else { noteHold("approved"); throw FollowingMigration.Failure.sourceChanged }
        }
        let context = store.newBackgroundContext()
        let heads = try await context.perform {
            let request = NSFetchRequest<CloudFollowingList>(entityName: "CloudFollowingList")
            request.predicate = NSPredicate(format: "ownerPubkey == %@", owner)
            return try context.fetch(request).map { head -> UUID in
                guard let id = head.revisionID.flatMap(UUID.init(uuidString:)) else { throw FollowingMigration.Failure.invalidRevision }
                return id
            }
        }
        let saved = try FollowingRecoveryBuffer.savedHistory(owner: owner, directory: directory)
        guard !heads.isEmpty else {
            if saved != nil { noteHold("noHead"); throw FollowingMigration.Failure.missingSource }
            return .ordinary
        }
        // A restart forgets the in-memory relay high-water mark. The last
        // removal guard alone cannot exclude keys from even older removals.
        if let saved, saved.resolution?.choice == .remove,
           saved.resolution?.revisionID == saved.current.revision.id,
           let boundary = saved.relayGuard?.boundary, !boundary.precedesOrMatches(event) {
            noteHold("staleBoundary"); throw FollowingMigration.Failure.sourceChanged
        }
        if cached {
            let check = try await CloudFollowingStorage.startup(owner: owner, event: event, directory: directory,
                                                               expectedRow: row, in: store)
            guard case .current = check else { noteHold("cached"); throw FollowingMigration.Failure.sourceChanged }
            return .ordinary
        }
        // A signed list that already matches this device must not stay held
        // just because CloudKit still has leftover revision records.
        if approved == nil, heads.count == 1, let saved,
           (try? await CloudFollowingStorage.reviewHistory(owner: owner, row: row, in: store)) == nil,
           try await CloudFollowingStorage.leftoverRevisionsAreSuperseded(owner: owner, history: saved, allowed: Set(event.pTags()), in: store),
           let accepted = try await acceptSignedRow(event, row: row, saved: saved, stillCurrent: stillCurrent) {
            return accepted
        }
        let aliases = saved?.rootAliases ?? []
        let active = heads.filter { !aliases.contains($0) }
        let known = saved.map { $0.earlier + [$0.current] } ?? []
        if heads.count > 1 {
            guard Set(heads).count == heads.count else { noteHold("dupHeads"); throw FollowingMigration.Failure.conflictingRows }
            if !aliases.isEmpty, active.count == 1, known.contains(where: { $0.revision.id == active[0] }) {
                let check = try await CloudFollowingStorage.startup(owner: owner, event: nil, directory: directory,
                                                                   expectedRow: row, in: store)
                switch check {
                case .current, .localEdits: return .ordinary
                default: noteHold("aliasHead"); throw FollowingMigration.Failure.conflictingRows
                }
            }
            let receipts = try await journal.verifiedCopies(for: owner, startup: true)
            guard let certified = try await CloudFollowingStorage.certifiedRoots(owner: owner, row: row, event: event,
                                                                                verified: receipts, in: store),
                  await stillCurrent() else { noteHold("multiHead"); throw FollowingMigration.Failure.sourceChanged }
            let buffer = try await openForResolution(saved ?? certified)
            try await buffer.adoptVerifiedChain(certified)
            let id = certified.current.revision.id
            try await verify(id, owner: owner, row: row)
            return .aligned(id)
        }

        guard aliases.isEmpty else { noteHold("aliases"); throw FollowingMigration.Failure.conflictingRows }
        // A signed descendant may reach us while CloudAccount still contains
        // the last accepted list. Treat that exact base like any older ancestor.
        if let saved, saved.pending == nil, saved.mirrorIntent == nil, saved.review == nil,
           let legacy = try? FollowingMigration(owner: owner, rows: [row]).prepare(id: saved.current.revision.id),
           try legacy.unpack().count > Set(event.pTags()).count,
           Set(event.pTags()).isSubset(of: try legacy.unpack()),
           known.contains(where: { $0.revision.packedKeys == legacy.packedKeys && $0.revision.hashtags == legacy.hashtags }),
           let remote = try? await CloudFollowingStorage.reviewHistory(owner: owner, row: row, in: store),
           remote.current.revision.id == heads[0], try remote.current.revision.unpack() == Set(event.pTags()),
           legacy != saved.current.revision || remote.current.publications?.last?.eventID == event.id,
           remote.current.revision.id == saved.current.revision.id ||
             remote.earlier.contains(where: { $0.revision == saved.current.revision }) {
            let receipts = try await FollowingRemovalReceipt.notices(owner: owner, in: store).map(\.receipt)
            let buffer = try await openForResolution(saved)
            guard await stillCurrent() else { noteHold("repairStale"); throw FollowingMigration.Failure.sourceChanged }
            do { try await buffer.repairAncestor(row, remote: remote, event: event, receipts: receipts) }
            catch { noteHold("repairAncestor"); throw error }
            guard await stillCurrent() else { noteHold("repairStale"); throw FollowingMigration.Failure.sourceChanged }
            let members = try FollowingMigration(owner: owner, rows: [row]).membership()
            let repaired = try await mirror(remote.current.revision, replacing: row, silent: members.silent)
            try await verify(heads[0], owner: owner, row: repaired)
            return .aligned(heads[0])
        }
        // When local protected history already matches the signed remote
        // head, a stale CloudAccount must not keep the list held forever.
        if !cached, let saved, saved.pending == nil, saved.mirrorIntent == nil, saved.review == nil,
           saved.relayGuard == nil || saved.relayGuard?.boundary != nil,
           let remote = try? await CloudFollowingStorage.reviewHistory(owner: owner, row: row, in: store),
           remote.current.revision.id == heads[0],
           try remote.current.revision.unpack() == Set(event.pTags()),
           Set(event.tTags()) == Set(remote.current.revision.hashtags),
           remote.current.publications?.last?.eventID == event.id,
           event.kind == .contactList, try event.verified(logInvalidID: false) {
            let source = FollowingMigration(owner: owner, rows: [row])
            let members = try source.membership()
            let localPeople = try saved.current.revision.unpack()
            let remotePeople = try remote.current.revision.unpack()
            let rowMatches = members.people == remotePeople && members.hashtags == Set(remote.current.revision.hashtags)
            let localMatches = localPeople == remotePeople && saved.current.revision.hashtags == remote.current.revision.hashtags
            let mixed = !remotePeople.isSubset(of: localPeople) && !localPeople.isSubset(of: remotePeople)
            var knownPeople = localPeople
            for entry in saved.earlier { knownPeople.formUnion(try entry.revision.unpack()) }
            // A CloudAccount addition that is not in protected history must
            // stay put. Only realign a stale row whose people are already known.
            if localMatches && !rowMatches && members.people.isSubset(of: knownPeople) || mixed {
                return try await applyVerifiedSignedHead(remote, event: event, row: row, saved: saved,
                                                         localPeople: localPeople, remotePeople: remotePeople,
                                                         rowMatches: rowMatches, localMatches: localMatches,
                                                         stillCurrent: stillCurrent)
            }
        }
        if saved == nil {
            // A fresh device may have received the merged head before either
            // parent event. Do not feed that stale event to the additive import.
            let check = try await CloudFollowingStorage.startup(owner: owner, event: event, directory: directory,
                                                               expectedRow: row, in: store)
            if case .awaitingRelay(let id) = check { return .awaitingRelay(id) }
            if case .combined(let read) = check { return .combined(read) }
            if case .current = check { return .ordinary }
        }
        if saved == nil || saved?.current.revision.id == heads[0] {
            let tip = saved?.pending?.revision ?? saved?.current.revision
            let mirror = try FollowingMigration(owner: owner, rows: [row]).prepare(id: tip?.id ?? heads[0])
            if mirror != tip {
                // Distinguish an unrelated relay event from a legacy write.
                // A fresh device must also prove the history has no siblings.
                let state = try await CloudFollowingStorage.startup(owner: owner, event: nil, directory: directory,
                                                                   expectedRow: row, in: store)
                switch state {
                case .membershipMismatch:
                    return try await reconcileLegacy(event, row: row, head: heads[0], saved: saved, stillCurrent: stillCurrent)
                case .current, .localEdits: break
                default: noteHold("legacyStartup"); throw FollowingMigration.Failure.conflictingRows
                }
            }
        }
        guard let saved else { return .ordinary }
        if known.contains(where: { $0.revision.id == heads[0] }) {
            // Winning a head race is not permission to ignore an extra child.
            // Keep the incoming list held until the displaced writer merges.
            if saved.current.publications != nil || saved.current.merge?.exportedChildDigest != nil {
                let state = try await CloudFollowingStorage.startup(owner: owner, event: nil, directory: directory,
                                                                   expectedRow: row, in: store)
                switch state {
                case .conflict, .waiting: noteHold("headRace"); throw FollowingMigration.Failure.conflictingRows
                default: break
                }
            }
            // Later unrelated lists still need Guardian's normal wipe checks.
            guard FollowingRecoveryHistory.parentMerge(of: event.id, in: known) != nil else { return .ordinary }
        }
        let matchingGroup = saved.pending?.publications?.count == 1 &&
            saved.pending?.publications?.first?.eventID == event.id
        guard saved.review == nil, saved.pending == nil || matchingGroup, saved.mirrorIntent == nil,
              saved.relayGuard == nil || saved.relayGuard?.boundary != nil else {
            noteHold(saved.pending != nil ? "pending" : saved.review != nil ? "review" : saved.mirrorIntent != nil ? "mirror" : "unboundGuard")
            throw FollowingMigration.Failure.conflictingRows
        }
        if saved.pending == nil, !known.contains(where: { $0.revision.id == heads[0] }),
           let remote = try? await CloudFollowingStorage.reviewHistory(owner: owner, row: row, in: store),
           remote.current.revision.id == heads[0], remote.current.publications?.last?.eventID == event.id,
           !remote.earlier.contains(where: { $0.revision == saved.current.revision }),
           let parent = remote.earlier.last, let visible = try? saved.current.revision.unpack(),
           try visible.isSubset(of: parent.revision.unpack()), try remote.current.revision.unpack().isStrictSubset(of: visible),
           try FollowingMigration(owner: owner, rows: [row]).prepare(id: heads[0]) == remote.current.revision {
            let copies = try await journal.verifiedCopies(for: owner, startup: true)
            let chain = remote.earlier + [remote.current]
            guard copies.allSatisfy({ copy in chain.contains(where: { $0.revision == copy }) || remote.recognizesRoot(copy) })
            else { noteHold("batchCopies"); throw FollowingMigration.Failure.conflictingRows }
            let buffer = try await openForResolution(saved)
            guard await stillCurrent() else { noteHold("batchStale"); throw FollowingMigration.Failure.sourceChanged }
            do { try await buffer.finishRemovalBatch(remote, event: event, expected: saved) }
            catch { noteHold("finishBatch"); throw error }
            try await verify(heads[0], owner: owner, row: row)
            return .aligned(heads[0])
        }
        // A receipt-backed removal has no local publication to replay.
        // Never apply it to a competing branch, a stale row or a partial import.
        if !known.contains(where: { $0.revision.id == heads[0] }),
           let remote = try? await CloudFollowingStorage.reviewHistory(owner: owner, row: row, in: store),
           remote.current.revision.id == heads[0],
           remote.earlier.contains(where: { $0.revision == saved.current.revision }) ||
             (saved.current.parentID != nil && saved.current.parentID == remote.current.parentID &&
              remote.current.publications == nil && saved.current.publications?.last?.eventID == event.id),
           remote.current.merge == nil {
            let source = FollowingMigration(owner: owner, rows: [row])
            let aligned = try source.prepare(id: heads[0]) == remote.current.revision
            // CloudAccount can arrive out of order. Repair only the exact
            // parent of our own signed edit, never a divergent legacy list.
            if !aligned {
                guard let parent = remote.earlier.last?.revision,
                      remote.current.parentID == parent.id,
                      saved.current.parentID == parent.id || matchingGroup,
                      saved.current.publications?.last?.eventID == event.id || matchingGroup,
                      try source.prepare(id: parent.id) == parent else {
                    noteHold("advanceRow"); throw FollowingMigration.Failure.sourceChanged
                }
            }
            let receipts = try await FollowingRemovalReceipt.notices(owner: owner, in: store).map(\.receipt)
            let buffer = try await openForResolution(saved)
            guard await stillCurrent() else { noteHold("advanceStale"); throw FollowingMigration.Failure.sourceChanged }
            do { try await buffer.advance(to: remote, event: event, receipts: receipts, repair: aligned ? nil : row) }
            catch { noteHold("advance"); throw error }
            var verifiedRow = row
            if !aligned {
                guard await stillCurrent() else { throw FollowingMigration.Failure.sourceChanged }
                verifiedRow = try await mirror(remote.current.revision, replacing: row, silent: source.membership().silent)
            }
            try await verify(heads[0], owner: owner, row: verifiedRow)
            return .aligned(heads[0])
        }
        guard saved.pending == nil else { noteHold("pending"); throw FollowingMigration.Failure.conflictingRows }
        let decision = try await CloudFollowingStorage.startup(owner: owner, event: event, directory: directory,
                                                               expectedRow: row, in: store)
        guard await stillCurrent() else { noteHold("startupStale"); throw FollowingMigration.Failure.sourceChanged }
        let id: UUID
        switch decision {
        case .reconcile(let proposal):
            let buffer = try await openForResolution(saved)
            if proposal.local == proposal.base, proposal.source.people == proposal.people,
               proposal.source.hashtags == proposal.hashtags {
                // Already on the signed descendant. Advance only the local
                // journal and leave the synced head and account untouched.
                let next = try await CloudFollowingStorage.editHistory(owner: owner, head: proposal.remote, in: store)
                guard next.current.publications?.last?.eventID == event.id,
                      try saved.reconcile(with: next.earlier + [next.current], legacy: proposal.source, event: event) == proposal,
                      await stillCurrent() else { throw FollowingMigration.Failure.sourceChanged }
                try await buffer.adoptVerifiedChain(next)
                try await verify(proposal.remote, owner: owner, row: row)
                return .aligned(proposal.remote)
            }
            // Never silently choose between two independent edits. Recompute
            // on tap so approval cannot follow a changed account or relay event.
            guard approved == proposal else { return .reviewChanges(proposal) }
            id = try await buffer.apply(proposal, event: event, in: store, expectedRow: row)
        case .resumeMerge(let revision):
            guard event.kind == .contactList, try event.verified(logInvalidID: false)
            else { noteHold("resumeSig"); throw FollowingMigration.Failure.invalidRevision }
            let buffer = try await openForResolution(saved)
            try await buffer.resumeMerge(id: revision, in: store)
            id = revision
        case .combined(let read): return .combined(read)
        case .awaitingRelay(let revision): return .awaitingRelay(revision)
        case .current: return .ordinary
        default:
            if case .conflict = decision,
               let remote = try? await CloudFollowingStorage.reviewHistory(owner: owner, row: row, in: store),
               remote.current.revision.id == heads[0],
               try remote.current.revision.unpack() == Set(event.pTags()),
               remote.current.publications?.last?.eventID == event.id,
               let localPeople = try? saved.current.revision.unpack(),
               let remotePeople = try? remote.current.revision.unpack(),
               localPeople != remotePeople {
                let members = try FollowingMigration(owner: owner, rows: [row]).membership()
                return try await applyVerifiedSignedHead(remote, event: event, row: row, saved: saved,
                                                         localPeople: localPeople, remotePeople: remotePeople,
                                                         rowMatches: members.people == remotePeople,
                                                         localMatches: false, stillCurrent: stillCurrent)
            }
            // A verified signed kind 3 with ordinary changes still updates
            // this device when CloudKit history cannot be read.
            if case .conflict = decision,
               event.kind == .contactList, (try? event.verified(logInvalidID: false)) == true {
                let members = try FollowingMigration(owner: owner, rows: [row]).membership()
                let incoming = Set(event.pTags())
                if incoming != members.people {
                    do {
                        try FollowingRemovalPolicy.check(before: members.people, incoming: incoming,
                                                          earlier: [], baseline: nil)
                        return .ordinary
                    } catch is FollowingRemovalPolicy.NeedsReview {
                        throw FollowingRemovalPolicy.NeedsReview(earlier: members.people.subtracting(incoming))
                    }
                } else {
                    return .ordinary
                }
            }
            noteHold(Self.startupHoldCode(decision))
            throw FollowingMigration.Failure.conflictingRows
        }
        // A parent relay event is stale after a merge. Feeding it to
        // Guardian here could resurrect an explicitly removed contact.
        let result = try await CloudFollowingStorage.startup(owner: owner, event: event, directory: directory, in: store)
        switch result {
        case .combined(let read) where read.revisionID == id: return .combined(read)
        case .current(let read) where read.revisionID == id: return .aligned(id)
        case .awaitingRelay(let revision) where revision == id: return .awaitingRelay(id)
        default: noteHold("postStartup"); throw FollowingMigration.Failure.sourceChanged
        }
    }

    // Ordinary additions already present on CloudAccount and in the signed
    // kind 3 can advance local history without a clean CloudKit chain.
    private func acceptSignedRow(_ event: NEvent, row: LegacyFollowingRow, saved: FollowingRecoveryHistory,
                                 stillCurrent: @MainActor @Sendable () -> Bool) async throws -> Incoming? {
        let owner = event.publicKey
        guard event.kind == .contactList, (try? event.verified(logInvalidID: false)) == true,
              saved.pending?.publications == nil, saved.mirrorIntent == nil, saved.review == nil,
              saved.relayGuard?.boundary?.precedesOrMatches(event) ?? true
        else { return nil }
        let source = FollowingMigration(owner: owner, rows: [row])
        let members = try source.membership()
        guard Set(event.pTags()) == members.people, Set(event.tTags()) == members.hashtags else { return nil }
        let base = saved.pending?.revision ?? saved.current.revision
        let localPeople = try base.unpack()
        let localTags = Set(base.hashtags)
        if localPeople == members.people && localTags == members.hashtags {
            return await stillCurrent() ? .ordinary : nil
        }
        guard localPeople.isSubset(of: members.people), localTags.isSubset(of: members.hashtags),
              members.people.isDisjoint(with: members.silent) else { return nil }
        try FollowingRemovalPolicy.check(before: localPeople, incoming: members.people, earlier: [], baseline: nil)
        let buffer = try await openForResolution(saved)
        guard await stillCurrent() else { noteHold("signedRowStale"); throw FollowingMigration.Failure.sourceChanged }
        let id = try await buffer.acceptLegacyMembership(source, from: base, event: event)
        return .aligned(id)
    }

    private func applyVerifiedSignedHead(_ remote: FollowingRecoveryHistory, event: NEvent, row: LegacyFollowingRow,
                                         saved: FollowingRecoveryHistory, localPeople: Set<String>, remotePeople: Set<String>,
                                         rowMatches: Bool, localMatches: Bool,
                                         stillCurrent: @MainActor @Sendable () -> Bool) async throws -> Incoming {
        let owner = event.publicKey
        let members = try FollowingMigration(owner: owner, rows: [row]).membership()
        try FollowingRemovalPolicy.check(before: localPeople.union(members.people),
                                          incoming: remotePeople, earlier: [], baseline: nil)
        guard remotePeople.isDisjoint(with: members.silent) else { throw FollowingMigration.Failure.privacyConflict }
        let copies = try await journal.verifiedCopies(for: owner, startup: true)
        let chain = remote.earlier + [remote.current]
        let copiesFit = copies.allSatisfy({ copy in chain.contains(where: { $0.revision == copy }) || remote.recognizesRoot(copy) })
        guard copiesFit || !localMatches else { noteHold("signedCopies"); throw FollowingMigration.Failure.conflictingRows }
        let buffer = try await openForResolution(saved)
        guard await stillCurrent() else { noteHold("signedStale"); throw FollowingMigration.Failure.sourceChanged }
        do {
            try await buffer.alignSignedHead(remote, event: event, row: row, expected: saved,
                                            replaceLocal: !localMatches || saved.current.revision.id != remote.current.revision.id)
        } catch {
            noteHold("alignSigned"); throw error
        }
        var verifiedRow = row
        if !rowMatches {
            guard await stillCurrent() else { noteHold("signedStale"); throw FollowingMigration.Failure.sourceChanged }
            verifiedRow = try await mirror(remote.current.revision, replacing: row, silent: members.silent)
        }
        try await verify(remote.current.revision.id, owner: owner, row: verifiedRow)
        if localMatches { return .aligned(remote.current.revision.id) }
        return .alignedSigned(remote.current.revision.id,
                              added: remotePeople.subtracting(localPeople),
                              removed: localPeople.subtracting(remotePeople))
    }

    private static func startupHoldCode(_ decision: CloudFollowingStorage.StartupDecision) -> String {
        switch decision {
        case .waiting: return "startupWaiting"
        case .conflict: return "startupConflict"
        case .membershipMismatch: return "startupMismatch"
        case .pendingReview: return "startupReview"
        case .localEdits: return "startupLocalEdits"
        case .equivalentRoots: return "startupRoots"
        case .resolved: return "startupResolved"
        case .finishLocalRestore: return "startupRestore"
        case .review: return "startupLegacyReview"
        default: return "startupOther"
        }
    }

    private func openForResolution(_ seed: FollowingRecoveryHistory) async throws -> FollowingRecoveryBuffer {
        let owner = seed.current.revision.owner
        if let buffer = buffers[owner] { return buffer }
        let buffer = try await FollowingRecoveryBuffer.open(directory: directory, seed: seed, now: Date())
        await buffer.mirrorFinalizedGroups(in: store)
        buffers[owner] = buffer
        return buffer
    }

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
            let hasRecords = try await hasProtectedRecords(owner)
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

    func validates(_ group: FollowingRemovalGroup) async throws -> Bool {
        let notices = try await FollowingRemovalReceipt.notices(owner: group.owner, in: store)
        return try FollowingRemovalGroup.detail(owner: group.owner, eventIDs: group.eventIDs, notices: notices)?.people == group.people
    }

    func prepareReview(owner: String, base: UUID, row: LegacyFollowingRow, event: NEvent?,
                       missing: Set<String>, choice: FollowingRecoveryHistory.Resolution.Choice,
                       automaticAfter previous: NEvent? = nil, restoringEarlier: Set<String> = []) async throws
        -> FollowingRecoveryBuffer.PreparedReview {
        guard let buffer = buffers[owner] else { throw FollowingMigration.Failure.missingSource }
        return try await buffer.prepareReview(base: base, row: row, event: event, missing: missing,
                                              choice: choice, in: store, automaticAfter: previous, restoringEarlier: restoringEarlier)
    }

    func commitReview(_ decision: FollowingRecoveryBuffer.PreparedReview, owner: String) async throws -> FollowingMigration.Revision {
        guard let buffer = buffers[owner] else { throw FollowingMigration.Failure.missingSource }
        return try await buffer.commitReview(decision)
    }

    // Ordinary Follow/Unfollow already changed CloudAccount. Record that
    // membership even when local protected history is behind the row.
    func acceptOrdinaryRow(owner: String, row: LegacyFollowingRow) async throws -> UUID? {
        do {
            _ = try await editBase(owner: owner, row: row, reviewing: true)
        } catch {
            // The tap already changed CloudAccount. Publish that list even
            // when CloudKit history cannot open.
        }
        guard let buffer = buffers[owner] else { return nil }
        let source = FollowingMigration(owner: owner, rows: [row])
        try await buffer.recordAccepted(source)
        let state = await buffer.snapshot()
        return state.pending?.revision.id ?? state.current.revision.id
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
            return state.recognizesRoot(copy)
        }), let saved = try FollowingRecoveryBuffer.savedHistory(owner: revision.owner, directory: directory),
              saved.mirrorIntent == state.mirrorIntent, saved.review == nil,
              (saved.pending?.revision ?? saved.current.revision) == revision,
              state.review == nil, (state.pending?.revision ?? state.current.revision) == revision,
              let intent = state.mirrorIntent, intent.before == row, intent.target == revision.id, intent.silent == silent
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
            if let receipt = intent.removal {
                guard receipt.owner == revision.owner, receipt.beforeID == state.current.parentID,
                      receipt.eventID == state.resolution?.eventID, state.resolution?.choice == .remove,
                      try receipt.removed() == account.followingPubkeys.subtracting(people)
                else { throw FollowingMigration.Failure.sourceChanged }
                try receipt.insertIfNeeded(in: context)
            }
            if account.followingPubkeys != people { account.followingPubkeys = people }
            if account.followingHashtags != Set(revision.hashtags) { account.followingHashtags = Set(revision.hashtags) }
            if account.privateFollowingPubkeys != silent { account.privateFollowingPubkeys = silent }
            try context.save()
            return LegacyFollowingRow(account)
        }
    }

    // Display only. A matching local recovery copy and protected store can
    // establish the last known list before a relay answers, never permission to sign.
    // The local journal includes edits still in the open group. A new
    // installation can bootstrap from the separate iCloud records alone.
    func primaryList(owner: String, row: LegacyFollowingRow, localOnly: Bool = false) async throws
        -> (FollowingMigration.Revision, FollowingRecoveryHistory.RelayGuard.Boundary?)? {
        let buffer: FollowingRecoveryBuffer
        if let current = buffers[owner] {
            buffer = current
        } else if let saved = try FollowingRecoveryBuffer.savedHistory(owner: owner, directory: directory) {
            buffer = try await openForResolution(saved)
        } else if localOnly {
            return nil
        } else if try await hasProtectedRecords(owner) {
            let history = try await CloudFollowingStorage.reviewHistory(owner: owner, row: row, in: store)
            // A verified, separately stored list takes precedence over the
            // compatibility row, which can arrive earlier or later.
            buffer = try await openForResolution(history)
        } else {
            return nil
        }
        let state = await buffer.snapshot()
        if localOnly, state.relayGuard != nil || state.mirrorIntent != nil { return nil }
        guard state.review == nil, state.mirrorIntent == nil else { throw FollowingMigration.Failure.sourceChanged }
        return (state.pending?.revision ?? state.current.revision, state.acceptedBoundary ?? state.relayGuard?.boundary)
    }

    func saveMembership(_ snapshot: FollowingStore.Snapshot, boundary: FollowingRecoveryHistory.RelayGuard.Boundary?) async throws {
        guard let buffer = buffers[snapshot.key] else { throw FollowingMigration.Failure.missingSource }
        try await buffer.saveMembership(snapshot, boundary: boundary)
    }

    func startupDisplay(owner: String, row: LegacyFollowingRow) async throws -> FollowingStore.Snapshot? {
        let local: FollowingMigration.Revision
        if let saved = try FollowingRecoveryBuffer.savedHistory(owner: owner, directory: directory) {
            guard saved.pending == nil, saved.mirrorIntent == nil, saved.review == nil else { return nil }
            local = saved.current.revision
        } else {
            let copies = try await journal.verifiedCopies(for: owner, startup: true)
            guard copies.count == 1, let initial = copies.first else { return nil }
            local = initial
        }
        let source = FollowingMigration(owner: owner, rows: [row])
        guard try source.prepare(id: local.id) != local else { return nil }
        let remote = try await CloudFollowingStorage.reviewHistory(owner: owner, row: row, in: store)
        guard (remote.earlier + [remote.current]).contains(where: { $0.revision == local }) else { return nil }
        let silent = try source.membership().silent
        return try .init(key: owner, people: local.unpack().subtracting(silent), silent: silent,
                         hashtags: Set(local.hashtags))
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
