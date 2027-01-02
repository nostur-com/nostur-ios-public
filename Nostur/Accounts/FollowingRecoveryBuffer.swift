import Foundation
import CoreData
import CryptoKit

/// One account and one trusted lineage. Only pass edits accepted by Guardian.
/// Relay candidates and raw legacy rows have separate review and capture paths.
struct FollowingRecoveryHistory: Codable, Sendable {
    typealias Revision = FollowingMigration.Revision

    struct Entry: Codable, Equatable, Sendable {
        let revision: Revision
        let parentID: UUID?
        let day: Int
        let stableID: UUID?
        var publications: [Publication]?
        var merge: Merge?
    }

    struct Pending: Codable, Sendable {
        let first: Date
        let last: Date
        let revision: Revision
        var publications: [Publication]?
        var deadline: Date { min(first.addingTimeInterval(300), last.addingTimeInterval(60)) }
    }

    struct Review: Codable, Sendable {
        let id: UUID
        let protected: Revision
        let eventID: String?
    }

    struct Resolution: Codable, Equatable, Sendable {
        enum Choice: String, Codable, Sendable { case restore, remove, ignore }
        let choice: Choice
        let eventID: String
        let revisionID: UUID
    }

    // Local only. The raw before-image exists only until the compatibility
    // save is verified. Neither private keys nor this marker enter a payload.
    struct MirrorIntent: Codable, Equatable, Sendable {
        let before: LegacyFollowingRow
        let target: UUID
        let silent: Set<String>
        var removal: FollowingRemovalReceipt?
    }

    // Local certificate. The original CloudKit records remain untouched.
    var rootAliases: Set<UUID>?

    func recognizesRoot(_ copy: Revision) -> Bool {
        guard copy.owner == current.revision.owner else { return false }
        if initialID == copy.id { return true }
        let base = earlier.first ?? current
        return rootAliases?.contains(copy.id) == true && base.parentID == nil &&
            base.revision.id == initialID && copy.packedKeys == base.revision.packedKeys &&
            copy.hashtags == base.revision.hashtags && copy.id.uuidString > base.revision.id.uuidString
    }

    var mirrorIntent: MirrorIntent?
    // A handoff gives us an ordering boundary, even when the relay has
    // not caught up yet. Never store a signed event for replay.
    struct RelayGuard: Codable, Equatable, Sendable {
        let edits: Edits
        var boundary: Boundary?

        struct Boundary: Codable, Equatable, Sendable {
            let timestamp: Int
            let id: String

            func precedesOrMatches(_ event: NEvent) -> Bool {
                event.createdAt.timestamp > timestamp || (event.createdAt.timestamp == timestamp && event.id <= id)
            }
        }
    }
    var relayGuard: RelayGuard?
    // Ordering survives restart even when the relay is behind this device.
    var acceptedBoundary: RelayGuard.Boundary?

    // Keep the journal identity across pruning without retaining its payload.
    private(set) var initialID: UUID?
    private(set) var current: Entry
    private(set) var earlier: [Entry] = []
    private(set) var pending: Pending?
    private(set) var review: Review?
    private(set) var resolution: Resolution?

    init(imported entries: [Entry]) throws {
        guard let first = entries.first, let last = entries.last else {
            throw FollowingMigration.Failure.invalidRevision
        }
        // A retained daily checkpoint need not be the original migration.
        initialID = first.parentID == nil ? first.revision.id : nil
        earlier = Array(entries.dropLast())
        current = last
    }

    init(verified: Revision, at date: Date) {
        initialID = verified.id
        current = Entry(revision: verified, parentID: nil, day: Self.day(date), stableID: nil)
    }

    private static func day(_ date: Date) -> Int {
        Int(floor(date.timeIntervalSince1970 / 86400))
    }

    var deadline: Date? { review == nil ? pending?.deadline : nil }

    var retainedIDs: Set<UUID> {
        Set([current.revision.id, current.parentID, current.stableID, review?.protected.id].compactMap { $0 })
    }

    /// The caller attests that Nostur published this exact signed change.
    /// A valid signature alone cannot establish that the user approved it.
    mutating func recordPublication(_ publication: NEvent, edits: Edits, source: FollowingMigration, at date: Date) throws {
        guard review == nil, source.owner == current.revision.owner, publication.publicKey == source.owner,
              publication.kind == .contactList, (try? publication.verified(logInvalidID: false)) == true
        else { throw FollowingMigration.Failure.invalidRevision }
        let accepted = try source.prepare()
        let visible = pending?.revision ?? current.revision
        let people = try accepted.unpack()
        guard Set(publication.pTags()) == people, Set(publication.tTags()) == Set(accepted.hashtags)
        else { throw FollowingMigration.Failure.sourceChanged }
        let proof = Publication(eventID: publication.id, edits: edits)
        // The parallel writer persists the accepted edit before signing.
        // Attribute it only if the explicit batch replays from the trusted base.
        if let group = pending, group.publications == nil,
           group.revision.packedKeys == accepted.packedKeys, group.revision.hashtags == accepted.hashtags {
            var prior = try current.revision.unpack()
            var tags = Set(current.revision.hashtags)
            try edits.apply(to: &prior, tags: &tags)
            guard prior == people, tags.sorted() == accepted.hashtags,
                  !(earlier + [current]).contains(where: { $0.publications?.contains { $0.eventID == publication.id } == true })
            else { throw FollowingMigration.Failure.sourceChanged }
            pending = Pending(first: group.first, last: group.last, revision: group.revision, publications: [proof])
            return
        }
        let previous = pending?.publications ?? current.publications
        if previous?.last == proof, visible.packedKeys == accepted.packedKeys,
           visible.hashtags == accepted.hashtags { return }
        guard !(earlier + [current]).contains(where: { $0.publications?.contains { $0.eventID == publication.id } == true }),
              pending?.publications?.contains(where: { $0.eventID == publication.id }) != true
        else { throw FollowingMigration.Failure.conflictingRows }
        var expected = try visible.unpack()
        var tags = Set(visible.hashtags)
        try edits.apply(to: &expected, tags: &tags)
        guard expected == people, tags.sorted() == accepted.hashtags else { throw FollowingMigration.Failure.sourceChanged }
        flush(at: date)
        // Do not attribute an earlier untracked edit to this publication.
        if pending != nil && pending?.publications == nil { flush(at: date, background: true) }
        pending = Pending(first: pending?.first ?? date, last: date, revision: accepted,
                          publications: (pending?.publications ?? []) + [proof])
    }

