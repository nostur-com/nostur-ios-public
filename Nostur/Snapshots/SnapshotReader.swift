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
    let text: [String: String]
    let media: [String: [String]]
    let quotes: [String: [String]]

    let replies: [SnapshotReply]

    init(snapshot: PostSnapshot, folder: URL, nested: Bool) {
        self.snapshot = snapshot
        self.folder = folder
        var index = [String: SnapshotEvent]()
        var requests = [String: SnapshotEvent]()
        var amounts = [String: Int64]()
        var text = [String: String]()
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
            let sources = event.snapshotMedia
            media[event.id] = sources
            let saved = Set(sources.filter { snapshot.media[$0] != nil })
            text[event.id] = event.snapshotText(renderedMedia: saved)
            quotes[event.id] = event.quotedIDs.sorted()
        }
        lookup = index
        zapRequests = requests
        self.amounts = amounts
        self.text = text
        self.media = media
        self.quotes = quotes
        sections = Dictionary(grouping: snapshot.interactions) { PostSnapshot.section($0, root: snapshot.root) }
        let events = sections[.replies] ?? []
        replies = nested ? SnapshotReply.thread(events) : events.map { SnapshotReply(event: $0) }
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

// Flatten before rendering so even a very deep thread stays lazy. Only the
// visible branch columns need continuation rails, regardless of thread depth.
struct SnapshotReply: Identifiable {
    let event: SnapshotEvent
    var id: String { event.id }
    var inset: CGFloat = 0
    var rails: [CGFloat] = []
    var branchFrom: CGFloat?
    var last = true
    var linear = false
    var hasChildren = false

    static func thread(_ events: [SnapshotEvent]) -> [SnapshotReply] {
        let sorted = events.sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
        var ids = Set(sorted.map(\.id))
        ids.formUnion(sorted.compactMap(\.coordinate))
        var roots = [SnapshotEvent]()
        var children = [String: [SnapshotEvent]]()
        for event in sorted {
            if let parent = event.parentId, ids.contains(parent) {
                children[parent, default: []].append(event)
            } else {
                roots.append(event)
            }
        }
        var rows = [SnapshotReply]()
        var seen = Set<String>()
        // Second pass preserves disconnected cycles in imported data, once per ID.
        for root in roots + sorted where !seen.contains(root.id) {
            var stack = [SnapshotReply(event: root)]
            while var row = stack.popLast() {
                guard seen.insert(row.id).inserted else { continue }
                var replies = children.removeValue(forKey: row.id) ?? []
                if let address = row.event.coordinate {
                    replies += children.removeValue(forKey: address) ?? []
                }
                row.hasChildren = !replies.isEmpty
                rows.append(row)
                let step = NestedThreadMetrics.stepInset(parentHasMultipleChildren: replies.count > 1, currentVisualInset: row.inset)
                var rails = row.rails
                if let from = row.branchFrom, !row.last { rails.append(from) }
                for child in replies.reversed() {
                    stack.append(SnapshotReply(event: child, inset: row.inset + step, rails: rails,
                                               branchFrom: step > 0 ? row.inset : nil,
                                               last: child.id == replies.last?.id, linear: replies.count == 1))
                }
            }
        }
        return rows
    }
}

struct SnapshotReader: View {
    let record: SnapshotRecord
    @Environment(\.theme) private var theme
    @State private var document: SnapshotDocument?
    @State private var errorText: String?

    var body: some View {
        Group {
            if let document {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        Box(navMode: .noNavigation) {
                            SnapshotRow(document: document, event: document.snapshot.root, detail: true)
                                .padding(.bottom, 12)
                        }
                        ForEach(document.replies) { reply in
                            Box(navMode: .noNavigation, showGutter: !reply.hasChildren) {
                                SnapshotRow(document: document, event: reply.event)
                                    .padding(.bottom, 12)
                            }
                            .padding(.leading, reply.inset)
                            .overlay { SnapshotRails(row: reply).allowsHitTesting(false) }
                        }
                    }
                }
            } else if let errorText { Text(errorText) }
            else { ProgressView() }
        }
        .background(theme.listBackground)
        .navigationTitle("Snapshot")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                if let document {
                    NavigationLink {
                        SnapshotDetails(record: record, document: document)
                    } label: {
                        Image(systemName: "info.circle").foregroundColor(theme.accent)
                    }
                    .accessibilityLabel("Snapshot information")
                }
            }
        }
        .task {
            guard document == nil else { return }
            do {
                let snapshot = try await SnapshotFiles.shared.load(record)
                let folder = await SnapshotFiles.shared.mediaFolder(record)
                let nested = SettingsStore.shared.nestedRepliesEnabled
                document = await Task.detached {
                    SnapshotDocument(snapshot: snapshot, folder: folder, nested: nested)
                }.value
            } catch { errorText = error.localizedDescription }
        }
    }
}

private struct SnapshotRails: View {
    typealias Metrics = NestedThreadMetrics
    let row: SnapshotReply
    @Environment(\.theme) private var theme

    var body: some View {
        GeometryReader { proxy in
            let height = proxy.size.height
            Path { path in
                func spine(_ inset: CGFloat, _ top: CGFloat, _ bottom: CGFloat) {
                    let x = inset + Metrics.spineX
                    path.move(to: CGPoint(x: x, y: top))
                    path.addLine(to: CGPoint(x: x, y: bottom))
                }
                for inset in row.rails { spine(inset, 0, height) }
                if row.linear { spine(row.inset, 0, DIMENSIONS.BOX_PADDING) }
                if row.hasChildren { spine(row.inset, Metrics.spineBelowPfpY, height) }
            }
            .stroke(theme.lineColor, lineWidth: Metrics.lineWidth)
            if let from = row.branchFrom {
                BranchRailShape(railHeight: height, spineX: from + Metrics.spineX, midY: Metrics.branchY,
                                endX: Metrics.branchEndX(stepInset: row.inset),
                                cornerRadius: Metrics.cornerRadius, isLastSibling: row.last)
                    .stroke(theme.lineColor, lineWidth: Metrics.lineWidth)
            }
        }
    }
}

