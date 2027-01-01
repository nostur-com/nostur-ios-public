import CoreData
import CryptoKit
import Foundation

/// One external event per receipt. Grouping and read state must never change
/// the recovery data. Only removed public keys are copied out of the history.
struct FollowingRemovalReceipt: Codable, Equatable, Sendable {
    let owner: String
    let eventID: String
    let timestamp: Int
    let beforeID: UUID
    // Absent on explicit Guardian decisions and receipts from older builds.
    let automaticAt: Date?
    private let baselineCount: Int?
    private let packed: Data

    var noticeID: FollowingNoticeID { .init(owner: owner, value: "removal-v1-" + eventID) }

    init(before: FollowingMigration.Revision, event: NEvent, missing: Set<String>, automaticAt: Date? = nil, baselineCount: Int? = nil) throws {
        guard event.publicKey == before.owner, event.kind == .contactList,
              try event.verified(logInvalidID: false), !missing.isEmpty,
              try before.unpack().subtracting(event.pTags()) == missing
        else { throw FollowingMigration.Failure.sourceChanged }
        owner = before.owner
        self.automaticAt = automaticAt
        self.baselineCount = baselineCount
        beforeID = before.id
        eventID = event.id
        timestamp = event.createdAt.timestamp
        packed = try FollowingMigration.pack(owner: owner, id: beforeID, people: missing, hashtags: []).packedKeys
    }

    func removed() throws -> Set<String> {
        try FollowingMigration.Revision(id: beforeID, owner: owner, packedKeys: packed, hashtags: []).unpack()
    }

    private func encoded() throws -> String {
        let bytes = try PropertyListEncoder().encode(self)
        return eventID + "." + (Data(SHA256.hash(data: bytes)) + bytes).base64EncodedString()
    }

    private static func decode(_ task: CloudTask) throws -> Self {
        let fields = task.value.split(separator: ".", maxSplits: 1)
        guard fields.count == 2, let data = Data(base64Encoded: String(fields[1])), data.count > 32,
              data.prefix(32).elementsEqual(SHA256.hash(data: data.dropFirst(32)))
        else { throw FollowingMigration.Failure.invalidRevision }
        let receipt = try PropertyListDecoder().decode(Self.self, from: Data(data.dropFirst(32)))
        guard receipt.owner == task.accountPubkey_, receipt.eventID == fields[0],
              isValidPubkey(receipt.owner), isValidPubkey(receipt.eventID), !receipt.packed.isEmpty,
              try !receipt.removed().isEmpty else { throw FollowingMigration.Failure.invalidRevision }
        return receipt
    }

    // Two devices can assign different revision UUIDs to the same pre-change
    // membership. Never union contradictory reports about the same event.
    private func agrees(with other: Self) -> Bool {
        owner == other.owner && eventID == other.eventID && timestamp == other.timestamp && packed == other.packed
    }

    @discardableResult
    func exists(in context: NSManagedObjectContext) throws -> Bool {
        let request = CloudTask.fetchRequest()
        request.predicate = NSPredicate(format: "accountPubkey_ == %@ AND type_ == %@ AND value_ BEGINSWITH %@",
                                        owner, CloudTask.CloudTaskType.followingRemoval.rawValue, eventID + ".")
        let rows = try context.fetch(request)
        for row in rows {
            guard try agrees(with: Self.decode(row)) else { throw FollowingMigration.Failure.conflictingRows }
        }
        return !rows.isEmpty
    }

    /// The caller saves this and the compatibility row in one transaction.
    func insertIfNeeded(in context: NSManagedObjectContext) throws {
        guard try !exists(in: context) else { return }
        let task = NSEntityDescription.insertNewObject(forEntityName: "CloudTask", into: context) as! CloudTask
        task.accountPubkey_ = owner
        task.type = .followingRemoval
        task.value = try encoded()
        task.createdAt = Date()
    }

    struct Notice: Equatable, Sendable {
        let receipt: FollowingRemovalReceipt
        let isRead: Bool
    }

    // Read markers and the relay's clock must not shorten the protection window.
    static func recentLosses(owner: String, now: Date, history: FollowingRecoveryHistory,
                             in context: NSManagedObjectContext) throws -> (people: Set<String>, baseline: Int?) {
        let request = CloudTask.fetchRequest()
        request.predicate = NSPredicate(format: "accountPubkey_ == %@ AND type_ == %@",
                                        owner, CloudTask.CloudTaskType.followingRemoval.rawValue)
        let entries = history.earlier + [history.current]
        var result = Set<String>()
        var first: (date: Date, count: Int)?
        var seen = [String: Self]()
        for task in try context.fetch(request) {
            let receipt = try decode(task)
            if let previous = seen[receipt.eventID], !previous.agrees(with: receipt) {
                throw FollowingMigration.Failure.conflictingRows
            }
            seen[receipt.eventID] = receipt
            guard let date = receipt.automaticAt, now.timeIntervalSince(date) < 86400 else { continue }
            var removed = try receipt.removed()
            // A later explicit unfollow or a refollow supersedes this loss.
            if let index = entries.firstIndex(where: { $0.revision.id == receipt.beforeID }) {
                for entry in entries.dropFirst(index + 1) {
                    removed.subtract(try entry.revision.unpack())
                    for publication in (entry.publications ?? []) + (entry.merge?.publications ?? []) {
                        removed.subtract(publication.edits.removed)
                        removed.subtract(publication.edits.added)
                    }
                }
            }
            if !removed.isEmpty, let count = receipt.baselineCount, count >= removed.count,
               first.map({ (date, count) < ($0.date, $0.count) }) ?? true {
                first = (date, count)
            }
            result.formUnion(removed)
        }
        return (result, first?.count)
    }

    static func notices(owner: String, in container: NSPersistentContainer) async throws -> [Notice] {
        let context = container.newBackgroundContext()
        return try await context.perform {
            let request = CloudTask.fetchRequest()
            request.predicate = NSPredicate(format: "accountPubkey_ == %@ AND type_ IN %@", owner,
                [CloudTask.CloudTaskType.followingRemoval.rawValue, CloudTask.CloudTaskType.followingNoticeRead.rawValue])
            var receipts = [String: Self]()
            var conflicts = Set<String>()
            var read = Set<String>()
            for task in try context.fetch(request) {
                if task.type == .followingNoticeRead { read.insert(task.value); continue }
                guard let receipt = try? decode(task) else {
                    conflicts.insert(String(task.value.prefix(64)))
                    continue
                }
                if let previous = receipts[receipt.eventID] {
                    if !previous.agrees(with: receipt) { conflicts.insert(receipt.eventID) }
                    if previous.beforeID.uuidString < receipt.beforeID.uuidString { continue }
                }
                receipts[receipt.eventID] = receipt
            }
            return receipts.values.filter { !conflicts.contains($0.eventID) }
                .sorted { $0.timestamp == $1.timestamp ? $0.eventID < $1.eventID : $0.timestamp > $1.timestamp }
                .map { Notice(receipt: $0, isRead: read.contains($0.noticeID.value)) }
        }
    }
}