    mutating func record(_ revision: Revision, at date: Date) throws {
        guard revision.owner == current.revision.owner else { throw FollowingMigration.Failure.wrongAccount }
        guard review == nil else { throw FollowingMigration.Failure.conflictingRows }
        // A suspended timer must not extend an expired group.
        flush(at: date)
        let visible = pending?.revision ?? current.revision
        guard visible.packedKeys != revision.packedKeys || visible.hashtags != revision.hashtags else { return }
        if pending?.publications != nil { flush(at: date, background: true) }
        if revision.packedKeys == current.revision.packedKeys && revision.hashtags == current.revision.hashtags {
            pending = nil
        } else {
            pending = Pending(first: pending?.first ?? date, last: date, revision: revision)
        }
    }

    mutating func flush(at date: Date, background: Bool = false) {
        guard review == nil, let pending, background || date >= pending.deadline else { return }
        let day = max(current.day, Self.day(background ? min(date, pending.deadline) : pending.deadline))
        earlier.append(current)
        current = Entry(revision: pending.revision, parentID: current.revision.id, day: day,
                        stableID: day > current.day ? current.revision.id : (current.stableID ?? current.revision.id),
                        publications: pending.publications)
        self.pending = nil
    }

    mutating func protect(reviewID: UUID, eventID: String? = nil) {
        guard review == nil else { return }
        review = Review(id: reviewID, protected: pending?.revision ?? current.revision, eventID: eventID)
    }

    mutating func resolve(reviewID: UUID, at date: Date) throws {
        guard review?.id == reviewID, review?.eventID == nil else { throw FollowingMigration.Failure.conflictingRows }
        review = nil
        flush(at: date)
    }

    /// One durable transition. A restart can discover the result without
    /// repeating the signing or publication side effects of a user action.
    mutating func accept(_ candidate: CloudFollowingStorage.StartupReview, choice: Resolution.Choice,
                         at date: Date) throws {
        guard let review, review.eventID == candidate.eventID,
              review.protected == current.revision, current.revision.id == candidate.revisionID,
              candidate.owner == current.revision.owner, pending == nil else {
            throw FollowingMigration.Failure.sourceChanged
        }
        let source = FollowingMigration(owner: candidate.owner, rows: [candidate.row])
        let legacy = try source.membership()
        guard try review.protected.unpack().subtracting(legacy.people) == candidate.missing,
              Set(review.protected.hashtags).subtracting(legacy.hashtags) == candidate.hashtags
        else { throw FollowingMigration.Failure.sourceChanged }
        let accepted = try source.prepare(restoring: choice == .remove ? [] : candidate.missing,
                                          hashtags: choice == .restore ? candidate.hashtags : [])
        self.review = nil
        try record(accepted, at: date)
        flush(at: date, background: true)
        resolution = Resolution(choice: choice, eventID: candidate.eventID, revisionID: current.revision.id)
    }

    // Live Guardian has already merged the incoming additions. Preserve the
    // complete pre-removal list separately, even inside a 60-second group.
    mutating func resolveMerged(_ source: FollowingMigration, event: NEvent?, missing: Set<String>,
                                choice: Resolution.Choice, at date: Date, automatic: Bool = false,
                                restoringEarlier: Set<String> = []) throws {
        let members = try source.membership()
        let tip = pending?.revision ?? current.revision
        let people = try tip.unpack()
        let tags = Set(tip.hashtags)
        guard !missing.isEmpty, missing.isSubset(of: members.people),
              people.isSubset(of: members.people), tags.isSubset(of: members.hashtags),
              mirrorIntent == nil, review == nil else { throw FollowingMigration.Failure.sourceChanged }
        if let event {
            guard event.kind == .contactList, event.publicKey == source.owner,
                  try event.verified(logInvalidID: false),
                  members.people.subtracting(people).isSubset(of: Set(event.pTags())),
                  members.hashtags.subtracting(tags).isSubset(of: Set(event.tTags().map { $0.lowercased() }))
            else { throw FollowingMigration.Failure.sourceChanged }
        } else if people != members.people || tags != members.hashtags {
            throw FollowingMigration.Failure.sourceChanged
        }
        let knownPublication = event.map { candidate in
            pending?.publications?.contains { $0.eventID == candidate.id } == true ||
            (earlier + [current]).contains { entry in
                entry.publications?.contains { $0.eventID == candidate.id } == true ||
                entry.merge?.publications.contains { $0.eventID == candidate.id } == true
            }
        } ?? false
        if automatic && (knownPublication || event == nil || choice != .remove) {
            throw FollowingMigration.Failure.sourceChanged
        }
        try record(source.prepare(), at: date)
        flush(at: date, background: true)
        if choice == .remove {
            var removal: FollowingRemovalReceipt?
            if let event, !knownPublication {
                removal = try FollowingRemovalReceipt(before: current.revision, event: event, missing: missing,
                                                       automaticAt: automatic ? date : nil,
                                                       baselineCount: automatic ? people.count : nil)
            }
            let accepted = try FollowingMigration.pack(owner: source.owner, id: UUID(),
                people: members.people.subtracting(missing), hashtags: members.hashtags)
            try record(accepted, at: date)
            flush(at: date, background: true)
            mirrorIntent = .init(before: source.rows[0], target: current.revision.id, silent: members.silent, removal: removal)
            relayGuard = .init(edits: .init(removed: missing))
            if let event { relayGuard?.boundary = .init(timestamp: event.createdAt.timestamp, id: event.id) }
        } else if choice == .restore, !restoringEarlier.isEmpty {
            guard restoringEarlier.isDisjoint(with: members.people), let event else {
                throw FollowingMigration.Failure.sourceChanged
            }
            try record(source.prepare(restoring: restoringEarlier, hashtags: []), at: date)
            flush(at: date, background: true)
            mirrorIntent = .init(before: source.rows[0], target: current.revision.id, silent: members.silent)
            relayGuard = .init(edits: .init(added: restoringEarlier),
                               boundary: .init(timestamp: event.createdAt.timestamp, id: event.id))
        }
        if let event { resolution = .init(choice: choice, eventID: event.id, revisionID: current.revision.id) }
    }

