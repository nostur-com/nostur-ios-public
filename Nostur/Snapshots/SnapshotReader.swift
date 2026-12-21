import NavigationBackport
import SwiftUI
import AVKit
import ImageIO

/// The viewer's moderation choices stay local, including for imported ZIPs.
struct SnapshotModeration {
    var blocked: Set<String> = []
    var own: Set<String> = []
    var mutedWords: [String] = []
    var allowed: (@Sendable (String) -> Bool)?

    @MainActor static func current() -> Self {
        var policy = Self(blocked: AppState.shared.bgAppState.blockedPubkeys,
                          own: AccountsState.shared.bgAccountPubkeys.union(AnonReplySession.shared.bgAnonPubkeys),
                          mutedWords: AppState.shared.bgAppState.mutedWords)
        if WOT_FILTER_ENABLED() { policy.allowed = { WebOfTrust.shared.isAllowed($0) } }
        return policy
    }

    func trustedReplies(_ replies: [SnapshotEvent], root: String) -> Set<String> {
        guard let allowed else { return Set(replies.map(\.id)) }
        let trusted = own.union([root]).union(Set(replies.map(\.pubkey)).filter(allowed))
        if replies.allSatisfy({ trusted.contains($0.pubkey) }) { return Set(replies.map(\.id)) }

        // Feed the live partitioner a cycle-free forest. Bound recursive depth
        // for untrusted imports, leaving the full iterative layout unrestricted.
        struct Node {
            let post: SnapshotEvent
            let children: [Node]
        }
        var roots = [Node]()
        var children = [String: [Node]]()
        for row in SnapshotReply.thread(replies).reversed() {
            let node = Node(post: row.event, children: children.removeValue(forKey: row.id) ?? [])
            if let parent = row.parent, row.depth % 64 != 0 {
                children[parent, default: []].append(node)
            } else {
                roots.append(node)
            }
        }
        let partition = NestedReplyWoTPartition.partition(
            roots, isInWoT: { trusted.contains($0.post.pubkey) }, author: { $0.post.pubkey },
            children: { $0.children }, replacingChildren: { Node(post: $0.post, children: $1) }
        )
        var visible = Set<String>()
        var stack = partition.main
        while let node = stack.popLast() {
            visible.insert(node.post.id)
            stack.append(contentsOf: node.children)
        }
        return visible
    }
}

/// Immutable index of saved content. Opening it never resolves live profiles or web previews.
struct SnapshotDocument {
    let snapshot: PostSnapshot
    let folder: URL
    let lookup: [String: SnapshotEvent]
    let sections: [PostSnapshot.Section: [SnapshotEvent]]
    let zapRequests: [String: SnapshotEvent]
    let amounts: [String: Int64]
    let blocks: [String: [SnapshotBlock]]
    let activity: [String: [PostSnapshot.Section: [SnapshotEvent]]]
    let replies: [SnapshotReply]
    let moreReplies: [SnapshotReply]
    let hiddenIDs: Set<String>
    let zapRecipients: Set<String>
    let privateIDs: Set<String>

