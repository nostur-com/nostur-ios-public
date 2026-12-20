import CoreData
import NavigationBackport
import NostrEssentials
import Nuke
import SwiftUI

@MainActor
enum OpeningReplay {
    nonisolated static let enabled = ProcessInfo.processInfo.arguments.contains("-benchmarkOpening")
    static var target: String?
    static var appeared: Double?

    static func detail(_ id: String) {
        if target == id && appeared == nil { appeared = CACurrentMediaTime() }
    }
}

struct OpeningScreen: View {
    @State private var path = NBNavigationPath()
    @State private var account: LoggedInAccount?
    @State private var mounted = false
    @StateObject private var playback = VideoPostPlaybackCoordinator()

    var body: some View {
        ZStack {
            if let account {
                AppEnvironment(la: account) {
                    HomeNavigationStack(path: $path, usesNativeNavigation: true) {
                        Text("Preparing opening…").onAppear { mounted = true }
                    }
                }
                .environmentObject(Themes.default)
                .environmentObject(playback)
                .environmentObject(ConnectionPool.shared)
                .environmentObject(ExchangeRateModel.shared)
                .environment(\.managedObjectContext, viewContext())
            } else { ProgressView() }
        }
        .task {
            do { try await play() }
            catch { AutonomousRun.fail(error) }
        }
    }

    @MainActor private func play() async throws {
        UIApplication.shared.isIdleTimerDisabled = true
        let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("Opening.zip")
        let digest = try await Task.detached { try SnapshotFiles.digest(url) }.value
        guard ProcessInfo.processInfo.arguments.last == digest else { throw "Recording checksum mismatch" }
        let files = SnapshotFiles(base: FeedBenchmark.storeDirectory.appendingPathComponent("Opening"))
        let record = try await files.openZIP(url)
        let snapshot = try await files.load(record)
        guard let trace = snapshot.opening else { throw "Expected a recorded opening" }
        UserDefaults.standard.set(trace.animatedProfiles, forKey: SettingsStore.Keys.animatedPFPenabled)
        let folder = await files.mediaFolder(record)
        let fixture = try await Task.detached { try OpeningFixture(snapshot, trace, folder) }.value
        let context = viewContext()
        let reader = CloudAccount(context: context)
        reader.publicKey = try Keys(privateKeyHex: String(repeating: "1", count: 64)).publicKeyHex
        reader.createdAt = Date()
        reader.name = "Benchmark"
        reader.followingPubkeys = fixture.authors
        try context.save()
        let post = try await fixture.prepare(snapshot)
        AccountsState.shared.changeAccount(reader)
        _ = Importer.shared
        _ = MessageParser.shared
        account = AccountsState.shared.loggedInAccount
        let run = AutonomousRun()
        try await run.wait("mount") { mounted && UIApplication.shared.applicationState == .active }
        try await Task.sleep(nanoseconds: 300_000_000)
        OpeningReplay.target = snapshot.root.id
        run.phase = "opening"
        run.start()
        defer { run.stop() }
        let origin = run.origin
        let replay = Task.detached(priority: .userInitiated) { try await fixture.deliver(origin) }
        if let post { path.append(post) }
        else { path.append(try await OpeningLookup.resolve(snapshot.root.id)) }
        let late = try await replay.value
        try await Task.sleep(nanoseconds: 500_000_000)
        guard let appeared = OpeningReplay.appeared else { throw "Post detail never appeared" }
        run.stop()
        let count = try await fixture.imported()
        guard fixture.incoming.isEmpty || count > 0 else { throw "No new post events imported" }
        try run.finishOpening(trace: trace, latency: appeared - origin, imported: count,
                              expected: fixture.incoming.count, late: late, media: snapshot.media.count)
    }
}

struct OpeningFixture {
    struct Frame {
        let time: Int
        let text: String
        let relay: RelayConnection
    }
    let frames: [Frame]
    let initial: [NEvent]
    let incoming: Set<String>
    let authors: Set<String>
    let duration: Int

    init(_ snapshot: PostSnapshot, _ trace: OpeningTrace, _ folder: URL) throws {
        let posts = [snapshot.root] + snapshot.embedded + snapshot.interactions
        let profiles = snapshot.profiles.values.compactMap(\.metadata) + trace.extraProfiles
        let events = Dictionary(uniqueKeysWithValues: (posts + profiles).map { ($0.id, $0) })
        let seed = Set(trace.seed)
        authors = Set(posts.map(\.pubkey))
        duration = trace.duration
        incoming = Set(posts.map(\.id)).subtracting(seed)
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        initial = try (profiles + posts).filter { seed.contains($0.id) }.map {
            try decoder.decode(NEvent.self, from: encoder.encode($0))
        }
        var clients = [Int: RelayConnection]()
        var scheduled = [Frame]()
        let queue = DispatchQueue(label: "nostur.opening.replay")
        for (index, request) in trace.requests.enumerated() {
            if clients[request.source] == nil {
                clients[request.source] = RelayConnection(RelayData.new(url: "wss://source-\(request.source).invalid"), queue: queue)
            }
            if let time = request.ended, let terminal = request.terminal, terminal == "EOSE" || terminal == "CLOSED" {
                let reason = terminal == "CLOSED" ? ",\"closed\"" : ""
                scheduled.append(Frame(time: time, text: "[\"\(terminal)\",\"DETAIL-\(index)\"\(reason)]", relay: clients[request.source]!))
            }
        }
        var wire = [String: String]()
        var budget = 96 * 1024 * 1024
        for arrival in trace.arrivals {
            guard let event = events[arrival.event] else { throw SnapshotError.invalid }
            if wire[event.id] == nil { wire[event.id] = String(decoding: try encoder.encode(event), as: UTF8.self) }
            let json = wire[event.id]!
            budget -= json.utf8.count
            guard budget >= 0 else { throw SnapshotError.tooLarge }
            let relay = clients[trace.requests[arrival.request].source]!
            scheduled.append(Frame(time: arrival.time, text: "[\"EVENT\",\"DETAIL-\(arrival.request)\",\(json)]", relay: relay))
        }
        // Preserve the wire order within each millisecond. An EOSE sharing
        // a timestamp with its last event must follow that event.
        frames = scheduled.sorted {
            if $0.time != $1.time { return $0.time < $1.time }
            return $0.text.hasPrefix("[\"EVENT\"") && !$1.text.hasPrefix("[\"EVENT\"")
        }
        try OpeningImages.shared.prepare(snapshot, trace, folder)
    }

