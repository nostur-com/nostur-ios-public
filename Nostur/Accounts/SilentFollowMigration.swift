import CoreData
import CryptoKit

/// Shared by iOS and Catalyst. Copy only, with no dependency on the
/// public-history writer, profile cache, block filters or relay client.
enum SilentFollowMigration {
    enum Result: Equatable, Sendable {
        case empty
        case verified(UUID, count: Int)
        case previouslyCopied(UUID)
    }

    private typealias Failure = FollowingMigration.Failure

    private static func source(_ owner: String, in context: NSManagedObjectContext) throws -> FollowingMigration {
        let rows = try DuplicateAccountCleanup.fetch(owner, context: context)
        guard rows.count == 1 else { throw Failure.conflictingRows }
        return FollowingMigration(owner: owner, rows: rows.map(LegacyFollowingRow.init))
    }

    // Keep only owner-scoped fingerprints. The legacy list may still contain
    // someone the user explicitly removed from the editable private feed.
    private struct Receipt {
        var seen: Set<Data>

        static func token(_ key: String, owner: String) -> Data {
            Data(SHA256.hash(data: Data("private-follows:\(owner):\(key)".utf8)))
        }

        func encoded(owner: String) -> String {
            var packed = Data()
            for hash in seen.sorted(by: { $0.lexicographicallyPrecedes($1) }) {
                packed.append(hash)
            }
            packed.append(contentsOf: SHA256.hash(data: Data(owner.utf8) + packed))
            return "v2:" + packed.base64EncodedString()
        }

        init(seen: Set<Data>) { self.seen = seen }

        init(value: String, owner: String) throws {
            guard value.hasPrefix("v2:"), let data = Data(base64Encoded: String(value.dropFirst(3))),
                  data.count >= 64, data.count.isMultiple(of: 32),
                  data.suffix(32).elementsEqual(SHA256.hash(data: Data(owner.utf8) + data.dropLast(32))) else {
                throw Failure.invalidRevision
            }
            seen = []
            for offset in stride(from: 0, to: data.count - 32, by: 32) {
                guard seen.insert(data.subdata(in: offset..<(offset + 32))).inserted else {
                    throw Failure.invalidRevision
                }
            }
        }
    }

    static func copiedCount(value: String, owner: String) async -> Int? {
        // Receipt validation can involve thousands of fingerprints.
        try? Receipt(value: value, owner: owner).seen.count
    }

    static func wasCopied(_ pubkey: String, owner: String, value: String) async -> Bool {
        guard let receipt = try? Receipt(value: value, owner: owner) else { return false }
        return receipt.seen.contains(Receipt.token(pubkey, owner: owner))
    }

    private static func list(_ id: UUID, owner: String, in context: NSManagedObjectContext) throws -> CloudFeed? {
        let request = CloudFeed.fetchRequest()
        request.predicate = NSPredicate(format: "id == %@", id as NSUUID)
        return try CloudFeed.reconcilePrivateCopies(context.fetch(request), owner: owner, in: context)
    }

    private static func receipt(_ owner: String, in context: NSManagedObjectContext) throws -> CloudTask? {
        let request = CloudTask.fetchRequest()
        request.predicate = NSPredicate(format: "accountPubkey_ == %@ AND type_ == %@", owner,
                                        CloudTask.CloudTaskType.silentFollowsCopied.rawValue)
        request.sortDescriptors = [NSSortDescriptor(keyPath: \CloudTask.createdAt_, ascending: true)]
        let rows = try context.fetch(request)
        guard rows.count > 1 else { return rows.first }
        let first = rows[0]
        guard let created = first.createdAt_, rows.dropFirst().allSatisfy({
            $0.createdAt > created && $0.value == first.value && $0.date_ == first.date_
        }) else { throw Failure.conflictingRows }
        for duplicate in rows.dropFirst() { context.delete(duplicate) }
        return first
    }

    // Distinguish an intentional deletion from a receipt arriving before its
    // feed. Save this marker in the same transaction as the user's deletion.
    static func recordDeletion(of feed: CloudFeed, in context: NSManagedObjectContext) {
        guard let owner = feed.accountPubkey, feed.isSilentFollowsList, feed.isVisible(to: owner) else { return }
        let marker = CloudTask(context: context)
        marker.accountPubkey_ = owner
        marker.type = .silentFollowsDeleted
        marker.value = feed.id?.uuidString ?? ""
        marker.createdAt = Date()
    }

    private static func deleted(_ id: UUID, owner: String, in context: NSManagedObjectContext) throws -> Bool {
        let request = CloudTask.fetchRequest()
        request.predicate = NSPredicate(format: "accountPubkey_ == %@ AND type_ == %@ AND value_ == %@",
                                        owner, CloudTask.CloudTaskType.silentFollowsDeleted.rawValue, id.uuidString)
        request.fetchLimit = 1
        return try !context.fetch(request).isEmpty
    }

