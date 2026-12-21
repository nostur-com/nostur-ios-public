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
                self.hotPosts.removeAll { blocked.contains($0.pubkey) }
            }.store(in: &subscriptions)
        receiveNotification(.muteListUpdated)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] notification in
                guard let self, let muted = notification.object as? Set<String> else { return }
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

    @MainActor func invalidate() {
        work?.cancel()
        generation = UUID()
        work = nil
        speculative = false
        lastAttempt = nil
        snapshot = nil
        hasPreparedRanking = false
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
        start(visit: !resume)
    }

    @MainActor func reload() { start(force: true) }

    @MainActor func refresh() async {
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

    @MainActor private func start(preload: Bool = false, visit: Bool = false, force: Bool = false) {
        let active = AccountsState.shared.activeAccountPublicKey
        let current = Nostur.follows()
        if account != active || hours != ago || follows != current {
            invalidate()
            account = active
            hours = ago
            follows = current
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
            await self.update(visit: visit, force: force)
        }
        speculative = preload
    }

    @MainActor private var valid: Bool {
        !Task.isCancelled && account == AccountsState.shared.activeAccountPublicKey &&
            hours == ago && follows == Nostur.follows()
    }

    @MainActor private func update(visit: Bool, force: Bool) async {
        let start = Date()
        let current = follows
        let audience = await Task.detached(priority: .utility) { ForYouSnapshot.fingerprint(current) }.value
        guard valid else { return }
        if local, snapshot == nil {
            snapshot = ForYouSnapshot.read(account: account, hours: hours, audience: audience)
        }
        let cutoff = Int(start.timeIntervalSince1970) - hours * 3600
        if let saved = snapshot {
            if !speculative && (hotPosts.isEmpty || (visit && hasPreparedRanking)) {
                let ids = await ForYouRanking.eligibleIDs(saved.ids, since: cutoff, day: day)
                guard valid else { return }
                await show(ids)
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
        let candidates = Array(ranked.prefix(day == nil ? 75 : 500))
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
        let ids = await ForYouRanking.eligibleIDs(candidates, since: cutoff, day: day)
        guard valid, !ids.isEmpty else { return }
        if complete || snapshot == nil {
            let result = ForYouSnapshot(hours: hours, audience: audience, ids: ids,
                rankedAt: complete ? start : .distantPast, limited: limited,
                lastFullFetch: complete && !limited && current.count <= 2000 ? start : snapshot?.lastFullFetch)
            snapshot = result
            if local && complete { result.save(account: account) }
        } else { return }
        switch ForYouRanking.presentation(displayed: hotPosts.map(\.id), ranked: ids,
                                          speculative: speculative, explicit: force || !local) {
        case .show: await show(ids)
        case .prepare: hasPreparedRanking = true
        case .unchanged: hasPreparedRanking = false
        }
    }

    @MainActor private func show(_ ids: [String]) async {
        guard !ids.isEmpty else { return }
        // Let the first screen render before constructing the rest. Later
        // batches only append, so they cannot move the reader's current row.
        let batchSize = local && hotPosts.isEmpty ? 15 : ids.count
        var firstBatch = true
        for offset in stride(from: 0, to: ids.count, by: batchSize) {
            let rows = await ForYouRanking.rows(Array(ids.dropFirst(offset).prefix(batchSize)))
            guard valid else { return }
            let blocked = blocks()
            let visible = rows.filter { !blocked.contains($0.pubkey) }
            guard !visible.isEmpty else { continue }
            if firstBatch {
                firstBatch = false
                hasPreparedRanking = false
                hotPosts = visible
                if !speculative {
                    ExploreDiscovery.shared.publish(ranked: visible.prefix(5).map(\.pubkey))
                }
                state = .ready
                speedTest?.loadingBarViewState = .finalLoad
                prefetchedIds.removeAll()
                if let first = visible.first { prefetch(first) }
            } else {
                hotPosts.append(contentsOf: visible)
            }
        }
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
