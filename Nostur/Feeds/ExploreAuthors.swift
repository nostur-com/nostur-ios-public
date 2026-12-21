import Combine
import Foundation
import CoreData
import NostrEssentials

struct ExploreAuthors {
    static let seeds = [EXPLORER_PUBKEY] + [
        "npub1n0sturny6w9zn2wwexju3m6asu7zh7jnv2jt2kx6tlmfhs7thq0qnflahe",
        "npub1995y964wmxl94crx3ksfley24szjr390skdd237ex9z7ttp5c9lqld8vtf",
        "npub1cgcwm56v5hyrrzl5ty4vq4kdud63n5u4czgycdl2r3jshzk55ufqe52ndy"
    ].compactMap { Keys.hex(npub: $0) }

    struct List {
        let timestamp: Int64
        let id: String
        let authors: Set<String>
    }

    private var lists: [String: List] = [:]
    private(set) var curated = Set<String>()

    func dueSeeds(now: Date, defaults: UserDefaults) -> [String] {
        Self.seeds.filter { seed in
            let last = defaults.object(forKey: "explore.seedRequest." + seed) as? Date ?? .distantPast
            return now.timeIntervalSince(last) >= (lists[seed] == nil ? 300 : 86400)
        }
    }

    @discardableResult
    mutating func update(_ list: List, from seed: String) -> Bool {
        guard Self.seeds.contains(seed) else { return false }
        if let old = lists[seed] {
            guard list.timestamp > old.timestamp ||
                    (list.timestamp == old.timestamp && list.id < old.id) else { return false }
        }
        lists[seed] = list
        curated = lists.values.reduce(into: Set<String>()) { $0.formUnion($1.authors) }
        return true
    }

    func resolve(account: String, following: Set<String>, blocked: Set<String>,
                 ranked: [String] = [], now: Date = .now, defaults: UserDefaults = .standard)
        -> (all: Set<String>, remote: Set<String>) {
        let excluded = following.union(blocked).union([account])
        let base = curated.subtracting(excluded)
        let key = "explore.discoveries." + account
        let saved = account.isEmpty ? [:] : defaults.dictionary(forKey: key) as? [String: Date] ?? [:]
        var recent = saved.filter { now.timeIntervalSince($0.value) < 30 * 86400 }
        if !account.isEmpty {
            for author in ranked.prefix(5) where !excluded.contains(author) && !curated.contains(author) {
                recent[author] = now
            }
            if recent.count > 500 {
                for entry in recent.sorted(by: { $0.value < $1.value }).prefix(recent.count - 500) {
                    recent[entry.key] = nil
                }
            }
            if saved != recent { defaults.set(recent, forKey: key) }
        }
        let additional = Set(recent.keys).subtracting(excluded)
        let all = base.union(additional)
        guard all.count > 2000 else { return (all, all) }
        // Keep discoveries in every request. Sample the larger seed union once per refresh.
        return (all, additional.union(base.subtracting(additional).shuffled().prefix(2000 - additional.count)))
    }
}

@MainActor
final class ExploreStartup {
    private var timer: Task<Void, Never>?
    private var started = false

    func schedule(after delay: UInt64 = 30_000_000_000, start: @escaping @MainActor () -> Void) {
        guard !started, timer == nil else { return }
        timer = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: delay) } catch { return }
            self?.begin(start)
        }
    }

    func begin(_ start: () -> Void) {
        guard !started else { return }
        started = true
        timer?.cancel()
        timer = nil
        start()
    }
}

private struct ExploreAudience: Sendable {
    let account: String
    let following: Set<String>
    let blocked: Set<String>
    let ranked: [String]

    @MainActor init(ranked: [String] = []) {
        account = AccountsState.shared.activeAccountPublicKey
        following = follows()
        blocked = blocks()
        self.ranked = ranked
    }
}

