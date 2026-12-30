import Foundation
import CoreData
import Combine

/// Session evidence is local to this process. A synced account flag cannot
/// establish whether another client has since published a following list.
final class FollowingStore {
    @MainActor private var snapshots: [String: Snapshot] = [:]
    @MainActor let changes = PassthroughSubject<Change, Never>()
    @MainActor var latest: [String: NEvent] = [:]
    @MainActor var publicationBatches: [String: FollowingPublicationBatch] = [:]
    @MainActor private var parallelCopy: FollowingParallelCopy?
    @MainActor private var copyTail: Task<Void, Never>?
    @MainActor private var retryCopy: Task<Void, Never>?
    #if DEBUG
    @MainActor var startupChecks: [String: FollowingStartupCheck] = [:]
    @MainActor private lazy var liveComparison: FollowingLiveComparison? =
        CommandLine.arguments.contains("--following-live-compare") ? FollowingLiveComparison() : nil
    #endif

    @MainActor
    func awaitingStartup(_ owner: String) -> Bool {
        #if DEBUG
        return startupChecks[owner]?.blocked == true
        #else
        return false
        #endif
    }

    @MainActor var reviews: [String: RemovedPubkeys] = [:]

    private struct Entry {
        weak var account: CloudAccount?
        let source: Source
    }

    private enum Source {
        case generatedHere
        case merged
    }

    struct Removals {
        var people: Set<String> = []
        var hashtags: Set<String> = []
    }

    // Keep an unsigned request separate from the send queue.
    @MainActor var signing: [String: (id: UUID, removals: Removals)] = [:]

    @MainActor
    func pendingRemovals(for key: String) -> Removals {
        signing[key]?.removals ?? Unpublisher.shared.queue.last {
            $0.type == .contactList && $0.nEvent.publicKey == key
        }?.removals ?? Removals()
    }

    private var entries: [String: Entry] = [:]

    @MainActor
    func generated(_ account: CloudAccount) {
        entries[account.publicKey] = Entry(account: account, source: .generatedHere)
    }

    @MainActor
    func merged(_ account: CloudAccount) {
        entries[account.publicKey] = Entry(account: account, source: .merged)
    }

    /// Recheck on each activation. Only the first activation of a key we just
    /// generated can start without relay evidence.
    @MainActor
    func activate(_ account: CloudAccount) -> Bool {
        #if DEBUG
        liveComparison?.schedule()
        #endif
        entries = entries.filter { $0.value.account != nil }
        guard let entry = entries.removeValue(forKey: account.publicKey),
              entry.account === account, entry.source == .generatedHere else { return false }
        return true
    }

    @MainActor
    func hasMergedList(for account: CloudAccount) -> Bool {
        guard let entry = entries[account.publicKey] else { return false }
        return entry.account === account && entry.source == .merged
    }
}

extension FollowingStore {
    struct Snapshot: Sendable, Equatable {
        let key: String
        let people: Set<String>
        let silent: Set<String>
        let hashtags: Set<String>

        // Read only on the owning context. Self and blocked-user filtering belong to the UI.
        init(_ account: CloudAccount) {
            key = account.publicKey
            people = account.followingPubkeys
            silent = account.privateFollowingPubkeys
            hashtags = account.followingHashtags
        }

        var feedAuthors: Set<String> {
            people.union(PrivateFollowsState.shared.pending(silent, owner: key)).union([key])
        }

        func matches(_ event: NEvent) -> Bool {
            key == event.publicKey && people.isDisjoint(with: silent)
                && people == Set(event.pTags()) && hashtags == Set(event.tTags().map { $0.lowercased() })
        }
    }

    enum Origin: Sendable { case local, relay, cloud, guardian }
    struct Change: Sendable {
        let snapshot: Snapshot
        let revision: UUID
        let added: Set<String>
        let removed: Set<String>
        let origin: Origin
    }

