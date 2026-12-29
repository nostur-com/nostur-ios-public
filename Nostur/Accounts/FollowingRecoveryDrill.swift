#if DEBUG
import CoreData
import NostrEssentials

/// Private signing material lives only on the writer's stack. This path
/// never starts AccountsState, Guardian's network listeners or Unpublisher.
enum FollowingRecoveryDrill {
    typealias Receipt = CloudFollowingStorage.ProbeReceipt
    typealias Failure = FollowingMigration.Failure
    private static let silent = String(repeating: "b", count: 64)
    private static let added = String(repeating: "c", count: 64)

    private static func localStore(_ directory: URL) throws -> NSPersistentContainer {
        let store = NSPersistentContainer(name: "NosturCloud")
        _ = try store.persistentStoreCoordinator.addPersistentStore(ofType: NSSQLiteStoreType,
            configurationName: "Cloud", at: directory.appendingPathComponent("Disposable.sqlite"))
        return store
    }

    static func migrate(_ run: UUID, directory: URL) async throws -> FollowingMigration.Revision {
        let keys = try Keys.newKeys()
        let owner = keys.publicKeyHex
        let original = CloudFollowingStorage.fixture(run)
        let people = try original.unpack()
        guard people.count == 1000, people.isDisjoint(with: [silent, added]) else { throw Failure.invalidRevision }
        let local = try localStore(directory)
        let context = local.newBackgroundContext()
        let source = try await context.perform {
            guard try context.count(for: CloudAccount.fetchRequest()) == 0 else { throw Failure.conflictingRows }
            let row = NSEntityDescription.insertNewObject(forEntityName: "CloudAccount", into: context) as! CloudAccount
            row.publicKey = owner
            row.followingPubkeys = people
            row.privateFollowingPubkeys = [silent]
            row.followingHashtags = Set(original.hashtags)
            try context.save()
            return FollowingMigration(owner: owner, rows: [LegacyFollowingRow(row)])
        }
        let journal = FollowingRecoveryJournal(directory: directory)
        let capture = try await journal.capture(source)
        try await CloudFollowingStorage.copyInitial(capture, journal: journal, in: local)
        guard try await CloudFollowingStorage.verifyInitialImport(owner: owner, in: local) == capture.id
        else { throw Failure.invalidRevision }
        let receipt = Receipt(owner: owner, revisionID: capture.id)
        let initial = try await CloudFollowingStorage.initialRecoveryCopy(owner: owner, id: capture.id, in: local)
        let buffer = try await FollowingRecoveryBuffer.open(directory: directory, verified: initial)
        let reviewID = UUID()
        try await buffer.protect(reviewID: reviewID)
        let reopened = try await FollowingRecoveryBuffer.open(directory: directory, verified: initial)
        let state = await reopened.snapshot()
        guard state.current.revision == initial, state.review?.id == reviewID,
              state.review?.protected == initial else { throw Failure.invalidRevision }
        var wipe = NEvent(content: "{}", kind: .contactList, tags: [NostrTag(["p", added]), NostrTag(["t", "new"])])
        let signedWipe = try wipe.sign(keys)
        guard try signedWipe.verified(), signedWipe.publicKey == owner else { throw Failure.invalidRevision }
        try await context.perform {
            guard let row = try context.fetch(CloudAccount.fetchRequest()).first else { throw Failure.missingSource }
            row.followingPubkeys = Set(signedWipe.pTags())
            row.followingHashtags = Set(signedWipe.tTags())
            try context.save()
            context.reset()
        }
        let recovered = try await recover(run, receipt: receipt, from: local, into: local)
        var restore = NEvent(content: signedWipe.content, kind: .contactList, tags: recovered)
        restore.createdAt = NTimestamp(timestamp: signedWipe.createdAt.timestamp + 1)
        let signedRestore = try restore.sign(keys)
        guard try signedRestore.verified(), signedRestore.publicKey == owner,
              Set(signedRestore.pTags()) == people.union([added]), signedRestore.pTags().count == 1001,
              Set(signedRestore.tTags()) == Set(original.hashtags).union(["new"]) else { throw Failure.invalidRevision }
        return try await CloudFollowingStorage.initialRecoveryCopy(owner: owner, id: capture.id, in: local)
    }

    /// The receiver starts with a one-person legacy list and no local journal.
    /// Never change CloudAccount in the mirrored store.
    static func restoreOnReceiver(_ run: UUID, receipt: Receipt, from cloud: NSPersistentContainer,
                                  directory: URL) async throws {
        let local = try localStore(directory)
        let context = local.newBackgroundContext()
        try await context.perform {
            let rows = try context.fetch(CloudAccount.fetchRequest())
            guard rows.count <= 1, rows.first.map({ $0.publicKey == receipt.owner }) ?? true
            else { throw Failure.conflictingRows }
            let row = rows.first ?? (NSEntityDescription.insertNewObject(forEntityName: "CloudAccount", into: context) as! CloudAccount)
            row.publicKey = receipt.owner
            row.followingPubkeys = [added]
            row.followingHashtags = ["new"]
            row.privateFollowingPubkeys = [silent]
            try context.save()
        }
        _ = try await recover(run, receipt: receipt, from: cloud, into: local)
    }

    private static func recover(_ run: UUID, receipt: Receipt, from storage: NSPersistentContainer,
                                into local: NSPersistentContainer) async throws -> [NostrTag] {
        let copy = try await CloudFollowingStorage.initialRecoveryCopy(owner: receipt.owner, id: receipt.revisionID, in: storage)
        guard copy == CloudFollowingStorage.fixture(run, receipt: receipt) else { throw Failure.invalidRevision }
        let people = try copy.unpack()
        let context = local.newBackgroundContext()
        try await context.perform {
            guard let row = try context.fetch(CloudAccount.fetchRequest()).first,
                  row.publicKey == receipt.owner, row.followingPubkeys == [added],
                  row.privateFollowingPubkeys == [silent], people.isDisjoint(with: row.privateFollowingPubkeys)
            else { throw Failure.privacyConflict }
            row.followingPubkeys.formUnion(people)
            row.followingHashtags.formUnion(copy.hashtags)
            try context.save()
        }
        let reader = local.newBackgroundContext()
        return try await reader.perform {
            guard let row = try reader.fetch(CloudAccount.fetchRequest()).first,
                  row.publicKey == receipt.owner, row.followingPubkeys == people.union([added]),
                  row.followingHashtags == Set(copy.hashtags).union(["new"]), row.privateFollowingPubkeys == [silent]
            else { throw Failure.invalidRevision }
            return FollowingStore.tags(for: .init(row), previous: [])
        }
    }
}
#endif
