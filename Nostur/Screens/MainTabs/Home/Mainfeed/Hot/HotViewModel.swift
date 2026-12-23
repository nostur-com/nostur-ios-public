//
//  HotViewModel.swift
//  Nostur
//
//  Created by Fabian Lachman on 07/09/2023.
//

import SwiftUI
import NostrEssentials
import Combine

typealias PostID = String
typealias RecommendedBy = Set
typealias Pubkey = String


class HotViewModel: ObservableObject {
    enum FeedState { case initializing, loading, fetchingFromFollows, ready, timeout }
    @Published private(set) var state: FeedState = .initializing
    @Published private(set) var hotPosts: [NRPost] = []
    @Published private(set) var refreshing = false
    enum ButtonFeedback: Equatable { case checking, unchanged }
    @Published private(set) var buttonFeedback: ButtonFeedback?
    @Published private(set) var refreshID = UUID()
    private var history: ForYouHistory?
    private var preparedRows: [NRPost] = []
    private var preparationVersion = UUID()
    @Published private(set) var hasPreparedRanking = false
    @AppStorage("feed_hot_ago") var ago: Int = 12

    let day: Range<Int>?
    private var speedTest: NXSpeedTest?
    private var subscriptions = Set<AnyCancellable>()
    private var prefetchedIds = Set<String>()
    private var account = ""
    private var hours = 0
    private var follows = Set<String>()
    private var snapshot: ForYouSnapshot?
    private var work: Task<Void, Never>?
    private var speculative = false
    private var lastAttempt: Date?
    private var generation = UUID()