    @MainActor
    func isConsistent(_ account: CloudAccount) -> Bool {
        let snapshot = Snapshot(account)
        guard snapshot.people.isDisjoint(with: snapshot.silent) else { return false }
        let rows = AccountsState.shared.accounts.filter { !$0.isDeleted && $0.publicKey == snapshot.key }
        return rows.allSatisfy { $0 === account || Snapshot($0) == snapshot }
    }

    @MainActor
    func canSend(_ event: NEvent) -> Bool {
        #if DEBUG
        if let check = startupChecks[event.publicKey], check.blocked, !check.permitsQueuedRestore(event) { return false }
        #endif
        guard event.kind == .contactList, !DataProvider.shared().hasActiveCloudKitImport,
              reviews[event.publicKey] == nil, signing[event.publicKey] == nil else { return false }
        let rows = AccountsState.shared.accounts.filter { !$0.isDeleted && $0.publicKey == event.publicKey }
        return !rows.isEmpty && rows.allSatisfy { row in
            row.invalidateFollowingCaches()
            return Snapshot(row).matches(event)
        }
    }

    @MainActor
    func forget(_ key: String) {
        PrivateFollowsState.shared.replace([], owner: key)
        publicationBatches[key] = nil
        enqueueCopy { await $0.forget(key) }
        #if DEBUG
        startupChecks[key] = nil
        liveComparison?.schedule()
        #endif
        entries[key] = nil
        latest[key] = nil
        snapshots[key] = nil
        reviews[key] = nil
        signing[key] = nil
        Unpublisher.shared.queue.removeAll { $0.type == .contactList && $0.nEvent.publicKey == key }
    }

    // A verified private copy changes only the derived author filter.
    // Do not enqueue an edit, reconcile a relay event or touch public history.
    @MainActor
    func refreshFeedMembership(_ account: CloudAccount) {
        changes.send(Change(snapshot: Snapshot(account), revision: UUID(),
                            added: [], removed: [], origin: .cloud))
    }

    // An in-place cloud merge can replace the strings without invalidating the
    // account caches. Preserve this session's known list until a decision.
    @MainActor
    func reconcileCloud(_ account: CloudAccount) -> Set<String> {
        account.invalidateFollowingCaches()
        let current = Snapshot(account)
        defer { record(account, origin: .cloud) }
        guard let old = snapshots[current.key], old != current else { return [] }
        let missing = old.people.subtracting(current.people).subtracting(current.silent)
        if !missing.isEmpty, account.isFullAccount {
            account.followingPubkeys.formUnion(missing)
            return missing
        }
        return []
    }

    @MainActor
    func record(_ account: CloudAccount, origin: Origin, previous: Snapshot? = nil) {
        let snapshot = Snapshot(account)
        let old = snapshots[snapshot.key]
        guard old != snapshot else { return }
        snapshots[snapshot.key] = snapshot
        #if DEBUG
        liveComparison?.schedule()
        #endif
        if parallelCopy != nil, origin != .cloud, reviews[snapshot.key] == nil {
            let input = FollowingMigration(owner: snapshot.key, rows: [LegacyFollowingRow(account)])
            let date = Date()
            enqueueCopy { try await $0.accepted(input, previous: previous ?? old, origin: origin, at: date) }
        }
        changes.send(Change(snapshot: snapshot, revision: UUID(),
                            added: snapshot.people.subtracting(old?.people ?? []),
                            removed: old?.people.subtracting(snapshot.people) ?? [], origin: origin))
    }

    @MainActor
    func followExplicitly(_ pubkey: String, on account: CloudAccount) -> Bool {
        guard !account.pendingSilentFollows.contains(pubkey) else { return false }
        let migrated = account.privateFollowingPubkeys.contains(pubkey)
        return edit(account, adding: [pubkey], explicitlyFollowingMigratedKey: migrated ? pubkey : nil)
    }

