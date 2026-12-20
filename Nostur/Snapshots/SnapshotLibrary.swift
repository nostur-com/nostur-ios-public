import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class SnapshotLibrary: ObservableObject {
    static let shared = SnapshotLibrary()
    @Published private(set) var records = [SnapshotRecord]()
    @Published private(set) var activeID: String?
    @Published private(set) var progress = ""
    @Published private(set) var pendingMode: SnapshotMode = .off
    @Published var failure: String?
    @Published private var disabled = Set(UserDefaults.standard.stringArray(forKey: "snapshotOff") ?? [])
    private var capture: Task<Void, Never>?

    func reload() async {
        do { records = try await SnapshotFiles.shared.records() }
        catch { failure = error.localizedDescription }
    }

    func latest(_ id: String) -> SnapshotRecord? {
        records.first { $0.rootID == id && !$0.imported }
    }

    func mode(_ id: String) -> SnapshotMode {
        if activeID == id { return pendingMode }
        return disabled.contains(id) ? .off : latest(id)?.mode ?? .off
    }

    func select(_ mode: SnapshotMode, id: String, account: String) {
        if mode == .off {
            if activeID == id { cancel() }
            disabled.insert(id)
            UserDefaults.standard.set(Array(disabled), forKey: "snapshotOff")
            return
        }
        guard activeID == nil else { return }
        activeID = id
        pendingMode = mode
        progress = String(localized: "Finding the post")
        failure = nil
        capture = Task {
            defer { activeID = nil; capture = nil }
            let collector = SnapshotCapture { value in self.progress = value }
            do {
                _ = try await collector.run(id: id, mode: mode, account: account)
                if !Task.isCancelled {
                    disabled.remove(id)
                    UserDefaults.standard.set(Array(disabled), forKey: "snapshotOff")
                }
                await reload()
            } catch {
                if !Task.isCancelled { failure = error.localizedDescription }
            }
        }
    }

#if NOSTUR_RECORD
    @Published var openingStatus = ""
    func recordOpening(_ post: NRPost, dismiss: @escaping () -> Void) {
        guard activeID == nil else { return }
        activeID = post.id
        pendingMode = .interactions
        progress = "Preparing recording"
        failure = nil
        capture = Task {
            defer { activeID = nil; capture = nil }
            do {
                let collector = SnapshotCapture { value in self.progress = value }
                let seed = try await collector.eventsForOpening(id: post.id, mode: .interactions)
                let animated = SettingsStore.shared.animatedPFPenabled
                let recorder = await Task.detached { OpeningRecorder(seed, animated: animated) }.value
                try Task.checkCancellation()
                dismiss()
                try await Task.sleep(nanoseconds: 450_000_000)
                openingStatus = "Recording opening · 15 seconds"
                defer { recorder.detach() }
                recorder.begin()
                navigateToOnMain(post)
                try await Task.sleep(nanoseconds: 15_000_000_000)
                openingStatus = "Saving recording…"
                let record = try await recorder.finish()
                let result = try await SnapshotFiles.shared.publishOpening(record)
                openingStatus = result
                await reload()
            } catch {
                failure = error.localizedDescription
                openingStatus = "Recording failed · " + error.localizedDescription
            }
        }
    }
#endif

    func cancel() { capture?.cancel() }
}

struct PostSnapshotMenu: View {
    let id: String
    let account: String
    let canCapture: Bool
    @ObservedObject private var library = SnapshotLibrary.shared
    @State private var showViewer = false
    @State private var exporting = false
    @State private var share: SnapshotShare?

    var body: some View {
        Section {
            if canCapture {
                Menu {
                    Picker("Snapshot", selection: Binding(get: { library.mode(id) }, set: {
                        library.select($0, id: id, account: account)
                    })) {
                        Text("Off").tag(SnapshotMode.off)
                        Text("This post only").tag(SnapshotMode.post)
                        Text("This post and interactions").tag(SnapshotMode.interactions)
                    }
                    .pickerStyle(.inline)
                    .disabled(library.activeID != nil)
                    if let latest = library.latest(id), library.mode(id) != .off {
                        Button {
                            exporting = true
                            Task {
                                defer { exporting = false }
                                do { share = SnapshotShare(url: try await SnapshotFiles.shared.export(latest)) }
                                catch { library.failure = error.localizedDescription }
                            }
                        } label: { Label("Download", systemImage: "arrow.down.doc") }
                        .disabled(exporting || library.activeID == id)
                    }
                    Button { showViewer = true } label: { Label("View snapshots", systemImage: "archivebox") }
                } label: {
                    HStack {
                        Label("Snapshot", systemImage: "camera")
                        Spacer()
                        if exporting { ProgressView() }
                        else { Text(library.mode(id).label).foregroundColor(.secondary) }
                    }
                }
            } else {
                Button { showViewer = true } label: { Label("View snapshots", systemImage: "archivebox") }
            }
            if library.activeID != nil { SnapshotProgress() }
            if let failure = library.failure { Text(failure).font(.footnote).foregroundColor(.secondary) }
        } footer: {
            if canCapture && library.activeID == nil {
                if let latest = library.latest(id), library.mode(id) != .off {
                    if latest.missing > 0 {
                        Text("Saved \(latest.date.formatted()) with \(latest.missing) issues. Open Snapshots for details.")
                    } else {
                        Text("Saved \(latest.date.formatted())")
                    }
                } else {
                    Text("Save a local copy from your relays and download media and profile pictures, including from other authors. Off keeps saved copies.")
                }
            }
        }
        .task { await library.reload() }
        .sheet(isPresented: $showViewer) { SnapshotViewerSheet(rootID: id) }
        .sheet(item: $share) { SnapshotShareView(share: $0) }
    }
}

