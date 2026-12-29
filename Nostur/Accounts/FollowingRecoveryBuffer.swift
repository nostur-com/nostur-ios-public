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
    }

    struct Pending: Codable, Sendable {
        let first: Date
        let last: Date
        let revision: Revision
        var deadline: Date { min(first.addingTimeInterval(300), last.addingTimeInterval(60)) }
    }

    struct Review: Codable, Sendable {
        let id: UUID
        let protected: Revision
    }

    private(set) var current: Entry
    private(set) var earlier: [Entry] = []
    private(set) var pending: Pending?
    private(set) var review: Review?

    init(verified: Revision, at date: Date) {
        current = Entry(revision: verified, parentID: nil, day: Self.day(date), stableID: nil)
    }

    private static func day(_ date: Date) -> Int {
        Int(floor(date.timeIntervalSince1970 / 86400))
    }

    var deadline: Date? { review == nil ? pending?.deadline : nil }

    var retainedIDs: Set<UUID> {
        Set([current.revision.id, current.parentID, current.stableID, review?.protected.id].compactMap { $0 })
    }

    mutating func record(_ revision: Revision, at date: Date) throws {
        guard revision.owner == current.revision.owner else { throw FollowingMigration.Failure.wrongAccount }
        guard review == nil else { throw FollowingMigration.Failure.conflictingRows }
        // A suspended timer must not extend an expired group.
        flush(at: date)
        let visible = pending?.revision ?? current.revision
        guard visible.packedKeys != revision.packedKeys || visible.hashtags != revision.hashtags else { return }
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
                        stableID: day > current.day ? current.revision.id : (current.stableID ?? current.revision.id))
        self.pending = nil
    }

    mutating func protect(reviewID: UUID) {
        guard review == nil else { return }
        review = Review(id: reviewID, protected: pending?.revision ?? current.revision)
    }

    mutating func resolve(reviewID: UUID, at date: Date) throws {
        guard review?.id == reviewID else { throw FollowingMigration.Failure.conflictingRows }
        review = nil
        flush(at: date)
    }

    /// The caller must attest to these exact revisions on the server. Never
    /// turn a generic CloudKit export completion into an acknowledgement.
    func removableIDs(confirmed: Set<UUID>, required: Set<UUID>) -> Set<UUID> {
        guard pending == nil, review == nil, retainedIDs.isSubset(of: confirmed) else { return [] }
        return Set(earlier.map { $0.revision.id }).intersection(confirmed)
            .subtracting(retainedIDs).subtracting(required)
    }

    mutating func prune(confirmed: Set<UUID>, required: Set<UUID>) {
        let ids = removableIDs(confirmed: confirmed, required: required)
        earlier.removeAll { ids.contains($0.revision.id) }
    }
}

/// A single writer per account. The pending group and the rotation it produces
/// share one atomic file so a restart sees either side of the transition.
actor FollowingRecoveryBuffer {
    typealias History = FollowingRecoveryHistory
    private let file: URL
    private var history: History
    private var lastSaved: Data?
    private var timer: Task<Void, Never>?

    private init(file: URL, history: History, lastSaved: Data?) {
        self.lastSaved = lastSaved
        self.file = file
        self.history = history
    }

    static func open(directory: URL, verified: FollowingMigration.Revision, now: Date = Date()) async throws -> FollowingRecoveryBuffer {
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
            state = History(verified: verified, at: now)
        }
        state.flush(at: now)
        let buffer = FollowingRecoveryBuffer(file: file, history: state, lastSaved: saved)
        try await buffer.save(state, now: now)
        return buffer
    }

    deinit { timer?.cancel() }

    func snapshot() -> History { history }

    func recordAccepted(_ source: FollowingMigration, at date: Date = Date()) throws {
        var next = history
        try next.record(source.prepare(), at: date)
        try save(next, now: date)
    }

    func background(at date: Date = Date()) throws {
        var next = history
        next.flush(at: date, background: true)
        try save(next, now: date)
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

    func prune(confirmed: Set<UUID>, required: Set<UUID>, in container: NSPersistentContainer) async throws {
        let before = history
        guard !before.removableIDs(confirmed: confirmed, required: required).isEmpty else { return }
        try await CloudFollowingStorage.prune(before, confirmed: confirmed, required: required, in: container)
        guard history.current == before.current, history.pending == nil, history.review == nil
        else { throw FollowingMigration.Failure.sourceChanged }
        var next = history
        next.prune(confirmed: confirmed, required: required)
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

    private func finish(_ deadline: Date) throws {
        guard history.deadline == deadline else { return }
        var next = history
        next.flush(at: deadline)
        try save(next, now: deadline)
    }
}