    @MainActor
    @discardableResult
    func edit(_ account: CloudAccount, adding: Set<String> = [], removing: Set<String> = [],
              addTags: Set<String> = [], removeTags: Set<String> = [],
              explicitlyFollowingMigratedKey: String? = nil) -> Bool {
        guard !account.isDeleted, !account.isFullAccount || FollowingGuardian.shared.canPublishContactList(for: account) else { return false }
        let previous = Snapshot(account)
        if snapshots[previous.key] == nil { record(account, origin: .cloud) }
        var hidden = previous.silent.subtracting(removing)
        // Only a deliberate single-person Follow can promote a migrated
        // contact. Bulk edits and relay imports keep their privacy guard.
        if let key = explicitlyFollowingMigratedKey {
            guard adding == [key], removing.isEmpty, previous.silent.contains(key),
                  !account.pendingSilentFollows.contains(key) else { return false }
            hidden.remove(key)
        }
        let people = previous.people.union(adding.subtracting(hidden)).subtracting(removing)
        let tags = previous.hashtags.union(addTags).subtracting(removeTags)
        guard people.isDisjoint(with: hidden) else { return false }
        let duplicates = AccountsState.shared.accounts.filter {
            $0 !== account && !$0.isDeleted && $0.publicKey == previous.key
        }
        guard duplicates.allSatisfy({ Snapshot($0) == previous }) else { return false }
        for row in [account] + duplicates {
            if people != previous.people { row.followingPubkeys = people }
            if hidden != previous.silent { row.privateFollowingPubkeys = hidden }
            if tags != previous.hashtags { row.followingHashtags = tags }
        }
        if parallelCopy != nil, account.isFullAccount, publicationBatches[previous.key] == nil {
            publicationBatches[previous.key] = FollowingPublicationBatch(start: previous)
        }
        publicationBatches[previous.key]?.record(from: previous, to: Snapshot(account))
        record(account, origin: .local, previous: previous)
        if account.isFullAccount {
            account.publishNewContactList(removing: removing, removingHashtags: removeTags)
        }
        DataProvider.shared().saveToDiskNow(.viewContext)
        return true
    }

    // Preserve client metadata, relay hints and petnames for retained contacts.
    static func tags(for snapshot: Snapshot, previous: [NostrTag]) -> [NostrTag] {
        var people = snapshot.people
        var hashtags = snapshot.hashtags
        var result = previous.filter { tag in
            switch tag.type {
            case "p": return people.remove(tag.value) != nil
            case "t": return hashtags.remove(tag.value.lowercased()) != nil
            default: return true
            }
        }
        result += people.sorted().map { NostrTag(["p", $0]) }
        result += hashtags.sorted().map { NostrTag(["t", $0]) }
        return result
    }
}

extension FollowingStore {
    /// Preserve the order of MainActor decisions while all storage work runs
    /// on the recovery actor and its private contexts.
    @MainActor
    private func enqueueCopy(_ action: @escaping @Sendable (FollowingParallelCopy) async throws -> Void) {
        guard let parallelCopy else { return }
        let previous = copyTail
        copyTail = Task {
            await previous?.value
            do { try await action(parallelCopy) }
            catch { L.cloud.debug("Following copy deferred. Legacy membership retained.") }
        }
    }

    @MainActor
    func refreshParallelCopy() {
        #if DEBUG
        liveComparison?.schedule()
        #endif
        guard UserDefaults.standard.bool(forKey: FollowingParallelCopy.enrollmentKey),
              NSClassFromString("XCTestCase") == nil else { return }
        let provider = DataProvider.shared()
        guard !provider.databaseProblem else { return }
        if provider.hasActiveCloudKitImport {
            if retryCopy == nil {
                retryCopy = Task { [weak self] in
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                    self?.retryCopy = nil
                    self?.refreshParallelCopy()
                }
            }
            return
        }
        if parallelCopy == nil {
            parallelCopy = FollowingParallelCopy(directory: NSPersistentContainer.defaultDirectoryURL(), store: provider.container)
        }
        let held = Set(reviews.keys)
        enqueueCopy { copy in
            let report = try await copy.refresh(excluding: held)
            L.cloud.debug("Following comparison: \(report.matched) matched, \(report.missing) missing lists, \(report.deferred) deferred.")
        }
    }

