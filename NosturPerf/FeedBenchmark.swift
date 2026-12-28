import CoreData
import NavigationBackport
import NostrEssentials
import SwiftUI
import os.signpost

@main
struct PerformanceApp: App {
    init() {
        // Only this dedicated app owns the disposable store and preferences.
        precondition(Bundle.main.bundleIdentifier == "nostur.com.NosturPerf")
        // Preserve only recorder choices across the disposable benchmark reset.
        let defaults = UserDefaults.standard
        var selections = defaults.dictionary(forKey: "recorderSelections") as? [String: String] ?? [:]
#if NOSTUR_RECORD
        // A manual launch has no environment override. A changed Mac preset
        // replaces the previous selection without touching saved recordings.
        if let value = ProcessInfo.processInfo.environment["NOSTUR_RECORDER_PRESET"],
           let preset = try? JSONDecoder().decode([String: String].self, from: Data(value.utf8)),
           selections.filter({ !["lastPost", "lastRelays"].contains($0.key) }) != preset {
            selections = preset
        }
#endif
        defaults.removePersistentDomain(forName: "nostur.com.NosturPerf")
        if !selections.isEmpty { defaults.set(selections, forKey: "recorderSelections") }
        UserDefaults.standard.set(false, forKey: SettingsStore.Keys.appWideSeenTrackeriCloud)
        // Ordinary feeds inherit the app default. Preserve recorded-opening replay settings.
        if ReplayImageProtocol.gifStress || OpeningReplay.enabled {
            UserDefaults.standard.set(true, forKey: SettingsStore.Keys.animatedPFPenabled)
        }
#if NOSTUR_RECORD
        UserDefaults.standard.set(true, forKey: SettingsStore.Keys.animatedPFPenabled)
#endif
        // MessageParser can first access settings on its background context.
        // Initialize before SwiftUI observes defaults, or its graph lock and
        // the singleton initializer can wait on each other during scene creation.
        _ = SettingsStore.shared
        let folder = FeedBenchmark.storeDirectory
        do {
            if FileManager.default.fileExists(atPath: folder.path) {
                try FileManager.default.removeItem(at: folder)
            }
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            fatalError("Cannot reset performance store: \(error)")
        }
    }

    var body: some Scene {
        WindowGroup {
#if NOSTUR_RECORD
            RecordingScreen()
#else
            if OpeningReplay.enabled { OpeningScreen() }
            else { BenchmarkScreen() }
#endif
        }
    }
}

private struct BenchmarkScreen: View {
    @State private var path = NBNavigationPath()
    @State private var config: NXColumnConfig?
    @State private var account: LoggedInAccount?
    @StateObject private var playback = VideoPostPlaybackCoordinator()
    @ObservedObject private var benchmark = FeedBenchmark.shared

    var body: some View {
        VStack(spacing: 0) {
            Button(benchmark.status) { benchmark.verify() }
                .font(.caption.monospacedDigit())
                .frame(height: 32)
                .accessibilityIdentifier("benchmark.status")
            if let account, let config {
                AppEnvironment(la: account) {
                    HomeNavigationStack(path: $path, usesNativeNavigation: true) {
                        GeometryReader { geometry in
                            NXColumnView(config: config, isVisible: true)
                                .environment(\.availableWidth, geometry.size.width)
                                .environment(\.availableHeight, geometry.size.height)
                        }
                        .navigationBarHidden(true)
                        .onAppear { benchmark.showingFeed = true }
                        .onDisappear { benchmark.showingFeed = false }
                    }
                }
                .environmentObject(Themes.default)
                .environmentObject(playback)
                .environmentObject(ConnectionPool.shared)
                .environmentObject(ExchangeRateModel.shared)
                .environment(\.managedObjectContext, viewContext())
            }
        }
        .task {
            do {
                if AutonomousRun.enabled { UIApplication.shared.isIdleTimerDisabled = true }
                config = try await benchmark.prepare()
                account = AccountsState.shared.loggedInAccount
                await benchmark.waitForFeed()
                if AutonomousRun.enabled { try await benchmark.run(path: $path) }
            } catch {
                if AutonomousRun.enabled { AutonomousRun.fail(error) }
                benchmark.status = "Setup failed \(error)"
            }
        }
    }
}