actor ExploreWorker {
    private var authors = ExploreAuthors()

    func loadCache() async {
        let context = DataProvider.shared().newTaskContext()
        let cached = await context.perform {
            ExploreAuthors.seeds.compactMap { seed -> (String, ExploreAuthors.List)? in
                let request = Event.fetchRequest()
                request.predicate = NSPredicate(format: "kind == 3 AND pubkey == %@", seed)
                request.sortDescriptors = [NSSortDescriptor(key: "created_at", ascending: false),
                                           NSSortDescriptor(key: "id", ascending: true)]
                request.fetchLimit = 1
                guard let event = try? context.fetch(request).first else { return nil }
                return (seed, .init(timestamp: event.created_at, id: event.id,
                                    authors: Set(event.pTags().filter(isValidPubkey))))
            }
        }
        for (seed, list) in cached { authors.update(list, from: seed) }
    }

    fileprivate func resolve(events: [NEvent], visits: [ExploreAudience], current: ExploreAudience,
                             previous: Set<String>) -> (all: Set<String>, remote: Set<String>)? {
        for event in events {
            let list = ExploreAuthors.List(timestamp: Int64(event.createdAt.timestamp), id: event.id,
                                           authors: Set(event.pTags().filter(isValidPubkey)))
            authors.update(list, from: event.publicKey)
        }
        for visit in visits {
            _ = authors.resolve(account: visit.account, following: visit.following,
                                blocked: visit.blocked, ranked: visit.ranked)
        }
        let result = authors.resolve(account: current.account, following: current.following, blocked: current.blocked)
        return result.all == previous ? nil : result
    }

    func dueSeeds() -> [String] {
        authors.dueSeeds(now: .now, defaults: .standard)
    }
}

@MainActor
final class ExploreDiscovery {
    static let shared = ExploreDiscovery()
    private let startup = ExploreStartup()
    private let worker = ExploreWorker()
    private var subscriptions = Set<AnyCancellable>()
    private var lastCheck = Date.distantPast
    private var ready = false
    private var pendingLists = [String: NEvent]()
    private var visits = [ExploreAudience]()
    private var processing = false
    private var needsUpdate = false
    private var refresh: Task<Void, Never>?

    func scheduleStartup() {
        startup.schedule { [weak self] in self?.start() }
    }

    func open() {
        startup.begin { start() }
        refreshIfNeeded()
    }

    private func start() {
        receiveNotification(.activeAccountChanged)
            .merge(with: receiveNotification(.followsChanged), receiveNotification(.blockListUpdated))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.publish() }
            .store(in: &subscriptions)

        receiveNotification(.firstConnection)
            .debounce(for: .seconds(1), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshIfNeeded() }
            .store(in: &subscriptions)

        Task(priority: .utility) {
            await worker.loadCache()
            ready = true
            refreshIfNeeded()
        }
    }

    func refreshIfNeeded() {
        guard ready, refresh == nil, Date().timeIntervalSince(lastCheck) >= 300 else { return }
        publish()
        refresh = Task(priority: .utility) {
            defer { refresh = nil }
            lastCheck = .now
            let due = await worker.dueSeeds()
            guard !due.isEmpty else { return }
            while Importer.shared.isImporting {
                do { try await Task.sleep(nanoseconds: 2_000_000_000) } catch { return }
            }
            guard ConnectionPool.shared.anyConnected else {
                lastCheck = .distantPast
                return
            }
            for seed in due { UserDefaults.standard.set(Date(), forKey: "explore.seedRequest." + seed) }
            req(RM.getAuthorContactsLists(pubkeys: due, limit: due.count))
        }
    }

    func receive(_ event: NEvent) {
        if let old = pendingLists[event.publicKey] {
            guard event.createdAt.timestamp > old.createdAt.timestamp ||
                    (event.createdAt.timestamp == old.createdAt.timestamp && event.id < old.id) else { return }
        }
        pendingLists[event.publicKey] = event
        publish()
    }

    func publish(ranked: [String] = []) {
        if !ranked.isEmpty { visits.append(ExploreAudience(ranked: ranked)) }
        guard ready else { return }
        needsUpdate = true
        guard !processing else { return }
        processing = true
        Task(priority: .utility) {
            defer { processing = false }
            // Serialize snapshots so account changes during a calculation supersede its result.
            while needsUpdate {
                needsUpdate = false
                let current = ExploreAudience()
                let events = Array(pendingLists.values)
                let pendingVisits = visits
                pendingLists.removeAll()
                visits.removeAll()
                let result = await worker.resolve(events: events, visits: pendingVisits, current: current,
                                                  previous: AppState.shared.rawExplorePubkeys)
                guard !needsUpdate, current.account == AccountsState.shared.activeAccountPublicKey,
                      let result else { continue }
                AppState.shared.remoteExplorePubkeys = result.remote
                AppState.shared.rawExplorePubkeys = result.all
            }
        }
    }
}
