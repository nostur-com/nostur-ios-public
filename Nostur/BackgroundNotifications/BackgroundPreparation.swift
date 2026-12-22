import CoreData
import NostrEssentials
import UIKit

/// Only immutable IDs leave the import context. A missing dependency never
/// advances feed progress or changes which notification was delivered.
struct BackgroundPostContext {
    let events: Set<String>
    let profiles: Set<String>
    let ready: Int
    let postIDs: [String]
    var total: Int { postIDs.count }

    static func inspect(_ posts: [Event], blocked: Set<String>, context: NSManagedObjectContext) -> Self {
        let rows = posts.prefix(20).filter { !blocked.contains($0.pubkey) && !$0.isMutedByWords }
        let dependencies = rows.map { post in
            [post.firstQuoteId, post.replyToId, post.replyToRootId, post.fastQs.first?.1]
                .compactMap { $0 }.filter(isValidPubkey)
        }
        let references = Set(dependencies.joined())
        let existing = Event.fetchEvents(references, context: context)
        let missing = references.subtracting(existing.map(\.id))
        let authors = rows.map(\.pubkey) + existing.map(\.pubkey)
        let mentions = rows.flatMap { $0.fastPs.prefix(3).map { $0.1 } }
        let keys = (authors + mentions).filter { isValidPubkey($0) && !blocked.contains($0) }
        let known = Set(Contact.fetchByPubkeys(Set(keys), context: context)
            .filter { $0.metadata_created_at > 0 }.map(\.pubkey))
        let ready = rows.indices.filter { known.contains(rows[$0].pubkey) && missing.isDisjoint(with: dependencies[$0]) }
        return Self(events: limited(dependencies.joined().filter(missing.contains), count: 30),
                    profiles: limited(keys.filter { !known.contains($0) }, count: 24),
                    ready: ready.count, postIDs: rows.map(\.id))
    }

    private static func limited(_ values: [String], count: Int) -> Set<String> {
        var ids = Set<String>()
        for value in values {
            ids.insert(value)
            if ids.count == count { break }
        }
        return ids
    }

    var filters: [Filters] {
        var result: [Filters] = []
        if !events.isEmpty { result.append(Filters(ids: events, limit: events.count)) }
        if !profiles.isEmpty { result.append(Filters(authors: profiles, kinds: [0], limit: profiles.count)) }
        return result
    }
}

struct BackgroundPreparation {
    let account: String
    let follows: Set<String>
    let relays: Set<RelayData>
    let plan: BackgroundFeedRefresh?
    let mentions: [String]

    @MainActor static func forYouEnabled(account: String, defaults: UserDefaults = .standard) -> Bool {
        UIDevice.current.userInterfaceIdiom == .phone && !account.isEmpty && account != EXPLORER_PUBKEY &&
        defaults.object(forKey: "enable_hot_feed") as? Bool != false &&
        ForYouUsage.recent(account: account, defaults: defaults)
    }

    @MainActor static func allowed(account: String) -> Bool {
        UIDevice.current.userInterfaceIdiom == .phone && !Task.isCancelled &&
        UIApplication.shared.applicationState == .background &&
        account == AccountsState.shared.activeAccountPublicKey && !SettingsStore.shared.lowDataMode &&
        !ProcessInfo.processInfo.isLowPowerModeEnabled && vpnGuardOK()
    }

    @MainActor private var current: Bool {
        Self.allowed(account: account) && (plan == nil || BackgroundFeedRefresh.pending(account: account) == plan)
    }

    @MainActor func run() async {
        guard current, (1...2).contains(relays.count) else { return }
        // Notification checks have priority. Bound everything remaining, even
        // if a relay never sends EOSE or the system foregrounds us mid-request.
        await withTaskGroup(of: Void.self) { group in
            group.addTask { try? await Task.sleep(nanoseconds: 15_000_000_000) }
            group.addTask {
                for await _ in NotificationCenter.default.notifications(named: UIApplication.willEnterForegroundNotification) { break }
            }
            group.addTask(priority: .utility) { await prepare() }
            await group.next()
            group.cancelAll()
        }
    }

