import SwiftUI
import AVKit
import ImageIO

/// No NRPost, profile lookups, URL previews or navigation into the live app.
private struct SnapshotDocument {
    let snapshot: PostSnapshot
    let folder: URL
    let lookup: [String: SnapshotEvent]
    let sections: [PostSnapshot.Section: [SnapshotEvent]]
    let zapRequests: [String: SnapshotEvent]
    let amounts: [String: Int64]
    let media: [String: [String]]
    let quotes: [String: [String]]

    init(snapshot: PostSnapshot, folder: URL) {
        self.snapshot = snapshot
        self.folder = folder
        var index = [String: SnapshotEvent]()
        var requests = [String: SnapshotEvent]()
        var amounts = [String: Int64]()
        var media = [String: [String]]()
        var quotes = [String: [String]]()
        for event in [snapshot.root] + snapshot.interactions + snapshot.embedded {
            index[event.id] = event
            if let address = event.coordinate { index[address] = event }
            if event.kind == 9735 {
                requests[event.id] = event.snapshotZapRequest
                if let invoice = event.tagValues("bolt11").first {
                    amounts[event.id] = YearReviewZap.invoice(invoice)?.millisats
                }
            }
            media[event.id] = event.snapshotMedia
            quotes[event.id] = event.quotedIDs.sorted()
        }
        lookup = index
        zapRequests = requests
        self.amounts = amounts
        self.media = media
        self.quotes = quotes
        sections = Dictionary(grouping: snapshot.interactions) { PostSnapshot.section($0, root: snapshot.root) }
    }

    func file(_ url: String) -> URL? {
        snapshot.media[url].map { folder.appendingPathComponent($0) }
    }

    func name(_ key: String) -> String {
        if let name = snapshot.profiles[key]?.name, !name.isEmpty { return name }
        return String(key.prefix(12)) + "…"
    }
}

private extension PostSnapshot.Section {
    var label: String {
        switch self {
        case .replies: return String(localized: "Replies")
        case .quotes: return String(localized: "Quotes")
        case .reposts: return String(localized: "Reposts")
        case .reactions: return String(localized: "Reactions")
        case .zaps: return String(localized: "Zaps")
        }
    }
}

struct SnapshotReader: View {
    let record: SnapshotRecord
    @Environment(\.dismiss) private var dismiss
    @State private var document: SnapshotDocument?
    @State private var errorText: String?
    @State private var selection = PostSnapshot.Section.replies

    var body: some View {
        NavigationView {
            Group {
                if let document {
                    List {
                        Section {
                            Text("Saved \(record.date.formatted())").font(.caption).foregroundColor(.secondary)
                            if record.imported {
                                Text("Imported archive. Media and completeness are supplied by the archive creator.")
                                    .font(.caption).foregroundColor(.secondary)
                            }
                            if record.missing > 0 {
                                DisclosureGroup("Unavailable items and warnings (\(record.missing))") {
                                    ForEach(document.snapshot.warnings + document.snapshot.missing, id: \.self) {
                                        Text(verbatim: $0).font(.caption).textSelection(.enabled)
                                    }
                                }
                            }
                            SnapshotRow(document: document, event: document.snapshot.root)
                        }
                        if !document.snapshot.interactions.isEmpty {
                            Section {
                                Picker("Interactions", selection: $selection) {
                                    ForEach(PostSnapshot.Section.allCases, id: \.self) { part in
                                        Text("\(part.label) (\(document.sections[part]?.count ?? 0))").tag(part)
                                    }
                                }.pickerStyle(.menu)
                                ForEach(document.sections[selection] ?? []) { event in
                                    SnapshotRow(document: document, event: event)
                                }
                            }
                        } else if record.mode == .interactions {
                            Text("No interactions were captured.")
                        }
                        if !document.snapshot.embedded.isEmpty {
                            NavigationLink {
                                List(document.snapshot.embedded) { event in
                                    SnapshotRow(document: document, event: event)
                                }.navigationTitle("Embedded posts")
                            } label: { Text("Embedded posts (\(document.snapshot.embedded.count))") }
                        }
                    }
                    .listStyle(.plain)
                } else if let errorText { Text(errorText) }
                else { ProgressView() }
            }
            .navigationTitle("Snapshot")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }.accessibilityLabel("Close")
                }
            }
            .task {
                do {
                    let snapshot = try await SnapshotFiles.shared.load(record)
                    let folder = await SnapshotFiles.shared.mediaFolder(record)
                    let loaded = await Task.detached { SnapshotDocument(snapshot: snapshot, folder: folder) }.value
                    selection = PostSnapshot.Section.allCases.first { loaded.sections[$0] != nil } ?? .replies
                    document = loaded
                } catch { errorText = error.localizedDescription }
            }
        }
        .navigationViewStyle(.stack)
    }
}

private struct SnapshotRow: View {
    let document: SnapshotDocument
    let event: SnapshotEvent
    var embedded = false

