import SwiftUI
import CoreData

/// The registry knows which rooms are occupied. Its event API also covers
/// announcements that haven't propagated to the user's usual Nostr relays.
actor HiveTalkDirectory {
    private let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        config.timeoutIntervalForResource = 10
        config.httpMaximumConnectionsPerHost = 4
        return URLSession(configuration: config)
    }()
    private var announcements = [NEvent]()
    private var lastFetch = Date.distantPast

    private func get<T: Decodable>(_ path: String, query: [URLQueryItem] = []) async throws -> T {
        var url = URLComponents(string: "https://relay.hivetalk.org/api/\(path)")!
        if !query.isEmpty { url.queryItems = query }
        guard let endpoint = url.url else { throw URLError(.badURL) }
        let (data, response) = try await session.data(from: endpoint)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return try JSONDecoder().decode(T.self, from: data)
    }

    private func events(_ kind: NEventKind, identifier: String? = nil) async -> [NEvent] {
        var query = [URLQueryItem(name: "kind", value: String(kind.id)), URLQueryItem(name: "limit", value: "100")]
        if let identifier { query.append(URLQueryItem(name: "identifier", value: identifier)) }
        let page: [NEvent] = (try? await get("events", query: query)) ?? []
        return page.filter { $0.kind == kind && (try? $0.verified(logInvalidID: false)) == true }
    }

    // Keep requests on the existing live subscriptions. Old spaces and
    // meetings may already be stored locally even after leaving the API page.
    private func localEvents() async -> [NEvent] {
        let context = DataProvider.shared().newTaskContext()
        return await context.perform {
            let request = Event.fetchRequest()
            request.predicate = NSPredicate(format: "kind IN {30312,30313} AND mostRecentId == nil")
            request.sortDescriptors = [NSSortDescriptor(key: "created_at", ascending: false)]
            request.fetchLimit = 300
            return ((try? context.fetch(request)) ?? []).map { $0.toNEvent() }
        }
    }

    private struct Registration: Decodable {
        let identifier: String
        let pubkey: String
        let status: String
    }

    private func registration(_ name: String) async -> Registration? {
        try? await get("room-info", query: [URLQueryItem(name: "room_name", value: name)])
    }

    func load(authors: Set<String>, force: Bool) async -> [HiveTalkActivity] {
        async let snapshot: [HiveTalkActivity.Occupancy]? = try? get("list-rooms")
        if force || Date().timeIntervalSince(lastFetch) >= 120 {
            async let rooms = events(.interactiveRoom)
            async let meetings = events(.roomMeeting)
            async let local = localEvents()
            let remote = await rooms + meetings
            let ids = Set(remote.map(\.id))
            let additional = await local.filter { !ids.contains($0.id) && (try? $0.verified(logInvalidID: false)) == true }
            announcements = remote + additional
            lastFetch = Date()
        }
        let occupied = (await snapshot ?? []).filter(\.occupied)
        var events = announcements.filter { authors.contains($0.publicKey) }

        // Old permanent rooms can be outside the latest page. Resolve those
        // by their immutable registry identifier, never by display name alone.
        let knownSpaces = events.filter { $0.kind == .interactiveRoom }
        let knownAddresses = Set(knownSpaces.map { "30312:\($0.publicKey):\($0.tagNamed("d") ?? "")" })
        let missingParents = Set(events.compactMap { event -> String? in
            guard event.kind == .roomMeeting, event.tagNamed("status") == "planned",
                  let start = event.tagNamed("starts").flatMap(Int.init), Double(start) > Date().timeIntervalSince1970,
                  let address = event.firstA(), !knownAddresses.contains(address),
                  address.hasPrefix("30312:\(event.publicKey):") else { return nil }
            return String(address.dropFirst("30312:\(event.publicKey):".count))
        })
        let knownNames = Set(announcements.filter { $0.kind == .interactiveRoom }.compactMap { $0.tagNamed("room") })
        let missing = occupied.filter { !knownNames.contains($0.name) }.prefix(12)
        await withTaskGroup(of: [NEvent].self) { group in
            for identifier in missingParents.sorted().prefix(8) {
                group.addTask { await self.events(.interactiveRoom, identifier: identifier) }
            }
            for active in missing {
                group.addTask {
                    guard let info = await self.registration(active.name), info.status == "open",
                          authors.contains(info.pubkey) else { return [] }
                    return await self.events(.interactiveRoom, identifier: info.identifier).filter { $0.publicKey == info.pubkey }
                }
            }
            for await extra in group { events += extra }
        }
        return HiveTalkActivity.resolve(events: events, occupancy: occupied, authors: authors, now: Date())
    }
}

@MainActor
final class HiveTalkDiscovery: ObservableObject {
    static let shared = HiveTalkDiscovery()
    @Published private(set) var activities = [HiveTalkActivity]()
    private let directory = HiveTalkDirectory()
    private var account: String?
    private var lastCheck = Date.distantPast
    private var pending: Task<Void, Never>?

    func refresh(force: Bool = false) async {
        guard HiveTalkAccess.current.enabled else { return }
        let key = AccountsState.shared.loggedInAccount?.pubkey
        if key != account {
            account = key
            activities = []
            lastCheck = .distantPast
            pending?.cancel()
            pending = nil
        }
        guard let key else { return }
        if let pending { await pending.value; return }
        guard force || Date().timeIntervalSince(lastCheck) >= 20 else { return }
        if Date().timeIntervalSince(lastCheck) > 45 { activities = [] }
        let authors = follows().union([key]).subtracting(blocks())
        let task = Task {
            let result = await directory.load(authors: authors, force: force)
            guard !Task.isCancelled else { return }
            pending = nil
            guard key == AccountsState.shared.loggedInAccount?.pubkey else { return }
            lastCheck = Date()
            let visible = result.filter { !blocks().contains($0.owner) }
            if activities != visible { activities = visible }
        }
        pending = task
        await task.value
    }
}

struct HiveTalkUpdates: ViewModifier {
    @Environment(\.scenePhase) private var phase
    @AppStorage(HiveTalkAccess.key) private var unlocked = false

    func body(content: Content) -> some View {
        content
            .task(id: phase == .active && (unlocked || HiveTalkAccess.current.enabled)) {
                guard phase == .active, HiveTalkAccess.current.enabled else { return }
                while !Task.isCancelled {
                    await HiveTalkDiscovery.shared.refresh()
                    try? await Task.sleep(nanoseconds: 25_000_000_000)
                }
            }
            .onReceive(receiveNotification(.activeAccountChanged)) { _ in
                Task { await HiveTalkDiscovery.shared.refresh() }
            }
            .onReceive(receiveNotification(.blockListUpdated)) { _ in
                Task { await HiveTalkDiscovery.shared.refresh(force: true) }
            }
    }
}