    // A second device can have the same baseline but no local publication
    // for a removal accepted elsewhere. Require a continuous, verified chain.
    mutating func advance(to remote: Self, event: NEvent, receipts: [FollowingRemovalReceipt]) throws {
        var local = earlier + [current]
        // Another device can accept our signed unfollow before our grouped
        // edit is exported. Both children must prove the same single change.
        if let parent = current.parentID, remote.current.parentID == parent {
            guard let base = earlier.last, base.revision.id == parent,
                  current.merge == nil, remote.current.publications == nil,
                  current.publications?.count == 1, let proof = current.publications?.first,
                  proof.eventID == event.id, !proof.edits.removed.isEmpty,
                  proof.edits == Edits(removed: proof.edits.removed),
                  current.revision.packedKeys == remote.current.revision.packedKeys,
                  current.revision.hashtags == remote.current.revision.hashtags,
                  current.revision.owner == remote.current.revision.owner,
                  try receipts.contains(where: {
                      guard $0.beforeID == parent, $0.owner == event.publicKey,
                            $0.timestamp == event.createdAt.timestamp, $0.eventID == event.id else { return false }
                      return try $0.removed() == proof.edits.removed
                  }) else { throw FollowingMigration.Failure.conflictingRows }
            try Self.validatePublications([base, current], afterCheckpoint: 1)
            local.removeLast()
        }
        let chain = remote.earlier + [remote.current]
        guard pending == nil, review == nil, mirrorIntent == nil, rootAliases == nil,
              relayGuard?.boundary?.precedesOrMatches(event) ?? (relayGuard == nil),
              chain.count > local.count, zip(local, chain).allSatisfy({ a, b in
                  a == b || (a.parentID == nil && b.parentID == nil && a.revision == b.revision)
              }), event.kind == .contactList, event.publicKey == current.revision.owner,
              try event.verified(logInvalidID: false),
              try remote.current.revision.unpack() == Set(event.pTags()),
              Set(remote.current.revision.hashtags) == Set(event.tTags())
        else { throw FollowingMigration.Failure.sourceChanged }
        let suffix = chain.dropFirst(local.count)
        guard let base = local.last else { throw FollowingMigration.Failure.missingSource }
        try Self.validatePublications([base] + suffix, afterCheckpoint: 1)
        var previous = base.revision
        // A relay edit can re-sign identical membership under a new ID.
        // Only a continuous chain of additions may use that signed tip.
        // Inspect every replayed edit, including removals later undone.
        var additionsOnly = true
        var lastRemoval: FollowingRemovalReceipt?
        for entry in suffix {
            let next = entry.revision
            guard entry.parentID == previous.id, entry.merge == nil else {
                throw FollowingMigration.Failure.conflictingRows
            }
            lastRemoval = nil
            if let publications = entry.publications {
                if publications.contains(where: { !$0.edits.removed.isEmpty || !$0.edits.unfollowedTags.isEmpty }) {
                    additionsOnly = false
                }
            } else {
                let old = try previous.unpack()
                let people = try next.unpack()
                let removed = old.subtracting(people)
                guard Set(previous.hashtags).isSubset(of: next.hashtags) else { throw FollowingMigration.Failure.sourceChanged }
                if !removed.isEmpty {
                    additionsOnly = false
                    guard people.isSubset(of: old), previous.hashtags == next.hashtags,
                          let receipt = try receipts.first(where: { receipt in
                              guard receipt.owner == next.owner, receipt.beforeID == previous.id else { return false }
                              return try receipt.removed() == removed
                          }) else { throw FollowingMigration.Failure.sourceChanged }
                    lastRemoval = receipt
                }
            }
            previous = next
        }
        guard additionsOnly || lastRemoval?.eventID == event.id || remote.current.publications?.last?.eventID == event.id else {
            throw FollowingMigration.Failure.sourceChanged
        }
        earlier = remote.earlier
        current = remote.current
        resolution = lastRemoval.map { Resolution(choice: .remove, eventID: $0.eventID, revisionID: current.revision.id) }
        relayGuard = .init(edits: .init(removed: try lastRemoval?.removed() ?? []),
                           boundary: .init(timestamp: event.createdAt.timestamp, id: event.id))
    }

    mutating func adoptSignedRemote(_ remote: Self) throws {
        guard pending == nil, review == nil, mirrorIntent == nil, rootAliases == nil else {
            throw FollowingMigration.Failure.sourceChanged
        }
        earlier = remote.earlier
        current = remote.current
        resolution = remote.resolution
    }