    var body: some View {
        let request = document.zapRequests[event.id]
        let pubkey = request?.pubkey ?? event.pubkey
        let anonymous = event.kind == 9735 && request == nil
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                if !anonymous, let picture = document.snapshot.profiles[pubkey]?.picture,
                   let url = document.file(picture) {
                    SnapshotPicture(url: url, avatar: true).frame(width: 42, height: 42).clipShape(Circle())
                } else {
                    Image(systemName: "person.crop.circle").font(.title).foregroundColor(.secondary)
                }
                VStack(alignment: .leading) {
                    Text(verbatim: anonymous ? String(localized: "Anonymous or unknown") : document.name(pubkey))
                        .font(.headline).lineLimit(2)
                    Text(Date(timeIntervalSince1970: Double(event.createdAt)).formatted()).font(.caption).foregroundColor(.secondary)
                }
            }
            if let parent = event.parentId, parent != document.snapshot.root.id, let post = document.lookup[parent] {
                Text("Reply to \(document.name(post.pubkey)) · \(post.preview.prefix(90))")
                    .font(.caption).foregroundColor(.secondary).lineLimit(3)
            }
            if event.kind == 9735 {
                if let msats = document.amounts[event.id] {
                    Label("Zap receipt · \(msats / 1000) sats", systemImage: "bolt.fill")
                } else { Label("Zap receipt", systemImage: "bolt.fill") }
                if let request, !request.content.isEmpty { Text(verbatim: request.content) }
            } else if event.kind == 6 || event.kind == 16 {
                Label("Reposted", systemImage: "arrow.2.squarepath").foregroundColor(.secondary)
            } else {
                if let title = event.tagValues("title").first { Text(verbatim: title).font(.title3.bold()) }
                Text(verbatim: event.content).textSelection(.enabled)
            }
            ForEach(document.media[event.id] ?? [], id: \.self) { source in
                if let url = document.file(source) {
                    if PostSnapshot.movieTypes.contains(url.pathExtension) {
                        SnapshotPlayer(url: url)
                    } else { SnapshotPicture(url: url) }
                } else {
                    Label("Media unavailable", systemImage: "photo").foregroundColor(.secondary)
                }
            }
            if !embedded {
                ForEach(document.quotes[event.id] ?? [], id: \.self) { id in
                    if let quoted = document.lookup[id] {
                        if quoted.id != document.snapshot.root.id {
                            SnapshotEmbeddedRow(document: document, event: quoted)
                        }
                    } else { Text("Embedded post unavailable").foregroundColor(.secondary) }
                }
            }
        }
        .padding(.vertical, 6)
    }
}

// Type erasure breaks the recursive view type. Only one embed is expanded
// inline, and the complete collection is available from Embedded posts.
private struct SnapshotEmbeddedRow: View {
    let document: SnapshotDocument
    let event: SnapshotEvent
    var body: some View {
        AnyView(SnapshotRow(document: document, event: event, embedded: true))
            .padding(10).overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.secondary.opacity(0.35)))
    }
}

private struct SnapshotPicture: View {
    let url: URL
    var avatar = false
    @State private var image: UIImage?
    @State private var animation: Data?
    @State private var failed = false

    var body: some View {
        Group {
            if let animation, let image {
                GIFImage(data: animation, isPlaying: .constant(true))
                    .aspectRatio(image.size, contentMode: avatar ? .fill : .fit)
            } else if let image {
                Image(uiImage: image).resizable().aspectRatio(contentMode: avatar ? .fill : .fit)
            } else if failed { Image(systemName: "photo") }
            else { ProgressView() }
        }
        .task(id: url) {
            let path = url
            let small = avatar
            let decoded = await Task.detached(priority: .utility) { () -> (UIImage?, Data?) in
                guard let source = CGImageSourceCreateWithURL(path as CFURL, nil),
                      let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                        kCGImageSourceCreateThumbnailFromImageAlways: true,
                        kCGImageSourceCreateThumbnailWithTransform: true,
                        kCGImageSourceShouldCacheImmediately: true,
                        kCGImageSourceThumbnailMaxPixelSize: small ? 150 : 1600
                      ] as CFDictionary) else { return (nil, nil) }
                if path.pathExtension == "gif", let data = try? Data(contentsOf: path, options: .mappedIfSafe),
                   ProfileImageSafety.isSafeAnimatedImage(data, policy: small ? .profilePicture : .post) {
                    return (UIImage(cgImage: cg), data)
                }
                return (UIImage(cgImage: cg), nil)
            }.value
            guard !Task.isCancelled else { return }
            image = decoded.0
            animation = decoded.1
            failed = image == nil
        }
    }
}

private struct SnapshotPlayer: View {
    let url: URL
    @State private var player: AVPlayer?
    var body: some View {
        VideoPlayer(player: player)
            .frame(height: 220)
            .onAppear {
                let asset = AVURLAsset(url: url, options: [
                    AVURLAssetReferenceRestrictionsKey: AVAssetReferenceRestrictions.forbidAll.rawValue
                ])
                player = AVPlayer(playerItem: AVPlayerItem(asset: asset))
            }
            .onDisappear { player?.pause(); player = nil }
    }
}