    @MainActor
    func flushParallelCopy() {
        enqueueCopy { await $0.background() }
    }

    @MainActor
    func dispatched(_ event: NEvent) {
        let owner = event.publicKey
        guard parallelCopy != nil, let batch = publicationBatches[owner],
              let account = AccountsState.shared.accounts.first(where: { !$0.isDeleted && $0.publicKey == owner }),
              Snapshot(account).matches(event) else { return }
        publicationBatches[owner] = nil
        let row = LegacyFollowingRow(account)
        enqueueCopy { try await $0.dispatched(event, batch: batch, row: row) }
    }
}

#if DEBUG
/// Opt-in observer for the normal app. No enrollment, recovery writer, or
/// reference to Guardian's publication gates. Never report account identities.
@MainActor
final class FollowingLiveComparison {
    typealias Storage = CloudFollowingStorage
    private var work: Task<Void, Never>?
    private var imports: AnyCancellable?
    private var sequence = 0

    func schedule() {
        let provider = DataProvider.shared()
        guard !provider.databaseProblem else { return }
        let container = provider.container
        if imports == nil {
            imports = NotificationCenter.default.publisher(for: NSPersistentCloudKitContainer.eventChangedNotification,
                                                          object: container)
                .filter { notification in
                    let event = notification.userInfo?[NSPersistentCloudKitContainer.eventNotificationUserInfoKey]
                        as? NSPersistentCloudKitContainer.Event
                    return event?.type == .import
                }
                .sink { [weak self] _ in
                    Task { @MainActor in self?.schedule() }
                }
        }
        work?.cancel()
        work = Task { [weak self] in
            do {
                // Coalesce startup, relay and account changes. Check once more
                // after the app has had time to receive delayed updates.
                for seconds in [2, 15] {
                    try await Task.sleep(nanoseconds: UInt64(seconds) * 1_000_000_000)
                    guard let self else { return }
                    let report = try await Self.evaluate(directory: NSPersistentContainer.defaultDirectoryURL(),
                                                         container: container) {
                        let state = AccountsState.shared
                        guard !provider.databaseProblem, !provider.hasActiveCloudKitImport else { return nil }
                        return Storage.ReadInput(state.accounts, active: state.activeAccountPublicKey)
                    }
                    try Task.checkCancellation()
                    guard let report else { continue }
                    sequence += 1
                    let message = "FollowingLive #\(sequence) activeMatched=\(report.activeMatched) matched=\(report.matched) duplicates=\(report.duplicates) missingLegacy=\(report.missingLegacy) waiting=\(report.waiting) different=\(report.different) conflicts=\(report.conflicts) pending=\(report.pending) unreadable=\(report.unreadable)"
                    L.cloud.notice("\(message, privacy: .public)")
                    #if !targetEnvironment(macCatalyst)
                    await Self.saveDiagnostic(message)
                    #endif
                }
            } catch is CancellationError {
                return
            } catch {
                L.cloud.debug("Live following comparison unavailable.")
            }
        }
    }

    static func evaluate(directory: URL, container: NSPersistentContainer,
                         capture: @MainActor () -> Storage.ReadInput?) async throws -> Storage.ReadComparison? {
        guard let before = capture(), !before.accounts.isEmpty else { return nil }
        let report = try await Storage.compareReads(before, directory: directory, in: container)
        try Task.checkCancellation()
        guard before == capture() else { return nil }
        return report
    }

    // One aggregate result for retrieval with devicectl, even after detaching
    // the debugger. Never copy the app's general console or its database.
    private nonisolated static func saveDiagnostic(_ message: String) async {
        let file = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FollowingLive.txt")
        let line = "\(Date().ISO8601Format()) \(message)\n"
        try? Data(line.utf8).write(to: file, options: .atomic)
    }
}
#endif
