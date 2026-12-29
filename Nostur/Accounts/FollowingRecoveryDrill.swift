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

    /// Two independently authorized edits on a disposable account. The
    /// signer, legacy row, silent follow and both edit buffers stay local.
    static func merge(_ run: UUID, directory: URL, retention: Bool = false, beforeFinalPrune: Bool = false) async throws -> (String, UUID, NSPersistentContainer) {
        let keys = try Keys.newKeys()
        let owner = keys.publicKeyHex
        let people = try CloudFollowingStorage.fixture(run).unpack()
        let removed = Array(people.sorted().prefix(2))
        guard people.count == 1000, people.isDisjoint(with: [silent, added]) else { throw Failure.invalidRevision }
        let store = try localStore(directory)
        let context = store.newBackgroundContext()
        func save(_ follows: Set<String>, _ tags: Set<String>) async throws -> FollowingMigration {
            try await context.perform {
                let rows = try context.fetch(CloudAccount.fetchRequest())
                guard rows.count <= 1, rows.first.map({ $0.publicKey == owner }) ?? true else { throw Failure.conflictingRows }
                let row = rows.first ?? (NSEntityDescription.insertNewObject(forEntityName: "CloudAccount", into: context) as! CloudAccount)
                row.publicKey = owner
                row.followingPubkeys = follows
                row.privateFollowingPubkeys = [silent]
                row.followingHashtags = tags
                try context.save()
                return FollowingMigration(owner: owner, rows: [LegacyFollowingRow(row)])
            }
        }
        func sign(_ source: FollowingMigration) throws -> NEvent {
            let membership = try source.membership()
            var list = NEvent(content: "{}", kind: .contactList, tags:
                membership.people.sorted().map { NostrTag(["p", $0]) } + membership.hashtags.sorted().map { NostrTag(["t", $0]) })
            return try list.sign(keys)
        }
        let initial = try await save(people, ["Swift", "日本語"])
        let journal = FollowingRecoveryJournal(directory: directory)
        let capture = try await journal.capture(initial)
        try await CloudFollowingStorage.copyInitial(capture, journal: journal, in: store)
        let base = try initial.prepare(id: capture.id)
        if retention {
            // Rotate in an isolated SQLite store. Only the surviving three
            // revisions and their head may enter the mirrored probe store.
            let start = Date(timeIntervalSince1970: 86400)
            let buffer = try await FollowingRecoveryBuffer.open(directory: directory, verified: base, now: start)
            for day in 1...2 {
                for edit in 1...3 {
                    let time = start.addingTimeInterval(Double(day * 86400 + edit * 120))
                    let source = try await save(people, ["日本語", "day\(day)x\(edit)"])
                    try await buffer.recordAccepted(source, at: time)
                    try await buffer.background(at: time)
                }
                let state = await buffer.snapshot()
                try await CloudFollowingStorage.append(state, in: store)
                if day == 2 && beforeFinalPrune { return (owner, state.current.revision.id, store) }
                try await buffer.prune(required: [], in: store, source: .isolated { $0 })
            }
            let retained = await buffer.snapshot()
            guard retained.earlier.count == 2, !retained.retainedIDs.contains(base.id) else { throw Failure.invalidRevision }
            return (owner, retained.current.revision.id, store)
        }
        let left = try await FollowingRecoveryBuffer.open(directory: directory, verified: base)
        let right = try await FollowingRecoveryBuffer.open(directory: directory.appendingPathComponent("other"), verified: base)
        let a = try await save(people.subtracting([removed[0]]).union([added]), ["日本語"])
        try await left.recordPublication(sign(a), edits: .init(added: [added], removed: [removed[0]], unfollowedTags: ["Swift"]), source: a)
        try await left.background()
        let b = try await save(people.subtracting([removed[1]]), ["Swift", "日本語", "new"])
        let event = try sign(b)
        try await right.recordPublication(event, edits: .init(removed: [removed[1]], followedTags: ["new"]), source: b)
        try await right.background()
        try await CloudFollowingStorage.append(right.snapshot(), in: store)
        let decision = try await CloudFollowingStorage.startup(owner: owner, event: event, directory: directory, in: store)
        guard case .reconcile(let proposal) = decision,
              proposal.people == people.subtracting(removed).union([added]),
              proposal.hashtags == ["日本語", "new"] else { throw Failure.invalidRevision }
        let id = try await left.apply(proposal, event: event, in: store)
        return (owner, id, store)
    }

    static func migrate(_ run: UUID, directory: URL, pauseForRestart: Bool = false) async throws -> FollowingMigration.Revision {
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
        let decision = try await CloudFollowingStorage.assessStartup(owner: owner, event: signedWipe,
            verified: journal.verifiedCopies(for: owner), history: buffer.snapshot(), in: local)
        guard case .review(let candidate) = decision, candidate.revisionID == capture.id,
              candidate.missing == people, candidate.hashtags == Set(original.hashtags)
        else { throw Failure.invalidRevision }
        let held = try await FollowingRecoveryBuffer.hold(candidate, directory: directory)
        let state = await held.snapshot()
        guard state.current.revision == initial, state.review?.eventID == signedWipe.id,
              state.review?.protected == initial else { throw Failure.invalidRevision }
        if pauseForRestart {
            // The test key dies with the first process. Resume using only the
            // signed replacement, local account and protected evidence.
            try Data(signedWipe.eventJson().utf8).write(to: directory.appendingPathComponent("wipe.json"),
                                                       options: .withoutOverwriting)
            return initial
        }
        try await held.accept(candidate, choice: .restore)
        let recovered = try await recover(run, receipt: receipt, from: local, into: local)
        var restore = NEvent(content: signedWipe.content, kind: .contactList, tags: recovered)
        restore.createdAt = NTimestamp(timestamp: signedWipe.createdAt.timestamp + 1)
        let signedRestore = try restore.sign(keys)
        guard try signedRestore.verified(), signedRestore.publicKey == owner,
              Set(signedRestore.pTags()) == people.union([added]), signedRestore.pTags().count == 1001,
              Set(signedRestore.tTags()) == Set(original.hashtags).union(["new"]) else { throw Failure.invalidRevision }
        return try await CloudFollowingStorage.initialRecoveryCopy(owner: owner, id: capture.id, in: local)
    }

    /// Second process records a simulated user choice. The third process
    /// opens the interrupted save without access to the private signing key.
    static func resume(_ run: UUID, directory: URL, approve: Bool) async throws {
        let bytes = try Data(contentsOf: directory.appendingPathComponent("wipe.json"))
        let event = try JSONDecoder().decode(NEvent.self, from: bytes)
        let owner = event.publicKey
        guard event.kind == .contactList, try event.verified(), event.pTags() == [added],
              event.tTags() == ["new"] else { throw Failure.invalidRevision }
        let store = try localStore(directory)
        let original = CloudFollowingStorage.fixture(run)
        let people = try original.unpack()
        let tags = Set(original.hashtags).union(["new"])
        let decision = try await CloudFollowingStorage.startup(owner: owner, event: event, directory: directory, in: store)
        if approve {
            guard case .review(let candidate) = decision, candidate.missing == people,
                  candidate.hashtags == Set(original.hashtags) else { throw Failure.invalidRevision }
            let buffer = try await FollowingRecoveryBuffer.hold(candidate, directory: directory)
            try await buffer.accept(candidate, choice: .restore)
            return
        }
        guard case .finishLocalRestore(let source, let restored, let hashtags) = decision,
              restored == people.union([added]), hashtags == tags else { throw Failure.invalidRevision }
        let context = store.newBackgroundContext()
        try await context.perform {
            guard let row = try context.fetch(CloudAccount.fetchRequest()).first,
                  LegacyFollowingRow(row) == source, row.privateFollowingPubkeys == [silent]
            else { throw Failure.sourceChanged }
            row.followingPubkeys = restored
            row.followingHashtags = hashtags
            try context.save()
            context.reset()
            guard let saved = try context.fetch(CloudAccount.fetchRequest()).first,
                  saved.privateFollowingPubkeys == [silent], saved.followingPubkeys == restored,
                  saved.followingHashtags == hashtags else { throw Failure.invalidRevision }
        }
        guard case .awaitingRelay = try await CloudFollowingStorage.startup(owner: owner, event: event,
            directory: directory, in: store) else { throw Failure.invalidRevision }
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
