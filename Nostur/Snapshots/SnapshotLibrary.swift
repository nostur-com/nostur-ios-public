import SwiftUI
import NavigationBackport
import UniformTypeIdentifiers

@MainActor
final class SnapshotLibrary: ObservableObject {
    static let shared = SnapshotLibrary()
    @Published private(set) var index: (records: [SnapshotRecord], authors: [SnapshotAuthorGroup]) = ([], [])
    var records: [SnapshotRecord] { index.records }
    @Published private(set) var activeID: String?
    @Published private(set) var progress = ""
    @Published private(set) var pendingMode: SnapshotMode = .off
    @Published var failure: String?
    @Published private var disabled = Set(UserDefaults.standard.stringArray(forKey: "snapshotOff") ?? [])
    private var capture: Task<Void, Never>?

    func reload() async {
        do { index = try await SnapshotFiles.shared.libraryIndex() }
        catch { failure = error.localizedDescription }
    }

    func latest(_ id: String) -> SnapshotRecord? {
        records.first { $0.rootID == id && !$0.imported }
    }

    func mode(_ id: String) -> SnapshotMode {
        if activeID == id { return pendingMode }
        return disabled.contains(id) ? .off : latest(id)?.mode ?? .off
    }

    func select(_ mode: SnapshotMode, id: String, account: String, includePrivateReplies: Bool = false) {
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
                _ = try await collector.run(id: id, mode: mode, account: account, includePrivateReplies: includePrivateReplies)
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

struct PostSnapshotSheet: View {
    let id: String
    let account: String
    let restricted: Bool
    let canCapture: Bool
    let rootDismiss: () -> Void
    @Environment(\.theme) private var theme
    @ObservedObject private var library = SnapshotLibrary.shared
    @State private var loaded = false

    var body: some View {
        NXList {
            if !loaded {
                ProgressView()
            } else if canCapture {
                SnapshotOptions(id: id, account: account, restricted: restricted)
            }
            if library.activeID == id { SnapshotProgress() }
            if let failure = library.failure {
                Text(failure).font(.footnote).foregroundColor(.secondary)
            }
            SavedSnapshots(items: library.records.filter { $0.rootID == id })
            NavigationLink { SnapshotCollection(rootDismiss: rootDismiss) } label: {
                Label("View all snapshots", systemImage: "archivebox")
                    .foregroundColor(theme.accent)
            }
        }
        .navigationTitle("Snapshot")
        .navigationBarTitleDisplayMode(.inline)
        .tint(theme.accent)
        .toolbar {
            ToolbarItem(placement: .primaryAction) { SnapshotSpecificationLink() }
            ToolbarItem(placement: .cancellationAction) {
                Button { rootDismiss() } label: { Image(systemName: "xmark") }
                    .accessibilityLabel("Close")
            }
        }
        .task {
            await library.reload()
            loaded = true
        }
    }
}

private struct SnapshotOptions: View {
    @State private var includePrivateReplies = false
    let id: String
    let account: String
    let restricted: Bool
    @Environment(\.theme) private var theme
    @ObservedObject private var library = SnapshotLibrary.shared

    var body: some View {
        let current = library.mode(id)
        Section {
            Toggle("Include private replies", isOn: $includePrivateReplies)
                .tint(theme.accent)
        } footer: {
            Text("With interactions, also save private reply text already on this device for this account. ZIPs never include private replies.")
        }
        .disabled(library.activeID != nil)
        Section {
            choice(.off, current: current)
            choice(.post, current: current, detail: "Include media, quoted posts, profiles and profile pictures.")
            choice(.interactions, current: current, detail: "Also include replies, reposts, quotes, reactions, zaps and their authors.")
            if current != .off && library.activeID == nil {
                Button { save(current) } label: {
                    Label("Save another snapshot", systemImage: "plus.circle")
                        .foregroundColor(theme.accent)
                }
            }
        } header: {
            Text("What to save")
        } footer: {
            if let active = library.activeID, active != id {
                Text("A snapshot of another post is being saved.")
            } else if restricted {
                Text("Restricted post. Saved locally from available events. ZIP export is unavailable.")
            } else {
                Text("Choosing a save option downloads a copy to this device.")
            }
        }
        .disabled(library.activeID != nil)
    }

    private func save(_ mode: SnapshotMode) {
        library.select(mode, id: id, account: account, includePrivateReplies: includePrivateReplies)
        includePrivateReplies = false
    }

    private func choice(_ mode: SnapshotMode, current: SnapshotMode, detail: LocalizedStringKey? = nil) -> some View {
        Button {
            guard current != mode else { return }
            save(mode)
        } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(mode.label).foregroundColor(.primary)
                    if let detail {
                        Text(detail).font(.footnote).foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 0)
                if current == mode {
                    Image(systemName: "checkmark").foregroundColor(theme.accent)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(current == mode ? .isSelected : [])
    }
}

extension SnapshotMode {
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
    @Environment(\.dismiss) private var dismiss
    @Environment(\.theme) private var theme

    var body: some View {
        NBNavigationStack {
            SnapshotCollection { dismiss() }
        }
        .tint(theme.accent)
        .presentationBackgroundCompat(theme.listBackground)
    }
}

struct SnapshotSpecificationLink: View {
    @Environment(\.theme) private var theme
    static let url = URL(string: "https://github.com/nostur-com/nids/blob/main/05.md")!

    var body: some View {
        Link(destination: Self.url) {
            Image(systemName: "info.circle").foregroundColor(theme.accent)
        }
        .accessibilityLabel("About the snapshot format (NID-05)")
    }
}

private struct SnapshotCollection: View {
    let rootDismiss: () -> Void
    @Environment(\.theme) private var theme
    @ObservedObject private var library = SnapshotLibrary.shared
    @State private var importing = false
    @State private var busy = false
    @State private var imported: SnapshotRecord?
    @State private var showImported = false

    var body: some View {
        NXList {
            Button { importing = true } label: {
                Label("Import ZIP archive", systemImage: "square.and.arrow.down")
                    .foregroundColor(theme.accent)
            }
            .disabled(busy)
            if busy { ProgressView() }
            if library.activeID != nil { SnapshotProgress() }
            if let failure = library.failure { Text(failure).foregroundColor(.secondary) }
            ForEach(library.index.authors) { group in
                SavedSnapshots(items: group.records, author: group)
            }
            if library.records.isEmpty && !busy {
                Text("Save a snapshot from a post menu or import a ZIP archive.").foregroundColor(.secondary)
            }
        }
        .navigationTitle("Snapshots")
        .navigationBarTitleDisplayMode(.inline)
        .tint(theme.accent)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button(action: rootDismiss) { Image(systemName: "xmark") }.accessibilityLabel("Close")
            }
            ToolbarItem(placement: .primaryAction) { SnapshotSpecificationLink() }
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
                    imported = record
                    showImported = true
                } catch { library.failure = error.localizedDescription }
            }
        }
        .nbNavigationDestination(isPresented: $showImported) {
            if let imported { SnapshotReader(record: imported) }
        }
    }
}

