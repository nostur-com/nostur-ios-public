import Foundation

extension FollowingRecoveryHistory {
    // A later edit moves the head but never makes an old branch tip a
    // new relay decision. Only match exact publication IDs from the merge.
    static func parentMerge(of eventID: String, in chain: [Entry]) -> Merge? {
        for index in chain.indices.reversed() where index > 0 {
            guard let merge = chain[index].merge,
                  index == chain.count - 1 || merge.exportedChildDigest != nil else { continue }
            if merge.publications.last?.eventID == eventID ||
                chain[index - 1].publications?.last?.eventID == eventID { return merge }
        }
        return nil
    }

    /// Supplied by the accepted edit path. Never derive these permissions
    /// from a replacement list received from a relay.
    struct Edits: Codable, Equatable, Sendable {
        var added: Set<String> = []
        var removed: Set<String> = []
        var followedTags: Set<String> = []
        var unfollowedTags: Set<String> = []

        func apply(to people: inout Set<String>, tags: inout Set<String>) throws {
            guard !added.isEmpty || !removed.isEmpty || !followedTags.isEmpty || !unfollowedTags.isEmpty,
                  added.isDisjoint(with: people), removed.isSubset(of: people),
                  followedTags.isDisjoint(with: tags), unfollowedTags.isSubset(of: tags),
                  added.allSatisfy({ $0.utf8.count == 64 && isValidPubkey($0) }),
                  followedTags.allSatisfy({ !$0.isEmpty && $0.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil })
            else { throw FollowingMigration.Failure.invalidRevision }
            people.subtract(removed)
            people.formUnion(added)
            tags.subtract(unfollowedTags)
            tags.formUnion(followedTags)
        }
    }

    struct Publication: Codable, Equatable, Sendable {
        let eventID: String
        let edits: Edits
    }

    /// The primary parent is the existing store head. Keep the second
    /// parent's approved operations so it can be replayed from the base.
    struct Merge: Codable, Equatable, Sendable {
        let base: UUID
        let local: UUID
        let publications: [Publication]
        let eventID: String
        // Present only when both parents were exported separately. Pin the
        // exact secondary record so a missing or changed copy blocks writes.
        var exportedChildDigest: Data?
        // Missing on older records. A reviewed result is safe to display
        // even when a relay still serves one of the two older lists.
        var reviewed: Bool?
    }

    struct Reconciliation: Equatable, Sendable, Identifiable {
        var id: UUID { remote }
        let owner: String
        let source: FollowingMigration.Membership
        let differences: Edits
        var evidence: Merge
        let base: UUID
        let local: UUID
        let remote: UUID
        let people: Set<String>
        let hashtags: Set<String>
    }

    /// Replay every approved operation. A remove followed by a re-add is
    /// significant when the other branch explicitly removed the same key.
    private struct Branch {
        var people: Set<String>
        var tags: Set<String>
        var touched = Set<String>()
        var touchedTags = Set<String>()
        var eventIDs = Set<String>()

        init(base: Revision, entries: ArraySlice<Entry>) throws {
            people = try base.unpack()
            tags = Set(base.hashtags)
            try replay(base: base, entries: entries)
        }

        mutating func replay(base: Revision, entries: ArraySlice<Entry>) throws {
            var parent = base.id
            for entry in entries {
                guard entry.parentID == parent, entry.revision.owner == base.owner,
                      let publications = entry.publications, !publications.isEmpty
                else { throw FollowingMigration.Failure.conflictingRows }
                try apply(publications)
                guard try entry.revision.unpack() == people, entry.revision.hashtags == tags.sorted()
                else { throw FollowingMigration.Failure.invalidRevision }
                parent = entry.revision.id
            }
        }

        mutating func apply(_ publications: [Publication]) throws {
            for publication in publications {
                guard publication.eventID.utf8.count == 64, isValidPubkey(publication.eventID),
                      eventIDs.insert(publication.eventID).inserted
                else { throw FollowingMigration.Failure.invalidRevision }
                let edits = publication.edits
                try edits.apply(to: &people, tags: &tags)
                touched.formUnion(edits.added)
                touched.formUnion(edits.removed)
                touchedTags.formUnion(edits.followedTags)
                touchedTags.formUnion(edits.unfollowedTags)
            }
        }