    init(snapshot: PostSnapshot, folder: URL, nested: Bool, moderation: SnapshotModeration = .init(),
         privateReplies: [SnapshotEvent] = []) {
        privateIDs = Set(privateReplies.map(\.id))
        let interactions = (snapshot.interactions + privateReplies)
        self.snapshot = snapshot
        self.folder = folder
        zapRecipients = Set(snapshot.profiles.compactMap { key, profile -> String? in
            guard let metadata = profile.metadata,
                  let fields = try? JSONSerialization.jsonObject(with: Data(metadata.content.utf8)) as? [String: Any]
            else { return nil }
            return ["lud16", "lud06"].contains { (fields[$0] as? String)?.isEmpty == false } ? key : nil
        })
        var index = [String: SnapshotEvent]()
        var requests = [String: SnapshotEvent]()
        var amounts = [String: Int64]()
        var blocks = [String: [SnapshotBlock]]()
        var activity = [String: [PostSnapshot.Section: [SnapshotEvent]]]()
        for event in [snapshot.root] + interactions + snapshot.embedded {
            index[event.id] = event
            if let address = event.coordinate { index[address] = event }
            if event.kind == 9735 {
                requests[event.id] = event.snapshotZapRequest
                if let invoice = event.tagValues("bolt11").first {
                    amounts[event.id] = YearReviewZap.invoice(invoice)?.millisats
                }
            }
            if privateIDs.contains(event.id) {
                blocks[event.id] = [.text(SnapshotMentions(event.content).rendered(profiles: snapshot.profiles))]
            } else if event.kind != 6 && event.kind != 16 && (event.kind != 9735 || requests[event.id] != nil) {
                blocks[event.id] = SnapshotBlock.build(event, body: requests[event.id]?.content ?? event.content,
                                                       profiles: snapshot.profiles)
            }
        }
        lookup = index
        zapRequests = requests
        self.amounts = amounts
        self.blocks = blocks
        let excluded = Set((interactions + snapshot.embedded).filter {
            moderation.blocked.contains($0.pubkey) ||
            moderation.blocked.contains(requests[$0.id]?.pubkey ?? "") ||
            !notMutedWords(in: requests[$0.id]?.content ?? $0.content, mutedWords: moderation.mutedWords)
        }.map(\.id))
        let candidates = interactions.filter { !excluded.contains($0.id) }
        let allReplies = candidates.filter { PostSnapshot.section($0, root: snapshot.root) == .replies }
        let visible = moderation.trustedReplies(allReplies, root: snapshot.root.pubkey)
        let more = allReplies.filter { !visible.contains($0.id) }
        hiddenIDs = excluded.union(more.map(\.id))
        moreReplies = nested ? SnapshotReply.thread(more) : more.map { SnapshotReply(event: $0) }
        var grouped = [PostSnapshot.Section: [SnapshotEvent]]()
        for event in candidates where !hiddenIDs.contains(event.id) {
            let category = PostSnapshot.section(event, root: snapshot.root)
            grouped[category, default: []].append(event)
            let targets: Set<String>
            switch category {
            case .replies: targets = Set([event.parentId ?? snapshot.root.id])
            case .quotes: targets = event.quotedIDs
            default: targets = Set([event.tagValues("e").last, event.tagValues("a").last].compactMap { $0 })
            }
            for target in Set(targets.compactMap({ index[$0]?.id })) {
                activity[target, default: [:]][category, default: []].append(event)
            }
        }
        self.activity = activity
        sections = grouped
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
    var rails: [(inset: CGFloat, owner: String)] = []
    var branchFrom: CGFloat?
    var last = true
    var linear = false
    var subtreeCount = 1
    var hasChildren: Bool { subtreeCount > 1 }
    var parent: String?
    var depth = 0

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
            while let row = stack.popLast() {
                guard seen.insert(row.id).inserted else { continue }
                var replies = children.removeValue(forKey: row.id) ?? []
                if let address = row.event.coordinate {
                    replies += children.removeValue(forKey: address) ?? []
                }
                rows.append(row)
                let step = NestedThreadMetrics.stepInset(parentHasMultipleChildren: replies.count > 1, currentVisualInset: row.inset)
                var rails = row.rails
                if let from = row.branchFrom, let owner = row.parent, !row.last { rails.append((from, owner)) }
                for child in replies.reversed() {
                    stack.append(SnapshotReply(event: child, inset: row.inset + step, rails: rails,
                                               branchFrom: step > 0 ? row.inset : nil,
                                               last: child.id == replies.last?.id, linear: replies.count == 1,
                                               parent: row.id, depth: row.depth + 1))
                }
            }
        }
        // Preorder keeps descendants contiguous, so folding can skip a whole
        // subtree without visiting its children or rebuilding any post content.
        var ends = [Int]()
        for i in rows.indices.reversed() {
            while let next = ends.last, rows[next].depth > rows[i].depth { ends.removeLast() }
            rows[i].subtreeCount = (ends.last ?? rows.count) - i
            ends.append(i)
        }
        return rows
    }

    static func visible(_ rows: [Self], collapsed: Set<String>) -> [Self] {
        guard !collapsed.isEmpty else { return rows }
        var result = [Self]()
        var index = 0
        while index < rows.count {
            let row = rows[index]
            result.append(row)
            index += collapsed.contains(row.id) ? row.subtreeCount : 1
        }
        return result
    }
}