private struct SnapshotAuthorHeader: View {
    let group: SnapshotAuthorGroup

    var body: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(randomColor(seed: group.id))
                .frame(width: 28, height: 28)
                .overlay {
                    if let picture = group.picture {
                        SnapshotPicture(url: picture, avatar: true)
                            .id(picture)
                    }
                }
                .clipShape(Circle())
                .accessibilityHidden(true)
            if let name = group.name {
                Text(verbatim: name)
            } else if SnapshotEvent.isHex(group.id, length: 64) {
                let key = npub(group.id)
                Text(verbatim: "\(key.prefix(12))…\(key.suffix(4))")
            } else {
                Text("Unknown author")
            }
        }
        .font(.subheadline.weight(.semibold))
        .foregroundColor(.primary)
        .lineLimit(1)
        .textCase(nil)
        .accessibilityAddTraits(.isHeader)
    }
}

private struct SavedSnapshots: View {
    let items: [SnapshotRecord]
    var author: SnapshotAuthorGroup? = nil
    private var forPost: Bool { author == nil }
    @ObservedObject private var library = SnapshotLibrary.shared
    @State private var exporting: UUID?
    @Environment(\.theme) private var theme
    @State private var deleting: SnapshotRecord?
    @State private var share: SnapshotShare?

    var body: some View {
        if !items.isEmpty {
            Section {
                ForEach(items) { record in
                    HStack {
                        NavigationLink { SnapshotReader(record: record) } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                if !forPost {
                                    Text(verbatim: record.title).lineLimit(1).foregroundColor(.primary)
                                }
                                Text(record.date, format: .dateTime.day().month().year().hour().minute())
                                    .font(forPost ? .body : .footnote)
                                    .foregroundColor(forPost ? .primary : .secondary)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        Menu {
                            Button {
                                exporting = record.id
                                library.failure = nil
                                Task {
                                    defer { exporting = nil }
                                    do { share = SnapshotShare(url: try await SnapshotFiles.shared.export(record)) }
                                    catch { library.failure = error.localizedDescription }
                                }
                            } label: { Label("Download", systemImage: "arrow.down.doc") }
                            .disabled(record.restricted == true)
                            Button(role: .destructive) { deleting = record } label: { Label("Delete", systemImage: "trash") }
                        } label: {
                            if exporting == record.id {
                                ProgressView().padding(8)
                            } else {
                                Image(systemName: "ellipsis.circle").foregroundColor(theme.accent).padding(8)
                            }
                        }
                        .buttonStyle(.borderless)
                        .disabled(exporting != nil)
                        .accessibilityLabel("Snapshot actions")
                    }
                }
            } header: {
                if let author {
                    SnapshotAuthorHeader(group: author)
                } else {
                    Text("Saved snapshots")
                }
            }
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
    }
}