private extension SnapshotMode {
    var label: LocalizedStringKey {
        switch self {
        case .off: return "Off"
        case .post: return "This post only"
        case .interactions: return "This post and interactions"
        }
    }
}

private struct SnapshotProgress: View {
    @ObservedObject private var library = SnapshotLibrary.shared
    var body: some View {
        HStack {
            ProgressView()
            Text(library.progress).font(.footnote)
            Spacer()
            Button("Cancel") { library.cancel() }.buttonStyle(.borderless)
        }
    }
}

private struct SnapshotShare: Identifiable {
    let url: URL
    var id: URL { url }
}

private struct SnapshotShareView: View {
    let share: SnapshotShare
    var body: some View {
        ActivityView(activityItems: [share.url])
            .onDisappear {
                let url = share.url
                Task.detached { try? FileManager.default.removeItem(at: url) }
            }
    }
}

struct SnapshotViewerSheet: View {
    var rootID: String? = nil
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var library = SnapshotLibrary.shared
    @State private var importing = false
    @State private var busy = false
    @State private var selected: SnapshotRecord?
    @State private var deleting: SnapshotRecord?
    @State private var share: SnapshotShare?

    var body: some View {
        NavigationView {
            List {
                Button { importing = true } label: { Label("Open ZIP archive", systemImage: "folder") }
                    .disabled(busy)
                if busy { ProgressView() }
                if library.activeID != nil { SnapshotProgress() }
                if let failure = library.failure { Text(failure).foregroundColor(.secondary) }
                if let rootID {
                    section("This post", items: library.records.filter { $0.rootID == rootID })
                }
                section(rootID == nil ? "Saved snapshots" : "Other snapshots",
                        items: library.records.filter { $0.rootID != rootID })
                if library.records.isEmpty && !busy {
                    Text("Save a snapshot from a post menu or open a Nostur ZIP archive.").foregroundColor(.secondary)
                }
            }
            .navigationTitle("Snapshots")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }.accessibilityLabel("Close")
                }
            }
            .task { await library.reload() }
            .fileImporter(isPresented: $importing, allowedContentTypes: [.zip]) { result in
                busy = true
                library.failure = nil
                Task {
                    defer { busy = false }
                    do {
                        let record = try await SnapshotFiles.shared.openZIP(result.get())
                        await library.reload()
                        selected = record
                    } catch { library.failure = error.localizedDescription }
                }
            }
            .sheet(item: $selected) { SnapshotReader(record: $0) }
            .sheet(item: $share) { SnapshotShareView(share: $0) }
            .alert("Delete this snapshot?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                   presenting: deleting) { record in
                Button("Delete", role: .destructive) {
                    Task {
                        do { try await SnapshotFiles.shared.delete(record); await library.reload() }
                        catch { library.failure = error.localizedDescription }
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: { _ in Text("Media used by other snapshots will be kept.") }
        }
        .navigationViewStyle(.stack)
    }

    @ViewBuilder private func section(_ title: LocalizedStringKey, items: [SnapshotRecord]) -> some View {
        if !items.isEmpty {
            Section(header: Text(title)) {
                ForEach(items) { record in
                    HStack {
                        Button { selected = record } label: {
                            VStack(alignment: .leading, spacing: 5) {
                                Text(verbatim: record.title).lineLimit(3).foregroundColor(.primary)
                                Text(record.date.formatted()).font(.caption).foregroundColor(.secondary)
                                Text(record.mode.label).font(.caption)
                                if record.missing > 0 {
                                    Label("\(record.missing) issues", systemImage: "exclamationmark.triangle").font(.caption)
                                }
                            }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                        }.buttonStyle(.plain)
                        Menu {
                            Button {
                                busy = true
                                Task {
                                    defer { busy = false }
                                    do { share = SnapshotShare(url: try await SnapshotFiles.shared.export(record)) }
                                    catch { library.failure = error.localizedDescription }
                                }
                            } label: { Label("Download", systemImage: "arrow.down.doc") }
                            Button(role: .destructive) { deleting = record } label: { Label("Delete", systemImage: "trash") }
                        } label: { Image(systemName: "ellipsis.circle").padding(8) }
                        .disabled(busy)
                        .accessibilityLabel("Snapshot actions")
                    }
                }
            }
        }
    }
}