    private func inspect(authors: Set<String>, until: Int) async -> BackgroundPostContext? {
        let context = bg()
        return await context.perform { [plan, mentions] in
            guard let blocked = try? CloudBlocked.fetchBlockedPubkeys(context: context) else { return nil }
            var posts = Event.fetchEvents(mentions, context: context)
            if let plan, !authors.isEmpty {
                posts += BackgroundAvatarPrefetch.upcoming(plan: plan, authors: authors, until: until, context: context)
            }
            var seen = Set<String>()
            return BackgroundPostContext.inspect(posts.filter { seen.insert($0.id).inserted }, blocked: blocked, context: context)
        }
    }

    @MainActor private func prepare() async {
        guard current else { return }
        let until = Int(Date().timeIntervalSince1970)
        var authors = follows
        if let plan {
            if plan.list != nil { authors = await plan.listAuthors(in: DataProvider.shared().newTaskContext()) ?? [] }
            if current, !authors.isEmpty { await plan.run(authors: authors, relays: relays) }
        }
        guard current else { return }
        if plan != nil || !mentions.isEmpty, let context = await inspect(authors: authors, until: until), current {
            if !context.filters.isEmpty {
                _ = await ForYouRelay.fetch(context.filters, account: account, relays: relays, background: true)
                guard current else { return }
                await saveImports()
            }
            #if DEBUG
            if current, let after = await inspect(authors: authors, until: until) {
                RefreshDiagnostics.recordContext(before: context, after: after)
            }
            #endif
        }
        guard current else { return }
        async let ranking: Void = prepareForYou()
        if let plan, !authors.isEmpty {
            await BackgroundAvatarPrefetch.run(plan: plan, authors: authors, follows: follows, until: until)
        }
        await ranking
    }

    private func saveImports() async {
        await withCheckedContinuation { continuation in
            DataProvider.shared().saveToDiskNow(.bgContext) { continuation.resume() }
        }
    }

    @MainActor private func prepareForYou() async {
        guard current, Self.forYouEnabled(account: account), !follows.isEmpty else { return }
        let audience = follows.union([account])
        let fingerprint = await Task.detached(priority: .utility) { ForYouSnapshot.fingerprint(audience) }.value
        let now = Date()
        let hours = (UserDefaults.standard.object(forKey: "feed_hot_ago") as? Int) ?? 12
        guard [2,4,8,12,24,48].contains(hours) else { return }
        let previous = ForYouSnapshot.read(account: account, hours: hours, audience: fingerprint)
        guard current, previous?.isFresh(at: now, preloading: true) != true else { return }
        let filter = Filters(authors: Set(audience.prefix(2000)), kinds: [6,16,7],
            since: ForYouSnapshot.since(hours: hours, lastFullFetch: previous?.lastFullFetch, now: now),
            limit: 250 / relays.count)
        guard await ForYouRelay.fetch([filter], account: account, relays: relays, background: true), current else { return }
        // Ranking uses a separate context so it cannot queue behind foreground
        // navigation. Make this batch visible to it before the query.
        await saveImports()
        guard current else { return }
        let cutoff = Int(now.timeIntervalSince1970) - hours * 3600
        let ranked = await ForYouRanking.rankedIDs(follows: audience, since: cutoff, day: nil, background: true)
        guard current, !ranked.isEmpty else { return }
        let viewed = ForYouHistory(account: account).viewed()
        let candidates = ForYouRanking.refreshCandidates(ranked, viewed: viewed)
        guard !candidates.isEmpty else { return }
        let context = bg()
        let missing = await context.perform {
            let known = Set(Event.fetchEvents(candidates, context: context).map(\.id))
            return Set(candidates.lazy.filter { !known.contains($0) && isValidPubkey($0) }.prefix(30))
        }
        if current, !missing.isEmpty {
            _ = await ForYouRelay.fetch([Filters(ids: missing, limit: missing.count)], account: account, relays: relays, background: true)
        }
        guard current else { return }
        await saveImports()
        let ids = await ForYouRanking.eligibleIDs(candidates, since: cutoff, day: nil)
        guard current, !ids.isEmpty, Self.forYouEnabled(account: account),
              ForYouSnapshot.read(account: account, hours: hours, audience: fingerprint) == previous else { return }
        ForYouSnapshot.backgroundPage(hours: hours, audience: fingerprint, ids: ids, now: now, previous: previous)
            .save(account: account)
    }
}
