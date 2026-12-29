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

    private static func list(_ id: UUID, owner: String, in context: NSManagedObjectContext) throws -> CloudFeed? {
        let request = CloudFeed.fetchRequest()
        request.predicate = NSPredicate(format: "id == %@", id as NSUUID)
        request.fetchLimit = 2
        let matches = try context.fetch(request)
        guard let feed = matches.first else { return nil }
        guard matches.count == 1, feed.accountPubkey == owner, feed.type == CloudFeedType.pubkeys.rawValue,
              !feed.sharedList, feed.listId == nil, feed.sharedTitle == nil else { throw Failure.privacyConflict }
        return feed
    }

    private static func receipt(_ owner: String, in context: NSManagedObjectContext) throws -> CloudTask? {
        let request = CloudTask.fetchRequest()
        request.predicate = NSPredicate(format: "accountPubkey_ == %@ AND type_ == %@", owner,
                                        CloudTask.CloudTaskType.silentFollowsCopied.rawValue)
        request.fetchLimit = 2
        let rows = try context.fetch(request)
        guard rows.count <= 1 else { throw Failure.conflictingRows }
        return rows.first
    }

    /// The receipt survives an intentional deletion. A changed legacy set
    /// requires reconciliation, never an unconditional replay of old members.
    static func copy(owner: String, in container: NSPersistentContainer) async throws -> Result {
        guard owner != GUEST_ACCOUNT_PUBKEY, owner.utf8.count == 64, isValidPubkey(owner) else { throw Failure.wrongAccount }
        let id = CloudFeed.silentFollowsID(owner: owner)
        let writer = container.newBackgroundContext()
        let input = try await writer.perform { try source(owner, in: writer) }
        let keys = try input.membership().silent
        guard !keys.isEmpty else { return .empty }
        let packed = keys.sorted().joined(separator: " ")
        let fingerprint = Data(SHA256.hash(data: Data(packed.utf8))).hexEncodedString2
        let created = try await writer.perform {
            let existing = try list(id, owner: owner, in: writer)
            if let prior = try receipt(owner, in: writer) {
                guard prior.value == fingerprint else { throw Failure.sourceChanged }
                return false
            }
            if let existing {
                guard existing.contactPubkeys == keys else { throw Failure.sourceChanged }
            } else {
                let feed = CloudFeed(context: writer)
                feed.id = id
                feed.accountPubkey = owner
                feed.name = String(localized: "Silent follows", comment: "Private list created for previously silent follows")
                feed.type = CloudFeedType.pubkeys.rawValue
                feed.createdAt = Date()
                feed.pubkeys = packed
                feed.sharedList = false
                feed.showAsTab = true
                feed.continue = true
                feed.wotEnabled = false
            }
            try writer.save()
            return true
        }
        guard created else { return .previouslyCopied(id) }

        let reader = container.newBackgroundContext()
        return try await reader.perform {
            try reader.setQueryGenerationFrom(.current)
            guard try source(owner, in: reader).rows == input.rows,
                  let feed = try list(id, owner: owner, in: reader), feed.contactPubkeys == keys
            else { throw Failure.sourceChanged }
            if let existing = try receipt(owner, in: reader) {
                guard existing.value == fingerprint else { throw Failure.sourceChanged }
                return .previouslyCopied(id)
            }
            let marker = CloudTask(context: reader)
            marker.type = .silentFollowsCopied
            marker.accountPubkey_ = owner
            marker.createdAt = Date()
            marker.value = fingerprint
            try reader.save()
            return .verified(id, count: keys.count)
        }
    }
}