    // A late legacy write can replay an ancestor after this device has
    // already accepted a removal. Require the complete, removal-only path
    // from that exact ancestor to the signed head, including the local tip.
    mutating func repairAncestor(_ row: LegacyFollowingRow, remote: Self, event: NEvent,
                                 receipts: [FollowingRemovalReceipt]) throws {
        let source = FollowingMigration(owner: event.publicKey, rows: [row])
        let local = earlier + [current]
        let chain = remote.earlier + [remote.current]
        guard pending == nil, review == nil, mirrorIntent == nil, rootAliases == nil,
              relayGuard?.boundary?.precedesOrMatches(event) ?? (relayGuard == nil),
              local.count <= chain.count, zip(local, chain).allSatisfy({ a, b in
                  a == b || (a.parentID == nil && b.parentID == nil && a.revision == b.revision)
              }), let index = try local.lastIndex(where: { try source.prepare(id: $0.revision.id) == $0.revision })
        else { throw FollowingMigration.Failure.sourceChanged }
        let base = local[index].revision
        let people = try base.unpack()
        let final = try remote.current.revision.unpack()
        guard final.isStrictSubset(of: people), final.isDisjoint(with: try source.membership().silent),
              chain.dropFirst(index + 1).allSatisfy({ entry in
                  entry.revision.hashtags == base.hashtags && entry.publications?.allSatisfy {
                      $0.edits == Edits(removed: $0.edits.removed) && !$0.edits.removed.isEmpty
                  } != false
              }) else { throw FollowingMigration.Failure.sourceChanged }
        if base == current.revision {
            guard remote.current.publications?.last?.eventID == event.id else { throw FollowingMigration.Failure.sourceChanged }
            try FollowingRemovalPolicy.check(before: people, incoming: final, earlier: [], baseline: nil)
        }
        var candidate = self
        candidate.current = local[index]
        candidate.earlier = Array(local.prefix(index))
        try candidate.advance(to: remote, event: event, receipts: receipts)
        candidate.relayGuard = .init(edits: .init(removed: people.subtracting(final)),
                                     boundary: .init(timestamp: event.createdAt.timestamp, id: event.id))
        candidate.mirrorIntent = .init(before: row, target: remote.current.revision.id,
                                       silent: try source.membership().silent)
        self = candidate
    }

    // A proposed rotation is not permission to drop anything. Keep the
    // merge parents until a later accepted edit has superseded the merge.
    func pruningCandidates(required: Set<UUID>) -> Set<UUID> {
        guard pending == nil, review == nil, current.merge == nil else { return [] }
        return Set(earlier.map { $0.revision.id }).subtracting(retainedIDs).subtracting(required)
    }

    mutating func prune(confirmed: Set<UUID>, required: Set<UUID>) {
        guard retainedIDs.isSubset(of: confirmed) else { return }
        let ids = pruningCandidates(required: required).intersection(confirmed)
        earlier.removeAll { ids.contains($0.revision.id) }
    }
}

