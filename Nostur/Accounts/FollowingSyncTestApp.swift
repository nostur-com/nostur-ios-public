#if DEBUG
import SwiftUI
import CoreData
import CloudKit
import CryptoKit
import NostrEssentials

/// Explicit diagnostic launch only. No account startup, relay connection,
/// duplicate cleanup or real account signing. Parallel and private copy checks use the app store.
struct FollowingSyncTestApp: App {
    @State private var status = "Preparing following sync test"
    @State private var started = false
    @State private var store: NSPersistentCloudKitContainer?

    var body: some Scene {
        WindowGroup {
            VStack(spacing: 16) {
                Text("Following sync test").font(.title2.bold())
                Text(status).multilineTextAlignment(.center)
            }
            .padding()
            .task {
                guard !started else { return }
                started = true
                await run()
            }
        }
    }

    @MainActor
    private func run() async {
        let args = CommandLine.arguments
        let cacheID = args.dropFirst().first == "--following-compare-cache" ? args.dropFirst(2).first.flatMap(UUID.init(uuidString:)) : nil
        if args.dropFirst().first == "--following-compare" || cacheID != nil {
            status = "Comparing local following lists"
            do {
                let directory = cacheID.map { probeDirectory($0) } ?? NSPersistentContainer.defaultDirectoryURL()
                let report = try await CloudFollowingStorage.compareLocalReads(directory: directory, probeCache: cacheID != nil)
                status = """
                \(report.matched) matched · \(report.duplicates) matching duplicates
                \(report.different) different · \(report.conflicts) conflicts
                \(report.missingLegacy) missing public lists · \(report.waiting) waiting
                \(report.pending) pending · \(report.unreadable) unreadable
                """
            } catch {
                status = "Local following comparison unavailable"
            }
            print("FollowingCompare " + status.replacingOccurrences(of: "\n", with: " · "))
            fflush(stdout)
            return
        }
        if args.dropFirst().first == "--private-follows-test" {
            await checkPrivateFollows(Array(args.dropFirst(2)))
            return
        }
        if args.dropFirst().first == "--following-parallel-copy" {
            await runParallelCopy()
            return
        }
        guard let index = args.firstIndex(of: "--following-sync-test"), args.count > index + 2,
              let id = UUID(uuidString: args[index + 2]) else {
            status = "Invalid test arguments"
            return
        }
        let directory = probeDirectory(id)
        // Separate process after verification, with no store open. Discard
        // only this run's local test cache, never the app's normal database.
        if args[index + 1] == "discard" {
            do {
                try FileManager.default.removeItem(at: directory)
                status = "Local test cache removed"
            } catch {
                status = "Could not remove local test cache"
            }
            print("FollowingProbe \(status)")
            fflush(stdout)
            return
        }
        guard let mode = CloudFollowingStorage.ProbeMode(rawValue: args[index + 1]) else {
            status = "Invalid test mode"
            return
        }
        func report(_ message: String) {
            status = message
            print("FollowingProbe \(mode.rawValue) \(message)")
            fflush(stdout)
            try? Data(message.utf8).write(to: directory.appendingPathComponent("status"), options: .atomic)
        }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            if mode == .write, let cut = args.last, ["stage", "mirror"].contains(cut), args.contains("--interrupted") {
                _ = try await FollowingRecoveryDrill.interrupted(id, directory: directory, cut: cut)
                report(cut == "stage" ? "Protected save complete, mirror pending" : "First repair verified, second mirror saved before verification")
                return
            }
            if let flag = args.firstIndex(of: "--cold-read") {
                guard mode == .read, args.count > flag + 1,
                      let arrival = CloudFollowingStorage.Arrival(rawValue: args[flag + 1])
                else { report("Invalid arrival"); return }
                let result = try await CloudFollowingStorage.coldRead(id, arrival: arrival, directory: directory)
                report(result.matched == 1 ? "Matched 1,000 keys and 2 hashtags" : "Incomplete · protected read withheld")
                return
            }
            if args.contains("--local-only") {
                if mode == .write {
                    let pause = args.contains("--pause-review")
                    _ = try await FollowingRecoveryDrill.migrate(id, directory: directory, pauseForRestart: pause)
                    report(pause ? "Pending review saved" : "Local migration, history and signed restore verified")
                } else if mode == .read {
                    let approve = args.contains("--simulate-restore")
                    try await FollowingRecoveryDrill.resume(id, directory: directory, approve: approve)
                    report(approve ? "Review reopened and choice saved" : "Restart verified · 1,001 public, 1 silent, 3 hashtags")
                } else {
                    report("Invalid local mode")
                }
                return
            }
            report("Checking iCloud")
            let identifier = "iCloud.com.nostur.data"
            guard try await CKContainer(identifier: identifier).accountStatus() == .available else {
                report("iCloud unavailable")
                return
            }
            let container = NSPersistentCloudKitContainer(name: "NosturCloud")
            store = container
            // Reuse the existing CloudKit mirror only for the owner-scoped
            // notice drill. Its disposable legacy store remains in Caches.
            let warm = args.contains("--notice-drill") && args.contains("--existing-mirror")
            let url = warm ? NSPersistentContainer.defaultDirectoryURL().appendingPathComponent("NosturCloud.sqlite")
                           : directory.appendingPathComponent("Probe.sqlite")
            guard !warm || FileManager.default.fileExists(atPath: url.path) else {
                report("Existing mirror unavailable")
                return
            }
            let description = NSPersistentStoreDescription(url: url)
            if warm {
                description.setOption(FileProtectionType.completeUntilFirstUserAuthentication as NSObject,
                                      forKey: NSPersistentStoreFileProtectionKey)
            }
            description.configuration = "Cloud"
            description.shouldAddStoreAsynchronously = true
            description.cloudKitContainerOptions = NSPersistentCloudKitContainerOptions(containerIdentifier: identifier)
            description.setOption(true as NSNumber, forKey: NSPersistentHistoryTrackingKey)
            description.setOption(true as NSNumber, forKey: NSPersistentStoreRemoteChangeNotificationPostOptionKey)
            container.persistentStoreDescriptions = [description]
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                container.loadPersistentStores { _, error in
                    if let error { continuation.resume(throwing: error) }
                    else { continuation.resume() }
                }
            }
            if args.contains("--notice-drill") {
                try await noticeDrill(id, mode: mode, directory: directory, store: container,
                    db: CKContainer(identifier: identifier).privateCloudDatabase, report: report)
                return
            }
            if let flag = args.firstIndex(of: "--concurrent"), args.indices.contains(flag + 1), mode == .write {
                try await runConcurrent(id, action: args[flag + 1], directory: directory, container: container, report: report)
                return
            }
            if let flag = args.firstIndex(of: "--race") {
                try await runRace(id, mode: mode, directory: directory, arguments: Array(args.dropFirst(flag + 1)),
                                  container: container, report: report)
                return
            }
            if let flag = args.firstIndex(of: "--prune-test") {
                try await runPruning(id, mode: mode, directory: directory, arguments: Array(args.dropFirst(flag + 1)),
                    container: container, database: CKContainer(identifier: identifier).privateCloudDatabase, report: report)
                return
            }
            if let flag = args.firstIndex(of: "--merge-test") {
                try await runMerge(id, mode: mode, directory: directory, arguments: Array(args.dropFirst(flag + 1)),
                                   container: container, database: CKContainer(identifier: identifier).privateCloudDatabase,
                                   report: report)
                return
            }
            var receipt: CloudFollowingStorage.ProbeReceipt?
            var migrated: FollowingMigration.Revision?
            if let flag = args.firstIndex(of: "--disposable") {
                if mode == .write {
                    let copy = try await FollowingRecoveryDrill.migrate(id, directory: directory)
                    migrated = copy
                    receipt = .init(owner: copy.owner, revisionID: copy.id)
                    // Only the disposable public address and revision travel to the reader.
                    print("DisposableReceipt \(copy.id.uuidString) \(copy.owner)")
                    report("Signed one-key wipe restored locally · 1,001 public, 1 silent")
                } else {
                    guard args.count > flag + 2, let revision = UUID(uuidString: args[flag + 1]),
                          isValidPubkey(args[flag + 2]) else { report("Invalid receipt"); return }
                    receipt = .init(owner: args[flag + 2], revisionID: revision)
                }
            }
            #if os(iOS) && !targetEnvironment(macCatalyst)
            let keepAwake = mode == .read || receipt != nil
            if keepAwake { UIApplication.shared.isIdleTimerDisabled = true }
            defer { if keepAwake { UIApplication.shared.isIdleTimerDisabled = false } }
            #endif
            if args.contains("--check-server"), mode != .write {
                let ids = try await CloudFollowingStorage.probeRecordIDs(id, receipt: receipt, in: container)
                let database = CKContainer(identifier: identifier).privateCloudDatabase
                guard try await CloudFollowingStorage.serverMatches(id, receipt: receipt, ids: ids, database: database, deleted: false)
                else { report("Server verification incomplete"); return }
                report("Private iCloud verified 1,000 keys and 2 hashtags")
                guard mode == .cleanup else { return }
                guard try await CloudFollowingStorage.probe(id, receipt: receipt, mode: .cleanup, in: container) == .removed
                else { report("Cleanup incomplete"); return }
                report("Test records removed locally")
                for _ in 0..<30 {
                    try await Task.sleep(nanoseconds: 5_000_000_000)
                    if try await CloudFollowingStorage.serverMatches(id, receipt: receipt, ids: ids, database: database, deleted: true) {
                        report("Both deletions confirmed by private iCloud")
                        return
                    }
                }
                report("Deletion not yet confirmed")
                return
            }
            report("Waiting for both records")
            var action = mode
            var verified = false
            for _ in 0..<900 {
                let result = try await CloudFollowingStorage.probe(id, receipt: receipt, migrated: migrated, mode: action, in: container)
                switch result {
                case .verified:
                    if !verified, let receipt, mode == .read {
                        try await FollowingRecoveryDrill.restoreOnReceiver(id, receipt: receipt, from: container, directory: directory)
                        report("Recovered 1,001 public, 1 silent and 3 hashtags · \(receipt.revisionID.uuidString)")
                    } else if !verified {
                        report("Verified 1,000 keys and 2 hashtags · \(receipt?.revisionID.uuidString ?? id.uuidString)")
                    }
                    verified = true
                    if mode == .write { return }
                case .removed:
                    report("Test records removed locally")
                    return
                case .waiting: break
                case .absent:
                    if verified {
                        report("Both test records removed on receiver")
                        return
                    }
                }
                if action == .write { action = .read }
                try await Task.sleep(nanoseconds: 2_000_000_000)
            }
            if !verified { report("Timed out waiting for both records") }
        } catch {
            let error = error as NSError
            report("Failed · \(error.domain) \(error.code)")
        }
    }

    private func probeDirectory(_ id: UUID) -> URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FollowingProbe-" + id.uuidString, isDirectory: true)
    }

    // Each device signs a different edit from the same base. The synthetic
    // identity is reproducible from the run ID and has no real credentials.
    @MainActor
    private func runConcurrent(_ run: UUID, action: String, directory: URL,
                               container: NSPersistentCloudKitContainer, report: (String) -> Void) async throws {
        typealias Storage = CloudFollowingStorage
        typealias Failure = FollowingMigration.Failure
        let seed = Data(SHA256.hash(data: Data(("following-test-only-" + run.uuidString).utf8)))
        let keys = try Keys(privateKeyHex: seed.hexEncodedString2)
        let owner = keys.publicKeyHex
        let receipt = Storage.ProbeReceipt(owner: owner, revisionID: run)
        let root = Storage.fixture(run, receipt: receipt)
        let people = try root.unpack()
        let removed = Array(people.sorted().prefix(2))
        let added = String(repeating: "c", count: 64)
        let final = people.subtracting(removed).union([added])
        let tags: Set<String> = ["new", "日本語"]
        guard final.count == 999 else { throw Failure.invalidRevision }
        let mac = ProcessInfo.processInfo.isMacCatalystApp
        let competing = CommandLine.arguments.contains("--competing-exports")
        #if !targetEnvironment(macCatalyst)
        UIApplication.shared.isIdleTimerDisabled = true
        defer { UIApplication.shared.isIdleTimerDisabled = false }
        #endif
        if action == "seed" {
            guard mac, try await Storage.probe(run, receipt: receipt, mode: .read, in: container) == .absent,
                  try await Storage.probe(run, receipt: receipt, migrated: root, mode: .write, in: container) == .verified
            else { throw Failure.sourceChanged }
            print("DisposableReceipt \(run.uuidString) \(owner)")
            report("Seed saved · 1000 public follows")
            return
        }
        let local = directory.appendingPathComponent("Concurrent", isDirectory: true)
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
        let legacy = local.appendingPathComponent("Legacy.sqlite")
        func row(apply people: Set<String>? = nil, hashtags: Set<String> = []) async throws -> LegacyFollowingRow {
            let context = container.newBackgroundContext()
            return try await context.perform {
                let request = CloudAccount.fetchRequest()
                request.predicate = NSPredicate(format: "publicKey_ == %@", owner)
                let rows = try context.fetch(request)
                guard rows.count == 1, let account = rows.first, account.objectID.persistentStore?.url == legacy,
                      account.privateFollowingPubkeys == [String(repeating: "b", count: 64)] else { throw Failure.conflictingRows }
                if let people {
                    account.followingPubkeys = people
                    account.followingHashtags = hashtags
                    try context.save()
                }
                return LegacyFollowingRow(account)
            }
        }
        func signed(_ people: Set<String>, _ tags: Set<String>) throws -> NEvent {
            var event = NEvent(content: "{}", kind: .contactList, tags:
                people.sorted().map { NostrTag(["p", $0]) } + tags.sorted().map { NostrTag(["t", $0]) })
            return try event.sign(keys)
        }
        let branch = mac ? people.subtracting([removed[0]]).union([added]) : people.subtracting([removed[1]])
        let branchTags: Set<String> = mac ? ["日本語"] : ["Swift", "new", "日本語"]
        let file = local.appendingPathComponent("event.json")
        if action != "resume" {
            for attempt in 0..<900 {
                if try await Storage.probe(run, receipt: receipt, mode: .read, in: container) == .verified { break }
                if attempt.isMultiple(of: 15) { report("Waiting for seed · \(attempt * 2)s") }
                try await Task.sleep(nanoseconds: 2_000_000_000)
            }
            guard try await Storage.probe(run, receipt: receipt, mode: .read, in: container) == .verified
            else { throw Failure.missingSource }
            if action == "ready" { report("Ready · 1000 follows verified"); return }
            guard let start = TimeInterval(action), start > Date().timeIntervalSince1970,
                  !FileManager.default.fileExists(atPath: file.path) else { throw Failure.sourceChanged }
            try await Storage.attachProbeLegacy(.init(verified: root, at: Date()), directory: local, in: container)
            let buffer = try await FollowingRecoveryBuffer.open(directory: local, verified: root)
            report("Ready for simultaneous edit")
            let delay = start - Date().timeIntervalSince1970
            guard delay > 0, delay < 180 else { throw Failure.sourceChanged }
            // Recheck the wall clock to limit timer coalescing on a long wait.
            while case let remaining = start - Date().timeIntervalSince1970, remaining > 0 {
                try await Task.sleep(nanoseconds: UInt64(min(remaining, 0.5) * 1_000_000_000))
            }
            let began = Date().timeIntervalSince1970
            let snapshot = try await row(apply: branch, hashtags: branchTags)
            let event = try signed(branch, branchTags)
            try JSONEncoder().encode(event).write(to: file, options: .atomic)
            let edits: FollowingRecoveryHistory.Edits = mac
                ? .init(added: [added], removed: [removed[0]], unfollowedTags: ["Swift"])
                : .init(removed: [removed[1]], followedTags: ["new"])
            try await buffer.recordPublication(event, edits: edits, source: .init(owner: owner, rows: [snapshot]))
            try await buffer.background()
            report("Independent edit saved · \(began)")
            // In competing mode neither device waits for the other export.
            if competing || !mac {
                let state = await buffer.snapshot()
                try await Storage.append(state, in: container)
                report("Submitted head \(state.current.revision.id.uuidString) · \(Date().timeIntervalSince1970)")
            }
        } else {
            guard let saved = try FollowingRecoveryBuffer.savedHistory(owner: owner, directory: local),
                  FileManager.default.fileExists(atPath: legacy.path) else { throw Failure.missingSource }
            try await Storage.attachProbeLegacy(saved, directory: local, in: container)
        }
        let event = try JSONDecoder().decode(NEvent.self, from: Data(contentsOf: file))
        let writer = FollowingParallelCopy(directory: local, store: container)
        if competing {
            guard let saved = try FollowingRecoveryBuffer.savedHistory(owner: owner, directory: local),
                  let child = (saved.earlier + [saved.current]).first(where: {
                      $0.parentID == run && $0.publications?.first?.eventID == event.id
                  }), event.publicKey == owner, try event.verified(logInvalidID: false),
                  try child.revision.unpack() == branch, Set(child.revision.hashtags) == branchTags
            else { throw Failure.invalidRevision }
            var waiting = false
            for attempt in 0..<900 {
                if let proof = try await Storage.competingReceipt(run, owner: owner, local: child, in: container) {
                    var snapshot = try await row()
                    if proof.payloads.count == 3 {
                        guard try FollowingMigration(owner: owner, rows: [snapshot]).prepare(id: child.revision.id) == child.revision
                        else { throw Failure.sourceChanged }
                        if proof.head != child.revision.id {
                            guard case .reviewChanges(let changes) = try await writer.resolveIncoming(event, row: snapshot, stillCurrent: { true }),
                                  case .combined(let result) = try await writer.resolveIncoming(event, row: snapshot, approved: changes, stillCurrent: { true }),
                                  result.people == final, result.hashtags == tags else { throw Failure.sourceChanged }
                            report("Displaced writer merged both exported edits")
                            continue
                        }
                        if !waiting {
                            do {
                                _ = try await writer.resolveIncoming(event, row: snapshot) { true }
                                throw Failure.sourceChanged
                            } catch Failure.conflictingRows {}
                            report("Selected writer held both edits without creating a second merge")
                            waiting = true
                        }
                    } else {
                        let remote = try await Storage.editHistory(owner: owner, head: proof.head, in: container)
                        guard let merge = remote.current.merge, merge.exportedChildDigest != nil,
                              try remote.current.revision.unpack() == final,
                              Set(remote.current.revision.hashtags) == tags else { throw Failure.invalidRevision }
                        // Only the protected records sync. Deliver the matching
                        // compatibility row locally on the receiving device.
                        if remote.current.parentID == child.revision.id {
                            snapshot = try await row(apply: final, hashtags: tags)
                        }
                        guard try FollowingMigration(owner: owner, rows: [snapshot]).prepare(id: proof.head) == remote.current.revision,
                              case .combined(let read) = try await writer.resolveIncoming(event, row: snapshot, stillCurrent: { true }),
                              read.revisionID == proof.head, read.people == final, read.hashtags == tags,
                              try await writer.editBase(owner: owner, row: snapshot) == proof.head,
                              let after = try FollowingRecoveryBuffer.savedHistory(owner: owner, directory: local),
                              after.current == remote.current, after.review == nil, after.pending == nil, after.mirrorIntent == nil
                        else { throw Failure.sourceChanged }
                        try await writer.verify(proof.head, owner: owner, row: snapshot)
                        print("MergeReceipt \(owner) \(proof.head.uuidString) \(proof.digest)")
                        report("Verified five records · 999 follows, two hashtags, private exclusion and writable history")
                        return
                    }
                }
                if attempt.isMultiple(of: 15) { report("Waiting for competing export or merge · \(attempt * 2)s") }
                try await Task.sleep(nanoseconds: 2_000_000_000)
            }
            throw Failure.missingSource
        }
        for attempt in 0..<900 {
            let context = container.newBackgroundContext()
            let head = try await context.perform { () -> UUID? in
                let request = NSFetchRequest<CloudFollowingList>(entityName: "CloudFollowingList")
                request.predicate = NSPredicate(format: "ownerPubkey == %@", owner)
                let heads = try context.fetch(request)
                guard heads.count == 1 else { throw Failure.conflictingRows }
                return heads.first?.revisionID.flatMap(UUID.init(uuidString:))
            }
            if let head, head != run, let remote = try? await Storage.editHistory(owner: owner, head: head, in: container) {
                if mac, remote.current.merge == nil {
                    let snapshot = try await row()
                    guard case .reviewChanges(let changes) = try await writer.resolveIncoming(event, row: snapshot, stillCurrent: { true }),
                          case .combined = try await writer.resolveIncoming(event, row: snapshot, approved: changes, stillCurrent: { true })
                    else { throw Failure.sourceChanged }
                    report("Mac merged both branches · stale parent held")
                    continue
                }
                if remote.current.merge != nil {
                    let proof = try await Storage.exportMerge(run, owner: owner, head: head, in: container)
                    print("MergeReceipt \(owner) \(head.uuidString) \(proof.digest)")
                    report("Imported and validated both edits")
                    // Legacy is intentionally local. Simulate delivery of the
                    // matching account row only after verifying the real import.
                    if !mac { _ = try await row(apply: final, hashtags: tags) }
                    let snapshot = try await row()
                    guard try FollowingMigration(owner: owner, rows: [snapshot]).prepare(id: head) == remote.current.revision,
                          case .combined = try await writer.resolveIncoming(event, row: snapshot, stillCurrent: { true }),
                          try await writer.resolveIncoming(signed(final, tags), row: snapshot, stillCurrent: { true }) == .ordinary,
                          try FollowingRecoveryBuffer.savedHistory(owner: owner, directory: local)?.current == remote.current
                    else { throw Failure.sourceChanged }
                    report("Verified 999 follows, 2 hashtags, private exclusion and stale parent protection")
                    if mac { return }
                    let coordinator = container.persistentStoreCoordinator
                    guard let disk = coordinator.persistentStores.first(where: { $0.url == legacy }) else { throw Failure.missingSource }
                    try coordinator.remove(disk)
                    for _ in 0..<900 {
                        if try await Storage.mergeProbe(run, owner: owner, head: head, digest: proof.digest, in: container) == .absent {
                            report("All four test records removed on receiver")
                            return
                        }
                        try await Task.sleep(nanoseconds: 2_000_000_000)
                    }
                    throw Failure.missingSource
                }
            }
            if attempt.isMultiple(of: 15) { report("Waiting for peer edit · \(attempt * 2)s") }
            try await Task.sleep(nanoseconds: 2_000_000_000)
        }
        throw Failure.missingSource
    }


    // Seed with --disposable. Use a separate directory for the interrupted
    // writer so the seed drill's local history cannot influence the result.
    @MainActor
    private func runRace(_ run: UUID, mode: CloudFollowingStorage.ProbeMode, directory: URL,
                         arguments: [String], container: NSPersistentCloudKitContainer,
                         report: (String) -> Void) async throws {
        typealias Storage = CloudFollowingStorage
        typealias Failure = FollowingMigration.Failure
        guard arguments.count == 4, let initial = UUID(uuidString: arguments[0]),
              isValidPubkey(arguments[1]), let head = UUID(uuidString: arguments[2]),
              head != initial else { throw Failure.invalidRevision }
        let owner = arguments[1], action = arguments[3]
        let receipt = Storage.ProbeReceipt(owner: owner, revisionID: initial)
        let root = Storage.fixture(run, receipt: receipt)
        let people = try root.unpack()
        let removed = people.sorted()
        let local = directory.appendingPathComponent("Race", isDirectory: true)
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
        #if !targetEnvironment(macCatalyst)
        UIApplication.shared.isIdleTimerDisabled = true
        defer { UIApplication.shared.isIdleTimerDisabled = false }
        #endif

        if action == "advance", mode == .write {
            for attempt in 0..<900 {
                if try await Storage.probe(run, receipt: receipt, mode: .read, in: container) == .verified { break }
                if attempt.isMultiple(of: 30) { report("Waiting for initial import · \(attempt * 2)s") }
                try await Task.sleep(nanoseconds: 2_000_000_000)
            }
            guard try await Storage.probe(run, receipt: receipt, mode: .read, in: container) == .verified
            else { throw Failure.missingSource }
            let now = Date()
            var history = FollowingRecoveryHistory(verified: root, at: now)
            let reduced = people.subtracting([removed[0]])
            let final = reduced.union([String(repeating: "c", count: 64)])
            try history.record(FollowingMigration.pack(owner: owner, id: UUID(), people: reduced, hashtags: ["日本語"]), at: now)
            history.flush(at: now, background: true)
            try history.record(FollowingMigration.pack(owner: owner, id: head, people: final, hashtags: ["recovered", "日本語"]), at: now)
            history.flush(at: now, background: true)
            try await Storage.attachProbeLegacy(history, directory: local, in: container)
            try await Storage.append(history, in: container)
            let proof = try await Storage.exportMerge(run, owner: owner, head: head, in: container)
            print("MergeReceipt \(owner) \(head.uuidString) \(proof.digest)")
            report("Phone advanced the head · two edits saved")
            let coordinator = container.persistentStoreCoordinator
            guard let legacy = coordinator.persistentStores.first(where: { $0.url == local.appendingPathComponent("Legacy.sqlite") })
            else { throw Failure.missingSource }
            try coordinator.remove(legacy)
            for _ in 0..<900 {
                if try await Storage.mergeProbe(run, owner: owner, head: head, digest: proof.digest, in: container) == .absent {
                    report("All four test records removed on receiver")
                    return
                }
                try await Task.sleep(nanoseconds: 2_000_000_000)
            }
            report("Timed out waiting for cleanup")
            return
        }

        guard (action == "stage" && mode == .write) || (action == "resume" && mode == .read)
        else { throw Failure.invalidRevision }
        try await Storage.attachProbeLegacy(.init(verified: root, at: Date()), directory: local, in: container)
        func legacyRow() async throws -> LegacyFollowingRow {
            let context = container.newBackgroundContext()
            return try await context.perform {
                let request = CloudAccount.fetchRequest()
                request.predicate = NSPredicate(format: "publicKey_ == %@", owner)
                let rows = try context.fetch(request)
                guard rows.count == 1, let row = rows.first, row.objectID.persistentStore?.url == local.appendingPathComponent("Legacy.sqlite")
                else { throw Failure.conflictingRows }
                return LegacyFollowingRow(row)
            }
        }
        let row = try await legacyRow()
        let writer = FollowingParallelCopy(directory: local, store: container)
        if action == "stage" {
            guard try await writer.editBase(owner: owner, row: row) == initial else { throw Failure.sourceChanged }
            _ = try await writer.stage(.init(removed: [removed[1]], followedTags: ["mac"]),
                                       owner: owner, base: initial, row: row, promoting: [])
            report("Mac edit durable · mirror interrupted")
            return
        }

        guard let before = try FollowingRecoveryBuffer.savedHistory(owner: owner, directory: local),
              let intent = before.mirrorIntent, intent.before == row else { throw Failure.sourceChanged }
        await writer.pauseRecoveryForProbe {
            print("FollowingProbe recovery paused before mirror")
            fflush(stdout)
            for _ in 0..<900 {
                if let proof = try? await Storage.exportMerge(run, owner: owner, head: head, in: container) {
                    print("MergeReceipt \(owner) \(head.uuidString) \(proof.digest)")
                    fflush(stdout)
                    return
                }
                try await Task.sleep(nanoseconds: 2_000_000_000)
            }
            throw Failure.missingSource
        }
        report("Recovering · waiting for the phone edit")
        for _ in 0..<2 {
            do {
                _ = try await writer.recoverEdit(owner: owner, row: row)
                throw Failure.sourceChanged
            } catch Failure.conflictingRows {}
            guard try await legacyRow() == row,
                  let saved = try FollowingRecoveryBuffer.savedHistory(owner: owner, directory: local),
                  saved.mirrorIntent == intent, saved.relayGuard == before.relayGuard,
                  saved.relayGuard?.boundary == nil else { throw Failure.sourceChanged }
            let tip = saved.pending?.revision ?? saved.current.revision
            guard tip.id == intent.target, try tip.unpack() == people.subtracting([removed[1]]),
                  tip.hashtags == ["Swift", "mac", "日本語"],
                  (saved.pending?.publications ?? saved.current.publications) == nil else { throw Failure.invalidRevision }
            _ = try await Storage.exportMerge(run, owner: owner, head: head, in: container)
        }
        report("Conflict held twice · Mac edit, original mirror and phone history intact")
    }


    @MainActor
    private func runMerge(_ run: UUID, mode: CloudFollowingStorage.ProbeMode, directory: URL,
                          arguments: [String], container: NSPersistentCloudKitContainer, database: CKDatabase,
                          report: (String) -> Void) async throws {
        typealias Storage = CloudFollowingStorage
        let retention = arguments.contains("--retention")
        let interrupted = arguments.contains("--interrupted")
        if mode == .write {
            let (owner, head, store) = try await interrupted
                ? FollowingRecoveryDrill.interrupted(run, directory: directory, cut: "finish")
                : FollowingRecoveryDrill.merge(run, directory: directory, retention: retention)
            let probe = try await Storage.exportMerge(run, owner: owner, head: head, in: store)
            print("MergeReceipt \(owner) \(head.uuidString) \(probe.digest)")
            fflush(stdout)
            _ = try await Storage.mergeProbe(run, owner: owner, head: head, digest: probe.digest, write: probe, in: container)
            guard try await Storage.mergeProbe(run, owner: owner, head: head, digest: probe.digest, in: container) == .verified
            else { throw FollowingMigration.Failure.invalidRevision }
            report(interrupted ? "Both repairs verified · four records saved" : retention ? "Verified three retained revisions · 1,000 follows" : "Verified four local records · 999 follows and 2 hashtags")
            return
        }
        guard arguments.count >= 3, isValidPubkey(arguments[0]), let head = UUID(uuidString: arguments[1]),
              arguments[2].utf8.count == 64 else { throw FollowingMigration.Failure.invalidRevision }
        let owner = arguments[0], digest = arguments[2]
        let count = arguments.contains("--five") ? 5 : 4
        // Distinguish server availability from a delayed Core Data import.
        // Never insert fetched records into the receiver's mirrored store.
        if mode == .read, let index = arguments.firstIndex(of: "--direct") {
            guard arguments.indices.contains(index + 1), let data = Data(base64Encoded: arguments[index + 1]),
                  let names = try? JSONDecoder().decode([String].self, from: data),
                  names.count == count + 1, Set(names.dropFirst()).count == count else { throw FollowingMigration.Failure.invalidRevision }
            let zone = CKRecordZone.ID(zoneName: names[0], ownerName: CKCurrentUserDefaultName)
            let ids = names.dropFirst().map { CKRecord.ID(recordName: $0, zoneID: zone) }
            let deleted = arguments.contains("--deleted")
            guard try await Storage.verifyServerMerge(run, owner: owner, head: head, digest: digest,
                ids: ids, database: database, deleted: deleted) else { throw FollowingMigration.Failure.sourceChanged }
            report(deleted ? "Direct lookup confirmed all \(count) deletions" : "Direct lookup verified all \(count) records")
            if deleted { return }
        }
        if mode == .cleanup || arguments.contains("--check-server") {
            guard try await Storage.mergeProbe(run, owner: owner, head: head, digest: digest, in: container) == .verified
            else { throw FollowingMigration.Failure.missingSource }
            // The local save can precede the server export by several minutes.
            // Keep the store open while waiting. Never authorize cleanup on a timeout.
            var ids = [CKRecord.ID]()
            for attempt in 0..<60 {
                let current = try await Storage.mergeRecordIDs(owner: owner, in: container)
                guard current.count == count else { throw FollowingMigration.Failure.invalidRevision }
                do {
                    guard try await Storage.verifyServerMerge(run, owner: owner, head: head, digest: digest,
                        ids: current, database: database, deleted: false) else { throw FollowingMigration.Failure.sourceChanged }
                    ids = current
                    break
                } catch let error as CKError where error.code == .unknownItem {
                    report("Waiting for private iCloud export · \(attempt * 15) seconds")
                    try await Task.sleep(nanoseconds: 15_000_000_000)
                }
            }
            guard ids.count == count else { throw FollowingMigration.Failure.missingSource }
            if arguments.contains("--receipt"), let zone = ids.first?.zoneID,
               ids.allSatisfy({ $0.zoneID == zone }) {
                let names = [zone.zoneName] + ids.map(\.recordName)
                print("ProbeIDs " + (try JSONEncoder().encode(names)).base64EncodedString())
            }
            report("Private iCloud verified all \(count) records")
            guard mode == .cleanup else { return }
            guard try await Storage.mergeProbe(run, owner: owner, head: head, digest: digest, cleanup: true, in: container) == .removed
            else { throw FollowingMigration.Failure.sourceChanged }
            report("\(count) test records removed locally")
            for _ in 0..<36 {
                try await Task.sleep(nanoseconds: 5_000_000_000)
                if try await Storage.verifyServerMerge(run, owner: owner, head: head, digest: digest,
                    ids: ids, database: database, deleted: true) {
                    report("All \(count) deletions confirmed by private iCloud")
                    return
                }
            }
            report("Deletion not yet confirmed")
            return
        }
        #if !targetEnvironment(macCatalyst)
        UIApplication.shared.isIdleTimerDisabled = true
        defer { UIApplication.shared.isIdleTimerDisabled = false }
        #endif
        var verified = arguments.contains("--await-deletion")
        for attempt in 0..<900 {
            let result = try await Storage.mergeProbe(run, owner: owner, head: head, digest: digest, in: container)
            if result == .verified && !verified {
                verified = true
                report((interrupted ? "Verified recovered history · 1000 → 999 → 1000 · 2 hashtags · " : retention ? "Verified two rotations · 1,000 follows and 2 hashtags · " : "Verified both branches and current revision · ") + head.uuidString)
            } else if verified && result == .absent {
                report("All \(count) test records removed on receiver")
                return
            } else if !verified && attempt.isMultiple(of: 15) {
                report((arguments.contains("--direct") ? "Direct lookup verified · waiting for local import · " : "Waiting for private iCloud · ") + "\(attempt * 2) seconds")
            }
            try await Task.sleep(nanoseconds: 2_000_000_000)
        }
        report("Timed out waiting for sync")
    }
    @MainActor
    private func runPruning(_ run: UUID, mode: CloudFollowingStorage.ProbeMode, directory: URL,
                            arguments: [String], container: NSPersistentCloudKitContainer, database: CKDatabase,
                            report: (String) -> Void) async throws {
        typealias Storage = CloudFollowingStorage
        if mode == .read {
            guard let encoded = arguments.first, let data = Data(base64Encoded: encoded)
            else { throw FollowingMigration.Failure.invalidRevision }
            let receipt = try JSONDecoder().decode(Storage.PruneReceipt.self, from: data)
            #if !targetEnvironment(macCatalyst)
            UIApplication.shared.isIdleTimerDisabled = true
            defer { UIApplication.shared.isIdleTimerDisabled = false }
            #endif
            var imported = false
            for attempt in 0..<240 {
                let server = try await receipt.check(run, database: database)
                let local = try await Storage.localPruneCount(run, receipt: receipt, in: container)
                if local > 0 { imported = true }
                report("Verified records · iCloud \(server) · local \(local) · \(attempt * 10)s")
                if server == 0 && local == 0 && imported { return }
                try await Task.sleep(nanoseconds: 10_000_000_000)
            }
            return
        }
        guard mode == .write else { throw FollowingMigration.Failure.invalidRevision }
        let owner: String
        if let existing = arguments.first {
            owner = existing
        } else {
            let (key, _, local) = try await FollowingRecoveryDrill.merge(run, directory: directory,
                retention: true, beforeFinalPrune: true)
            owner = key
            guard let state = try FollowingRecoveryBuffer.savedHistory(owner: key, directory: directory)
            else { throw FollowingMigration.Failure.missingSource }
            print("PruneOwner " + key)
            fflush(stdout)
            try await Storage.seedPruneProbe(run, state: state, from: local, in: container)
            report("Saved six revisions and a head")
        }
        guard let state = try FollowingRecoveryBuffer.savedHistory(owner: owner, directory: directory)
        else { throw FollowingMigration.Failure.missingSource }
        try await Storage.attachProbeLegacy(state, directory: directory, in: container)
        if arguments.contains("--finish") {
            guard let encoded = arguments.last, let data = Data(base64Encoded: encoded) else { throw FollowingMigration.Failure.invalidRevision }
            let receipt = try JSONDecoder().decode(Storage.PruneReceipt.self, from: data)
            guard receipt.owner == owner, receipt.head == state.current.revision.id,
                  try await receipt.check(run, database: database) == 7,
                  try await Storage.localPruneCount(run, receipt: receipt, in: container) == 7
            else { throw FollowingMigration.Failure.sourceChanged }
            let buffer = try await FollowingRecoveryBuffer.open(directory: directory, verified: state.current.revision)
            try await buffer.prune(required: [], in: container)
            guard await buffer.snapshot().earlier.count == 2,
                  try await Storage.localPruneCount(run, receipt: receipt, in: container) == 4
            else { throw FollowingMigration.Failure.sourceChanged }
            report("Pruned three revisions locally")
            for _ in 0..<120 {
                if try await receipt.check(run, database: database) == 4 {
                    report("iCloud verified three deletions and four retained records")
                    return
                }
                try await Task.sleep(nanoseconds: 5_000_000_000)
            }
            report("Awaiting deletion export")
            return
        }
        for attempt in 0..<120 {
            do {
                guard let proof = try await Storage.confirmPrune(state, required: [], in: container, source: .privateCloud)
                else { throw FollowingMigration.Failure.invalidRevision }
                let receipt = try Storage.pruneReceipt(run, proof: proof, state: state, in: container)
                guard try await receipt.check(run, database: database) == 7 else { throw FollowingMigration.Failure.invalidRevision }
                print("PruneReceipt " + (try JSONEncoder().encode(receipt)).base64EncodedString())
                report("Verified seven records before pruning")
                return
            } catch let error as CKError where error.code == .unknownItem {
            } catch FollowingMigration.Failure.sourceChanged {
            } catch FollowingMigration.Failure.missingSource {
            }
            report("Waiting for seven exact records · \(attempt * 10)s")
            try await Task.sleep(nanoseconds: 10_000_000_000)
        }
    }

    nonisolated private static func fingerprint(_ source: FollowingMigration, keys: FollowingMigration.Membership) -> String {
        let parts = [source.owner, keys.people.sorted().joined(separator: " "),
                             keys.silent.sorted().joined(separator: " "), keys.hashtags.sorted().joined(separator: " ")]
        return Data(SHA256.hash(data: Data(parts.joined(separator: "|").utf8))).hexEncodedString2
    }

    /// Explicit device test. Only the Mac may create the private copy, and
    /// only for the exact active membership inspected on both devices.
    @MainActor
    private func checkPrivateFollows(_ arguments: [String]) async {
        func report(_ message: String) {
            status = message
            print("PrivateFollowsProbe " + message)
            fflush(stdout)
            let url = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("PrivateFollowsProbe.txt")
            try? Data(message.utf8).write(to: url, options: .atomic)
        }
        report("Checking private store")
        do {
            let provider = DataProvider.shared()
            let container = provider.container
            report("Checking iCloud account")
            guard !provider.databaseProblem, try await CKContainer(identifier: "iCloud.com.nostur.data").accountStatus() == .available
            else { report("Store unavailable"); return }
            report("Checking active account")
            try await Task.sleep(nanoseconds: 3_000_000_000)
            let owner = UserDefaults.standard.string(forKey: "activeAccountPublicKey") ?? ""
            guard owner.count == 64, owner != GUEST_ACCOUNT_PUBKEY else { report("No active account"); return }
            var copied = false
            for attempt in 0..<300 {
                if provider.hasActiveCloudKitImport && !copied {
                    if attempt % 15 == 0 {
                        let check = container.newBackgroundContext()
                        let accounts = try await check.perform { try check.count(for: CloudAccount.fetchRequest()) }
                        report("Waiting for iCloud import, accounts=\(accounts)")
                    }
                    try await Task.sleep(nanoseconds: 2_000_000_000)
                    continue
                }
                if attempt == 0 { report("Reading local membership, import active: \(provider.hasActiveCloudKitImport)") }
                let context = container.newBackgroundContext()
                let result = try await context.perform {
                    let rows = try DuplicateAccountCleanup.fetch(owner, context: context)
                    if arguments.first == "inspect" {
                        let all = try context.fetch(CloudAccount.fetchRequest())
                        let matched = all.filter { row in
                            let input = FollowingMigration(owner: row.publicKey, rows: [LegacyFollowingRow(row)])
                            guard let keys = try? input.membership() else { return false }
                            return String(Self.fingerprint(input, keys: keys).prefix(24)) == arguments.last
                        }
                        print("PrivateFollowsProbe accounts=\(all.count) activeRows=\(rows.count) matchingPhone=\(matched.count) activeMatch=\(matched.first?.publicKey == owner)")
                        fflush(stdout)
                    }
                    let notice = FollowingNoticeID.privateFollows(owner: owner)
                    guard rows.count == 1 else { throw FollowingMigration.Failure.conflictingRows }
                    let source = FollowingMigration(owner: owner, rows: rows.map(LegacyFollowingRow.init))
                    let keys = try source.membership()
                    let fingerprint = Self.fingerprint(source, keys: keys)
                    let request = CloudFeed.fetchRequest()
                    request.predicate = NSPredicate(format: "id == %@", CloudFeed.silentFollowsID(owner: owner) as NSUUID)
                    let feeds = try context.fetch(request)
                    let tasksRequest = CloudTask.fetchRequest()
                    tasksRequest.predicate = notice.migrationPredicate
                    let tasks = try context.fetch(tasksRequest)
                    let receipts = tasks.filter { $0.type == .silentFollowsCopied }
                    let matches = feeds.count == 1 && feeds[0].isVisible(to: owner)
                        && feeds[0].contactPubkeys == keys.silent && feeds[0].showAsTab
                    let read = tasks.contains { $0.type == .followingNoticeRead }
                    return (fingerprint, keys.people.count, keys.silent.count, keys.hashtags.count,
                            feeds.count, matches, receipts.count, receipts.first?.value, read,
                            notice.unreadReceipt(tasks) != nil)
                }
                let (fingerprint, people, silent, tags, feeds, matches, receipts, value, read, unread) = result
                let count = await SilentFollowMigration.copiedCount(value: value ?? "", owner: owner)
                let summary = "snapshot=\(fingerprint.prefix(24)) public=\(people) silent=\(silent) tags=\(tags) feeds=\(feeds) exact=\(matches) receipts=\(receipts) verifiedCount=\(count ?? 0) read=\(read) unread=\(unread)"
                report(summary)
                guard arguments.count == 2, arguments[1] == String(fingerprint.prefix(24)), silent > 0 else { return }
#if targetEnvironment(macCatalyst)
                if arguments[0] == "copy", !copied {
                    guard feeds == 0, receipts == 0, !read else { return }
                    _ = try await SilentFollowMigration.copy(owner: owner, in: container)
                    copied = true
                    continue
                }
#endif
                if matches && receipts == 1 && count == silent && (arguments[0] == "wait-read" ? read : unread) { return }
                try await Task.sleep(nanoseconds: 3_000_000_000)
            }
            report("Timed out waiting for private sync")
        } catch let error as FollowingMigration.Failure {
            report("Private check deferred: " + String(describing: error))
        } catch { report("Private check deferred: " + String(describing: type(of: error))) }
    }

    @MainActor
    private func runParallelCopy() async {
        func update(_ text: String) {
            status = text
            print("FollowingCopy " + text)
            fflush(stdout)
        }
        do {
            let provider = DataProvider.shared()
            let container = provider.container
            guard !provider.databaseProblem, try await CKContainer(identifier: "iCloud.com.nostur.data").accountStatus() == .available
            else { update("Store unavailable"); return }
            let copy = FollowingParallelCopy(directory: NSPersistentContainer.defaultDirectoryURL(), store: container)
            try await Task.sleep(nanoseconds: 3_000_000_000)
            for _ in 0..<90 where provider.hasActiveCloudKitImport {
                try await Task.sleep(nanoseconds: 2_000_000_000)
            }
            guard !provider.hasActiveCloudKitImport else { update("Import still active"); return }
            let report = try await copy.refresh()
            update("Matched \(report.matched) accounts, \(report.people) follows, \(report.hashtags) tags, \(report.missing) missing lists, \(report.deferred) deferred")
            guard report.matched > 0 else { return }
            for _ in 0..<30 {
                do {
                    let verified = try await copy.verifyServer()
                    update("Private iCloud verified \(verified) accounts")
                    return
                } catch let error as CKError where error.code == .unknownItem {
                } catch FollowingMigration.Failure.missingSource {}
                try await Task.sleep(nanoseconds: 5_000_000_000)
            }
            update("Waiting for private iCloud export")
        } catch { update("Comparison deferred · \((error as NSError).domain) \((error as NSError).code)") }
    }

}
#endif
