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
    private static let general = "wss://relay.ditto.pub\nwss://nos.lol\nwss://relay.damus.io\nwss://relay.primal.net"
    private let presetID: String?
    private let presetLabel: String?
    private let presetSources: String
    @State private var input: String
    @State private var sources: String
    @State private var mode = OpeningMode.cold

    init() {
        let preferences = UserDefaults.standard.dictionary(forKey: "recorderSelections") as? [String: String] ?? [:]
        let preset = preferences["post"].flatMap { OpeningMode.postID($0) }
        let last = preferences["lastPost"]
        presetID = preset
        presetLabel = preferences["label"]
        presetSources = preferences["relays"] ?? Self.general
        _input = State(initialValue: last ?? preset ?? "")
        _sources = State(initialValue: preferences["lastRelays"] ?? presetSources)
    }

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

    @State private var selectedCopy: SnapshotRecord?
    @State private var changingPost = false
    @State private var advanced = false
    @FocusState private var editing: Bool
    @State private var saved = false
    private var selectedID: String? { OpeningMode.postID(input) }
    private var relayNames: [String] {
        sources.split(whereSeparator: { $0.isWhitespace }).map(String.init)
    }
    private var defaults: String { presetID == nil || selectedID == presetID ? presetSources : Self.general }

    private var controls: some View {
        Form {
            Section("Post") {
                if changingPost || selectedID == nil {
                    TextField("Paste a post ID, note1 or nevent1", text: $input)
                        .textInputAutocapitalization(.never).disableAutocorrection(true)
                        .focused($editing)
                        .submitLabel(.done)
                    if !input.isEmpty && selectedID == nil {
                        Text("Enter a 64-digit hex ID or a note1 or nevent1 link.").foregroundColor(.red)
                    }
                    if let presetID {
                        Button("Use configured post") {
                            input = presetID
                            sources = presetSources
                            editing = false
                            changingPost = false
                        }
                    }
                } else {
                    HStack(alignment: .firstTextBaseline) {
                        VStack(alignment: .leading, spacing: 5) {
                            if let id = selectedID {
                                if id == presetID, let presetLabel {
                                    Text(verbatim: presetLabel).font(.headline)
                                } else {
                                    Text("Selected post").font(.headline)
                                }
                                Text("\(id.prefix(12))…\(id.suffix(8))").font(.caption.monospaced())
                            }
                        }
                        Spacer()
                        Button("Change") { input = ""; changingPost = true; editing = true }
                            .buttonStyle(.borderless)
                    }
                }
            }
            Section("What should be loaded before recording?") {
                ModeRow(choice: .cold, title: "Nothing", detail: "Measure the first visit, including finding the post.", selection: $mode)
                ModeRow(choice: .root, title: "Just the post", detail: "Load the text first. Record replies, profiles and media as they arrive.", selection: $mode)
                ModeRow(choice: .existing, title: "Saved copy", detail: "Reopen a previous recording or imported snapshot with its cached images.", selection: $mode)
                if mode == .existing {
                    if let copy = selectedCopy, copy.rootID == selectedID {
                        Text("Saved \(copy.date.formatted()) · \(copy.count) interactions").font(.footnote)
                    } else {
                        Text("No copy here yet. Record a first visit or import a snapshot.").font(.footnote)
                    }
                    Button { importing = true } label: { Label("Import snapshot ZIP", systemImage: "doc.badge.plus") }
                }
            }
            Section {
                DisclosureGroup(isExpanded: $advanced) {
                    Text("Read relays · one wss address per line, up to eight.")
                        .font(.footnote).foregroundColor(.secondary)
                    TextEditor(text: $sources).font(.footnote.monospaced()).frame(minHeight: 125)
                        .textInputAutocapitalization(.never).disableAutocorrection(true).focused($editing)
                    Button("Restore default relays") { sources = defaults }
                } label: {
                    HStack {
                        Text("Advanced")
                        Spacer()
                        Text("\(relayNames.count) relays").foregroundColor(.secondary)
                    }
                }
            } footer: {
                Text("This recorder uses its own storage. Your Nostur account and cache stay untouched.")
            }
        }
        .disabled(started || busy)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 10) {
                if !message.isEmpty {
                    Text(message).font(.subheadline.weight(.medium))
                }
                if started && !busy {
                    if saved { Text("Ready for replay on the Mac.").font(.subheadline) }
                    Text("Quit and reopen Recorder to start a fresh session.").font(.footnote)
                } else if busy {
                    ProgressView()
                } else {
                    Text("The post opens automatically. Keep it on screen for 15 seconds.")
                        .font(.footnote).foregroundColor(.secondary)
                    Button {
                        editing = false
                        busy = true
                        Task { await record() }
                    } label: {
                        Label("Start recording", systemImage: "record.circle")
                            .font(.headline).frame(maxWidth: .infinity).padding(.vertical, 6)
                    }
                    .buttonStyle(.borderedProminent).tint(.red)
                    .disabled(selectedID == nil || (mode == .existing && selectedCopy?.rootID != selectedID))
                }
            }
            .multilineTextAlignment(.center).padding().frame(maxWidth: .infinity).background(.regularMaterial)
        }
        .navigationTitle("Record post opening")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("Done") { editing = false }
            }
        }
        .onChange(of: input) { _ in
            if !started { message = "" }
            if sources == Self.general || sources == presetSources { sources = defaults }
        }
        .onChange(of: mode) { _ in message = "" }
        .task(id: selectedID) {
            guard let id = selectedID else { selectedCopy = nil; return }
            do {
                let copies = try await SnapshotFiles.shared.records()
                guard !Task.isCancelled, selectedCopy?.rootID != id else { return }
                selectedCopy = copies.filter { $0.rootID == id }.max { $0.date < $1.date }
            } catch { message = error.localizedDescription }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.zip]) { result in
            Task {
                busy = true
                defer { busy = false }
                do {
                    let url = try result.get()
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    let imported = try await SnapshotFiles.shared.openZIP(url)
                    selectedCopy = imported
                    input = imported.rootID
                    changingPost = false
                    message = "Snapshot ready"
                } catch { message = error.localizedDescription }
            }
        }
    }

    @MainActor private func record() async {
        defer { busy = false; UIApplication.shared.isIdleTimerDisabled = false }
        guard let id = OpeningMode.postID(input) else { return }
        let urls = Set(relayNames)
        guard (1...8).contains(urls.count), urls.allSatisfy({
            guard let u = URL(string: $0) else { return false }
            return u.scheme == "wss" && u.host != nil && u.user == nil && u.password == nil
        }) else { advanced = true; message = "Enter one to eight wss relay URLs separated by spaces."; return }
        let relays = urls.sorted().map { RelayData.new(url: $0, read: true) }
        let library = SnapshotLibrary.shared
        do {
            var cached: SnapshotRecord?
            if mode == .existing {
                cached = selectedCopy
                guard cached != nil else { message = "Record this post first or import a snapshot."; return }
            }
            let preferences = UserDefaults.standard
            var selections = preferences.dictionary(forKey: "recorderSelections") ?? [:]
            selections["lastPost"] = id
            selections["lastRelays"] = sources
            preferences.set(selections, forKey: "recorderSelections")
            started = true
            UIApplication.shared.isIdleTimerDisabled = true
            message = "Preparing isolated session…"
            await Task.detached {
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
            for seconds in (1...15).reversed() {
                library.openingStatus = "Recording · \(seconds)s remaining"
                try await Task.sleep(nanoseconds: 1_000_000_000)
            }
            library.openingStatus = "Saving…"
            let record = try await recorder.finish()
            message = try await SnapshotFiles.shared.publishOpening(record)
            saved = true
            library.openingStatus = message
        } catch {
            message = error.localizedDescription
            library.openingStatus = message
        }
    }
}
private struct ModeRow: View {
    let choice: OpeningMode
    let title: LocalizedStringKey
    let detail: LocalizedStringKey
    @Binding var selection: OpeningMode

    var body: some View {
        Button { selection = choice } label: {
            HStack(spacing: 12) {
                Image(systemName: selection == choice ? "checkmark.circle.fill" : "circle")
                    .font(.title3).foregroundColor(selection == choice ? .accentColor : .secondary)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(.headline)
                    Text(detail).font(.subheadline).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selection == choice ? .isSelected : [])
    }
}
#endif
