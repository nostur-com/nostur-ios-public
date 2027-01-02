import Foundation
import CoreData
import Combine

/// Session evidence is local to this process. A synced account flag cannot
/// establish whether another client has since published a following list.
final class FollowingStore: ObservableObject {
    @MainActor private var boundaries: [String: FollowingRecoveryHistory.RelayGuard.Boundary] = [:]
    @MainActor private var pendingEdits: [String: PendingEdit] = [:]
    @MainActor private var snapshots: [String: Snapshot] = [:]
    @MainActor let editFinished = PassthroughSubject<String, Never>()
    @MainActor let changes = PassthroughSubject<Change, Never>()
    @MainActor var latest: [String: NEvent] = [:]
    @MainActor var publicationBatches: [String: FollowingPublicationBatch] = [:]
    @MainActor private var parallelCopy: FollowingParallelCopy?
    @MainActor private var copyTail: Task<Void, Never>?
    @MainActor @Published private var resolving: [String: UUID] = [:]
    @MainActor func resolvingReview(_ key: String) -> Bool { resolving[key] != nil }
    @MainActor private var recoveryChecks: [String: UUID] = [:]
    @MainActor fileprivate private(set) var heldLists: [String: NEvent] = [:]
    #if DEBUG
    @MainActor fileprivate var holdReasons: [String: String] = [:]
    #endif
    // A changed CloudAccount can arrive before the signed list. Keep the
    // session's last accepted membership visible until Guardian decides.
    @MainActor
    private func hold(_ event: NEvent?, for key: String) {
        if FollowingGuardian.shared.changeReviews[key] != nil,
           event == nil || heldLists[key]?.id != event?.id {
            FollowingGuardian.shared.changeReviews[key] = nil
        }
        heldLists[key] = event
        FollowingReadCache.shared.hold(event == nil ? nil : snapshots[key], for: key)
        #if DEBUG
        if event == nil { holdReasons[key] = nil }
        #endif
    }

    @MainActor private var checkingLists: [String: UUID] = [:]
    @MainActor private var checkedOwners = Set<String>()
    @MainActor private var recovered: [String: FollowingRecoveryHistory.RelayGuard] = [:]
    @MainActor private var deferredLists: [String: (event: NEvent, cached: Bool)] = [:]
    @MainActor private var scheduledMigration: Task<Void, Never>?
    @MainActor private var maintenance: Task<Void, Never>?
    @MainActor private var retryCopy: Task<Void, Never>?
    #if DEBUG
    @MainActor var startupChecks: [String: FollowingStartupCheck] = [:]
    #endif
    @MainActor private lazy var liveComparison = FollowingLiveComparison()

    @MainActor
    func awaitingStartup(_ owner: String) -> Bool {
        if recoveryChecks[owner] != nil || holdingList(owner) { return true }
        #if DEBUG
        return startupChecks[owner]?.blocked == true
        #else
        return false
        #endif
    }

    @MainActor @Published var reviews: [String: RemovedPubkeys] = [:]
    @MainActor @Published var appliedChanges: [String: AppliedFollowChanges] = [:]

    struct AppliedFollowChanges: Equatable {
        let added: Set<String>
        let removed: Set<String>
        var date: Date = Date()
        var people: [String] { (added.union(removed)).sorted() }
    }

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
        let edits = recovered[key]?.edits
        return signing[key]?.removals ?? Unpublisher.shared.queue.last {
            $0.type == .contactList && $0.nEvent.publicKey == key
        }?.removals ?? Removals(people: edits?.removed ?? [], hashtags: edits?.unfollowedTags ?? [])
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
        liveComparison.schedule()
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

        init(key: String, people: Set<String>, silent: Set<String>, hashtags: Set<String>) {
            self.key = key
            self.people = people
            self.silent = silent
            self.hashtags = hashtags
        }

        // Read only on the owning context. Self and blocked-user filtering belong to the UI.
        init(_ account: CloudAccount) {
            key = account.publicKey
            people = account.followingPubkeys
            silent = account.privateFollowingPubkeys
            hashtags = account.followingHashtags
        }

        // Change events already carry the latest local edit. Never substitute
        // an older cached revision for that value.
        var feedAuthors: Set<String> { Membership(self).feedAuthors }