struct SnapshotReader: View {
    @AppStorage("activeAccountPublicKey") private var account = ""
    let record: SnapshotRecord
    @Environment(\.theme) private var theme
    @State private var showMore = false
    @State private var collapsed = Set<String>()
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
                        replyRows(document.replies, document: document)
                        if !document.moreReplies.isEmpty {
                            Divider().padding(.vertical, 8)
                            if showMore {
                                replyRows(document.moreReplies, document: document)
                            } else {
                                Button("Show more") { showMore = true }
                                    .padding(10).foregroundColor(theme.accent)
                            }
                        }
                    }
                }
                .modifier(SnapshotProfileNavigation(document: document))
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
        .task(id: account) {
            document = nil
            errorText = nil
            do {
                let snapshot = try await SnapshotFiles.shared.load(record)
                let folder = await SnapshotFiles.shared.mediaFolder(record)
                let nested = SettingsStore.shared.nestedRepliesEnabled
                let moderation = SnapshotModeration.current()
                let privateReplies = try await SnapshotFiles.shared.privateReplies(record, account: account)
                let loaded = await Task.detached {
                    SnapshotDocument(snapshot: snapshot, folder: folder, nested: nested, moderation: moderation, privateReplies: privateReplies)
                }.value
                if !Task.isCancelled { document = loaded }
            } catch { if !Task.isCancelled { errorText = error.localizedDescription } }
        }
    }

    private func replyRows(_ rows: [SnapshotReply], document: SnapshotDocument) -> some View {
        ForEach(SnapshotReply.visible(rows, collapsed: collapsed)) { reply in
            let folded = collapsed.contains(reply.id)
            VStack(alignment: .leading, spacing: 0) {
                if folded {
                    let key = reply.event.pubkey
                    CollapsedThreadButton(name: document.name(key), count: reply.subtreeCount, expand: {
                        withAnimation(.easeInOut(duration: 0.28)) { _ = collapsed.remove(reply.id) }
                    }) {
                        SnapshotAvatar(document: document, pubkey: key, size: NestedThreadMetrics.collapsedPfpSize)
                    }
                } else {
                    Box(navMode: .noNavigation, showGutter: false) {
                        SnapshotRow(document: document, event: reply.event)
                    }
                }
            }
            .padding(.leading, reply.inset)
            .overlay {
                SnapshotRails(row: reply, folded: folded) { id in
                    withAnimation(.easeInOut(duration: 0.28)) { _ = collapsed.insert(id) }
                }
            }
        }
    }
}

private struct SnapshotRails: View {
    typealias Metrics = NestedThreadMetrics
    let row: SnapshotReply
    let folded: Bool
    let collapse: (String) -> Void
    @Environment(\.theme) private var theme