    init(day: Range<Int>? = nil) {
        self.day = day
        receiveNotification(.blockListUpdated)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] notification in
                guard let self, let blocked = notification.object as? Set<String> else { return }
                self.discardPrepared()
                self.hotPosts.removeAll { blocked.contains($0.pubkey) }
            }.store(in: &subscriptions)
        receiveNotification(.muteListUpdated)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] notification in
                guard let self, let muted = notification.object as? Set<String> else { return }
                self.discardPrepared()
                for post in self.hotPosts {
                    post.muted = muted.contains(post.id) || muted.contains(post.replyToRootId ?? "!")
                        || (post.isRepost && muted.contains(post.firstQuoteId ?? "!"))
                }
                self.objectWillChange.send()
            }.store(in: &subscriptions)
        receiveNotification(.mutedWordsChanged)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] notification in
                let update = notification.object as? [String]
                Task { @MainActor in
                    guard let self else { return }
                    self.discardPrepared()
                    let words = update ?? AppState.shared.bgAppState.mutedWords
                    self.hotPosts.removeAll { !notMutedWords(in: $0.plainText, mutedWords: words) }
                    if words.isEmpty, self.state == .ready, !self.speculative {
                        self.lastAttempt = nil
                        self.snapshot = nil
                        if !self.local || UserDefaults.standard.string(forKey: "selected_subtab") == "Hot" {
                            self.reload()
                        }
                    }
                }
            }.store(in: &subscriptions)
    }

    deinit { work?.cancel() }

    static func dayPredicate(_ day: Range<Int>) -> NSPredicate {
        NSPredicate(format: "created_at >= %lld AND created_at < %lld", Int64(day.lowerBound), Int64(day.upperBound))
    }

    @MainActor private var local: Bool { day == nil && UIDevice.current.userInterfaceIdiom == .phone }
    /// Phone For You and the Mac column remember posts that actually stayed on screen.
    @MainActor private var remembersViews: Bool { local || (IS_CATALYST && day == nil) }

    @MainActor func recordViewed(_ ids: Set<String>) {
        guard remembersViews, !ids.isEmpty, !refreshing, account == AccountsState.shared.activeAccountPublicKey else { return }
        if history == nil { history = ForYouHistory(account: account) }
        history?.record(ids.intersection(hotPosts.map(\.id)))
        recheckPrepared()
    }

    @MainActor func invalidate() {
        work?.cancel()
        generation = UUID()
        work = nil
        speculative = false
        lastAttempt = nil
        snapshot = nil
        discardPrepared()
        prefetchedIds.removeAll()
        hotPosts = []
        state = .initializing
    }

    @MainActor func stopPreload() {
        guard speculative else { return }
        work?.cancel()
        work = nil
        speculative = false
        generation = UUID()
    }

    @MainActor func preloadIfUseful() {
        let active = AccountsState.shared.activeAccountPublicKey
        guard local, work == nil, ForYouUsage.recent(account: active),
              !SettingsStore.shared.lowDataMode, !ProcessInfo.processInfo.isLowPowerModeEnabled,
              !AppState.shared.appIsInBackground, ConnectionPool.shared.anyConnected,
              !Importer.shared.isImporting, vpnGuardOK(),
              Date().timeIntervalSince(lastAttempt ?? .distantPast) >= 600 else { return }
        start(preload: true)
    }

    @MainActor func load(speedTest: NXSpeedTest, resume: Bool = false) {
        self.speedTest = speedTest
        if local { recheckPrepared() }
        start(visit: !resume && !local)
    }

    @MainActor func reload() { start(force: true) }

    private var explicitRequest: UUID?
    private var applyingRefresh = false

    @MainActor func cancelRefresh() {
        buttonFeedback = nil
        guard explicitRequest != nil else { return }
        explicitRequest = nil
        refreshing = false
        if applyingRefresh {
            work?.cancel()
            work = nil
            generation = UUID()
            applyingRefresh = false
        }
    }

    @MainActor func refresh(fromButton: Bool = false) async {
        if remembersViews {
            guard !refreshing else { return }
            buttonFeedback = nil
            if consumePreparedRefresh() { return }
            // The page can expire between drawing the button and receiving the tap.
            // Keep the tap alive through the same cancellable path as a pull.
            if fromButton { buttonFeedback = .checking }
            let request = UUID()
            explicitRequest = request
            refreshing = true
            defer {
                if explicitRequest == request {
                    explicitRequest = nil
                    if buttonFeedback == .checking { buttonFeedback = nil }
                    refreshing = false
                    applyingRefresh = false
                }
            }
            let active = account
            await work?.value
            guard explicitRequest == request, active == AccountsState.shared.activeAccountPublicKey,
                  !Task.isCancelled else { return }
            if consumePreparedRefresh() { return }
            applyingRefresh = true
            let previous = refreshID
            start(force: true, explicit: true)
            await work?.value
            // The Mac toolbar has no pull-to-refresh ending, so say when nothing changed.
            if (fromButton || IS_CATALYST), explicitRequest == request, active == account,
               !Task.isCancelled, previous == refreshID, fromButton || !hotPosts.isEmpty {
                buttonFeedback = .unchanged
            }
            return
        }
        if let work {
            await work.value
            guard hasPreparedRanking else { return }
        }
        if hasPreparedRanking {
            start(visit: true)
        } else {
            start(force: true)
        }
        await work?.value
    }

    @MainActor private func start(preload: Bool = false, visit: Bool = false, force: Bool = false, explicit: Bool = false) {
        let active = AccountsState.shared.activeAccountPublicKey
        let current = Nostur.follows()
        if account != active || hours != ago || follows != current {
            invalidate()
            account = active
            hours = ago
            follows = current
            history = nil
        }
        if remembersViews, history == nil, !active.isEmpty {
            history = ForYouHistory(account: active)
        }
        guard !active.isEmpty, !current.isEmpty else {
            if !preload { state = .timeout }
            return
        }
        if !preload {
            speculative = false
            if hotPosts.isEmpty {
                state = .fetchingFromFollows
                speedTest?.start()
            }
        }
        guard work == nil else { return }
        let token = UUID()
        generation = token
        work = Task(priority: preload ? .utility : .userInitiated) { @MainActor [weak self] in
            guard let self, self.generation == token else { return }
            defer {
                if self.generation == token {
                    self.work = nil
                    if !self.speculative {
                        self.state = self.hotPosts.isEmpty ? .timeout : .ready
                        self.speedTest?.loadingBarViewState = self.hotPosts.isEmpty ? .timeout : .finalLoad
                    }
                    self.speculative = false
                }
            }
            await self.update(visit: visit, force: force, explicit: explicit)
        }
        speculative = preload
    }

    @MainActor private var valid: Bool {
        !Task.isCancelled && account == AccountsState.shared.activeAccountPublicKey &&
            hours == ago && follows == Nostur.follows()
    }

    @MainActor private func update(visit: Bool, force: Bool, explicit: Bool) async {
        let start = Date()
        let current = follows
        let audience = await Task.detached(priority: .utility) { ForYouSnapshot.fingerprint(current) }.value
        guard valid else { return }
        let cutoff = Int(start.timeIntervalSince1970) - hours * 3600
        // A background refresh can finish while this model remains alive.
        // Prepare its rows without replacing the list the user left on screen.
        if local, !explicit, !force,
           let saved = ForYouSnapshot.read(account: account, hours: hours, audience: audience),
           snapshot == nil || saved.rankedAt > (snapshot?.rankedAt ?? .distantPast) {
            snapshot = saved
            discardPrepared()
            if !hotPosts.isEmpty, saved.isFresh(at: start, preloading: true) {
                let eligible = await ForYouRanking.eligibleIDs(saved.ids, since: cutoff, day: day)
                await prepare(eligible)
                guard valid else { return }
            }
        }
        if !explicit, let saved = snapshot {
            if !speculative && (hotPosts.isEmpty || (visit && hasPreparedRanking)) {
                let ids = await ForYouRanking.eligibleIDs(saved.displayed ?? saved.ids, since: cutoff, day: day)
                guard valid else { return }
                await show(ids)
                if valid, local, saved.displayed != nil, saved.isFresh(at: start, preloading: true) {
                    let eligible = await ForYouRanking.eligibleIDs(saved.ids, since: cutoff, day: day)
                    guard valid else { return }
                    // If the entire old page expired, there is no position to preserve.
                    if hotPosts.isEmpty { await show(eligible) }
                    else { await prepare(eligible) }
                }
            }
            guard valid else { return }
            if !force && saved.isFresh(at: start, preloading: speculative) && (!hotPosts.isEmpty || speculative) { return }
        }
        let limited = speculative
        let relays: Set<RelayData> = limited ? await ForYouRelay.preloadTargets(account: account) : []
        guard valid, !limited || !relays.isEmpty else { return }
        lastAttempt = start
        let since = ForYouSnapshot.since(hours: hours, lastFullFetch: snapshot?.lastFullFetch, now: start)
        let authors = current.count > 2000 ? Set(current.shuffled().prefix(2000)) : current
        let interactions = Filters(authors: authors, kinds: [6, 16, 7],
                                   since: day?.lowerBound ?? since, until: day.map { $0.upperBound - 1 },
                                   limit: limited ? 250 : 9999)
        let received = await ForYouRelay.fetch(interactions, account: account, relays: relays)
        guard valid else { return }
        // Always recompute the full rolling window, including expiry of old votes.
        let ranked = await ForYouRanking.rankedIDs(follows: current, since: cutoff, day: day)
        guard valid, !ranked.isEmpty else { return }
        let viewed = history?.viewed() ?? []
        // Prepare the same unseen window a pull would request without replacing the live list.
        let preparing = local && !force && !hotPosts.isEmpty
        let candidates = explicit || preparing ? ForYouRanking.refreshCandidates(ranked, viewed: viewed)
            : Array(ranked.prefix(day == nil ? 75 : 500))
        let missing = await bg().perform {
            Set(candidates.lazy.filter { Importer.shared.existingIds[$0] == nil }.prefix(limited ? 30 : 500))
        }
        guard valid else { return }
        var complete = received
        if !missing.isEmpty {
            let filter = Filters(ids: missing, since: day?.lowerBound, until: day.map { $0.upperBound - 1 }, limit: missing.count)
            let fetched = await ForYouRelay.fetch(filter, account: account, relays: relays)
            complete = complete && fetched
        }
        guard valid else { return }
        var ids = await ForYouRanking.eligibleIDs(candidates, since: cutoff, day: day)
        var exhausted = false
        if explicit, ids.isEmpty, !viewed.isEmpty, valid {
            // Search further down the local ranking before starting another cycle.
            let rest = ranked.filter { !viewed.contains($0) }.dropFirst(candidates.count)
            for offset in stride(from: 0, to: rest.count, by: 250) {
                guard valid else { return }
                ids = await ForYouRanking.eligibleIDs(Array(rest.dropFirst(offset).prefix(250)), since: cutoff, day: day)
                if !ids.isEmpty { break }
            }
            if ids.isEmpty && complete {
                ids = await ForYouRanking.eligibleIDs(Array(ranked.prefix(75)), since: cutoff, day: day)
                exhausted = !ids.isEmpty
            }
        }
        guard valid, !ids.isEmpty else { return }
        if complete || snapshot == nil || explicit {
            var result = ForYouSnapshot(hours: hours, audience: audience, ids: ids,
                rankedAt: complete ? start : .distantPast, limited: limited,
                lastFullFetch: complete && !limited && current.count <= 2000 ? start : snapshot?.lastFullFetch)
            if local && !explicit && !force {
                result.displayed = hotPosts.isEmpty ? snapshot?.displayed : hotPosts.map(\.id)
            }
            if explicit {
                if buttonFeedback == .checking && ids.first == hotPosts.first?.id { return }
                await show(ids, explicit: true)
                guard valid, hotPosts.map(\.id) == ids else { return }
                if exhausted { history?.reset() }
                snapshot = result
                if local { result.save(account: account) }
                return
            }
            discardPrepared()
            snapshot = result
            if local && complete { result.save(account: account) }
        } else { return }
        switch ForYouRanking.presentation(displayed: hotPosts.map(\.id), ranked: ids,
                                          speculative: speculative, explicit: force || !local) {
        case .show: await show(ids)
        case .prepare:
            await prepare(ids)
        case .unchanged: discardPrepared()
        }
    }

    private func discardPrepared() {
        preparationVersion = UUID()
        preparedRows.removeAll()
        if hasPreparedRanking { hasPreparedRanking = false }
    }

    @MainActor private func prepare(_ ids: [String]) async {
        guard valid, local, !hotPosts.isEmpty else { return }
        let next = ForYouRanking.refreshCandidates(ids, viewed: history?.viewed() ?? [])
        guard !next.isEmpty else { return }
        let version = preparationVersion
        // Reuse live models for overlapping posts. Build only the missing rows in
        // small batches so opening another post can still use the background context.
        var models = Dictionary(hotPosts.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let missing = next.filter { models[$0] == nil }
        for offset in stride(from: 0, to: missing.count, by: 15) {
            let rows = await ForYouRanking.rows(Array(missing.dropFirst(offset).prefix(15)))
            guard valid, version == preparationVersion else { return }
            for row in rows { models[row.id] = row }
        }
        preparedRows = next.compactMap { models[$0] }
        recheckPrepared()
    }

    // Keep an otherwise ready page when its first post matches. Once the reader
    // actually views that post, the next unseen row can become the new first row.
    @MainActor private func recheckPrepared() {
        guard !preparedRows.isEmpty || hasPreparedRanking else { return }
        let available = valid && snapshot != nil && !readyRows().isEmpty
        if available != hasPreparedRanking { hasPreparedRanking = available }
    }

    @MainActor func clearRefreshNotice() {
        if buttonFeedback == .unchanged { buttonFeedback = nil }
    }

    @MainActor private func readyRows() -> [NRPost] {
        let blocked = blocks()
        let cutoff = Date().addingTimeInterval(-Double(hours * 3600))
        let rows = preparedRows.filter { $0.createdAt > cutoff && !blocked.contains($0.pubkey) }
        let ids = Set(ForYouRanking.readyIDs(rows.map(\.id), displayed: hotPosts.map(\.id),
                                             viewed: history?.viewed() ?? []))
        return rows.filter { ids.contains($0.id) }
    }

    // Consume ready models without waiting on Core Data or relays.
    @MainActor private func consumePreparedRefresh() -> Bool {
        guard hasPreparedRanking else { return false }
        guard valid, var saved = snapshot else {
            discardPrepared()
            return false
        }
        let rows = readyRows()
        guard !rows.isEmpty else {
            discardPrepared()
            return false
        }
        work?.cancel()
        generation = UUID()
        work = nil
        speculative = false
        saved.ids = rows.map(\.id)
        saved.displayed = nil
        snapshot = saved
        replaceRows(rows, explicit: true)
        saved.save(account: account)
        return true
    }

    @MainActor private func show(_ ids: [String], explicit: Bool = false) async {
        guard !ids.isEmpty else { return }
        // Let the first screen render before constructing the rest. Later
        // batches only append, so they cannot move the reader's current row.
        let batchSize = local && hotPosts.isEmpty && !explicit ? 15 : ids.count
        var firstBatch = true
        for offset in stride(from: 0, to: ids.count, by: batchSize) {
            let rows = await ForYouRanking.rows(Array(ids.dropFirst(offset).prefix(batchSize)))
            guard valid else { return }
            let blocked = blocks()
            let visible = rows.filter { !blocked.contains($0.pubkey) }
            guard !visible.isEmpty else { continue }
            if firstBatch {
                firstBatch = false
                replaceRows(visible, explicit: explicit)
            } else {
                hotPosts.append(contentsOf: visible)
            }
        }
    }

    @MainActor private func replaceRows(_ visible: [NRPost], explicit: Bool) {
        discardPrepared()
        if explicit {
            guard visible.map(\.id) != hotPosts.map(\.id) else { return }
            // Replace the list once at the top, only for a user-requested ranking.
            refreshID = UUID()
        }
        hotPosts = visible
        if !speculative {
            ExploreDiscovery.shared.publish(ranked: visible.prefix(5).map(\.pubkey))
        }
        state = .ready
        speedTest?.loadingBarViewState = .finalLoad
        prefetchedIds.removeAll()
        if let first = visible.first { prefetch(first) }
    }

    public func prefetch(_ post:NRPost) {
        guard SettingsStore.shared.fetchCounts && SettingsStore.shared.rowFooterEnabled else { return }
        guard !self.prefetchedIds.contains(post.id) else { return }
        guard let index = self.hotPosts.firstIndex(of: post) else { return }
        guard index % 5 == 0 else { return }

        let nextIds = self.hotPosts.dropFirst(max(0,index - 1)).prefix(5).map { $0.id }
        guard !nextIds.isEmpty else { return }
#if DEBUG
        L.fetching.debug("🔢 Fetching counts for \(nextIds.count) posts")
#endif
        fetchStuffForLastAddedNotes(ids: nextIds)
        self.prefetchedIds = self.prefetchedIds.union(Set(nextIds))
    }

}