        func matches(_ event: NEvent) -> Bool {
            key == event.publicKey && people.isDisjoint(with: silent)
                && people == Set(event.pTags()) && hashtags == Set(event.tTags().map { $0.lowercased() })
        }
    }

    /// Membership for display and background consumers. Signing uses the same public keys.
    struct Membership: Sendable {
        let owner: String
        let people: Set<String>
        let hashtags: Set<String>
        let pendingSilent: Set<String>
        let revisionID: UUID?

        fileprivate init(_ source: Snapshot, verified: CloudFollowingStorage.ProtectedRead? = nil) {
            owner = source.key
            people = verified?.people ?? source.people
            hashtags = verified?.hashtags ?? source.hashtags
            revisionID = verified?.revisionID
            pendingSilent = PrivateFollowsState.shared.pending(source.silent, owner: owner)
        }

        var publicAuthors: Set<String> { people.union([owner]) }
        var followedAuthors: Set<String> { people.union(pendingSilent) }
        var feedAuthors: Set<String> { followedAuthors.union([owner]) }

        /// Reserve one relay filter slot for the account itself.
        func requestAuthors() -> Set<String> {
            let authors = followedAuthors
            guard authors.count > 1999 else { return authors.union([owner]) }
            return Set(authors.shuffled().prefix(1999)).union([owner])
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


    func usesPrimary(_ owner: String) -> Bool { FollowingReadCache.shared.accepted(owner) != nil }

    @MainActor
    func lastTimestamp(_ key: String) -> Int {
        max(latest[key]?.createdAt.timestamp ?? 0, boundaries[key]?.timestamp ?? 0)
    }

    @MainActor
    func allowsIncoming(_ event: NEvent) -> Bool {
        if let pending = recovered[event.publicKey], pending.boundary == nil {
            return FollowingReadCache.shared.accepted(event.publicKey)?.matches(event) == true
        }
        guard let boundary = boundaries[event.publicKey] else { return true }
        if boundary.id == event.id {
            return FollowingReadCache.shared.accepted(event.publicKey)?.matches(event) == true
        }
        return boundary.precedesOrMatches(event)
    }

    // Only the transition release needs these writes for older installations.
    @MainActor
    func mirrorForCompatibility(_ list: Snapshot, on account: CloudAccount) {
        if account.followingPubkeys_ == nil || account.followingPubkeys != list.people { account.followingPubkeys = list.people }
        if account.followingHashtags != list.hashtags { account.followingHashtags = list.hashtags }
    }

    @MainActor
    private func installPrimary(_ list: Snapshot, on account: CloudAccount) {
        let key = list.key
        FollowingReadCache.shared.install(list, for: key)
        snapshots[key] = list
        hold(nil, for: key)
        refreshFeedMembership(account)
        if let la = AccountsState.shared.loggedInAccount, la.account === account { la.refreshDerivedFollows() }
    }

    @MainActor
    func acceptPrimary(_ list: Snapshot, on account: CloudAccount, event: NEvent? = nil, origin: Origin) {
        let before = account.displayedFollows
        let key = list.key
        if let event {
            recovered[key] = nil
            boundaries[key] = .init(timestamp: event.createdAt.timestamp, id: event.id)
        }
        FollowingReadCache.shared.install(list, for: key)
        snapshots[key] = list
        mirrorForCompatibility(list, on: account)
        let added = list.people.subtracting(before.people)
        let removed = before.people.subtracting(list.people)
        if !added.isEmpty || !removed.isEmpty {
            rememberAppliedChanges(owner: key, added: added, removed: removed)
        }
        if before != list {
            changes.send(Change(snapshot: list, revision: UUID(), added: added, removed: removed, origin: origin))
            if let la = AccountsState.shared.loggedInAccount, la.account === account { la.refreshDerivedFollows() }
        }
        persistPrimary(list)
    }

    // Store only public membership and the ordering of the verified event.
    // A relay may also have included keys that this account keeps private.
    @MainActor
    private func persistPrimary(_ list: Snapshot) {
        let boundary = boundaries[list.key]
        enqueueCopy { writer in try await writer.saveMembership(list, boundary: boundary) }
    }

    @MainActor
    func isConsistent(_ account: CloudAccount) -> Bool {
        let snapshot = account.displayedFollows
        guard snapshot.people.isDisjoint(with: snapshot.silent) else { return false }
        let rows = AccountsState.shared.accounts.filter { !$0.isDeleted && $0.publicKey == snapshot.key }
        return rows.allSatisfy { $0 === account || Snapshot($0) == snapshot }
    }

    @MainActor
    func hasAcceptedRow(_ account: CloudAccount) -> Bool {
        let key = account.publicKey
        guard checkedOwners.contains(key), parallelCopy != nil, !account.objectID.isTemporaryID else { return false }
        let row = Snapshot(account)
        return snapshots[key] == row || pendingEdits[key]?.mirroring == row
    }

    @MainActor
    func canSend(_ event: NEvent) -> Bool {
        (usesPrimary(event.publicKey) || !DataProvider.shared().hasActiveCloudKitImport) && canQueue(event)
    }

    @MainActor
    func canQueue(_ event: NEvent) -> Bool {
        #if DEBUG
        if let check = startupChecks[event.publicKey], check.blocked, !check.permitsQueuedRestore(event) { return false }
        #endif
        guard recoveryChecks[event.publicKey] == nil, event.kind == .contactList,
              signing[event.publicKey] == nil else { return false }
        let rows = AccountsState.shared.accounts.filter { !$0.isDeleted && $0.publicKey == event.publicKey }
        // An identical duplicate can diverge on the next import. Keep the
        // queued event intact until there is exactly one account to check.
        guard rows.count == 1, let row = rows.first else { return false }
        row.invalidateFollowingCaches()
        guard row.displayedFollows.matches(event) else { return false }
        // A review still protects people restored onto the current row. An
        // ordinary Follow or Unfollow may publish that row, including one
        // person the user just removed from the review.
        if let review = reviews[event.publicKey] {
            return review.pubkeys.isSubset(of: row.displayedFollows.people.union(row.privateFollowingPubkeys))
        }
        return true
    }

    @MainActor
    func forget(_ key: String) {
        FollowingGuardian.shared.forgetRequests(key)
        boundaries[key] = nil
        FollowingReadCache.shared.install(nil, for: key)
        resolving[key] = nil
        hold(nil, for: key)
        checkingLists[key] = nil
        checkedOwners.remove(key)
        recoveryChecks[key] = nil
        deferredLists[key] = nil
        recovered[key] = nil
        pendingEdits[key] = nil
        PrivateFollowsState.shared.replace([], owner: key)
        publicationBatches[key] = nil
        enqueueCopy { await $0.forget(key) }
        #if DEBUG
        startupChecks[key] = nil
        #endif
        liveComparison.schedule()
        entries[key] = nil
        latest[key] = nil
        snapshots[key] = nil
        reviews[key] = nil
        signing[key] = nil
        appliedChanges[key] = nil
        UserDefaults.standard.removeObject(forKey: "followingApplied." + key)
        Unpublisher.shared.queue.removeAll { $0.type == .contactList && $0.nEvent.publicKey == key }
    }

    // A verified private copy changes only the derived author filter.
    // Do not enqueue an edit, reconcile a relay event or touch public history.
    @MainActor
    func refreshFeedMembership(_ account: CloudAccount) {
        changes.send(Change(snapshot: account.displayedFollows, revision: UUID(),
                            added: [], removed: [], origin: .cloud))
    }

    // An in-place cloud merge can replace the strings without invalidating the
    // account caches. Preserve this session's known list until a decision.
    @MainActor
    func reconcileCloud(_ account: CloudAccount) -> Set<String> {
        account.invalidateFollowingCaches()
        if usesPrimary(account.publicKey) { return [] }
        let current = Snapshot(account)
        if holdingList(current.key) || resolving[current.key] != nil || recoveryChecks[current.key] != nil || pendingEdits[current.key]?.mirroring == current { return [] }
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
        if usesPrimary(account.publicKey) { return }
        let snapshot = Snapshot(account)
        let old = snapshots[snapshot.key]
        guard old != snapshot else { return }
        snapshots[snapshot.key] = snapshot
        liveComparison.schedule()
        if parallelCopy != nil, recoveryChecks[snapshot.key] == nil, origin != .cloud, pendingEdits[snapshot.key] == nil, reviews[snapshot.key] == nil {
            let input = FollowingMigration(owner: snapshot.key, rows: [LegacyFollowingRow(account)])
            let date = Date()
            enqueueCopy { try await $0.accepted(input, previous: previous ?? old, origin: origin, at: date) }
        }
        changes.send(Change(snapshot: snapshot, revision: UUID(),
                            added: snapshot.people.subtracting(old?.people ?? []),
                            removed: old?.people.subtracting(snapshot.people) ?? [], origin: origin))
    }

    // Keep UI intent separate from the managed row until its protected
    // revision is durable. A burst shares one writer and one signing request.
    @MainActor
    private final class PendingEdit {
        let id = UUID()
        let active = AccountsState.shared.activeAccountPublicKey
        let original: LegacyFollowingRow
        let initial: Snapshot
        let supersedesRequest: Bool
        let expected: UUID?
        var target: Snapshot
        var mirroring: Snapshot?
        var promotions = Set<String>()
        var refollow: FollowingRemovalGroup?
        var ordinary = false

        init(_ account: CloudAccount, target: Snapshot, supersedesRequest: Bool) {
            self.supersedesRequest = supersedesRequest
            initial = Snapshot(account)
            original = LegacyFollowingRow(account)
            expected = account.followingMembership.revisionID
            self.target = target
        }
    }

    struct SavedEdit: Sendable {
        let writer: FollowingParallelCopy
        let revision: UUID
        let row: LegacyFollowingRow
        // A cloud-only review can start without a relay event.
        struct ReviewSource: Sendable { let eventID: String? }
        var reviewSource: ReviewSource? = nil
        var refollow = false
        var ordinary = false

        @MainActor
        func reviewIsCurrent(owner: String, store: FollowingStore) -> Bool {
            guard let reviewSource else { return true }
            return AccountsState.shared.activeAccountPublicKey == owner
                && FollowingGuardian.shared.accountPubkey == owner
                && store.latest[owner]?.id == reviewSource.eventID
        }
    }

    @MainActor
    func projectedPeople(_ account: CloudAccount) -> Set<String> {
        pendingEdits[account.publicKey]?.target.people ?? account.followingMembership.people
    }

    @MainActor
    func saving(_ owner: String) -> Bool { pendingEdits[owner] != nil }

    // An ordinary Unfollow of someone the review restored is the user's
    // decision. Drop that person from the review so the current row can publish.
    @MainActor
    private func noteOrdinaryReviewChange(removing: Set<String>, owner: String) {
        guard var review = reviews[owner], !removing.isEmpty else { return }
        review.pubkeys.subtract(removing)
        reviews[owner] = review.pubkeys.isEmpty ? nil : review
    }

    @MainActor
    func refollow(_ group: FollowingRemovalGroup, confirmed: Set<String>, on account: CloudAccount,
                  individual: Bool = false) -> Bool {
        let key = group.owner
        guard !confirmed.isEmpty, !account.isDeleted, account.isFullAccount,
              account.publicKey == key, AccountsState.shared.activeAccountPublicKey == key,
              FollowingGuardian.shared.accountPubkey == key,
              AccountsState.shared.accounts.contains(where: { $0 === account }),
              !account.objectID.isTemporaryID, writerForAccount(account) != nil,
              signing[key] == nil, !saving(key), Unpublisher.shared.queuedContactList(of: key) == nil,
              group.allows(confirmed, individual: individual, from: account.displayedFollows) else { return false }
        if usesPrimary(key) { return edit(account, adding: confirmed, ordinary: true) }
        guard edit(account, adding: confirmed), let edit = pendingEdits[key] else { return false }
        edit.refollow = group
        return true
    }

    @MainActor
    private func queueEdit(_ account: CloudAccount, target: Snapshot, promotion: String?,
                           removing: Set<String>, removeTags: Set<String>, ordinary: Bool = false) {
        let key = target.key
        let existing = pendingEdits[key]
        let edit = existing ?? PendingEdit(account, target: target, supersedesRequest:
            signing[key] != nil || Unpublisher.shared.queuedContactList(of: key) != nil)
        edit.target = target
        if ordinary { edit.ordinary = true }
        if let promotion { edit.promotions.insert(promotion) }
        var removals = pendingRemovals(for: key)
        removals.people.formUnion(removing)
        removals.people.subtract(target.people)
        removals.hashtags.formUnion(removeTags)
        removals.hashtags.subtract(target.hashtags)
        signing[key] = (edit.id, removals)
        Unpublisher.shared.queue.removeAll { $0.type == .contactList && $0.nEvent.publicKey == key }
        guard existing == nil else { return }
        pendingEdits[key] = edit
        if parallelCopy == nil {
            parallelCopy = FollowingParallelCopy(directory: NSPersistentContainer.defaultDirectoryURL(),
                                                 store: DataProvider.shared().container)
        }
        guard let writer = parallelCopy else { return }
        let prior = copyTail
        copyTail = Task { @MainActor [weak self, weak account] in
            await prior?.value
            guard let self, self.pendingEdits[key] === edit else { return }
            defer { self.editFinished.send(key) }
            do {
                guard let account else { throw FollowingMigration.Failure.missingSource }
                try await self.finishEdit(edit, account: account, writer: writer)
            } catch {
                guard self.pendingEdits[key] === edit else { return }
                self.pendingEdits[key] = nil
                if self.signing[key]?.id == edit.id { self.signing[key] = nil }
                self.publicationBatches[key] = nil
                // Never overwrite a newer imported row with a failed edit.
                FollowingGuardian.shared.needsFollowRefresh.insert(key)
                if let la = AccountsState.shared.loggedInAccount, la.pubkey == key { la.refreshDerivedFollows() }
                self.objectWillChange.send()
            }
        }
    }

    @MainActor
    private func finishEdit(_ edit: PendingEdit, account: CloudAccount, writer: FollowingParallelCopy) async throws {
        let key = edit.target.key
        func check(_ row: LegacyFollowingRow) throws {
            guard pendingEdits[key] === edit, signing[key]?.id == edit.id, !account.isDeleted,
                  account.isFullAccount, account.publicKey == key,
                  LegacyFollowingRow(account) == row || (edit.ordinary && Snapshot(account) == edit.target),
                  AccountsState.shared.activeAccountPublicKey == edit.active,
                  AccountsState.shared.accounts.filter({ !$0.isDeleted && $0.publicKey == key }).count == 1,
                  AccountsState.shared.accounts.contains(where: { $0 === account }),
                  (edit.ordinary ? FollowingGuardian.shared.canApplyOrdinaryFollow(of: account)
                                 : FollowingGuardian.shared.canEditFollows(of: account))
            else { throw FollowingMigration.Failure.sourceChanged }
        }

        var row = edit.ordinary ? LegacyFollowingRow(account) : edit.original
        try check(row)
        if edit.initial == edit.target && !edit.supersedesRequest {
            pendingEdits[key] = nil
            signing[key] = nil
            return
        }
        var base = edit.ordinary ? nil : try await writer.editBase(owner: key, row: row)
        try check(row)
        if edit.ordinary {
            base = try? await writer.acceptOrdinaryRow(owner: key, row: LegacyFollowingRow(account))
            try check(row)
            guard Snapshot(account) == edit.target else { throw FollowingMigration.Failure.sourceChanged }
            if publicationBatches[key] == nil { publicationBatches[key] = FollowingPublicationBatch(start: edit.initial) }
            publicationBatches[key]?.record(from: edit.initial, to: edit.target)
            record(account, origin: .local, previous: edit.initial)
            rememberAppliedChanges(owner: key,
                                   added: edit.target.people.subtracting(edit.initial.people),
                                   removed: edit.initial.people.subtracting(edit.target.people))
        } else {
        if let group = edit.refollow {
            guard base != nil, try await writer.validates(group) else { throw FollowingMigration.Failure.sourceChanged }
            try check(row)
        }
        if let expected = edit.expected, expected != base { throw FollowingMigration.Failure.sourceChanged }
        while true {
            let previous = edit.ordinary && Snapshot(account) == edit.target ? edit.initial : Snapshot(account)
            let target = edit.target
            if previous == target {
                if let base {
                    try await writer.verify(base, owner: key, row: row)
                    try check(row)
                    if edit.target != target { continue }
                }
                break
            }
            let delta = FollowingRecoveryHistory.Edits(added: target.people.subtracting(previous.people),
                removed: previous.people.subtracting(target.people),
                followedTags: target.hashtags.subtracting(previous.hashtags),
                unfollowedTags: previous.hashtags.subtracting(target.hashtags))
            if let expected = base {
                let promotions = delta.added.intersection(previous.silent)
                guard promotions.isSubset(of: edit.promotions),
                      promotions.isDisjoint(with: account.pendingSilentFollows) else {
                    throw FollowingMigration.Failure.privacyConflict
                }
                let revision = try await writer.stage(delta, owner: key, base: expected, row: row, promoting: promotions, targetSilent: target.silent)
                try check(row)
                edit.mirroring = target
                row = try await writer.mirror(revision, replacing: row, silent: target.silent)
                try await writer.verify(revision.id, owner: key, row: row)
                try check(row)
                guard Snapshot(account) == target else { throw FollowingMigration.Failure.sourceChanged }
                base = revision.id
                edit.mirroring = nil
            } else {
                // An import may still be delivering this account's first protected copy.
                guard !DataProvider.shared().hasActiveCloudKitImport else { throw FollowingMigration.Failure.sourceChanged }
                if previous.people != target.people { account.followingPubkeys = target.people }
                if previous.hashtags != target.hashtags { account.followingHashtags = target.hashtags }
                if previous.silent != target.silent { account.privateFollowingPubkeys = target.silent }
                DataProvider.shared().saveToDiskNow(.viewContext)
            }
            if publicationBatches[key] == nil { publicationBatches[key] = FollowingPublicationBatch(start: previous) }
            publicationBatches[key]?.record(from: previous, to: target)
            record(account, origin: .local, previous: previous)
            if target == edit.target { break }
        }
        }
        guard let request = signing[key], request.id == edit.id else { throw FollowingMigration.Failure.sourceChanged }
        let saved: SavedEdit?
        if edit.ordinary {
            saved = SavedEdit(writer: writer, revision: base ?? UUID(), row: row, ordinary: true)
        } else {
            saved = base.map { SavedEdit(writer: writer, revision: $0, row: row, refollow: edit.refollow != nil) }
        }
        pendingEdits[key] = nil
        signing[key] = nil
        if let la = AccountsState.shared.loggedInAccount, la.pubkey == key { la.refreshDerivedFollows() }
        if edit.initial == edit.target && !edit.supersedesRequest {
            publicationBatches[key] = nil
            return
        }
        account.publishContactList(removing: request.removals.people, removingHashtags: request.removals.hashtags, saved: saved)
    }

    #if DEBUG
    @MainActor
    func installTestWriter(_ writer: FollowingParallelCopy?) { parallelCopy = writer }

    @MainActor
    func waitForEdits() async {
        // Startup can enqueue another history check for a deferred relay list.
        while let tail = copyTail {
            await tail.value
            if tail == copyTail { return }
        }
    }
    #endif

    @MainActor
    func followExplicitly(_ pubkey: String, on account: CloudAccount, ordinary: Bool = false) -> Bool {
        guard !account.pendingSilentFollows.contains(pubkey) else { return false }
        let migrated = account.privateFollowingPubkeys.contains(pubkey)
        return edit(account, adding: [pubkey], explicitlyFollowingMigratedKey: migrated ? pubkey : nil, ordinary: ordinary)
    }

    @MainActor
    @discardableResult
    func edit(_ account: CloudAccount, adding: Set<String> = [], removing: Set<String> = [],
              addTags: Set<String> = [], removeTags: Set<String> = [],
              explicitlyFollowingMigratedKey: String? = nil, ordinary: Bool = false) -> Bool {
        let allowed = ordinary ? FollowingGuardian.shared.canApplyOrdinaryFollow(of: account)
                               : FollowingGuardian.shared.canEditFollows(of: account)
        guard !account.isDeleted, !account.isFullAccount || allowed else { return false }
        let previous = pendingEdits[account.publicKey]?.target ?? account.displayedFollows
        if snapshots[previous.key] == nil { record(account, origin: .cloud) }
        var hidden = previous.silent.subtracting(removing)
        // Only a deliberate single-person Follow can promote a migrated
        // contact. Bulk edits and relay imports keep their privacy guard.
        if let key = explicitlyFollowingMigratedKey {
            guard adding == [key], removing.isEmpty, previous.silent.contains(key),
                  !account.pendingSilentFollows.contains(key) else { return false }
            hidden.remove(key)
        }
        // A quick undo of an explicit promotion must retain the original
        // privacy exclusion, including when both taps precede the first save.
        if let edit = pendingEdits[previous.key] {
            hidden.formUnion(edit.initial.silent.intersection(removing).intersection(edit.promotions))
        }
        let people = previous.people.union(adding.subtracting(hidden)).subtracting(removing)
        let tags = previous.hashtags.union(addTags).subtracting(removeTags)
        guard people.isDisjoint(with: hidden) else { return false }
        let duplicates = AccountsState.shared.accounts.filter {
            $0 !== account && !$0.isDeleted && $0.publicKey == previous.key
        }
        guard duplicates.allSatisfy({ Snapshot($0) == previous }) else { return false }
        if account.isFullAccount, !account.objectID.isTemporaryID,
           parallelCopy != nil || account.managedObjectContext === DataProvider.shared().container.viewContext {
            guard duplicates.isEmpty else { return false }
            let target = Snapshot(key: previous.key, people: people, silent: hidden, hashtags: tags)
            guard target != previous else { return true }
            if usesPrimary(previous.key), let writer = parallelCopy {
                guard !saving(previous.key) else { return false }
                if hidden != previous.silent { account.privateFollowingPubkeys = hidden }
                noteOrdinaryReviewChange(removing: removing, owner: previous.key)
                acceptPrimary(target, on: account, origin: .local)
                let saved = SavedEdit(writer: writer, revision: UUID(), row: LegacyFollowingRow(account), ordinary: true)
                account.publishContactList(removing: removing, removingHashtags: removeTags, saved: saved)
                if account.managedObjectContext === DataProvider.shared().viewContext {
                    DataProvider.shared().saveToDiskNow(.viewContext)
                }
                return true
            }
            queueEdit(account, target: target, promotion: explicitlyFollowingMigratedKey,
                      removing: removing, removeTags: removeTags, ordinary: ordinary)
            if ordinary {
                if people != previous.people { account.followingPubkeys = people }
                if hidden != previous.silent { account.privateFollowingPubkeys = hidden }
                if tags != previous.hashtags { account.followingHashtags = tags }
                account.invalidateFollowingCaches()
                record(account, origin: .local, previous: previous)
                if holdingList(previous.key) {
                    snapshots[previous.key] = Snapshot(account)
                    FollowingReadCache.shared.hold(snapshots[previous.key], for: previous.key)
                }
                noteOrdinaryReviewChange(removing: removing, owner: previous.key)
                objectWillChange.send()
                if let la = AccountsState.shared.loggedInAccount, la.account === account {
                    la.refreshDerivedFollows()
                }
            }
            return true
        }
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
    // Only the app's account store or an explicitly installed disposable writer.
    @MainActor
    func ordinaryWriter(for account: CloudAccount) -> FollowingParallelCopy? {
        writerForAccount(account)
    }

    @MainActor
    private func writerForAccount(_ account: CloudAccount) -> FollowingParallelCopy? {
        if let parallelCopy { return parallelCopy }
        let container = DataProvider.shared().container
        guard account.managedObjectContext === container.viewContext else { return nil }
        let writer = FollowingParallelCopy(directory: NSPersistentContainer.defaultDirectoryURL(), store: container)
        parallelCopy = writer
        return writer
    }

    @MainActor
    func resolveReview(_ review: RemovedPubkeys, on account: CloudAccount,
                       action: FollowingGuardian.ReviewAction, guardian: FollowingGuardian,
                       automaticAfter previous: NEvent? = nil) -> Bool {
        guard account.isFullAccount, let writer = writerForAccount(account) else { return false }
        let key = review.accountPubkey
        guard reviews[key]?.id == review.id, reviews[key]?.pubkeys == review.pubkeys, reviews[key]?.earlierRemovals == review.earlierRemovals,
              resolving[key] == nil else { return true }
        let event = latest[key]
        let original = LegacyFollowingRow(account)
        let expected = account.followingMembership.revisionID
        let prior = copyTail
        resolving[key] = review.id
        copyTail = Task { @MainActor [weak account] in
            await prior?.value
            defer {
                if self.resolving[key] == review.id {
                    self.resolving[key] = nil
                }
            }
            guard let account else { return }
            @MainActor func check(_ row: LegacyFollowingRow) throws {
                let rows = AccountsState.shared.accounts.filter { !$0.isDeleted && $0.publicKey == key }
                guard rows.count == 1, rows.first === account, account.isFullAccount,
                      guardian.accountPubkey == key, AccountsState.shared.activeAccountPublicKey == key,
                      self.resolving[key] == review.id, self.reviews[key]?.id == review.id,
                      self.latest[key]?.id == event?.id, LegacyFollowingRow(account) == row,
                      !self.awaitingStartup(key), !self.saving(key), self.signing[key] == nil,
                      !DataProvider.shared().hasActiveCloudKitImport,
                      Unpublisher.shared.queuedContactList(of: key) == nil else {
                    throw FollowingMigration.Failure.sourceChanged
                }
            }
            do {
                try check(original)
                if previous != nil, account.hasChanges, let context = account.managedObjectContext {
                    // Incoming additions may still be waiting for the view-context save.
                    try await context.perform { if context.hasChanges { try context.save() } }
                    try check(original)
                }
                let base = try await writer.editBase(owner: key, row: original, reviewing: true)
                try check(original)
                if let expected, base != expected { throw FollowingMigration.Failure.sourceChanged }
                guard let base else {
                    guard previous == nil else { return }
                    guardian.applyResolution(review, on: account, action: action)
                    return
                }
                let choice: FollowingRecoveryHistory.Resolution.Choice
                switch action {
                case .restore: choice = .restore
                case .ignore: choice = .ignore
                case .remove: choice = .remove
                }
                let earlier = choice == .restore ? review.earlierRemovals : []
                let decision = try await writer.prepareReview(owner: key, base: base, row: original,
                    event: event, missing: review.pubkeys, choice: choice, automaticAfter: previous,
                    restoringEarlier: earlier)
                try check(original)
                let revision = try await writer.commitReview(decision, owner: key)
                try check(original)
                var row = original
                if choice == .remove || !earlier.isEmpty {
                    row = try await writer.mirror(revision, replacing: original, silent: account.privateFollowingPubkeys)
                }
                try await writer.verify(revision.id, owner: key, row: row)
                try check(row)
                try await writer.appendReviewed(owner: key, revision: revision.id)
                try await writer.verify(revision.id, owner: key, row: row)
                try check(row)
                account.invalidateFollowingCaches()
                self.reviews[key] = nil
                self.publicationBatches[key] = nil
                self.record(account, origin: .guardian)
                if choice == .remove, !review.pubkeys.isEmpty {
                    self.rememberAppliedChanges(owner: key, added: [], removed: review.pubkeys)
                }
                if let la = AccountsState.shared.loggedInAccount, la.pubkey == key { la.refreshDerivedFollows() }
                if choice == .restore {
                    let saved = SavedEdit(writer: writer, revision: revision.id, row: row, reviewSource: .init(eventID: event?.id))
                    account.publishContactList(restoring: true, removing: [], removingHashtags: [], saved: saved)
                }
            } catch let hold as FollowingRemovalPolicy.NeedsReview {
                if self.reviews[key]?.id == review.id { self.reviews[key]?.earlierRemovals = hold.earlier }
            } catch {
                if previous == nil, self.reviews[key]?.id == review.id, AccountsState.shared.activeAccountPublicKey == key {
                    guardian.needsFollowRefresh.insert(key)
                }
            }
        }
        return true
    }

    /// The relay editor may change kind 3 content only. Pin the same row and
    /// revision across signing, including absence of a protected history.
    struct RelayEdit {
        let row: LegacyFollowingRow
        let revision: UUID?
        let latestID: String?
    }

    @MainActor
    func checkRelayEdit(_ account: CloudAccount, event: NEvent, previous: RelayEdit? = nil) async throws -> RelayEdit {
        let key = event.publicKey
        let row = LegacyFollowingRow(account)
        let latestID = latest[key]?.id
        let expected = account.followingMembership.revisionID
        func check() throws {
            guard !account.isDeleted, account.isFullAccount, account.publicKey == key,
                  AccountsState.shared.activeAccountPublicKey == key, FollowingGuardian.shared.accountPubkey == key,
                  AccountsState.shared.accounts.contains(where: { $0 === account }),
                  LegacyFollowingRow(account) == row, latest[key]?.id == latestID,
                  previous != nil || latestID == nil || latestID == event.id,
                  previous == nil || (previous?.row == row && previous?.latestID == latestID),
                  !saving(key), !awaitingStartup(key), Unpublisher.shared.queuedContactList(of: key) == nil,
                  FollowingGuardian.shared.canPublishContactList(for: account), canSend(event)
            else { throw FollowingMigration.Failure.sourceChanged }
        }
        try check()
        if usesPrimary(key) { return RelayEdit(row: row, revision: nil, latestID: latestID) }
        let writer = writerForAccount(account)
        await copyTail?.value
        try check()
        let revision = try await writer?.editBase(owner: key, row: row)
        guard previous == nil || previous?.revision == revision, expected == nil || expected == revision
        else { throw FollowingMigration.Failure.sourceChanged }
        if let revision { try await writer?.verify(revision, owner: key, row: row) }
        try check()
        return RelayEdit(row: row, revision: revision, latestID: latestID)
    }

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

    // Cached lists may seed the UI, but cannot resolve a branch or
    // authorize a write. A live relay response takes priority.
    @MainActor
    func checkCachedHistory(_ event: NEvent, on account: CloudAccount) -> Bool {
        let key = event.publicKey
        guard checkedOwners.contains(key), account.isFullAccount, let writer = parallelCopy else { return false }
        let row = LegacyFollowingRow(account)
        Task { @MainActor [weak self, weak account] in
            guard let self, let account,
                  (try? await writer.resolveIncoming(event, row: row, cached: true, stillCurrent: { false })) == .ordinary,
                  !account.isDeleted, self.checkedOwners.contains(key), LegacyFollowingRow(account) == row,
                  !DataProvider.shared().hasActiveCloudKitImport else { return }
            FollowingGuardian.shared.mergeCachedList(event, checked: true)
        }
        return true
    }

    // Check an actual incoming membership change before the legacy
    // additive fallback restores contacts that were deliberately removed.
    @MainActor
    func checkChangedMirror(_ account: CloudAccount) -> Bool {
        let key = account.publicKey
        guard !usesPrimary(key) else { return false }
        // The signed list can arrive before the last field of the legacy row.
        // Retry on that delivery without needing another relay event or login.
        if let held = heldLists[key] {
            account.invalidateFollowingCaches()
            if checkingLists[key] == nil, Snapshot(account).matches(held) {
                _ = checkHistories(held, on: account)
            }
            return true
        }
        guard !awaitingStartup(key), let event = latest[key], let old = snapshots[key] else { return false }
        account.invalidateFollowingCaches()
        guard old != Snapshot(account) else { return false }
        return checkHistories(event, on: account, cloudRefresh: true)
    }

    // The head and the legacy strings can arrive in separate imports. A
    // revision-only delivery has no CloudAccount change to trigger Guardian.
    @MainActor
    func recheckImportedHistory() {
        guard let writer = parallelCopy, let account = AccountsState.shared.loggedInAccount?.account,
              !account.isDeleted, account.isFullAccount else { return }
        let key = account.publicKey
        guard !usesPrimary(key), checkedOwners.contains(key), checkingLists[key] == nil,
              let event = heldLists[key] ?? latest[key] else { return }
        if DataProvider.shared().hasActiveCloudKitImport {
            retryAfterImport()
            return
        }
        if holdingList(key) {
            FollowingGuardian.shared.receivedNewContactList(event)
            return
        }
        Task { @MainActor [weak self, weak account] in
            guard (try? await writer.hasCompetingHistory(owner: key)) == true,
                  let self, let account, !account.isDeleted, account.publicKey == key,
                  self.latest[key]?.id == event.id, !self.awaitingStartup(key),
                  AccountsState.shared.loggedInAccount?.account === account else { return }
            _ = self.checkHistories(event, on: account, cloudRefresh: true)
        }
    }

    // Keep an incoming parent out of the ordinary additive relay merge until
    // we know whether it belongs to a competing protected history.
    @MainActor
    func checkHistories(_ event: NEvent, on account: CloudAccount, cloudRefresh: Bool = false,
                        approved: FollowingRecoveryHistory.Reconciliation? = nil,
                        acceptSigned: Bool = false) -> Bool {
        let key = event.publicKey
        guard !usesPrimary(key), checkedOwners.contains(key), account.isFullAccount, let writer = parallelCopy,
              pendingEdits[key] == nil, reviews[key] == nil, signing[key] == nil,
              Unpublisher.shared.queuedContactList(of: key) == nil else { return false }
        if let old = heldLists[key], old.createdAt.timestamp > event.createdAt.timestamp ||
            (old.createdAt.timestamp == event.createdAt.timestamp && old.id < event.id) { return true }
        if checkingLists[key] != nil, heldLists[key]?.id == event.id { return true }
        let token = UUID()
        checkingLists[key] = token
        #if DEBUG
        holdReasons[key] = nil
        #endif
        hold(event, for: key)
        if Snapshot(account).matches(event), key == FollowingGuardian.shared.accountPubkey {
            FollowingGuardian.shared.didReceiveContactListThisSession = true
        }
        let prior = copyTail
        copyTail = Task { @MainActor [weak self, weak account] in
            await prior?.value
            guard let self, self.checkingLists[key] == token else { return }
            defer { if self.checkingLists[key] == token { self.checkingLists[key] = nil } }
            guard let account, !account.isDeleted, account.publicKey == key else { return }
            let row = LegacyFollowingRow(account)
            let current: @MainActor @Sendable () -> Bool = { [weak self] in
                guard let self, self.checkingLists[key] == token, self.reviews[key] == nil,
                      self.signing[key] == nil, self.pendingEdits[key] == nil,
                      !DataProvider.shared().hasActiveCloudKitImport else { return false }
                let rows = AccountsState.shared.accounts.filter { !$0.isDeleted && $0.publicKey == key }
                return rows.count == 1 && rows.first.map { LegacyFollowingRow($0) == row && $0.isFullAccount } == true
            }
            do {
                guard current() else {
                    #if DEBUG
                    self.holdReasons[key] = "stale"
                    #endif
                    throw FollowingMigration.Failure.sourceChanged
                }
                let result = try await writer.resolveIncoming(event, row: row, approved: approved,
                                                             acceptSigned: acceptSigned, stillCurrent: current)
                if case .reviewChanges(let changes) = result {
                    guard current() else { throw FollowingMigration.Failure.sourceChanged }
                    if FollowingGuardian.shared.changeReviews[key] != changes {
                        FollowingGuardian.shared.changeReviews[key] = changes
                    }
                    #if DEBUG
                    self.holdReasons[key] = "reviewChanges"
                    #endif
                    return
                }
                guard self.checkingLists[key] == token, !account.isDeleted, account.publicKey == key,
                      !DataProvider.shared().hasActiveCloudKitImport else { throw FollowingMigration.Failure.sourceChanged }
                if case .legacyReview(let missing, let hashtags) = result {
                    guard current() else { throw FollowingMigration.Failure.sourceChanged }
                    account.invalidateFollowingCaches()
                    self.hold(nil, for: key)
                    self.checkingLists[key] = nil
                    FollowingGuardian.shared.reviewLegacyReplacement(event, on: account, missing: missing, hashtags: hashtags)
                    return
                }
                if result != .ordinary {
                    guard AccountsState.shared.accounts.filter({ !$0.isDeleted && $0.publicKey == key }).count == 1,
                          account.isFullAccount else { throw FollowingMigration.Failure.sourceChanged }
                    account.invalidateFollowingCaches()
                    if case .aligned = result, !Snapshot(account).matches(event) {
                        #if DEBUG
                        self.holdReasons[key] = "alignedRow"
                        #endif
                        throw FollowingMigration.Failure.sourceChanged
                    }
                    if case .alignedSigned(_, let added, let removed) = result {
                        guard Snapshot(account).matches(event) else {
                            #if DEBUG
                            self.holdReasons[key] = "alignedRow"
                            #endif
                            throw FollowingMigration.Failure.sourceChanged
                        }
                        if !added.isEmpty || !removed.isEmpty {
                            self.rememberAppliedChanges(owner: key, added: added, removed: removed)
                        }
                    }
                    if case .combined(let read) = result, !read.matches(Snapshot(account)) {
                        #if DEBUG
                        self.holdReasons[key] = "combinedRow"
                        #endif
                        throw FollowingMigration.Failure.sourceChanged
                    }
                    self.recovered[key] = nil
                    FollowingReadCache.shared.hold(nil, for: key)
                    self.record(account, origin: .cloud)
                    if let la = AccountsState.shared.loggedInAccount, la.pubkey == key { la.refreshDerivedFollows() }
                    if case .awaitingRelay = result {
                        #if DEBUG
                        self.holdReasons[key] = "awaitingRelay"
                        #endif
                        return
                    }
                } else if !current() {
                    #if DEBUG
                    self.holdReasons[key] = "staleOrdinary"
                    #endif
                    throw FollowingMigration.Failure.sourceChanged
                }
                self.hold(nil, for: key)
                self.checkingLists[key] = nil
                if case .combined = result {
                    // Record the relay timestamp and content for a future user
                    // edit without importing either parent's stale membership.
                    self.latest[key] = event
                    self.merged(account)
                    let guardian = FollowingGuardian.shared
                    if guardian.accountPubkey == key {
                        guardian.didReceiveContactListThisSession = true
                        if let la = AccountsState.shared.loggedInAccount, la.account === account {
                            la.finishLoadingFollowingList()
                        }
                    }
                } else if cloudRefresh && result == .ordinary {
                    FollowingGuardian.shared.reconcileCloud(account, checked: true)
                } else {
                    FollowingGuardian.shared.processContactList(event, checked: true)
                }
            } catch let review as FollowingRemovalPolicy.NeedsReview {
                if self.checkingLists[key] == token, !account.isDeleted, account.publicKey == key {
                    let missing = account.followingPubkeys.subtracting(event.pTags())
                    self.hold(nil, for: key)
                    self.checkingLists[key] = nil
                    FollowingGuardian.shared.reviewLegacyReplacement(event, on: account, missing: missing.isEmpty ? review.earlier : missing, hashtags: [])
                    return
                }
            } catch {
                #if DEBUG
                if self.holdReasons[key] == nil {
                    self.holdReasons[key] = await writer.lastHoldReason ?? FollowingLiveComparison.holdCode(error)
                }
                #endif
                if approved != nil, self.checkingLists[key] == token, AccountsState.shared.activeAccountPublicKey == key {
                    FollowingGuardian.shared.needsFollowRefresh.insert(key)
                }
                if DataProvider.shared().hasActiveCloudKitImport {
                    self.retryAfterImport()
                } else if self.checkingLists[key] == token, !account.isDeleted,
                          account.publicKey == key, LegacyFollowingRow(account) != row {
                    // A matching row may have arrived while this check was
                    // suspended. Retry once for that change, never in a loop
                    // against the same conflicting snapshot.
                    self.checkingLists[key] = nil
                    _ = self.checkChangedMirror(account)
                }
                // A verified signed kind 3 with ordinary changes still updates
                // this device when CloudFollowingList/Revision cannot be read.
                if self.checkingLists[key] == token, !account.isDeleted, account.publicKey == key,
                   event.kind == .contactList, (try? event.verified(logInvalidID: false)) == true {
                    let current = Snapshot(account).people
                    let incoming = Set(event.pTags())
                    let ordinary = (try? FollowingRemovalPolicy.check(before: current, incoming: incoming,
                                                                       earlier: [], baseline: nil)) != nil
                        || incoming == current
                    if ordinary || incoming == current {
                        self.hold(nil, for: key)
                        self.checkingLists[key] = nil
                        FollowingGuardian.shared.processContactList(event, checked: true)
                        return
                    }
                }
                L.cloud.debug("Held incoming list until protected history can be verified.")
            }
        }
        return true
    }

    @MainActor
    func acceptChanges(_ proposal: FollowingRecoveryHistory.Reconciliation, on account: CloudAccount) -> Bool {
        let key = proposal.owner
        guard FollowingGuardian.shared.accountPubkey == key, !account.isDeleted, account.publicKey == key,
              AccountsState.shared.accounts.contains(where: { $0 === account }),
              FollowingGuardian.shared.changeReviews[key] == proposal,
              let event = heldLists[key], event.id == proposal.evidence.eventID,
              checkingLists[key] == nil, !DataProvider.shared().hasActiveCloudKitImport else { return false }
        return checkHistories(event, on: account, approved: proposal)
    }

    @MainActor
    func acceptSignedList(on account: CloudAccount) -> Bool {
        let key = account.publicKey
        guard FollowingGuardian.shared.accountPubkey == key, !account.isDeleted, account.publicKey == key,
              AccountsState.shared.accounts.contains(where: { $0 === account }),
              let event = heldLists[key],
              checkingLists[key] == nil, !DataProvider.shared().hasActiveCloudKitImport else { return false }
        return checkHistories(event, on: account, acceptSigned: true)
    }

    @MainActor
    func holdingList(_ key: String) -> Bool {
        heldLists[key] != nil || FollowingReadCache.shared.isHeld(key)
    }

    @MainActor
    func deferListIfRecovering(_ event: NEvent, cached: Bool) -> Bool {
        let key = event.publicKey
        guard recoveryChecks[key] != nil else { return false }
        if let old = deferredLists[key] {
            if old.cached != cached {
                if cached { return true }
            } else if old.event.createdAt.timestamp > event.createdAt.timestamp ||
                        (old.event.createdAt.timestamp == event.createdAt.timestamp && old.event.id <= event.id) {
                return true
            }
        }
        deferredLists[key] = (event, cached)
        return true
    }

    @MainActor
    func recoveredAdditions(for key: String) -> Set<String> { recovered[key]?.edits.added ?? [] }

    @MainActor
    func checkRecoveredList(_ event: NEvent, account: CloudAccount) {
        let key = event.publicKey
        guard let guardState = recovered[key] else { return }
        if let boundary = guardState.boundary {
            guard boundary.precedesOrMatches(event) else { return }
        } else {
            guard Snapshot(account).matches(event) else { return }
            // Matching membership ends the guard without claiming we sent it.
            enqueueCopy { try await $0.observedMatchingList(event) }
        }
        recovered[key] = nil
    }

    // Install the gate synchronously, before login can merge a cached or relay list.
    // Failed checks stay held for the next refresh. Never recreate a signing request.
    @MainActor
    func recoverInterruptedEdits(_ accounts: [CloudAccount], using writer: FollowingParallelCopy) {
        for account in accounts where !account.isDeleted && account.isFullAccount {
            let key = account.publicKey
            guard key != GUEST_ACCOUNT_PUBKEY, !checkedOwners.contains(key), pendingEdits[key] == nil,
                  reviews[key] == nil, signing[key] == nil, Unpublisher.shared.queuedContactList(of: key) == nil else { continue }
            let token = UUID()
            recoveryChecks[key] = token
            let prior = copyTail
            copyTail = Task { @MainActor [weak self, weak account] in
                await prior?.value
                guard let self, self.recoveryChecks[key] == token, let account, !account.isDeleted,
                      account.publicKey == key else { return }
                do {
                    let row = LegacyFollowingRow(account)
                    let importing = DataProvider.shared().hasActiveCloudKitImport
                    let result = importing ? nil : try await writer.recoverEdit(owner: key, row: row)
                    let primary = try await writer.primaryList(owner: key, row: result?.row ?? row, localOnly: importing)
                    guard self.recoveryChecks[key] == token, !account.isDeleted, account.publicKey == key else { return }
                    if primary == nil && (importing || DataProvider.shared().hasActiveCloudKitImport) {
                        self.retryAfterImport()
                        return
                    }
                    if let result {
                        guard LegacyFollowingRow(account) == result.row else { throw FollowingMigration.Failure.sourceChanged }
                        account.invalidateFollowingCaches()
                        self.recovered[key] = result.relayGuard
                        self.record(account, origin: .cloud)
                        if let la = AccountsState.shared.loggedInAccount, la.pubkey == key { la.refreshDerivedFollows() }
                    }
                    self.checkedOwners.insert(key)
                    self.recoveryChecks[key] = nil
                    if let (revision, boundary) = primary {
                        let hidden = account.privateFollowingPubkeys
                        let list = try Snapshot(key: key, people: revision.unpack().subtracting(hidden),
                                                silent: hidden, hashtags: Set(revision.hashtags))
                        self.boundaries[key] = boundary
                        self.installPrimary(list, on: account)
                    } else if result == nil { FollowingGuardian.shared.reconcileCloud(account) }
                    if let list = self.deferredLists.removeValue(forKey: key) {
                        if list.cached { FollowingGuardian.shared.mergeCachedList(list.event) }
                        else { FollowingGuardian.shared.receivedNewContactList(list.event) }
                    }
                } catch {
                    if self.recoveryChecks[key] == token { self.recoveryChecks[key] = nil }
                    if DataProvider.shared().hasActiveCloudKitImport { self.retryAfterImport() }
                    L.cloud.debug("Interrupted following edit held for reconciliation.")
                }
            }
        }
    }

    @MainActor
    func rememberAppliedChanges(owner: String, added: Set<String>, removed: Set<String>) {
        guard !added.isEmpty || !removed.isEmpty else { return }
        let date = Date()
        appliedChanges[owner] = AppliedFollowChanges(added: added, removed: removed, date: date)
        UserDefaults.standard.set(["added": Array(added), "removed": Array(removed), "date": date.timeIntervalSince1970],
                                  forKey: "followingApplied." + owner)
    }

    @MainActor
    private func restoreAppliedChanges() {
        for account in AccountsState.shared.accounts where !account.isDeleted {
            let key = account.publicKey
            guard appliedChanges[key] == nil,
                  let saved = UserDefaults.standard.dictionary(forKey: "followingApplied." + key),
                  let added = saved["added"] as? [String], let removed = saved["removed"] as? [String],
                  let stamp = saved["date"] as? TimeInterval,
                  !added.isEmpty || !removed.isEmpty else { continue }
            appliedChanges[key] = AppliedFollowChanges(added: Set(added), removed: Set(removed),
                                                       date: Date(timeIntervalSince1970: stamp))
        }
    }

    @MainActor
    func refreshParallelCopy() {
        liveComparison.schedule()
        guard NSClassFromString("XCTestCase") == nil else { return }
        let provider = DataProvider.shared()
        guard !provider.databaseProblem else { return }
        if parallelCopy == nil {
            parallelCopy = FollowingParallelCopy(directory: NSPersistentContainer.defaultDirectoryURL(), store: provider.container)
        }
        restoreAppliedChanges()
        if let parallelCopy { recoverInterruptedEdits(AccountsState.shared.accounts, using: parallelCopy) }
        if let account = AccountsState.shared.loggedInAccount?.account {
            if !usesPrimary(account.publicKey) { FollowingGuardian.shared.applyOrdinaryRemoval(on: account) }
            FollowingGuardian.shared.announceWipeIfNeeded(on: account)
        }
        if provider.hasActiveCloudKitImport {
            retryAfterImport()
            return
        }
        recheckImportedHistory()
        for (key, event) in heldLists where checkingLists[key] == nil {
            FollowingGuardian.shared.receivedNewContactList(event)
        }
        scheduleMigration()
    }

    // Only migrate a saved, unique full account after its interrupted edits
    // have been checked. The writer compares these bytes to a fresh fetch.
    @MainActor
    func migrationRows(_ accounts: [CloudAccount]) -> [String: LegacyFollowingRow] {
        let groups = Dictionary(grouping: accounts.filter { !$0.isDeleted }, by: { $0.publicKey })
        var rows = [String: LegacyFollowingRow]()
        for (key, group) in groups {
            guard group.count == 1, let account = group.first, account.isFullAccount,
                  key != GUEST_ACCOUNT_PUBKEY, !account.objectID.isTemporaryID,
                  checkedOwners.contains(key), !awaitingStartup(key), reviews[key] == nil,
                  resolving[key] == nil, !saving(key), signing[key] == nil,
                  publicationBatches[key] == nil, Unpublisher.shared.queuedContactList(of: key) == nil
            else { continue }
            rows[key] = LegacyFollowingRow(account)
        }
        return rows
    }

    @MainActor
    fileprivate func scheduleMigration() {
        scheduledMigration?.cancel()
        scheduledMigration = Task { @MainActor [weak self] in
            // Coalesce the login, foreground and iCloud callbacks.
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled, let self else { return }
            self.enqueueCopy { [weak self] writer in
                let rows = await self?.eligibleRows() ?? [:]
                guard !rows.isEmpty else { return }
                let report = try await writer.refresh(eligible: rows)
                L.cloud.debug("Following comparison: \(report.matched) matched, \(report.missing) missing lists, \(report.deferred) deferred.")
                for (owner, row) in rows {
                    if self?.usesPrimary(owner) == true { continue }
                    guard let (list, boundary) = try? await writer.primaryList(owner: owner, row: row) else { continue }
                    await self?.finishEnrollment(owner, row: row, revision: list, boundary: boundary)
                }
                await self?.scheduleMaintenance(rows, writer: writer)
            }
        }
    }

    @MainActor
    private func finishEnrollment(_ owner: String, row: LegacyFollowingRow, revision: FollowingMigration.Revision,
                                  boundary: FollowingRecoveryHistory.RelayGuard.Boundary?) {
        guard eligibleRows()[owner] == row,
              let account = AccountsState.shared.accounts.first(where: { !$0.isDeleted && $0.publicKey == owner }),
              let people = try? revision.unpack(), people == account.followingPubkeys,
              Set(revision.hashtags) == account.followingHashtags else { return }
        boundaries[owner] = boundary
        installPrimary(Snapshot(account), on: account)
    }

    @MainActor
    private func eligibleRows() -> [String: LegacyFollowingRow] {
        let provider = DataProvider.shared()
        guard !provider.databaseProblem else { return [:] }
        if provider.hasActiveCloudKitImport {
            retryAfterImport()
            return [:]
        }
        return migrationRows(AccountsState.shared.accounts)
    }

    @MainActor
    private func scheduleMaintenance(_ rows: [String: LegacyFollowingRow], writer: FollowingParallelCopy) {
        maintenance?.cancel()
        maintenance = Task { @MainActor [weak self] in
            var remaining = rows
            // The first pass may stage a checkpoint. Only retry after export
            // has had time to run. Never wait for CloudKit on copyTail.
            for delay in [UInt64(5), 60] {
                try? await Task.sleep(nanoseconds: delay * 1_000_000_000)
                guard !Task.isCancelled else { return }
                for (owner, row) in remaining {
                    guard !Task.isCancelled, self?.eligibleRows()[owner] == row else { continue }
                    do {
                        try await writer.maintainHistory(owner: owner, row: row) { [weak self] in
                            !Task.isCancelled && self?.eligibleRows()[owner] == row
                        }
                        remaining[owner] = nil
                    } catch {
                        L.cloud.debug("Following history retained pending verification.")
                    }
                }
                if remaining.isEmpty { return }
            }
        }
    }

    @MainActor
    private func retryAfterImport() {
        guard retryCopy == nil else { return }
        retryCopy = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            self?.retryCopy = nil
            self?.refreshParallelCopy()
        }
    }

    @MainActor
    func flushParallelCopy() {
        enqueueCopy { await $0.background() }
    }

    @MainActor
    private func rememberDispatched(_ event: NEvent, row: LegacyFollowingRow) {
        let key = event.publicKey
        guard let old = latest[key], old.createdAt.timestamp < event.createdAt.timestamp ||
              (old.createdAt.timestamp == event.createdAt.timestamp && event.id < old.id),
              let account = AccountsState.shared.accounts.first(where: { !$0.isDeleted && $0.publicKey == key }),
              LegacyFollowingRow(account) == row else { return }
        latest[key] = event
        if holdingList(key) { _ = checkHistories(event, on: account) }
    }

    @MainActor
    func dispatched(_ event: NEvent) {
        let owner = event.publicKey
        if usesPrimary(owner), let list = FollowingReadCache.shared.accepted(owner), list.matches(event) {
            recovered[owner] = nil
            latest[owner] = event
            boundaries[owner] = .init(timestamp: event.createdAt.timestamp, id: event.id)
            persistPrimary(list)
            return
        }
        guard parallelCopy != nil, let batch = publicationBatches[owner],
              let account = AccountsState.shared.accounts.first(where: { !$0.isDeleted && $0.publicKey == owner }),
              Snapshot(account).matches(event) else { return }
        recovered[owner] = nil
        publicationBatches[owner] = nil
        let row = LegacyFollowingRow(account)
        enqueueCopy { [weak self] writer in
            try await writer.dispatched(event, batch: batch, row: row)
            // A cloud refresh must compare against the signed edit we sent,
            // even when a relay has not echoed it back to this session.
            await self?.rememberDispatched(event, row: row)
        }
        if NSClassFromString("XCTestCase") == nil { scheduleMigration() }
    }
}

extension CloudAccount {
    // Capture on the account's context. Only the value can cross queues.
    // Display only. Signing, Guardian and persistence check the actual row.
    var displayedFollows: FollowingStore.Snapshot {
        let current = followingMembership
        return .init(key: current.owner, people: current.people, silent: privateFollowingPubkeys, hashtags: current.hashtags)
    }

    var followingMembership: FollowingStore.Membership {
        FollowingReadCache.shared.resolve(self)
    }
}

final class FollowingReadCache: @unchecked Sendable {
    // Preserve the comparison-only diagnostic without changing normal launches.
    static let enabled: Bool = {
        #if DEBUG
        return !CommandLine.arguments.contains("--following-live-compare")
            || CommandLine.arguments.contains("--following-protected-reads")
        #else
        return true
        #endif
    }()
    static let shared = FollowingReadCache()
    private let lock = NSLock()
    private var primary: [String: FollowingStore.Snapshot] = [:]

    func install(_ list: FollowingStore.Snapshot?, for owner: String) {
        lock.withLock { primary[owner] = list }
    }

    func accepted(_ owner: String) -> FollowingStore.Snapshot? {
        lock.withLock { primary[owner] }
    }

    private var reads: [String: CloudFollowingStorage.ProtectedRead] = [:]
    private var held: [String: FollowingStore.Snapshot] = [:]

    func isHeld(_ key: String) -> Bool {
        lock.withLock { held[key] != nil }
    }

    func hold(_ snapshot: FollowingStore.Snapshot?, for key: String) {
        lock.withLock { held[key] = snapshot }
    }

    func replace(_ values: [String: CloudFollowingStorage.ProtectedRead]) {
        lock.withLock { reads = values }
    }

    func resolve(_ account: CloudAccount) -> FollowingStore.Membership {
        if let list = accepted(account.publicKey) {
            let hidden = account.privateFollowingPubkeys
            return .init(.init(key: list.key, people: list.people.subtracting(hidden), silent: hidden, hashtags: list.hashtags))
        }
        let source = FollowingStore.Snapshot(account)
        let (accepted, read) = lock.withLock { (held[source.key], reads[source.key]) }
        if let accepted {
            // Display only. Never return a verified revision for a held row
            // or expose a newly private key while imports are incomplete.
            return .init(.init(key: source.key, people: accepted.people.subtracting(source.silent),
                               silent: source.silent, hashtags: accepted.hashtags))
        }
        guard account.followingPubkeys_ != nil, let read, read.matches(source) else { return .init(source) }
        return .init(source, verified: read)
    }
}

/// Verify existing revisions independently of writer enrollment and publication.
@MainActor
final class FollowingLiveComparison {
    typealias Storage = CloudFollowingStorage
    private var work: Task<Void, Never>?
    private var imports: AnyCancellable?
    private var saves: AnyCancellable?
    #if DEBUG
    private var sequence = 0
    private let diagnostics = CommandLine.arguments.contains("--following-live-compare")
        || CommandLine.arguments.contains("--following-protected-reads")
    #endif

    func schedule() {
        guard NSClassFromString("XCTestCase") == nil else { return }
        work?.cancel()
        let cache = FollowingReadCache.enabled ? FollowingReadCache.shared : nil
        cache?.replace([:])
        let provider = DataProvider.shared()
        guard !provider.databaseProblem else { return }
        let container = provider.container
        if imports == nil {
            // A grouped edit can finalize locally long after the original tap.
            saves = NotificationCenter.default.publisher(for: Storage.revisionSaved,
                                                         object: container.persistentStoreCoordinator)
                .sink { [weak self] _ in
                    Task { @MainActor in
                        self?.schedule()
                        FollowingGuardian.shared.followingStore.scheduleMigration()
                    }
                }
            imports = NotificationCenter.default.publisher(for: NSPersistentCloudKitContainer.eventChangedNotification,
                                                          object: container)
                .filter { notification in
                    let event = notification.userInfo?[NSPersistentCloudKitContainer.eventNotificationUserInfoKey]
                        as? NSPersistentCloudKitContainer.Event
                    return event?.type == .import
                }
                .sink { [weak self] notification in
                    let finished = (notification.userInfo?[NSPersistentCloudKitContainer.eventNotificationUserInfoKey]
                        as? NSPersistentCloudKitContainer.Event)?.endDate != nil
                    Task { @MainActor in
                        self?.schedule()
                        if finished { FollowingGuardian.shared.followingStore.scheduleMigration() }
                    }
                }
        }
        work = Task { [weak self] in
            do {
                // Normal operation is event driven. Only diagnostics need a second sample.
                var delays = [2]
                #if DEBUG
                if self?.diagnostics == true { delays.append(15) }
                #endif
                for seconds in delays {
                    try await Task.sleep(nanoseconds: UInt64(seconds) * 1_000_000_000)
                    guard self != nil else { return }
                    let report = try await Self.evaluate(directory: NSPersistentContainer.defaultDirectoryURL(),
                                                         container: container, cache: cache) {
                        let state = AccountsState.shared
                        guard !provider.databaseProblem, !provider.hasActiveCloudKitImport else { return nil }
                        return Storage.ReadInput(state.accounts, active: state.activeAccountPublicKey)
                    }
                    try Task.checkCancellation()
                    #if DEBUG
                    guard let self, diagnostics, let report else { continue }
                    sequence += 1
                    let state = AccountsState.shared
                    let active = state.accounts.first { !$0.isDeleted && $0.publicKey == state.activeAccountPublicKey }
                    let selected = cache != nil && active?.followingMembership.revisionID != nil
                    let store = FollowingGuardian.shared.followingStore
                    let owner = state.activeAccountPublicKey
                    let row = active.map { LegacyFollowingRow($0) }
                    let directory = NSPersistentContainer.defaultDirectoryURL()
                    let local = await Task.detached { try? FollowingRecoveryBuffer.savedHistory(owner: owner, directory: directory) }.value
                    var remote: FollowingRecoveryHistory?
                    var remoteErr = "-"
                    if let row {
                        do { remote = try await Storage.reviewHistory(owner: owner, row: row, in: container) }
                        catch { remoteErr = FollowingLiveComparison.holdCode(error) }
                    }
                    var startup = "-"
                    if row != nil {
                        switch try? await Storage.startup(owner: owner, event: nil, directory: directory, in: container) {
                        case .current: startup = "current"
                        case .conflict: startup = "conflict"
                        case .waiting: startup = "waiting"
                        case .membershipMismatch: startup = "mismatch"
                        case .localEdits: startup = "localEdits"
                        case .pendingReview: startup = "pendingReview"
                        case .none: startup = "none"
                        default: startup = "other"
                        }
                    }
                    let event = store.latest[owner] ?? store.heldLists[owner]
                    let history = "local=\((try? local?.current.revision.unpack().count) ?? -1) remote=\((try? remote?.current.revision.unpack().count) ?? -1) signed=\(remote?.current.publications?.last?.eventID == event?.id) missing=\(store.reviews[owner]?.pubkeys.count ?? 0)"
                    let counts = "display=\(active?.followingMembership.people.count ?? -1) row=\(active?.followingPubkeys.count ?? -1) applied=\(store.latest[owner]?.pTags().count ?? -1) held=\(store.heldLists[owner]?.pTags().count ?? -1) recovering=\(store.awaitingStartup(owner)) import=\(DataProvider.shared().hasActiveCloudKitImport) review=\(store.reviews[owner] != nil)"
                    let hold = store.holdReasons[owner] ?? (store.heldLists[owner] == nil ? "-" : "held")
                    let localFlags = "pending=\(local?.pending != nil) reviewHold=\(local?.review != nil) mirror=\(local?.mirrorIntent != nil) guard=\(local?.relayGuard != nil) bound=\(local?.relayGuard?.boundary != nil)"
                    let remoteParent = (try? remote?.earlier.last?.revision.unpack().count) ?? -1
                    let localParent = (try? local?.earlier.last?.revision.unpack().count) ?? -1
                    let rowMatch = event.map { event in active.map { FollowingStore.Snapshot($0).matches(event) } ?? false } ?? false
                    let ancestor = local.flatMap { saved in remote?.earlier.contains(where: { $0.revision == saved.current.revision }) } ?? false
                    let localPeople = try? local?.current.revision.unpack()
                    let remotePeople = try? remote?.current.revision.unpack()
                    let rowPeople = active?.followingPubkeys
                    let eventPeople = event.map { Set($0.pTags()) }
                    func delta(_ left: Set<String>?, _ right: Set<String>?) -> String {
                        guard let left, let right else { return "-/-" }
                        return "\(left.subtracting(right).count)/\(right.subtracting(left).count)"
                    }
                    let headCount = await Self.cloudCount(entity: "CloudFollowingList", owner: owner, in: container)
                    let revCount = await Self.cloudCount(entity: "CloudFollowingRevision", owner: owner, in: container)
                    let diffs = "dLR=\(delta(localPeople, remotePeople)) dRE=\(delta(rowPeople, eventPeople)) dLRow=\(delta(localPeople, rowPeople)) localPub=\(local?.current.publications?.count ?? -1) remotePub=\(remote?.current.publications?.count ?? -1) heads=\(headCount) revs=\(revCount)"
                    let gates = "hold=\(hold) rowMatch=\(rowMatch) ancestor=\(ancestor) localParent=\(localParent) remoteParent=\(remoteParent) remoteErr=\(remoteErr) startup=\(startup) \(diffs) \(localFlags)"
                    let message = "FollowingLive \(history) \(counts) \(gates) #\(sequence) activeMatched=\(report.activeMatched) protectedActive=\(selected) matched=\(report.matched) duplicates=\(report.duplicates) missingLegacy=\(report.missingLegacy) waiting=\(report.waiting) different=\(report.different) conflicts=\(report.conflicts) pending=\(report.pending) unreadable=\(report.unreadable)"
                    L.cloud.notice("\(message, privacy: .public)")
                    #if !targetEnvironment(macCatalyst)
                    await Self.saveDiagnostic(message)
                    #endif
                    #else
                    _ = report
                    #endif
                }
            } catch is CancellationError {
                return
            } catch {
                L.cloud.debug("Live following comparison unavailable.")
            }
        }
    }

    static func evaluate(directory: URL, container: NSPersistentContainer, cache: FollowingReadCache? = nil,
                         capture: @MainActor () -> Storage.ReadInput?) async throws -> Storage.ReadComparison? {
        cache?.replace([:])
        guard let before = capture(), !before.accounts.isEmpty else { return nil }
        let result = try await Storage.compareReads(before, directory: directory, in: container)
        try Task.checkCancellation()
        guard before == capture() else { return nil }
        cache?.replace(result.verified)
        return result.report
    }

    #if DEBUG
    private static func cloudCount(entity: String, owner: String, in container: NSPersistentContainer) async -> Int {
        let context = container.newBackgroundContext()
        return await context.perform {
            let request = NSFetchRequest<NSManagedObject>(entityName: entity)
            request.predicate = NSPredicate(format: "ownerPubkey == %@", owner)
            return (try? context.count(for: request)) ?? -1
        }
    }

    nonisolated static func holdCode(_ error: Error) -> String {
        if let failure = error as? FollowingMigration.Failure {
            switch failure {
            case .sourceChanged: return "sourceChanged"
            case .conflictingRows: return "conflictingRows"
            case .missingSource: return "missingSource"
            case .invalidRevision: return "invalidRevision"
            case .wrongAccount: return "wrongAccount"
            case .privacyConflict: return "privacyConflict"
            case .invalidKey: return "invalidKey"
            case .invalidHashtag: return "invalidHashtag"
            }
        }
        if error is FollowingRemovalPolicy.NeedsReview { return "wipeReview" }
        return "error"
    }

    // One aggregate result for retrieval with devicectl, even after detaching
    // the debugger. Never copy the app's general console or its database.
    private nonisolated static func saveDiagnostic(_ message: String) async {
        let file = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("FollowingLive.txt")
        let line = "\(Date().ISO8601Format()) \(message)\n"
        try? Data(line.utf8).write(to: file, options: .atomic)
    }
    #endif
}