/// A single writer per account. The pending group and the rotation it produces
/// share one atomic file so a restart sees either side of the transition.
actor FollowingRecoveryBuffer {
    typealias History = FollowingRecoveryHistory
    private let directory: URL
    private let file: URL
    private var history: History
    private var lastSaved: Data?
    private var timer: Task<Void, Never>?

    private init(directory: URL, file: URL, history: History, lastSaved: Data?) {
        self.lastSaved = lastSaved
        self.directory = directory
        self.file = file
        self.history = history
    }

    /// Inspect a saved group without starting a timer or flushing overdue edits.
    static func savedHistory(owner: String, directory: URL) throws -> History? {
        guard owner.utf8.count == 64, isValidPubkey(owner) else { throw FollowingMigration.Failure.wrongAccount }
        let file = directory.appendingPathComponent("FollowingEdits-v1", isDirectory: true).appendingPathComponent(owner)
        guard let bytes = try read(file) else { return nil }
        let state = try PropertyListDecoder().decode(History.self, from: bytes)
        guard state.current.revision.owner == owner,
              state.pending.map({ $0.revision.owner == owner }) ?? true,
              state.review.map({ $0.protected == (state.pending?.revision ?? state.current.revision) }) ?? true
        else { throw FollowingMigration.Failure.invalidRevision }
        return state
    }

    static func open(directory: URL, verified: FollowingMigration.Revision, now: Date = Date()) async throws -> FollowingRecoveryBuffer {
        try await open(directory: directory, seed: History(verified: verified, at: now), now: now)
    }

    static func open(directory: URL, seed: History, now: Date) async throws -> FollowingRecoveryBuffer {
        let verified = seed.current.revision
        guard verified.owner.utf8.count == 64, isValidPubkey(verified.owner) else {
            throw FollowingMigration.Failure.wrongAccount
        }
        var folder = directory.appendingPathComponent("FollowingEdits-v1", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var attributes = URLResourceValues()
        attributes.isExcludedFromBackup = true
        try folder.setResourceValues(attributes)
        #if targetEnvironment(macCatalyst)
        // Keep atomic replacements private even while the temporary file exists.
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        #endif
        let file = folder.appendingPathComponent(verified.owner)
        var state: History
        let saved = try read(file)
        if let saved {
            state = try PropertyListDecoder().decode(History.self, from: saved)
            guard state.current.revision == verified || state.earlier.contains(where: { $0.revision == verified })
            else { throw FollowingMigration.Failure.conflictingRows }
        } else {
            state = seed
        }
        state.flush(at: now)
        let buffer = FollowingRecoveryBuffer(directory: directory, file: file, history: state, lastSaved: saved)
        try await buffer.save(state, now: now)
        return buffer
    }

    deinit { timer?.cancel() }

    func snapshot() -> History { history }

    func recordPublication(_ event: NEvent, edits: History.Edits, source: FollowingMigration, at date: Date = Date()) throws {
        var next = history
        guard next.mirrorIntent == nil else { throw FollowingMigration.Failure.sourceChanged }
        try next.recordPublication(event, edits: edits, source: source, at: date)
        next.relayGuard?.boundary = .init(timestamp: event.createdAt.timestamp, id: event.id)
        try save(next, now: date)
    }

    func observedMatchingList(_ event: NEvent) throws {
        let tip = history.pending?.revision ?? history.current.revision
        guard history.mirrorIntent == nil, history.relayGuard != nil, history.relayGuard?.boundary == nil,
              event.publicKey == tip.owner, event.kind == .contactList, try tip.unpack() == Set(event.pTags()),
              Set(tip.hashtags) == Set(event.tTags()), try event.verified(logInvalidID: false) else { return }
        var next = history
        next.relayGuard?.boundary = .init(timestamp: event.createdAt.timestamp, id: event.id)
        try save(next, now: Date())
    }

    /// Recheck the exact mirror and the durable tip before an edit or after
    /// saving the mirror. A readable duplicate root is never a writable base.
    func verifyEditBase(_ expected: UUID, row: LegacyFollowingRow,
                        in store: NSPersistentContainer) async throws -> FollowingMigration.Revision {
        let base = history.pending?.revision ?? history.current.revision
        guard base.id == expected, history.review == nil, !storeUpdateInProgress,
              let saved = lastSaved else { throw FollowingMigration.Failure.sourceChanged }
        let decision = try await CloudFollowingStorage.startup(owner: base.owner, event: nil, directory: directory,
                                                              expectedRow: row, in: store)
        switch decision {
        case .current(let read) where read.revisionID == expected: break
        case .localEdits(let id) where id == expected: break
        default: throw FollowingMigration.Failure.conflictingRows
        }
        if let receipt = history.mirrorIntent?.removal {
            let reader = store.newBackgroundContext()
            guard try await reader.perform({ try receipt.exists(in: reader) }) else {
                throw FollowingMigration.Failure.missingSource
            }
        }
        try Task.checkCancellation()
        // The actor can accept another change while the store is being read.
        guard !storeUpdateInProgress, lastSaved == saved, try Self.read(file) == saved else {
            throw FollowingMigration.Failure.sourceChanged
        }
        if let intent = history.mirrorIntent {
            guard intent.target == expected, intent.before.sourceID == row.sourceID,
                  try FollowingMigration(owner: base.owner, rows: [row]).membership().silent == intent.silent
            else { throw FollowingMigration.Failure.sourceChanged }
            var next = history
            next.mirrorIntent = nil
            try save(next, now: Date())
        }
        return base
    }

    struct PreparedReview: Sendable {
        fileprivate let before: Data
        fileprivate let next: History
    }

    func prepareReview(base: UUID, row: LegacyFollowingRow, event: NEvent?, missing: Set<String>,
                       choice: History.Resolution.Choice, in store: NSPersistentContainer,
                       automaticAfter previous: NEvent? = nil, restoringEarlier: Set<String> = []) async throws -> PreparedReview {
        let tip = history.pending?.revision ?? history.current.revision
        guard tip.id == base, let saved = lastSaved, !storeUpdateInProgress else { throw FollowingMigration.Failure.sourceChanged }
        let decision = try await CloudFollowingStorage.startup(owner: tip.owner, event: nil, directory: directory,
                                                              expectedRow: row, in: store)
        switch decision {
        case .current(let read) where read.revisionID == base: break
        case .localEdits(let id) where id == base: break
        case .membershipMismatch where event != nil: break // checked against the signed additions below
        default: throw FollowingMigration.Failure.conflictingRows
        }
        guard lastSaved == saved else { throw FollowingMigration.Failure.sourceChanged }
        let now = Date()
        var next = history
        let source = FollowingMigration(owner: tip.owner, rows: [row])
        if previous != nil || !restoringEarlier.isEmpty {
            let snapshot = history
            let context = store.newBackgroundContext()
            let recent = try await context.perform {
                try FollowingRemovalReceipt.recentLosses(owner: tip.owner, now: now, history: snapshot, in: context)
            }
            let members = try source.membership()
            let earlier = recent.people.subtracting(members.people).subtracting(members.silent)
            guard restoringEarlier.isSubset(of: earlier), lastSaved == saved else { throw FollowingMigration.Failure.sourceChanged }
            if let previous {
                let people = try tip.unpack()
                guard let event, previous.publicKey == tip.owner, previous.kind == .contactList,
                      try previous.verified(logInvalidID: false), Set(previous.pTags()) == people,
                      FollowingRemovalPolicy.newer(event, than: previous),
                      event.publicKey == tip.owner, event.kind == .contactList, try event.verified(logInvalidID: false),
                      event.pTags().allSatisfy(isValidPubkey), Set(event.pTags()).isDisjoint(with: members.silent),
                      people.subtracting(event.pTags()) == missing,
                      history.relayGuard?.boundary?.precedesOrMatches(event) ?? (history.relayGuard == nil)
                else { throw FollowingMigration.Failure.sourceChanged }
                try FollowingRemovalPolicy.check(before: people, incoming: Set(event.pTags()), earlier: earlier,
                                                  baseline: recent.baseline)
            }
        }
        try next.resolveMerged(source, event: event, missing: missing, choice: choice, at: now,
                               automatic: previous != nil, restoringEarlier: restoringEarlier)
        if let receipt = next.mirrorIntent?.removal {
            // Reject damaged or conflicting imports before committing the local decision.
            let reader = store.newBackgroundContext()
            _ = try await reader.perform { try receipt.exists(in: reader) }
        }
        return PreparedReview(before: saved, next: next)
    }

    // The main actor rechecks the review, event and active account between
    // preparation and commit. Reject any intervening local writer as well.
    func commitReview(_ decision: PreparedReview) throws -> FollowingMigration.Revision {
        let next = decision.next
        guard lastSaved == decision.before else { throw FollowingMigration.Failure.sourceChanged }
        try save(next, now: Date())
        guard let reopened = try Self.savedHistory(owner: next.current.revision.owner, directory: directory),
              reopened.current == next.current, reopened.mirrorIntent == next.mirrorIntent,
              reopened.resolution == next.resolution else { throw FollowingMigration.Failure.invalidRevision }
        return reopened.current.revision
    }

    /// Apply only the caller's explicit operations to a verified revision.
    /// The result is a durable local edit, never permission to sign or send.
    func stageEdit(_ edits: History.Edits, from expected: UUID, row: LegacyFollowingRow,
                   in store: NSPersistentContainer, promoting: Set<String> = [],
                   targetSilent: Set<String>? = nil, at date: Date = Date()) async throws -> FollowingMigration.Revision {
        let base = try await verifyEditBase(expected, row: row, in: store)
        guard (history.pending?.revision ?? history.current.revision) == base, history.review == nil else {
            throw FollowingMigration.Failure.sourceChanged
        }
        let source = try FollowingMigration(owner: base.owner, rows: [row]).membership()
        var people = try base.unpack()
        var tags = Set(base.hashtags)
        try edits.apply(to: &people, tags: &tags)
        guard promoting.isSubset(of: edits.added), promoting.isSubset(of: source.silent),
              people.isDisjoint(with: source.silent.subtracting(promoting))
        else { throw FollowingMigration.Failure.privacyConflict }
        let revision = try FollowingMigration.pack(owner: base.owner, id: UUID(), people: people, hashtags: tags)
        var next = history
        try next.record(revision, at: date)
        // Undoing a whole group can return to the original revision ID.
        let tip = next.pending?.revision ?? next.current.revision
        let silent = targetSilent ?? source.silent.subtracting(promoting)
        guard silent.isDisjoint(with: people), silent.isSubset(of: source.silent.union(edits.removed)) else {
            throw FollowingMigration.Failure.privacyConflict
        }
        next.mirrorIntent = .init(before: row, target: tip.id, silent: silent)
        var pending = history.relayGuard.flatMap { $0.boundary == nil ? $0.edits : nil } ?? History.Edits()
        pending.added.formUnion(edits.added)
        pending.added.subtract(edits.removed)
        pending.removed.formUnion(edits.removed)
        pending.removed.subtract(edits.added)
        pending.followedTags.formUnion(edits.followedTags)
        pending.followedTags.subtract(edits.unfollowedTags)
        pending.unfollowedTags.formUnion(edits.unfollowedTags)
        pending.unfollowedTags.subtract(edits.followedTags)
        next.relayGuard = .init(edits: pending)
        try save(next, now: date)
        guard let reopened = try Self.savedHistory(owner: base.owner, directory: directory),
              (reopened.pending?.revision ?? reopened.current.revision) == tip,
              reopened.mirrorIntent == next.mirrorIntent, reopened.relayGuard == next.relayGuard,
              reopened.review == nil else { throw FollowingMigration.Failure.invalidRevision }
        return tip
    }

    func acceptLegacyMembership(_ source: FollowingMigration, from base: History.Revision,
                                event: NEvent) throws -> UUID {
        let members = try source.membership()
        guard (history.pending?.revision ?? history.current.revision) == base,
              history.pending?.publications == nil, history.review == nil,
              history.mirrorIntent == nil, try base.unpack().isSubset(of: members.people),
              source.rows.count == 1, event.publicKey == base.owner, event.kind == .contactList,
              try event.verified(logInvalidID: false), Set(event.pTags()) == members.people,
              Set(event.tTags()) == members.hashtags
        else { throw FollowingMigration.Failure.sourceChanged }
        // A missing field is not an explicit unfollow. Older Nostur builds
        // write the empty string when the last hashtag is removed.
        if !Set(base.hashtags).isSubset(of: members.hashtags) {
            guard let raw = source.rows[0].hashtags, raw.isEmpty || !members.hashtags.isEmpty
            else { throw FollowingMigration.Failure.missingSource }
        }
        try recordAccepted(source)
        // Reversing the entire open group returns to the original tip.
        return history.pending?.revision.id ?? history.current.revision.id
    }

    func saveMembership(_ snapshot: FollowingStore.Snapshot, boundary: History.RelayGuard.Boundary?) throws {
        guard history.mirrorIntent == nil, history.review == nil,
              snapshot.key == history.current.revision.owner,
              snapshot.people.isDisjoint(with: snapshot.silent) else { throw FollowingMigration.Failure.sourceChanged }
        let now = Date()
        var next = history
        try next.record(FollowingMigration.pack(owner: snapshot.key, id: UUID(), people: snapshot.people,
                                               hashtags: snapshot.hashtags), at: now)
        next.acceptedBoundary = boundary ?? history.acceptedBoundary ?? history.relayGuard?.boundary
        next.relayGuard = nil
        try save(next, now: now)
    }

    func recordAccepted(_ source: FollowingMigration, at date: Date = Date()) throws {
        guard history.mirrorIntent == nil else { throw FollowingMigration.Failure.sourceChanged }
        var next = history
        try next.record(source.prepare(), at: date)
        try save(next, now: date)
    }

    func background(at date: Date = Date()) throws {
        var next = history
        next.flush(at: date, background: true)
        try save(next, now: date)
    }

    static func hold(_ candidate: CloudFollowingStorage.StartupReview, directory: URL) async throws -> FollowingRecoveryBuffer {
        let seed = try savedHistory(owner: candidate.owner, directory: directory)
            ?? History(imported: candidate.lineage)
        let buffer = try await open(directory: directory, seed: seed, now: Date())
        try await buffer.hold(candidate)
        return buffer
    }

    private func hold(_ candidate: CloudFollowingStorage.StartupReview) throws {
        guard history.pending == nil, history.current.revision.id == candidate.revisionID,
              history.current.revision == candidate.lineage.last?.revision else {
            throw FollowingMigration.Failure.sourceChanged
        }
        if let review = history.review {
            guard review.eventID == candidate.eventID else { throw FollowingMigration.Failure.conflictingRows }
            return
        }
        var next = history
        next.protect(reviewID: UUID(), eventID: candidate.eventID)
        try save(next, now: Date())
    }

    func accept(_ candidate: CloudFollowingStorage.StartupReview, choice: History.Resolution.Choice) throws {
        var next = history
        let now = Date()
        try next.accept(candidate, choice: choice, at: now)
        try save(next, now: now)
    }

    func protect(reviewID: UUID) throws {
        var next = history
        next.protect(reviewID: reviewID)
        try save(next, now: Date())
    }

    func resolve(reviewID: UUID, at date: Date = Date()) throws {
        var next = history
        try next.resolve(reviewID: reviewID, at: date)
        try save(next, now: date)
    }

    func prune(required: Set<UUID>, in container: NSPersistentContainer,
               source: CloudFollowingStorage.RetentionSource = .privateCloud,
               expected: UUID? = nil, eligible: @MainActor @Sendable () -> Bool = { true }) async throws {
        guard expected == nil || (history.current.revision.id == expected && history.mirrorIntent == nil)
        else { throw FollowingMigration.Failure.sourceChanged }
        guard history.rootAliases == nil, !checkingRetention, !storeUpdateInProgress, try Self.read(file) == lastSaved
        else { throw FollowingMigration.Failure.sourceChanged }
        let before = history
        let saved = lastSaved
        checkingRetention = true
        defer { checkingRetention = false }
        guard let proof = try await CloudFollowingStorage.confirmPrune(before, required: required,
            in: container, source: source) else { return }
        // Edits and wipe reviews stay available during slow network requests.
        guard await eligible(), !storeUpdateInProgress, saved == lastSaved, try Self.read(file) == saved
        else { throw FollowingMigration.Failure.sourceChanged }
        storeUpdateInProgress = true
        defer { storeUpdateInProgress = false }
        try await CloudFollowingStorage.finishPrune(proof, state: before, in: container)
        storeUpdateInProgress = false
        var next = before
        next.prune(confirmed: proof.confirmedIDs, required: required)
        try save(next, now: Date())
    }

    private var checkingRetention = false
    private var storeUpdateInProgress = false

    func repairAncestor(_ row: LegacyFollowingRow, remote: History, event: NEvent,
                        receipts: [FollowingRemovalReceipt]) throws {
        var next = history
        try next.repairAncestor(row, remote: remote, event: event, receipts: receipts)
        try save(next, now: Date())
    }

    func advance(to remote: History, event: NEvent, receipts: [FollowingRemovalReceipt], repair: LegacyFollowingRow? = nil) throws {
        var next = history
        // The receipt can arrive before the local 60-second group closes.
        // Finalize only in this candidate so a failed check leaves it open.
        if let pending = next.pending {
            guard pending.publications?.count == 1, pending.publications?.first?.eventID == event.id,
                  remote.current.parentID == next.current.revision.id else {
                throw FollowingMigration.Failure.conflictingRows
            }
            next.flush(at: Date(), background: true)
        }
        let local = next.current
        try next.advance(to: remote, event: event, receipts: receipts)
        if let repair {
            let source = FollowingMigration(owner: event.publicKey, rows: [repair])
            guard let parent = next.earlier.last?.revision, local.parentID == parent.id,
                  local.publications?.last?.eventID == event.id,
                  next.resolution?.choice == .remove, next.resolution?.eventID == event.id,
                  let receipt = receipts.first(where: { $0.eventID == event.id && $0.beforeID == parent.id }),
                  try source.prepare(id: parent.id) == parent else { throw FollowingMigration.Failure.sourceChanged }
            next.mirrorIntent = .init(before: repair, target: next.current.revision.id,
                                      silent: try source.membership().silent, removal: receipt)
        }
        try save(next, now: Date())
    }

    // Another device can group three unfollows while this device has
    // already accepted the first two. No merge or publication is needed
    // when the only remaining differences are proven removals in that batch.
    func finishRemovalBatch(_ remote: History, event: NEvent, expected: History) throws {
        guard history.current == expected.current, history.relayGuard == expected.relayGuard, history.pending == nil, history.mirrorIntent == nil,
              history.review == nil, history.rootAliases == nil, !storeUpdateInProgress,
              history.relayGuard?.boundary?.precedesOrMatches(event) ?? (history.relayGuard == nil),
              history.resolution == nil || history.resolution?.choice == .remove,
              let base = remote.earlier.last, remote.current.parentID == base.revision.id,
              remote.current.merge == nil, let publications = remote.current.publications,
              publications.last?.eventID == event.id,
              publications.allSatisfy({ $0.edits == History.Edits(removed: $0.edits.removed) }),
              event.kind == .contactList, event.publicKey == history.current.revision.owner,
              try event.verified(logInvalidID: false) else { throw FollowingMigration.Failure.sourceChanged }
        let before = try base.revision.unpack()
        let visible = try history.current.revision.unpack()
        let after = try remote.current.revision.unpack()
        guard visible.isSubset(of: before), after.isStrictSubset(of: visible),
              before.count - after.count <= 3, after == Set(event.pTags()),
              history.current.revision.hashtags == remote.current.revision.hashtags,
              Set(event.tTags()) == Set(remote.current.revision.hashtags) else { throw FollowingMigration.Failure.sourceChanged }
        try History.validatePublications([base, remote.current], afterCheckpoint: 1)
        try FollowingRemovalPolicy.check(before: before, incoming: after, earlier: [], baseline: nil)
        var next = remote
        next.relayGuard = .init(edits: .init(removed: before.subtracting(after)),
                                boundary: .init(timestamp: event.createdAt.timestamp, id: event.id))
        try save(next, now: Date())
    }

    // Signed remote membership is already verified. Align the local journal
    // and, when needed, pin a CloudAccount rewrite to that exact head.
    func alignSignedHead(_ remote: History, event: NEvent, row: LegacyFollowingRow,
                         expected: History, replaceLocal: Bool) throws {
        guard history.current == expected.current, history.relayGuard == expected.relayGuard,
              history.pending == nil, history.mirrorIntent == nil, history.review == nil,
              history.rootAliases == nil, !storeUpdateInProgress,
              history.relayGuard?.boundary?.precedesOrMatches(event) ?? (history.relayGuard == nil),
              remote.current.publications?.last?.eventID == event.id || replaceLocal,
              event.kind == .contactList, event.publicKey == history.current.revision.owner,
              try event.verified(logInvalidID: false),
              try remote.current.revision.unpack() == Set(event.pTags()),
              Set(event.tTags()) == Set(remote.current.revision.hashtags)
        else { throw FollowingMigration.Failure.sourceChanged }
        let source = FollowingMigration(owner: event.publicKey, rows: [row])
        let members = try source.membership()
        var next = history
        if replaceLocal || history.current.revision.id != remote.current.revision.id {
            try next.adoptSignedRemote(remote)
        } else {
            guard try history.current.revision.unpack() == remote.current.revision.unpack(),
                  history.current.revision.hashtags == remote.current.revision.hashtags
            else { throw FollowingMigration.Failure.sourceChanged }
        }
        let before = try history.current.revision.unpack()
        let after = try remote.current.revision.unpack()
        next.relayGuard = .init(edits: .init(added: after.subtracting(before), removed: before.subtracting(after)),
                                boundary: .init(timestamp: event.createdAt.timestamp, id: event.id))
        if members.people != after || members.hashtags != Set(remote.current.revision.hashtags) {
            next.mirrorIntent = .init(before: row, target: remote.current.revision.id, silent: members.silent)
        }
        try save(next, now: Date())
    }

    /// A signed snapshot can establish a writable primary for identical
    /// roots. Never replace a local branch, pending decision or private edit.
    func adoptVerifiedChain(_ next: History) throws {
        let chain = next.earlier + [next.current]
        guard let root = chain.first, root.parentID == nil,
              history.pending == nil, history.review == nil, history.resolution == nil,
              history.mirrorIntent == nil, history.relayGuard == nil || history.relayGuard?.boundary != nil,
              history.rootAliases == nil || history.rootAliases == next.rootAliases else {
            throw FollowingMigration.Failure.conflictingRows
        }
        let old = history.earlier + [history.current]
        if old.count == 1, history.current.parentID == nil {
            let copy = history.current.revision
            guard next.recognizesRoot(copy), root.revision.packedKeys == copy.packedKeys,
                  root.revision.hashtags == copy.hashtags else { throw FollowingMigration.Failure.conflictingRows }
        } else {
            guard old.count <= chain.count, history.initialID == root.revision.id,
                  old.first?.revision == root.revision, old.dropFirst().elementsEqual(chain.prefix(old.count).dropFirst())
            else { throw FollowingMigration.Failure.conflictingRows }
        }
        try save(next, now: Date())
    }

    func apply(_ proposal: History.Reconciliation, event: NEvent, in store: NSPersistentContainer,
               expectedRow: LegacyFollowingRow? = nil) async throws -> UUID {
        guard !storeUpdateInProgress, try Self.read(file) == lastSaved else { throw FollowingMigration.Failure.sourceChanged }
        storeUpdateInProgress = true
        defer { storeUpdateInProgress = false }
        let id = try await CloudFollowingStorage.commitMerge(proposal, local: history, event: event, in: store, expectedRow: expectedRow)
        let next = try await CloudFollowingStorage.mergedHistory(id: id, local: history, in: store)
        storeUpdateInProgress = false
        try save(next, now: Date())
        return id
    }

    static func resumeMerge(id: UUID, owner: String, directory: URL, in store: NSPersistentContainer) async throws {
        guard let saved = try savedHistory(owner: owner, directory: directory),
              saved.review == nil, saved.pending == nil else { throw FollowingMigration.Failure.sourceChanged }
        let buffer = try await open(directory: directory, seed: saved, now: Date())
        try await buffer.resumeMerge(id: id, in: store)
    }

    func resumeMerge(id: UUID, in store: NSPersistentContainer) async throws {
        guard !storeUpdateInProgress, try Self.read(file) == lastSaved else { throw FollowingMigration.Failure.sourceChanged }
        if history.current.revision.id == id, history.current.merge != nil { return }
        storeUpdateInProgress = true
        defer { storeUpdateInProgress = false }
        let next = try await CloudFollowingStorage.mergedHistory(id: id, local: history, in: store)
        storeUpdateInProgress = false
        try save(next, now: Date())
    }

    // A bit flip in packed keys can still decode as a valid property list.
    private static func read(_ file: URL) throws -> Data? {
        let bytes: Data
        do { bytes = try Data(contentsOf: file) }
        catch CocoaError.fileReadNoSuchFile { return nil }
        let length = SHA256.Digest.byteCount
        let payload = Data(bytes.dropFirst(length))
        guard bytes.prefix(length).elementsEqual(SHA256.hash(data: payload)) else {
            throw FollowingMigration.Failure.invalidRevision
        }
        return payload
    }

    private func save(_ next: History, now: Date) throws {
        guard !storeUpdateInProgress else { throw FollowingMigration.Failure.sourceChanged }
        // A stale timer or reopened writer cannot repair damage by overwriting it.
        guard try Self.read(file) == lastSaved else { throw FollowingMigration.Failure.sourceChanged }
        let payload = try PropertyListEncoder().encode(next)
        if payload != lastSaved {
            let bytes = Data(SHA256.hash(data: payload)) + payload
            #if targetEnvironment(macCatalyst)
            try bytes.write(to: file, options: .atomic)
            #else
            try bytes.write(to: file, options: [.atomic, .completeFileProtection])
            #endif
            lastSaved = payload
        }
        history = next
        timer?.cancel()
        guard let deadline = next.deadline else { return }
        let delay = min(300, max(0, deadline.timeIntervalSince(now)))
        timer = Task { [weak self] in
            do {
                try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                guard !Task.isCancelled else { return }
                try await self?.finish(deadline)
            } catch {
                // Pending data remains durable. Retry on the next edit, resume or background.
            }
        }
    }

    private var mirror: NSPersistentContainer?

    func mirrorFinalizedGroups(in store: NSPersistentContainer) { mirror = store }

    private func finish(_ deadline: Date) async throws {
        guard history.deadline == deadline else { return }
        var next = history
        next.flush(at: deadline)
        try save(next, now: deadline)
        if let mirror { try await CloudFollowingStorage.append(next, in: mirror) }
    }
}
