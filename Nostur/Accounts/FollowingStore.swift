import Foundation
import Combine

/// Session evidence is local to this process. A synced account flag cannot
/// establish whether another client has since published a following list.
final class FollowingStore {
    @MainActor private var snapshots: [String: Snapshot] = [:]
    @MainActor let changes = PassthroughSubject<Change, Never>()
    @MainActor var latest: [String: NEvent] = [:]
    #if DEBUG
    @MainActor var publicationBatches: [String: FollowingPublicationBatch] = [:]
    @MainActor var startupChecks: [String: FollowingStartupCheck] = [:]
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
        #if DEBUG
        publicationBatches[key] = nil
        startupChecks[key] = nil
        #endif
        entries[key] = nil
        latest[key] = nil
        snapshots[key] = nil
        reviews[key] = nil
        signing[key] = nil
        Unpublisher.shared.queue.removeAll { $0.type == .contactList && $0.nEvent.publicKey == key }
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
    func record(_ account: CloudAccount, origin: Origin) {
        let snapshot = Snapshot(account)
        let old = snapshots[snapshot.key]
        guard old != snapshot else { return }
        snapshots[snapshot.key] = snapshot
        changes.send(Change(snapshot: snapshot, revision: UUID(),
                            added: snapshot.people.subtracting(old?.people ?? []),
                            removed: old?.people.subtracting(snapshot.people) ?? [], origin: origin))
    }

    @MainActor
    @discardableResult
    func edit(_ account: CloudAccount, adding: Set<String> = [], removing: Set<String> = [],
              silent: Set<String> = [], addTags: Set<String> = [], removeTags: Set<String> = []) -> Bool {
        guard !account.isDeleted, !account.isFullAccount || FollowingGuardian.shared.canPublishContactList(for: account) else { return false }
        let previous = Snapshot(account)
        if snapshots[previous.key] == nil { record(account, origin: .cloud) }
        let hidden = previous.silent.subtracting(removing).union(silent)
        let people = previous.people.union(adding.subtracting(hidden)).subtracting(removing).subtracting(silent)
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
        #if DEBUG
        publicationBatches[previous.key]?.record(from: previous, to: Snapshot(account))
        #endif
        record(account, origin: .local)
        if account.isFullAccount {
            account.publishNewContactList(removing: removing.union(silent), removingHashtags: removeTags)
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