    /// Check a fresh store snapshot. A partial import must not hide a
    /// legacy key, and a manual removal must not silently re-follow it.
    static func verifiedMembers(owner: String, in container: NSPersistentContainer) async throws -> Set<String> {
        let reader = container.newBackgroundContext()
        return try await reader.perform {
            try reader.setQueryGenerationFrom(.current)
            let keys = try source(owner, in: reader).membership().silent
            guard !keys.isEmpty, let marker = try receipt(owner, in: reader) else { return [] }
            let receipt = try Receipt(value: marker.value, owner: owner)
            let id = CloudFeed.silentFollowsID(owner: owner)
            let feed = try list(id, owner: owner, in: reader)
            let wasDeleted = try deleted(id, owner: owner, in: reader)
            guard !reader.hasChanges, feed != nil || wasDeleted else { return [] }
            let members = feed?.contactPubkeys ?? []
            let edited = feed?.updatedAt != nil
            return keys.filter {
                (members.contains($0) || edited || wasDeleted) && receipt.seen.contains(Receipt.token($0, owner: owner))
            }
        }
    }

    static func copy(owner: String, in container: NSPersistentContainer) async throws -> Result {
        guard owner != GUEST_ACCOUNT_PUBKEY, owner.utf8.count == 64, isValidPubkey(owner) else { throw Failure.wrongAccount }
        let id = CloudFeed.silentFollowsID(owner: owner)
        let writer = container.newBackgroundContext()
        let input = try await writer.perform { try source(owner, in: writer) }
        let keys = try input.membership().silent
        guard !keys.isEmpty else { return .empty }
        let tokens = Dictionary(uniqueKeysWithValues: keys.map { ($0, Receipt.token($0, owner: owner)) })
        let pending = try await writer.perform { () -> (expected: Set<String>, prior: String?, next: String)? in
            guard try source(owner, in: writer).rows == input.rows else { throw Failure.sourceChanged }
            if try deleted(id, owner: owner, in: writer) { return nil }
            let existing = try list(id, owner: owner, in: writer)
            let marker = try receipt(owner, in: writer)
            var receipt = try marker.map { try Receipt(value: $0.value, owner: owner) } ?? Receipt(seen: [])
            let additions = Set(tokens.compactMap { receipt.seen.contains($0.value) ? nil : $0.key })
            if additions.isEmpty {
                // A receipt can arrive before the list, or survive deletion.
                // Neither is permission to recreate it.
                if writer.hasChanges { try writer.save() }
                return nil
            }

            let expected: Set<String>
            if let existing {
                if marker == nil {
                    // Interrupted initial copy, or a feed imported before its receipt.
                    guard existing.contactPubkeys == keys else { throw Failure.sourceChanged }
                }
                expected = existing.contactPubkeys.union(additions)
                if expected != existing.contactPubkeys { existing.contactPubkeys = expected }
            } else {
                guard marker == nil else { throw Failure.sourceChanged }
                expected = keys
                let feed = CloudFeed(context: writer)
                feed.id = id
                feed.accountPubkey = owner
                feed.name = String(localized: "Private Follows", comment: "Private list created for previously silent follows")
                feed.type = CloudFeedType.pubkeys.rawValue
                feed.createdAt = Date()
                feed.pubkeys = keys.sorted().joined(separator: " ")
                feed.sharedList = false
                feed.showAsTab = true
                feed.continue = true
                feed.wotEnabled = false
            }
            receipt.seen.formUnion(tokens.values)
            try writer.save()
            return (expected, marker?.value, receipt.encoded(owner: owner))
        }
        guard let pending else { return .previouslyCopied(id) }

        let reader = container.newBackgroundContext()
        return try await reader.perform {
            try reader.setQueryGenerationFrom(.current)
            guard try !deleted(id, owner: owner, in: reader),
                  try source(owner, in: reader).rows == input.rows,
                  let feed = try list(id, owner: owner, in: reader), feed.contactPubkeys == pending.expected
            else { throw Failure.sourceChanged }
            let existing = try receipt(owner, in: reader)
            if existing?.value == pending.next {
                if reader.hasChanges { try reader.save() }
                return .previouslyCopied(id)
            }
            guard existing?.value == pending.prior else { throw Failure.sourceChanged }
            let marker = existing ?? CloudTask(context: reader)
            if existing == nil {
                marker.type = .silentFollowsCopied
                marker.accountPubkey_ = owner
                marker.createdAt = Date()
            }
            marker.value = pending.next
            try reader.save()
            return .verified(id, count: keys.count)
        }
    }
}