@MainActor
final class FeedBenchmark: NSObject, ObservableObject {
    static let shared = FeedBenchmark()
    nonisolated static let storeDirectory = FileManager.default.temporaryDirectory
        .appendingPathComponent("FollowingBenchmark", isDirectory: true)
    @Published var status = "Preparing Following"
    var showingFeed = false
    private var landedAt = 0.0
    private weak var layout: NXFeedLayoutStabilizer?
    private weak var model: NXColumnViewModel?
    private weak var list: UICollectionView?
    private var initialIDs = [String]()
    private var incomingIDs = [String]()
    private var frames = [String]()
    private let testingUnread = ProcessInfo.processInfo.arguments.contains("-benchmarkUnread")
    private let quick = ProcessInfo.processInfo.arguments.contains("-benchmarkQuick")
    private var unreadStart: Int { quick ? 2 : 20 }
    private let timing = OSLog(subsystem: "nostur.com.NosturPerf", category: "Navigation")
    private var landedIDs = [String]()
    private var decoded = Set<URL>()
    private(set) var socialViews = Set<String>()
    func recordSocial(_ name: String) {
        socialViews.insert(name)
    }

    private var hasSocialFooter: Bool {
        ["likes", "replies", "sats"].allSatisfy(socialViews.contains)
    }
    private(set) var avatarURLs = Set<URL>()
    func avatarAppeared(_ url: URL) {
        guard OpeningReplay.enabled || (url.host == ReplayImageProtocol.host && url.path.contains("/avatar/")) else { return }
        avatarURLs.insert(url)
    }

    enum Rendered: String, CaseIterable {
        case article, video, single, grid, quote, repost
    }
    private var rendered = Set<Rendered>()
    private var gridImages = [String: Set<URL>]()

    func record(_ item: Rendered) {
        if ReplayImageProtocol.mixed && (quick || dragCount > 0) { rendered.insert(item) }
    }

    func decodedImage(_ url: URL) {
        guard quick || dragCount > 0, url.host == ReplayImageProtocol.host else { return }
        decoded.insert(url)
        guard ReplayImageProtocol.mixed else { return }
        if url.path.contains("/single/") { record(.single) }
        if url.path.contains("/grid/") {
            let group = url.deletingLastPathComponent().deletingLastPathComponent().path
            gridImages[group, default: []].insert(url)
            if gridImages[group]?.count == 4 { record(.grid) }
        }
    }

    private var dragCount = 0
    private var dragStartY: CGFloat = 0
    private var draggedDistance: CGFloat = 0
    private let relay = RelayConnection(RelayData.new(url: "wss://replay.invalid"),
                                        queue: DispatchQueue(label: "nostur.benchmark.replay"))

    func prepare() async throws -> NXColumnConfig {
        let context = viewContext()
        guard !DataProvider.shared().databaseProblem else { throw "SQLite setup failed" }
        let fixture = try await Task.detached { try FollowingFixture() }.value
        let account = CloudAccount(context: context)
        account.publicKey = fixture.reader
        account.createdAt = Date()
        account.name = "Benchmark"
        account.followingPubkeys = Set(fixture.profiles.map(\.publicKey))
        let feed = CloudFeed.reconciledAccountFeed(type: .following, accountPubkey: account.publicKey,
                                                    accountName: "Benchmark", context: context).feed
        feed.continue = true
        // Keep thread descendants out of the restored unread sequence.
        feed.repliesEnabled = false
        try context.save()
        let subscriptionID = feed.subscriptionId
        initialIDs = fixture.posts.map(\.id)
        incomingIDs = fixture.burst.map(\.id)
        frames = await Task.detached {
            fixture.burst.map { "[\"EVENT\",\"\(subscriptionID)\",\($0.eventJson())]" }
        }.value
        let background = bg()
        try await background.perform {
            for event in fixture.profiles {
                _ = Event.saveEvent(event: event, context: background)
                Contact.saveOrUpdateContact(event: event, context: background)
            }
            for event in fixture.originals {
                _ = Event.saveEvent(event: event, context: background)
            }
            for (index, event) in fixture.posts.enumerated() {
                let post = Event.saveEvent(event: event, context: background)
                // Replay cached zap aggregates. No wallet, invoice or payment.
                if index.isMultiple(of: 3) {
                    post.zapsCount = Int64(1 + index % 7)
                    post.zapTally = post.zapsCount * Int64(21 + index * 3)
                }
            }
            for event in fixture.interactions {
                _ = Event.saveEvent(event: event, context: background)
            }
            try background.save()
        }
        if testingUnread {
            guard let feedID = feed.id else { throw "Missing Following ID" }
            let state = LocalFeedState(cloudFeedId: feedID.uuidString, onScreenIds: Array(initialIDs.prefix(50)),
                                       parentIds: [], scrollToId: initialIDs[unreadStart])
            LocalFeedStateManager.shared.updateFeedState(state)
        }
        AccountsState.shared.changeAccount(account)
        _ = Importer.shared
        _ = MessageParser.shared
        return NXColumnConfig(id: subscriptionID, columnType: .following(feed),
                              accountPubkey: account.publicKey, name: "Following")
    }