    func prepare(_ snapshot: PostSnapshot) async throws -> NRPost? {
        guard !initial.isEmpty else { return nil }
        return try await Self.seed(initial, snapshot)
    }

    static func seed(_ initial: [NEvent], _ snapshot: PostSnapshot) async throws -> NRPost {
        let context = bg()
        return try await context.perform {
            var root: Event?
            for (key, profile) in snapshot.profiles where profile.metadata == nil {
                let contact = Contact(context: context)
                contact.pubkey = key
                contact.name = profile.name
                contact.picture = profile.picture
            }
            for event in initial {
                let saved = Event.saveEvent(event: event, context: context)
                if event.kind.id == 0 { Contact.saveOrUpdateContact(event: event, context: context) }
                if event.id == snapshot.root.id { root = saved }
            }
            try context.save()
            guard let root else { throw SnapshotError.invalid }
            return NRPost(event: root)
        }
    }

    func deliver(_ origin: Double) async throws -> Double {
        func wait(_ time: Int) async throws -> Double {
            let target = origin + Double(time) / 1000
            let remaining = target - CACurrentMediaTime()
            if remaining > 0 { try await Task.sleep(nanoseconds: UInt64(remaining * 1e9)) }
            return CACurrentMediaTime() - target
        }
        var late = 0.0
        for frame in frames {
            late = max(late, try await wait(frame.time))
            MessageParser.shared.socketReceivedMessage(text: frame.text, relayUrl: frame.relay.url, client: frame.relay)
        }
        _ = try await wait(duration)
        return late
    }

    func imported() async throws -> Int {
        guard !incoming.isEmpty else { return 0 }
        let context = bg()
        return try await context.perform {
            let request = Event.fetchRequest()
            request.predicate = NSPredicate(format: "id IN %@", Array(incoming))
            return try context.count(for: request)
        }
    }
}

/// Installed once, before mounting the benchmark UI. No live fallback.
final class OpeningImages: @unchecked Sendable {
    static let shared = OpeningImages()
    private var responses = [String: (URL?, Int)]()
    private let lock = NSLock()

    func prepare(_ snapshot: PostSnapshot, _ trace: OpeningTrace, _ folder: URL) throws {
        let pfp = ImageProcessing.shared.pfp
        let content = ImageProcessing.shared.content
        pfp.cache.removeAll()
        content.cache.removeAll()
        let avatars = Set(snapshot.profiles.values.compactMap(\.picture))
        var prepared = [String: (URL?, Int)]()
        for image in trace.images where prepared[image.url] == nil {
            let file = snapshot.media[image.url].map { folder.appendingPathComponent($0) }
            let delay = image.end - image.start
            prepared[image.url] = (image.outcome == "failed" ? nil : file, delay)
            guard let file, let url = URL(string: image.url), ["disk", "memory"].contains(image.outcome) else { continue }
            let data = try Data(contentsOf: file, options: .mappedIfSafe)
            let avatar = avatars.contains(image.url)
            let pipeline = avatar ? pfp : content
            let request = avatar ? pfpImageRequestFor(url) : ImageRequest(url: url)
            pipeline.cache.storeCachedData(data, for: request)
            if image.outcome == "memory", let decoded = UIImage(data: data) {
                pipeline.cache[request] = ImageContainer(image: decoded, type: file.pathExtension == "gif" ? .gif : nil, data: data)
            }
        }
        lock.lock()
        responses = prepared
        lock.unlock()
    }

    func lookup(_ url: URL) -> (URL?, Int) {
        lock.lock()
        defer { lock.unlock() }
        return responses[url.absoluteString] ?? (nil, 0)
    }
}

// The same cold path runs on both phones. Only the recorder sends on the wire.
// Wait asynchronously for the parser/importer to publish the signed root.
enum OpeningLookup {
    static func resolve(_ id: String) async throws -> NRPost {
        let subscription = "DETAIL-" + UUID().uuidString
        req(RM.getEvent(id: id, subscriptionId: subscription), activeSubscriptionId: subscription)
        let context = bg()
        let deadline = CACurrentMediaTime() + 15
        while CACurrentMediaTime() < deadline {
            let post = await context.perform { () -> NRPost? in
                guard let event = Event.fetchEvent(id: id, context: context), event.kind == 1 else { return nil }
                return NRPost(event: event)
            }
            if let post { return post }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        throw SnapshotError.missingPost
    }
}
