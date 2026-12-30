import CoreData
import Foundation

/// SwiftUI and background feed builders can read this snapshot without
/// fetching Core Data or waiting for the migration worker.
final class PrivateFollowsState: @unchecked Sendable {
    static let shared = PrivateFollowsState()
    private let lock = NSLock()
    private var verified: [String: Set<String>] = [:]

    func pending(_ legacy: Set<String>, owner: String) -> Set<String> {
        guard !legacy.isEmpty else { return [] }
        let copied = lock.withLock { verified[owner] }
        guard let copied else { return legacy }
        return legacy.subtracting(copied)
    }

    @discardableResult
    func replace(_ copied: Set<String>, owner: String) -> Bool {
        let old = lock.withLock {
            copied.isEmpty ? verified.removeValue(forKey: owner) : verified.updateValue(copied, forKey: owner)
        }
        return (old ?? []) != copied
    }
}

@MainActor
final class PrivateFollowsCoordinator {
    static let shared = PrivateFollowsCoordinator()
    private var running = false
    private var requested = false

    // Coalesce account loading, foreground and CloudKit notifications. Never
    // cancel a save between writing the list and verifying the receipt.
    func schedule() {
        guard NSClassFromString("XCTestCase") == nil,
              ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PREVIEWS"] != "1" else { return }
        requested = true
        guard !running else { return }
        running = true
        Task { @MainActor in
            defer { running = false }
            let provider = DataProvider.shared()
            while requested && !provider.databaseProblem {
                requested = false
                let state = AccountsState.shared
                let owners = Set(state.accounts.compactMap { row -> String? in
                    guard !row.isDeleted, row.privateFollowingPubkeys_?.isEmpty == false,
                          row.publicKey != GUEST_ACCOUNT_PUBKEY else { return nil }
                    return row.publicKey
                })
                for owner in owners {
                    if provider.hasActiveCloudKitImport {
                        try? await Task.sleep(nanoseconds: 2_000_000_000)
                        requested = true
                        break
                    }
                    guard let row = Self.uniqueAccount(owner, state: state) else { continue }
                    let source = row.privateFollowingPubkeys_
                    let copied = await Self.prepare(owner: owner, active: state.activeAccountPublicKey == owner,
                                                    in: provider.container)
                    if provider.hasActiveCloudKitImport { requested = true; break }
                    guard let copied, let current = Self.uniqueAccount(owner, state: state),
                          current.privateFollowingPubkeys_ == source else { continue }
                    Self.activate(copied, for: current, loggedIn: state.loggedInAccount)
                }
            }
        }
    }

    // Migrate on first use of an account. Inactive columns can consume
    // an already verified copy from another device without creating one.
    static func prepare(owner: String, active: Bool, in container: NSPersistentContainer) async -> Set<String>? {
        if active && !hasPendingEdits(owner, in: container.viewContext) {
            do { _ = try await SilentFollowMigration.copy(owner: owner, in: container) }
            catch { L.cloud.debug("Private Follows copy deferred. Legacy membership retained.") }
        }
        return try? await SilentFollowMigration.verifiedMembers(owner: owner, in: container)
    }

    private static func uniqueAccount(_ owner: String, state: AccountsState) -> CloudAccount? {
        let rows = state.accounts.filter { !$0.isDeleted && $0.publicKey == owner }
        return rows.count == 1 ? rows.first : nil
    }

    private static func hasPendingEdits(_ owner: String, in context: NSManagedObjectContext) -> Bool {
        let id = CloudFeed.silentFollowsID(owner: owner)
        return context.insertedObjects.union(context.updatedObjects).union(context.deletedObjects).contains { object in
            if let feed = object as? CloudFeed { return feed.id == id }
            guard let account = object as? CloudAccount, account.publicKey == owner else { return false }
            return account.isInserted || account.changedValues().keys.contains("privateFollowingPubkeys_")
        }
    }

    static func activate(_ copied: Set<String>, for account: CloudAccount, loggedIn: LoggedInAccount?) {
        guard PrivateFollowsState.shared.replace(copied, owner: account.publicKey) else { return }
        account.invalidateFollowingCaches()
        FollowingGuardian.shared.followingStore.refreshFeedMembership(account)
        if let loggedIn, loggedIn.account === account {
            loggedIn.refreshDerivedFollows()
#if DEBUG
            if CommandLine.arguments.contains("--verify-private-follows") {
                let expected = account.followingPubkeys.union([account.publicKey])
                let exact = loggedIn.viewFollowingPublicKeys == expected && loggedIn.followingPublicKeys == expected
                    && FollowingStore.Snapshot(account).feedAuthors == expected
                    && account.toStruct().privateFollowingPubkeys.isEmpty
                let message = "PrivateFollowsActivation copied=\(copied.count) publicOnly=\(exact)"
                Task.detached {
                    print(message)
                    fflush(stdout)
                    let url = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
                        .appendingPathComponent("PrivateFollowsActivation.txt")
                    try? Data(message.utf8).write(to: url, options: .atomic)
                }
            }
#endif
        }
    }
}