private struct SnapshotDetails: View {
    let record: SnapshotRecord
    let document: SnapshotDocument

    var body: some View {
        let snapshot = document.snapshot
        NXList {
            Section {
                Text("Saved \(record.date.formatted())")
                Text(record.mode.label)
                if record.imported {
                    Text("Imported archive. Media and completeness are supplied by the archive creator.")
                        .font(.footnote).foregroundColor(.secondary)
                }
                Link("Snapshot format (NID-05)", destination: SnapshotSpecificationLink.url)
            }
            Section {
                ForEach(PostSnapshot.Section.allCases, id: \.self) { part in
                    if let events = document.sections[part] {
                        NavigationLink {
                            SnapshotPosts(document: document, events: events).navigationTitle(part.label)
                        } label: { Text("\(part.label) (\(events.count))") }
                    }
                }
                if !snapshot.embedded.isEmpty {
                    NavigationLink {
                        SnapshotPosts(document: document, events: snapshot.embedded).navigationTitle("Embedded posts")
                    } label: { Text("Embedded posts (\(snapshot.embedded.count))") }
                }
            }
            let issues = snapshot.warnings + snapshot.missing
            if !issues.isEmpty {
                Section {
                    ForEach(issues.indices, id: \.self) { index in
                        Text(verbatim: issues[index]).font(.footnote).textSelection(.enabled)
                    }
                } header: { Text("Unavailable items and warnings (\(issues.count))") }
            }
        }
        .navigationTitle("Snapshot information")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct SnapshotPosts: View {
    let document: SnapshotDocument
    let events: [SnapshotEvent]
    @Environment(\.theme) private var theme

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(events) { event in
                    Box(navMode: .noNavigation) {
                        SnapshotRow(document: document, event: event).padding(.bottom, 12)
                    }
                }
            }
        }
        .background(theme.listBackground)
    }
}

private struct SnapshotRow: View {
    let document: SnapshotDocument
    let event: SnapshotEvent
    var detail = false
    var embedded = false
    @Environment(\.theme) private var theme

    private var request: SnapshotEvent? { document.zapRequests[event.id] }
    private var pubkey: String { request?.pubkey ?? event.pubkey }
    private var anonymous: Bool { event.kind == 9735 && request == nil }

    var body: some View {
        Group {
            if detail {
                PostColumns.detail {
                    avatar
                    header
                    Spacer(minLength: 0)
                } content: {
                    content
                    if !document.snapshot.interactions.isEmpty { counts }
                }
            } else {
                PostColumns.reply {
                    avatar
                } content: {
                    header
                    content
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var avatar: some View {
        Group {
            if !anonymous, let picture = document.snapshot.profiles[pubkey]?.picture,
               let url = document.file(picture) {
                SnapshotPicture(url: url, avatar: true)
            } else {
                Image(systemName: "person.crop.circle").resizable().foregroundColor(.secondary)
            }
        }
        .frame(width: DIMENSIONS.POST_ROW_PFP_DIAMETER, height: DIMENSIONS.POST_ROW_PFP_DIAMETER)
        .clipShape(Circle())
    }

    private var header: some View {
        VStack(alignment: .leading) {
            PostHeaderView(pubkey: pubkey, name: anonymous ? String(localized: "Anonymous or unknown") : document.name(pubkey),
                           via: event.tagValues("client").first, createdAt: Date(timeIntervalSince1970: Double(event.createdAt)),
                           displayUserAgentEnabled: SettingsStore.shared.displayUserAgentEnabled, singleLine: !detail, isDetail: detail)
        }
        .environment(\.nxViewingContext, [.preview])
    }

    private var counts: some View {
        VStack {
            Divider()
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 16) {
                    ForEach(PostSnapshot.Section.allCases, id: \.self) { part in
                        if let events = document.sections[part] {
                            NavigationLink {
                                SnapshotPosts(document: document, events: events).navigationTitle(part.label)
                            } label: { Text("\(events.count) \(part.label)") }
                        }
                    }
                }
                .font(.system(size: 14))
                .foregroundColor(.secondary)
                .buttonStyle(.plain)
            }
        }
        .padding(.top, 10)
    }

    @ViewBuilder private var content: some View {
        if event.kind == 9735 {
            if let msats = document.amounts[event.id] {
                Label("Zap receipt · \(msats / 1000) sats", systemImage: "bolt.fill")
            } else { Label("Zap receipt", systemImage: "bolt.fill") }
            if let request, !request.content.isEmpty { Text(verbatim: request.content) }
        } else if event.kind == 6 || event.kind == 16 {
            Label("Reposted", systemImage: "arrow.2.squarepath").foregroundColor(.secondary)
        } else {
            if let title = event.tagValues("title").first { Text(verbatim: title).font(.title3.bold()) }
            if let text = document.text[event.id], !text.isEmpty {
                Text(verbatim: text).font(.nosturBody()).textSelection(.enabled)
            }
        }
        ForEach(document.media[event.id] ?? [], id: \.self) { source in
            if let url = document.file(source) {
                if PostSnapshot.movieTypes.contains(url.pathExtension) {
                    SnapshotPlayer(url: url)
                } else { SnapshotPicture(url: url) }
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