        func combined(with other: Branch) throws -> (people: Set<String>, tags: Set<String>) {
            guard eventIDs.isDisjoint(with: other.eventIDs),
                  touched.intersection(other.touched).isDisjoint(with: people.symmetricDifference(other.people)),
                  touchedTags.intersection(other.touchedTags).isDisjoint(with: tags.symmetricDifference(other.tags))
            else { throw FollowingMigration.Failure.conflictingRows }
            return (people.subtracting(other.touched).union(other.people.intersection(other.touched)),
                    tags.subtracting(other.touchedTags).union(other.tags.intersection(other.touchedTags)))
        }
    }

    /// Legacy entries have no edit evidence. Start a new verification range
    /// after each of them. A tracked segment must replay exactly to its tip.
    static func validatePublications(_ entries: [Entry], afterCheckpoint count: Int = 0) throws {
        // Retained edits may lack their original base, but their event IDs
        // still cannot be reused by an edit after the checkpoint.
        var seen = Set(entries.prefix(count).flatMap { $0.publications?.map(\.eventID) ?? [] })
        for i in entries.indices where i >= count && entries[i].publications != nil {
            guard i > 0 else { throw FollowingMigration.Failure.invalidRevision }
            let replay = try Branch(base: entries[i-1].revision, entries: entries[i...i])
            guard seen.isDisjoint(with: replay.eventIDs) else { throw FollowingMigration.Failure.invalidRevision }
            seen.formUnion(replay.eventIDs)
        }
    }

    static func validateMerges(_ entries: [Entry], afterCheckpoint count: Int = 0) throws {
        for (index, entry) in entries.enumerated() where index >= count {
            guard let merge = entry.merge else { continue }
            let prefix = entries.prefix(index)
            guard let base = prefix.firstIndex(where: { $0.revision.id == merge.base }),
                  base + 1 < index, entry.parentID == prefix.last?.revision.id,
                  entry.publications == nil, entry.revision.owner == entries[base].revision.owner,
                  (merge.local == merge.base) == merge.publications.isEmpty,
                  merge.local != entry.revision.id,
                  !prefix.dropFirst(base + 1).contains(where: { $0.revision.id == merge.local })
            else { throw FollowingMigration.Failure.invalidRevision }
            var left = try Branch(base: entries[base].revision, entries: [])
            try left.apply(merge.publications)
            let right = try Branch(base: entries[base].revision, entries: entries[(base+1)..<index])
            let result = try left.combined(with: right)
            guard merge.eventID == merge.publications.last?.eventID || merge.eventID == prefix.last?.publications?.last?.eventID,
                  try entry.revision.unpack() == result.people, entry.revision.hashtags == result.tags.sorted()
            else { throw FollowingMigration.Failure.invalidRevision }
        }
    }

    func isParent(of imported: [Entry]) -> Bool {
        let chain = earlier + [current]
        guard pending == nil, review == nil, let tip = imported.last, let merge = tip.merge,
              let base = chain.firstIndex(where: { $0.revision.id == merge.base }),
              imported.contains(where: { $0.revision == chain[base].revision }) else { return false }
        // The device that supplied the primary parent has already retained
        // its edits in the main chain. Match all retained common entries.
        if current.revision.id == tip.parentID {
            return chain.allSatisfy { entry in
                imported.contains { $0 == entry || (entry.parentID == nil && $0.parentID == nil && $0.revision == entry.revision) }
            }
        }
        guard current.revision.id == merge.local else { return false }
        let suffix = chain.dropFirst(base + 1)
        guard let replay = try? Branch(base: chain[base].revision, entries: suffix) else { return false }
        return replay.eventIDs.count == merge.publications.count &&
            suffix.flatMap { $0.publications ?? [] } == merge.publications
    }