    // Only the rail is interactive. Leave the avatar and expand label clear.
    private func target(_ id: String, inset: CGFloat, top: CGFloat, bottom: CGFloat) -> some View {
        Button { collapse(id) } label: {
            Color.clear.frame(width: Metrics.railHitWidth, height: max(0, bottom - top))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Collapse thread")
        .position(x: inset + Metrics.spineX, y: (top + bottom) / 2)
    }

    var body: some View {
        GeometryReader { proxy in
            let height = proxy.size.height
            let extra = folded ? (DIMENSIONS.POST_ROW_PFP_DIAMETER - Metrics.collapsedPfpSize) / 2 : 0
            let top = DIMENSIONS.BOX_PADDING + extra
            Path { path in
                func spine(_ inset: CGFloat, _ top: CGFloat, _ bottom: CGFloat) {
                    let x = inset + Metrics.spineX
                    path.move(to: CGPoint(x: x, y: top))
                    path.addLine(to: CGPoint(x: x, y: bottom))
                }
                for rail in row.rails { spine(rail.inset, 0, height) }
                if row.linear { spine(row.inset, 0, top) }
                if row.hasChildren && !folded { spine(row.inset, Metrics.spineBelowPfpY, height) }
            }
            .stroke(theme.lineColor, lineWidth: Metrics.lineWidth)
            .allowsHitTesting(false)
            ForEach(row.rails.indices, id: \.self) { i in
                target(row.rails[i].owner, inset: row.rails[i].inset, top: 0, bottom: height)
            }
            if row.hasChildren && !folded {
                target(row.id, inset: row.inset, top: Metrics.spineBelowPfpY, bottom: height)
            }
            if let parent = row.parent {
                if row.linear {
                    target(parent, inset: row.inset, top: 0, bottom: DIMENSIONS.BOX_PADDING)
                } else if let from = row.branchFrom {
                    BranchRailShape(railHeight: height, spineX: from + Metrics.spineX, midY: Metrics.branchY,
                                    endX: Metrics.branchEndX(stepInset: row.inset) + extra,
                                    cornerRadius: Metrics.cornerRadius, isLastSibling: row.last)
                        .stroke(theme.lineColor, lineWidth: Metrics.lineWidth)
                        .allowsHitTesting(false)
                    target(parent, inset: from, top: 0, bottom: row.last ? Metrics.branchY : height)
                }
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
                if snapshot.root.isRestricted { Label("Restricted post · Local only", systemImage: "lock") }
                if !document.privateIDs.isEmpty {
                    Text("Private replies are only visible to this account and are excluded from ZIPs.")
                }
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
                let embedded = snapshot.embedded.filter { !document.hiddenIDs.contains($0.id) }
                if !embedded.isEmpty {
                    NavigationLink {
                        SnapshotPosts(document: document, events: embedded).navigationTitle("Embedded posts")
                    } label: { Text("Embedded posts (\(embedded.count))") }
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
        .modifier(SnapshotProfileNavigation(document: document))
    }
}

private struct SnapshotAvatar: View {
    let document: SnapshotDocument
    let pubkey: String
    let size: CGFloat
    var anonymous = false

    var body: some View {
        Circle()
            .fill(anonymous ? Color.secondary : randomColor(seed: pubkey))
            .overlay(Circle().strokeBorder(.primary.opacity(0.12), lineWidth: 1))
            .frame(width: size, height: size)
            .overlay {
                if !anonymous, let picture = document.snapshot.profiles[pubkey]?.picture,
                   let url = document.file(picture) {
                    SnapshotPicture(url: url, avatar: true)
                }
            }
            .clipShape(Circle())
    }
}

private struct SnapshotRow: View {
    let document: SnapshotDocument
    let event: SnapshotEvent
    var detail = false
    var ancestors: [String] = []
    private var embedded: Bool { !ancestors.isEmpty }
    private var size: CGFloat { embedded ? 20 : DIMENSIONS.POST_ROW_PFP_DIAMETER }
    private var activity: [PostSnapshot.Section: [SnapshotEvent]] { document.activity[event.id] ?? [:] }
    @Environment(\.theme) private var theme

    private var request: SnapshotEvent? { document.zapRequests[event.id] }
    private var pubkey: String { request?.pubkey ?? event.pubkey }
    private var anonymous: Bool { event.kind == 9735 && request == nil }

    var body: some View {
        Group {
            if embedded {
                VStack(alignment: .leading) {
                    HStack(spacing: 5) {
                        avatar
                        Text(verbatim: document.name(pubkey)).fontWeightBold().lineLimit(1)
                        Group {
                            Text(verbatim: "·")
                            Ago(Date(timeIntervalSince1970: Double(event.createdAt))).equatable()
                            if let via = event.tagValues("client").first { Text("· via \(via)") }
                        }
                        .font(.subheadline).foregroundColor(.secondary).lineLimit(1)
                        Spacer(minLength: 0)
                    }
                    VStack(alignment: .leading) { content }
                }
                .modifier(EmbeddedPostFrame())
            } else if detail {
                PostColumns.detail {
                    avatar
                    header
                    Spacer(minLength: 0)
                    copyMenu
                } content: {
                    content
                    if document.snapshot.mode == .interactions { counts }
                }
            } else {
                PostColumns.reply {
                    avatar
                } content: {
                    HStack(alignment: .top) {
                        header
                        Spacer(minLength: 0)
                        copyMenu
                    }
                    content
                    if SettingsStore.shared.rowFooterEnabled && event.kind == 1 { footer }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var avatar: some View {
        SnapshotAvatar(document: document, pubkey: pubkey, size: size, anonymous: anonymous)
    }

    private var header: some View {
        VStack(alignment: .leading) {
            PostHeaderView(pubkey: pubkey, name: anonymous ? String(localized: "Anonymous or unknown") : document.name(pubkey),
                           via: event.tagValues("client").first, createdAt: Date(timeIntervalSince1970: Double(event.createdAt)),
                           displayUserAgentEnabled: SettingsStore.shared.displayUserAgentEnabled, singleLine: !detail,
                           restricted: event.isRestricted, isPrivate: document.privateIDs.contains(event.id), isDetail: detail)
        }
        .environment(\.nxViewingContext, [.preview])
    }

    private var copyMenu: some View {
        Menu {
            Button { UIPasteboard.general.string = event.content } label: {
                Label("Copy text", systemImage: "doc.on.doc")
            }
            Button { UIPasteboard.general.string = event.id } label: {
                Label("Copy event ID", systemImage: "number")
            }
        } label: { Image(systemName: "ellipsis").foregroundColor(theme.accent).frame(width: 24, height: 24) }
        .accessibilityLabel("Post options")
    }

    @ViewBuilder private func listLink<Label: View>(_ part: PostSnapshot.Section, events: [SnapshotEvent],
                                       @ViewBuilder label: () -> Label) -> some View {
        if events.isEmpty {
            label()
        } else {
            NavigationLink {
                SnapshotPosts(document: document, events: events).navigationTitle(part.label)
            } label: { label() }
        }
    }

    private func count(_ part: PostSnapshot.Section, _ title: LocalizedStringKey) -> some View {
        let events = activity[part] ?? []
        return listLink(part, events: events) {
            HStack(spacing: 2) { Text(events.count.formatted()); Text(title) }.lineLimit(1)
        }
    }

    private var counts: some View {
        VStack(spacing: 5) {
            Divider()
            HStack(spacing: 2) {
                count(.reactions, "reactions")
                Spacer()
                count(.reposts, "reposts")
                Spacer()
                count(.quotes, "mentions")
                Spacer()
                count(.zaps, "zaps")
            }
            .font(.system(size: 14))
            .foregroundColor(.gray)
            .buttonStyle(.plain)
            Divider()
            footer
        }
        .padding(.top, 10)
    }

    private func stat(_ part: PostSnapshot.Section, icon: String) -> some View {
        let items = (activity[part] ?? []) + (part == .reposts ? activity[.quotes] ?? [] : [])
        return listLink(part, events: items) {
            HStack(spacing: 5) {
                Image(systemName: icon)
                if !items.isEmpty { Text(items.count.formatted()) }
            }
        }
        .accessibilityLabel("\(items.count) \(part.label)")
    }

    // Read-only totals open saved events. No publishing or account actions.
    private var footer: some View {
        HStack {
            stat(.replies, icon: "bubble.left")
            Spacer()
            stat(.reposts, icon: "arrow.2.squarepath")
            Spacer()
            stat(.reactions, icon: "heart")
            Spacer()
            stat(.zaps, icon: "bolt")
                .opacity(activity[.zaps] == nil && !document.zapRecipients.contains(pubkey) ? 0.3 : 1)
        }
        .buttonStyle(.plain)
        .foregroundColor(theme.footerButtons)
        .font(.system(size: 14))
        .padding(.top, 10)
        .padding(.bottom, detail ? 5 : 21)
    }

    @ViewBuilder private var content: some View {
        if event.kind == 9735 {
            if let msats = document.amounts[event.id] {
                Label("Zap receipt · \(msats / 1000) sats", systemImage: "bolt.fill")
            } else { Label("Zap receipt", systemImage: "bolt.fill") }
        } else if event.kind == 6 || event.kind == 16 {
            Label("Reposted", systemImage: "arrow.2.squarepath").foregroundColor(.secondary)
        } else if let title = event.tagValues("title").first {
            Text(verbatim: title).font(.title3.bold())
        }
        let blocks = document.blocks[event.id] ?? []
        ForEach(blocks.indices, id: \.self) { i in
            switch blocks[i] {
            case .text(let text):
                Text(text).font(.nosturBody()).textSelection(.enabled).tint(theme.accent)
            case .link(let url):
                let tags = document.snapshot.linkPreviews?[url.absoluteString] ?? [:]
                Link(destination: url) {
                    PostLinkCard(url: url, tags: tags) {
                        if let source = tags["image"], let file = document.file(source) {
                            SnapshotPicture(url: file)
                        } else { PostLinkPlaceholder() }
                    }
                }
                .buttonStyle(.plain)
                .contextMenu {
                    Button { UIPasteboard.general.url = url } label: {
                        Label("Copy link", systemImage: "doc.on.doc")
                    }
                }
                .padding(.vertical, 10)
            case .media(let source):
                if let url = document.file(source) {
                    if PostSnapshot.movieTypes.contains(url.pathExtension) {
                        SnapshotPlayer(url: url)
                    } else { SnapshotPicture(url: url).padding(.vertical, 10) }
                } else {
                    Text(verbatim: source).lineLimit(1).foregroundColor(.secondary).textSelection(.enabled)
                }
            case .quote(let id):
                if let quoted = document.lookup[id] {
                    if !document.hiddenIDs.contains(quoted.id) && quoted.id != event.id && !ancestors.contains(quoted.id) {
                        if ancestors.count < 2 {
                            AnyView(SnapshotRow(document: document, event: quoted, ancestors: ancestors + [event.id]))
                                .padding(.vertical, 10)
                        } else {
                            NavigationLink {
                                SnapshotPosts(document: document, events: [quoted]).navigationTitle("Quoted post")
                            } label: {
                                Label(document.name(quoted.pubkey), systemImage: "quote.bubble")
                            }
                        }
                    }
                } else { Text("Embedded post unavailable").foregroundColor(.secondary) }
            }
        }
    }
}

// Register one destination outside the lazy rows, including for embedded posts.
private struct SnapshotProfileNavigation: ViewModifier {
    let document: SnapshotDocument
    @State private var destination: URL?

    func body(content: Content) -> some View {
        content
            .environment(\.openURL, OpenURLAction { url in
                guard url.scheme == "snapshot-profile" || url.scheme == "snapshot-tag" else { return .systemAction }
                destination = url
                return .handled
            })
            .nbNavigationDestination(isPresented: Binding(
                get: { destination != nil },
                set: { if !$0 { destination = nil } }
            )) {
                if let destination, destination.scheme == "snapshot-tag" {
                    let tag = "#" + destination.path
                    let snapshot = document.snapshot
                    let posts = [snapshot.root] + snapshot.interactions + snapshot.embedded
                    SnapshotPosts(document: document, events: posts.filter { !document.hiddenIDs.contains($0.id) && $0.content.localizedCaseInsensitiveContains(tag) })
                        .navigationTitle(tag)
                } else if let key = destination?.host, SnapshotEvent.isHex(key, length: 64) {
                    SnapshotProfileView(document: document, key: key)
                }
            }
    }
}

private struct SnapshotProfileView: View {
    let document: SnapshotDocument
    let key: String

    var body: some View {
        let profile = document.snapshot.profiles[key]
        NXList {
            Section {
                if let picture = profile?.picture, let url = document.file(picture) {
                    SnapshotPicture(url: url, avatar: true)
                        .frame(width: 80, height: 80).clipShape(Circle())
                }
                if let name = profile?.name, !name.isEmpty {
                    Text(verbatim: name).font(.headline)
                }
                Text(verbatim: npub(key)).font(.footnote).textSelection(.enabled)
            } footer: {
                if profile == nil { Text("This profile wasn’t saved in the snapshot.") }
            }
        }
        .navigationTitle("Saved profile")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct SnapshotPicture: View {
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