    func attach(_ view: UICollectionView, layout: NXFeedLayoutStabilizer, model: NXColumnViewModel) {
        self.layout = layout
        self.model = model
        guard list !== view else { return }
        list?.panGestureRecognizer.removeTarget(self, action: #selector(dragged))
        list = view
        view.panGestureRecognizer.addTarget(self, action: #selector(dragged))
    }

    private var ready: Bool {
        guard let model, let layout, !model.vmInner.isPreparingForScrollRestore,
              !model.vmInner.isPerformingScroll, model.currentNRPostsOnScreen.count >= 10 else { return false }
        if testingUnread {
            return layout.isItemAtVisibleTop(id: initialIDs[unreadStart]) &&
                model.vmInner.unreadState.unreadCount == unreadStart
        }
        return layout.liveVisiblePostID() == initialIDs.first
    }

    func waitForFeed() async {
        for _ in 0..<150 {
            try? await Task.sleep(nanoseconds: 100_000_000)
            guard !Task.isCancelled else { return }
            if ready {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard ready else { continue }
                status = "Ready"
                return
            }
        }
        status = "Unexpected start, unread \(model?.vmInner.unreadState.unreadCount ?? -1)"
    }

    func beginUnreadTap() {
        guard testingUnread else { return }
        os_signpost(.begin, log: timing, name: "NextUnread", signpostID: .exclusive)
    }

    func landedOnUnread(_ id: String) {
        guard testingUnread else { return }
        os_signpost(.end, log: timing, name: "NextUnread", signpostID: .exclusive)
        landedAt = CACurrentMediaTime()
        landedIDs.append(id)
    }

    private var playbackTimer: Timer?

    @objc private func dragged(_ gesture: UIPanGestureRecognizer) {
        guard (!testingUnread || quick), status == "Ready", let list else { return }
        if gesture.state == .ended {
            draggedDistance += max(0, list.contentOffset.y - dragStartY)
            return
        }
        guard gesture.state == .began else { return }
        if ReplayImageProtocol.mixed && playbackTimer == nil {
            let timer = Timer(timeInterval: 0.04, repeats: true) { _ in
                MainActor.assumeIsolated { GIFPlayback.shared.check() }
            }
            RunLoop.main.add(timer, forMode: .common)
            playbackTimer = timer
        }
        dragStartY = list.contentOffset.y
        dragCount += 1
        guard dragCount == 1 else { return }
        replay()
    }

    private func replay() {
        Task.detached { [relay, frames] in
            for (index, frame) in frames.enumerated() {
                if index.isMultiple(of: 6) { try? await Task.sleep(nanoseconds: AutonomousRun.stress ? 1_400_000_000 : (ReplayImageProtocol.enabled ? 800_000_000 : 250_000_000)) }
                MessageParser.shared.socketReceivedMessage(text: frame, relayUrl: relay.url, client: relay)
            }
        }
    }

    // Only queried after XCTest stops measuring.
    func verify() {
        playbackTimer?.invalidate()
        if ReplayImageProtocol.mixed && !GIFPlayback.shared.passed {
            status = "Missing GIF playback: \(GIFPlayback.shared.verified)"
            return
        }
        guard hasSocialFooter else {
            status = "Incomplete social footer: \(socialViews.sorted())"
            return
        }
        guard avatarURLs.count >= 4 else {
            status = "Only \(avatarURLs.count) distinct profile images appeared"
            return
        }
        if quick {
            guard landedIDs == [initialIDs[unreadStart - 1]] else {
                status = "Unexpected quick unread landing"
                return
            }
        } else if testingUnread {
            let expected = Array(initialIDs[(unreadStart - 8)..<unreadStart].reversed())
            status = landedIDs == expected ? "Verified 8 unread" : "Unexpected unread sequence (\(landedIDs.count) landings)"
            return
        }
        guard dragCount == (quick ? 4 : 8), draggedDistance > (list?.bounds.height ?? 0) else {
            status = "Recorded \(dragCount) drags, \(Int(draggedDistance)) points"
            return
        }
        if ReplayImageProtocol.mixed {
            let missing = Rendered.allCases.filter { !rendered.contains($0) }
            if !missing.isEmpty {
                status = "Missing " + missing.map(\.rawValue).joined(separator: ", ")
                return
            }
        }
        if ReplayImageProtocol.enabled && decoded.count < 4 {
            status = "Only \(decoded.count) distinct images decoded during scroll"
            return
        }
        Task {
            status = await verifiedImports() ? "Verified \(incomingIDs.count) imports" : "Incomplete import"
        }
    }

    private func verifiedImports() async -> Bool {
        let ids = incomingIDs
        let context = bg()
        for _ in 0..<40 {
            let count = await context.perform {
                let request = Event.fetchRequest()
                request.predicate = NSPredicate(format: "id IN %@", ids)
                return (try? context.count(for: request)) ?? 0
            }
            let hasNewPosts = model?.hasHeldNewerPosts == true ||
                model?.currentNRPostsOnScreen.contains(where: { ids.contains($0.id) }) == true
            if count == ids.count && hasNewPosts {
                return true
            }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        return false
    }

    func run(path: Binding<NBNavigationPath>) async throws {
        guard ready, let list, let model, let post = model.currentNRPostsOnScreen.first,
              showingFeed, list.window != nil else { throw "Feed unavailable: \(status)" }
        let run = AutonomousRun()
        run.start()
        defer { run.stop() }
        sendNotification(.shouldScrollToFirstUnread)
        try await run.wait("unread") { !self.landedIDs.isEmpty }
        guard landedIDs == [initialIDs[unreadStart - 1]], model.vmInner.unreadState.unreadCount == 1,
              layout?.isItemAtVisibleTop(id: landedIDs[0]) == true else { throw "Incorrect unread landing" }
        let jump = landedAt - run.origin
        replay()
        try await run.scroll(list)
        guard GIFPlayback.shared.passed else { throw "Missing GIF playback: \(GIFPlayback.shared.verified)" }
        let missing = Rendered.allCases.filter { !rendered.contains($0) }
        guard hasSocialFooter else { throw "Incomplete social footer: \(socialViews.sorted())" }
        guard avatarURLs.count >= 4 else { throw "Only \(avatarURLs.count) distinct profile images appeared" }
        guard missing.isEmpty, decoded.count >= 4 else { throw "Missing media \(missing), decoded \(decoded.count)" }
        guard await verifiedImports() else { throw "Incomplete import" }

        for route in ["post", "profile", "note"] {
            run.phase = route
            let start = CACurrentMediaTime()
            switch route {
            case "post": path.wrappedValue.append(post)
            case "profile": path.wrappedValue.append(post.contact)
            default: path.wrappedValue.append(NotePath(id: incomingIDs[0]))
            }
            try await run.wait(route) { !self.showingFeed }
            run.pushes[route] = CACurrentMediaTime() - start
            if route == "post" {
                try await run.wait("nested reply in detail") { self.socialViews.contains("nested") }
            }
            try await Task.sleep(nanoseconds: 450_000_000)
            guard path.wrappedValue.count == 1 else { throw "Unexpected stack depth" }
            run.phase = "back"
            path.wrappedValue.removeLast(1)
            try await run.wait("return") { self.showingFeed && self.list?.window != nil }
            try await Task.sleep(nanoseconds: 500_000_000)
        }
        try run.finish(jump: jump, imports: incomingIDs.count, images: decoded.count)
    }
}

private struct FollowingFixture: Sendable {
    let reader: String
    let profiles: [NEvent]
    let originals: [NEvent]
    let posts: [NEvent]
    let burst: [NEvent]
    let interactions: [NEvent]

    init() throws {
        let now = Int(Date().timeIntervalSince1970)
        let authors = try (1...12).map { try Keys(privateKeyHex: String(format: "%064x", $0)) }
        reader = try Keys(privateKeyHex: String(repeating: "1", count: 64)).publicKeyHex
        func signed(_ index: Int, _ timestamp: Int, _ text: String, kind: NEventKind = .textNote, tags: [NostrTag] = []) throws -> NEvent {
            let key = authors[index % authors.count]
            var event = NEvent(publicKey: key.publicKeyHex, createdAt: NTimestamp(timestamp: timestamp),
                               content: text, kind: kind, tags: tags)
            return try event.sign(key)
        }
        profiles = try authors.indices.map {
            try signed($0, now - 86400, "{\"name\":\"Rider \($0 + 1)\",\"picture\":\"\(ReplayImageProtocol.avatar($0))\"}", kind: .setMetadata)
        }
        let snippets = [
            "The wind changed just before the bridge. 🌤️",
            "A quieter route home today.\n\nWe followed the canal past the old railway station and stopped for coffee.",
            "A few notes from the ride #cycling\n• 42 km before lunch\n• Three ferry crossings\n• One flat tyre",
            "Back on the coast. The dunes are full of birds this morning. " +
                "We left the bikes at the lighthouse and walked the last stretch along the beach."
        ]
        // Save signed reactions and branching conversations through the normal
        // event handlers. Each sixth root has two direct replies and a child.
        func discussion(_ roots: [NEvent], start: Int) throws -> [NEvent] {
            var events = [NEvent]()
            for (index, root) in roots.enumerated() where index.isMultiple(of: 2) {
                let time = start - index * 30
                let author = NostrTag(["p", root.publicKey])
                let target = NostrTag(["e", root.id])
                events.append(try signed(index + 1, time + 1, "+", kind: .reaction, tags: [target, author]))
                guard index.isMultiple(of: 6) else { continue }
                let thread = NostrTag(["e", root.id, "", "root"])
                let first = try signed(index + 2, time + 2, "Was the ferry running today?", tags: [thread, author])
                events.append(first)
                events.append(try signed(index + 3, time + 3, "The detour by the old bridge is lovely too.", tags: [thread, author]))
                events.append(try signed(index, time + 4, "Yes, every half hour until sunset.", tags: [
                    thread, NostrTag(["e", first.id, "", "reply"]), NostrTag(["p", first.publicKey])
                ]))
            }
            return events
        }
        if ReplayImageProtocol.mixed {
            _ = ReplayGIF.avatar
            _ = ReplayGIF.post
            let cycle = ReplayImageProtocol.gifStress ? 12 : 7
            // Distinct, older originals keep quote/repost lookups local and
            // prevent feed deduplication from collapsing unrelated rows.
            let count = AutonomousRun.stress ? 480 : 48
            let sources = try (0..<((240 + count) / 3)).map { index in
                try signed(index + 1, now - 86400 - index, "Route \(index + 1). " + snippets[index % snippets.count])
            }
            func mixedPost(_ index: Int, _ timestamp: Int) throws -> NEvent {
                let text = "Ride \(index + 1) · " + snippets[index % snippets.count] + "\n"
                // Keep all six original post kinds, then one or six GIFs per cycle.
                let slot = (index + cycle - 2) % cycle
                if slot >= 6 {
                    return try signed(index, timestamp, text + ReplayImageProtocol.mixedURL("motion/\(index).gif"))
                }
                switch slot {
                case 0:
                    return try signed(index, timestamp, text + ReplayImageProtocol.photo("single", index))
                case 1:
                    return try signed(index, timestamp, text + ReplayImageProtocol.mixedURL("article/\(index)"))
                case 2:
                    let source = sources[index / cycle * 2]
                    guard let note = note1(source.id) else { throw "Invalid quote ID" }
                    return try signed(index, timestamp, text + "nostr:" + note,
                                      tags: [NostrTag(["q", source.id]), NostrTag(["p", source.publicKey])])
                case 3:
                    return try signed(index, timestamp, text + ReplayImageProtocol.mixedURL("clip/\(index).mp4"))
                case 4:
                    let source = sources[index / cycle * 2 + 1]
                    return try signed(index, timestamp, source.eventJson(), kind: .repost,
                                      tags: [NostrTag(["e", source.id]), NostrTag(["p", source.publicKey])])
                default:
                    let photos = (0..<4).map { ReplayImageProtocol.photo("grid", index, $0) }
                    return try signed(index, timestamp, text + photos.joined(separator: "\n"))
                }
            }
            originals = sources
            posts = try (0..<240).map { try mixedPost($0, now - max(120, count + 72) - $0 * 30) }
            interactions = try discussion(posts, start: now - max(120, count + 72))
            burst = try (0..<count).map { try mixedPost(240 + $0, now - count + $0) }
            return
        }
        originals = []
        posts = try (0..<240).map { index in
            try signed(index, now - 120 - index * 30, "Ride \(index + 1) · " + snippets[index % snippets.count] + ReplayImageProtocol.suffix(index))
        }
        interactions = try discussion(posts, start: now - 120)
        burst = try (0..<48).map { index in
            try signed(index, now - 48 + index, "Update \(index + 1) · " + snippets[index % snippets.count] + ReplayImageProtocol.suffix(240 + index))
        }
    }
}
