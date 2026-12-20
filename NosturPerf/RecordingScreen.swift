#if NOSTUR_RECORD
import SwiftUI
import Nuke
import UniformTypeIdentifiers
import CoreData
import NostrEssentials
import NavigationBackport

/// Separate app sandbox, no personal account, CloudKit or app-group entitlements.
/// One run per launch also isolates in-process importer, post and contact caches.
struct RecordingScreen: View {
    @State private var input = "4ffbe3c06798d49682417a5a82de8e45f4d4545ede6234da7b6a4bb86c570d86"
    @State private var mode = OpeningMode.cold
    @State private var sources = "wss://relay.damus.io wss://nos.lol wss://relay.primal.net wss://relay.nostr.band"
    @State private var path = NBNavigationPath()
    @State private var account: LoggedInAccount?
    @State private var busy = false
    @State private var started = false
    @State private var message = ""
    @State private var importing = false
    @StateObject private var playback = VideoPostPlaybackCoordinator()

    var body: some View {
        Group {
            if let account {
                AppEnvironment(la: account) {
                    HomeNavigationStack(path: $path, usesNativeNavigation: true) { controls }
                }
                .environmentObject(Themes.default)
                .environmentObject(playback)
                .environmentObject(ConnectionPool.shared)
                .environmentObject(ExchangeRateModel.shared)
                .environment(\.managedObjectContext, viewContext())
            } else if message.isEmpty { ProgressView() }
            else { Text(message) }
        }
        .task {
            guard account == nil else { return }
            do {
                UserDefaults.standard.set(true, forKey: SettingsStore.Keys.animatedPFPenabled)
                let context = viewContext()
                let reader = CloudAccount(context: context)
                reader.publicKey = try Keys(privateKeyHex: String(repeating: "1", count: 64)).publicKeyHex
                reader.createdAt = Date()
                reader.name = "Recorder"
                try context.save()
                AccountsState.shared.changeAccount(reader)
                _ = Importer.shared
                _ = MessageParser.shared
                account = AccountsState.shared.loggedInAccount
            } catch { message = error.localizedDescription }
        }
    }

    private var controls: some View {
        Form {
            Section("Public post") {
                TextField("Post ID, note1 or nostr:nevent1", text: $input)
                    .autocapitalization(.none).disableAutocorrection(true)
                Picker("Starting state", selection: $mode) {
                    ForEach(OpeningMode.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .pickerStyle(.inline)
                if mode == .existing {
                    Text("Uses the latest recording or snapshot imported here for this post. Your daily Nostur app stays separate.")
                    Button("Import snapshot ZIP") { importing = true }
                } else {
                    Text(mode == .cold ? "Start timing before requesting the post." : "Fetch just the signed post before timing.")
                }
            }.disabled(started || busy)
            Section("Read relays") {
                TextEditor(text: $sources).frame(minHeight: 90)
                    .autocapitalization(.none).disableAutocorrection(true)
            }.disabled(started || busy)
            Section {
                Button("Start recording") {
                    busy = true
                    Task { await record() }
                }.disabled(started || busy || OpeningMode.postID(input) == nil)
                if !message.isEmpty { Text(message) }
                if started && !busy { Text("Relaunch the recorder for a fresh session.") }
            }
        }
        .navigationTitle("Record post opening")
        .fileImporter(isPresented: $importing, allowedContentTypes: [.zip]) { result in
            Task {
                busy = true
                defer { busy = false }
                do {
                    let url = try result.get()
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    let imported = try await SnapshotFiles.shared.openZIP(url)
                    input = imported.rootID
                    message = "Snapshot ready"
                } catch { message = error.localizedDescription }
            }
        }
    }

    @MainActor private func record() async {
        defer { busy = false; UIApplication.shared.isIdleTimerDisabled = false }
        guard let id = OpeningMode.postID(input) else { return }
        let urls = Set(sources.split(whereSeparator: { $0.isWhitespace }).map(String.init))
        guard (1...8).contains(urls.count), urls.allSatisfy({
            guard let u = URL(string: $0) else { return false }
            return u.scheme == "wss" && u.host != nil && u.user == nil && u.password == nil
        }) else { message = "Enter one to eight wss relay URLs separated by spaces."; return }
        let relays = urls.sorted().map { RelayData.new(url: $0, read: true) }
        let library = SnapshotLibrary.shared
        do {
            var cached: SnapshotRecord?
            if mode == .existing {
                cached = try await SnapshotFiles.shared.records().filter { $0.rootID == id }.max { $0.date < $1.date }
                guard cached != nil else { message = "Record this post first or import a snapshot."; return }
            }
            started = true
            UIApplication.shared.isIdleTimerDisabled = true
            message = "Preparing isolated session…"
            try await Task.detached {
                ImageProcessing.shared.pfp.cache.removeAll()
                ImageProcessing.shared.content.cache.removeAll()
                URLCache.shared.removeAllCachedResponses()
            }.value
            for relay in relays { ConnectionPool.shared.addConnection(relay) }
            let recorder: OpeningRecorder
            let prepared: NRPost?
            if mode == .cold {
                recorder = OpeningRecorder(cold: id, animated: true)
                prepared = nil
            } else {
                let snapshot: PostSnapshot
                if let cached {
                    snapshot = try await SnapshotFiles.shared.load(cached)
                    let folder = await SnapshotFiles.shared.mediaFolder(cached)
                    try await Task.detached {
                        for (source, name) in snapshot.media {
                            guard let url = URL(string: source) else { continue }
                            let data = try Data(contentsOf: folder.appendingPathComponent(name), options: .mappedIfSafe)
                            ImageProcessing.shared.content.cache.storeCachedData(data, for: .init(url: url))
                            ImageProcessing.shared.pfp.cache.storeCachedData(data, for: pfpImageRequestFor(url))
                        }
                    }.value
                } else {
                    message = "Fetching signed root…"
                    snapshot = try await SnapshotCapture { _ in }.rootOnly(id, sources: relays)
                }
                guard snapshot.root.kind == 1 else { throw SnapshotError.missingPost }
                let selected = mode
                let result = try await Task.detached {
                    let events = snapshot.profiles.values.compactMap(\.metadata) + [snapshot.root] + snapshot.embedded + snapshot.interactions
                    let initial = try events.map { try JSONDecoder().decode(NEvent.self, from: JSONEncoder().encode($0)) }
                    return (OpeningRecorder(snapshot, animated: true, mode: selected), initial)
                }.value
                recorder = result.0
                prepared = try await OpeningFixture.seed(result.1, snapshot)
            }
            message = "Recording · resolving post…"
            library.openingStatus = "Recording · keep this post open"
            recorder.begin()
            defer { recorder.detach() }
            if let prepared { path.append(prepared) }
            else { path.append(try await OpeningLookup.resolve(id)) }
            try await Task.sleep(nanoseconds: 15_000_000_000)
            library.openingStatus = "Saving…"
            let record = try await recorder.finish()
            message = try await SnapshotFiles.shared.publishOpening(record)
            library.openingStatus = message
        } catch {
            message = error.localizedDescription
            library.openingStatus = message
        }
    }
}
#endif