    /// Read-only three-way comparison. A proposal grants no permission to
    /// overwrite either head, apply a removal, sign or publish.
    func reconcile(with remote: [Entry], legacy: FollowingMigration.Membership,
                   event: NEvent) throws -> Reconciliation {
        let local = earlier + [current]
        let owner = current.revision.owner
        guard pending == nil, review == nil, let tip = remote.last,
              Set(local.map { $0.revision.id }).count == local.count,
              Set(remote.map { $0.revision.id }).count == remote.count,
              local.allSatisfy({ $0.revision.owner == owner }),
              remote.allSatisfy({ $0.revision.owner == owner }),
              current.revision.id != tip.revision.id else { throw FollowingMigration.Failure.conflictingRows }

        let positions = Dictionary(uniqueKeysWithValues: remote.indices.map { (remote[$0].revision.id, $0) })
        var common: (Int, Int)?
        for (i, entry) in local.enumerated() {
            guard let j = positions[entry.revision.id] else { continue }
            let other = remote[j]
            // Initial records predate the day field.
            guard entry.revision == other.revision, entry.parentID == other.parentID,
                  entry.parentID == nil || entry == other else { throw FollowingMigration.Failure.invalidRevision }
            common = (i, j)
        }
        guard let (i, j) = common, j < remote.count - 1 else { throw FollowingMigration.Failure.conflictingRows }
        let base = local[i].revision
        let left = try Branch(base: base, entries: local.dropFirst(i + 1))
        let right = try Branch(base: base, entries: remote.dropFirst(j + 1))
        let (people, tags) = try left.combined(with: right)

        guard event.kind == .contactList, event.publicKey == owner,
              (try? event.verified(logInvalidID: false)) == true else { throw FollowingMigration.Failure.invalidRevision }
        let remoteEvent = tip.publications?.last?.eventID == event.id
        guard remoteEvent || current.publications?.last?.eventID == event.id,
              Set(event.pTags()) == (remoteEvent ? right.people : left.people),
              Set(event.tTags()) == (remoteEvent ? right.tags : left.tags),
              (legacy.people == left.people && legacy.hashtags == left.tags)
                || (legacy.people == right.people && legacy.hashtags == right.tags)
        else { throw FollowingMigration.Failure.sourceChanged }
        guard legacy.silent.isDisjoint(with: people), legacy.silent.isDisjoint(with: event.pTags())
        else { throw FollowingMigration.Failure.privacyConflict }
        let evidence = Merge(base: base.id, local: current.revision.id,
                             publications: local.dropFirst(i + 1).flatMap { $0.publications ?? [] }, eventID: event.id)
        let differences = Edits(added: people.subtracting(left.people.intersection(right.people)),
                                removed: left.people.union(right.people).subtracting(people),
                                followedTags: tags.subtracting(left.tags.intersection(right.tags)),
                                unfollowedTags: left.tags.union(right.tags).subtracting(tags))
        return Reconciliation(owner: owner, source: legacy, differences: differences,
                              evidence: evidence, base: base.id, local: current.revision.id,
                              remote: tip.revision.id, people: people, hashtags: tags)
    }
}

/// Collect only explicit local edits for one account while the send queue
/// coalesces them. An unrelated change between edits invalidates the batch.
struct FollowingPublicationBatch: Sendable {
    private let start: FollowingStore.Snapshot
    private var end: FollowingStore.Snapshot
    private(set) var invalidated = false

    init(start: FollowingStore.Snapshot) {
        self.start = start
        end = start
    }

    mutating func record(from previous: FollowingStore.Snapshot, to current: FollowingStore.Snapshot) {
        guard previous == end, current.key == start.key else {
            invalidated = true
            return
        }
        end = current
    }

    func dispatched(_ event: NEvent, row: LegacyFollowingRow, to buffer: FollowingRecoveryBuffer) async throws {
        guard !invalidated, end.matches(event) else { throw FollowingMigration.Failure.sourceChanged }
        let source = FollowingMigration(owner: end.key, rows: [row])
        let actual = try source.membership()
        guard actual.people == end.people, actual.hashtags == end.hashtags, actual.silent == end.silent
        else { throw FollowingMigration.Failure.sourceChanged }
        let edits = FollowingRecoveryHistory.Edits(added: end.people.subtracting(start.people),
            removed: start.people.subtracting(end.people), followedTags: end.hashtags.subtracting(start.hashtags),
            unfollowedTags: start.hashtags.subtracting(end.hashtags))
        try await buffer.recordPublication(event, edits: edits, source: source)
    }
}
