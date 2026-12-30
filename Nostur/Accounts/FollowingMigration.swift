import Foundation

/// Preflight only. No account writes, signing, or relay access.
/// Capture on the account's context before deduplication. Unlike the UI getters,
/// this keeps malformed input, nil fields and stale-cache replacements intact.
struct LegacyFollowingRow: Equatable, Codable, Sendable {
    let sourceID: String
    let owner: Data?
    let people: Data?
    let silent: Data?
    let hashtags: Data?

    init(_ account: CloudAccount) {
        sourceID = account.objectID.uriRepresentation().absoluteString
        owner = account.publicKey_.map { Data($0.utf8) }
        people = account.followingPubkeys_.map { Data($0.utf8) }
        silent = account.privateFollowingPubkeys_.map { Data($0.utf8) }
        hashtags = account.followingHashtags_.map { Data($0.utf8) }
    }
}

/// Keep the raw rows local. Only the public revision is a candidate for sync.
struct FollowingMigration: Codable, Sendable {
    enum Failure: Error {
        case missingSource, wrongAccount, invalidKey, invalidHashtag, privacyConflict
        case conflictingRows, sourceChanged, invalidRevision
    }

    struct Revision: Codable, Equatable, Sendable {
        let id: UUID
        let owner: String
        let packedKeys: Data
        let hashtags: [String]

        func unpack() throws -> Set<String> {
            guard packedKeys.count.isMultiple(of: 32) else { throw Failure.invalidRevision }
            var result = Set<String>()
            for offset in stride(from: 0, to: packedKeys.count, by: 32) {
                let key = packedKeys.subdata(in: offset..<(offset + 32)).hexEncodedString2
                guard result.insert(key).inserted else { throw Failure.invalidRevision }
            }
            return result
        }
    }

    struct Membership: Equatable, Sendable {
        let people: Set<String>
        let silent: Set<String>
        let hashtags: Set<String>
    }

    let owner: String
    let rows: [LegacyFollowingRow]

    init(owner: String, rows: [LegacyFollowingRow]) {
        self.owner = owner
        self.rows = rows.sorted { $0.sourceID < $1.sourceID }
    }

    private func fields(_ bytes: Data?) throws -> Set<String> {
        guard let bytes else { return [] }
        guard let value = String(data: bytes, encoding: .utf8) else { throw Failure.invalidRevision }
        return Set(value.split(separator: " ").map(String.init))
    }

    private func validKey(_ key: String) -> Bool {
        key.utf8.count == 64 && isValidPubkey(key)
    }

    func membership() throws -> Membership {
        guard validKey(owner) else { throw Failure.wrongAccount }
        var agreed: Membership?
        for row in rows {
            guard row.owner == Data(owner.utf8) else { throw Failure.wrongAccount }
            // A missing public field can mean the list has not arrived yet.
            // Legacy writers store a deliberately emptied set as an empty string.
            guard let people = row.people else { throw Failure.missingSource }
            guard people.isEmpty || people.contains(where: { $0 != 0x20 }) else { throw Failure.invalidKey }
            let candidate = try Membership(people: fields(people), silent: fields(row.silent),
                                           hashtags: fields(row.hashtags))
            guard candidate.people.allSatisfy(validKey), candidate.silent.allSatisfy(validKey)
            else { throw Failure.invalidKey }
            guard candidate.people.isDisjoint(with: candidate.silent) else { throw Failure.privacyConflict }
            guard candidate.hashtags.allSatisfy({ $0.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil })
            else { throw Failure.invalidHashtag }
            if let agreed, agreed != candidate { throw Failure.conflictingRows }
            agreed = candidate
        }
        guard let agreed else { throw Failure.missingSource }
        return agreed
    }

    func prepare(id: UUID = UUID()) throws -> Revision {
        try prepare(id: id, restoring: [], hashtags: [])
    }

    func prepare(id: UUID = UUID(), restoring: Set<String>, hashtags: Set<String>) throws -> Revision {
        let source = try membership()
        guard restoring.isDisjoint(with: source.silent) else { throw Failure.privacyConflict }
        return try Self.pack(owner: owner, id: id, people: source.people.union(restoring),
                             hashtags: source.hashtags.union(hashtags))
    }

    static func pack(owner: String, id: UUID, people: Set<String>, hashtags: Set<String>) throws -> Revision {
        var packed = Data(capacity: people.count * 32)
        for key in people.sorted() {
            let bytes: Data = try key.hexa()
            packed.append(bytes)
        }
        return Revision(id: id, owner: owner, packedKeys: packed, hashtags: hashtags.sorted())
    }

    /// Compare a reopened copy against the original capture and a fresh fetch.
    /// A concurrent edit requires a new capture, even if only private data changed.
    func verify(_ reopened: Revision, expectedID: UUID, current: FollowingMigration) throws {
        guard current.owner == owner, current.rows == rows else { throw Failure.sourceChanged }
        let source = try membership()
        guard reopened.id == expectedID, reopened.owner == owner,
              reopened.hashtags == source.hashtags.sorted(),
              try reopened.unpack() == source.people else { throw Failure.invalidRevision }
    }
}
