#if DEBUG
import SwiftUI
import CoreData
import CloudKit

/// Explicit diagnostic launch only. No account startup, relay connection,
/// duplicate cleanup or shared database. Use a fresh cache for a cold import.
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
        guard let index = args.firstIndex(of: "--following-sync-test"), args.count > index + 2,
              let id = UUID(uuidString: args[index + 2]) else {
            status = "Invalid test arguments"
            return
        }
        let directory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FollowingProbe-" + id.uuidString, isDirectory: true)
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
            let description = NSPersistentStoreDescription(url: directory.appendingPathComponent("Probe.sqlite"))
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
                #if os(iOS) && !targetEnvironment(macCatalyst)
                // Keep the diagnostic reader awake only while it is visible.
                UIApplication.shared.isIdleTimerDisabled = true
                #endif
            }
            defer {
                #if os(iOS) && !targetEnvironment(macCatalyst)
                if receipt != nil { UIApplication.shared.isIdleTimerDisabled = false }
                #endif
            }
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

    @MainActor
    private func runMerge(_ run: UUID, mode: CloudFollowingStorage.ProbeMode, directory: URL,
                          arguments: [String], container: NSPersistentCloudKitContainer, database: CKDatabase,
                          report: (String) -> Void) async throws {
        typealias Storage = CloudFollowingStorage
        if mode == .write {
            let (owner, head, store) = try await FollowingRecoveryDrill.merge(run, directory: directory)
            let probe = try await Storage.exportMerge(run, owner: owner, head: head, in: store)
            print("MergeReceipt \(owner) \(head.uuidString) \(probe.digest)")
            fflush(stdout)
            _ = try await Storage.mergeProbe(run, owner: owner, head: head, digest: probe.digest, write: probe, in: container)
            guard try await Storage.mergeProbe(run, owner: owner, head: head, digest: probe.digest, in: container) == .verified
            else { throw FollowingMigration.Failure.invalidRevision }
            report("Verified four local records · 999 follows and 2 hashtags")
            return
        }
        guard arguments.count >= 3, isValidPubkey(arguments[0]), let head = UUID(uuidString: arguments[1]),
              arguments[2].utf8.count == 64 else { throw FollowingMigration.Failure.invalidRevision }
        let owner = arguments[0], digest = arguments[2]
        if mode == .cleanup || arguments.contains("--check-server") {
            guard try await Storage.mergeProbe(run, owner: owner, head: head, digest: digest, in: container) == .verified
            else { throw FollowingMigration.Failure.missingSource }
            let ids = try await Storage.mergeRecordIDs(owner: owner, in: container)
            guard try await Storage.verifyServerMerge(run, owner: owner, head: head, digest: digest,
                ids: ids, database: database, deleted: false) else { throw FollowingMigration.Failure.sourceChanged }
            report("Private iCloud verified all four records")
            guard mode == .cleanup else { return }
            guard try await Storage.mergeProbe(run, owner: owner, head: head, digest: digest, cleanup: true, in: container) == .removed
            else { throw FollowingMigration.Failure.sourceChanged }
            report("Four test records removed locally")
            for _ in 0..<36 {
                try await Task.sleep(nanoseconds: 5_000_000_000)
                if try await Storage.verifyServerMerge(run, owner: owner, head: head, digest: digest,
                    ids: ids, database: database, deleted: true) {
                    report("All four deletions confirmed by private iCloud")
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
        var verified = false
        for attempt in 0..<900 {
            let result = try await Storage.mergeProbe(run, owner: owner, head: head, digest: digest, in: container)
            if result == .verified && !verified {
                verified = true
                report("Verified both branches · 999 follows and 2 hashtags · " + head.uuidString)
            } else if verified && result == .absent {
                report("All four test records removed on receiver")
                return
            } else if !verified && attempt.isMultiple(of: 15) {
                report("Waiting for private iCloud · \(attempt * 2) seconds")
            }
            try await Task.sleep(nanoseconds: 2_000_000_000)
        }
        report("Timed out waiting for sync")
    }
}
#endif
