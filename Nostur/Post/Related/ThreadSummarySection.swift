import SwiftUI
import Combine

@available(iOS 26, macCatalyst 26, *)
struct ThreadSummarySection: ViewModifier {
    let post: NRPost
    @ObservedObject private var settings = SettingsStore.shared
    @Environment(\.locale) private var locale
    @Environment(\.scenePhase) private var phase
    @State private var replies = [NRPost]()
    @State private var deleted = Set<String>()
    @State private var supported = false
    @State private var filtered = false

    func body(content: Content) -> some View {
        let eligible = !replies.isEmpty
        let language = locale.identifier
        VStack(spacing: GUTTER) {
            if eligible && supported {
                let key = ThreadSummaryInput.Key(root: post.id, replies: replies.map(\.id), language: language)
                ThreadSummaryPanel(key: key, post: post, replies: replies, filtered: filtered) {
                    let current = eligibleReplies()
                    guard current.map(\.id) == key.replies else {
                        replies = current
                        return false
                    }
                    return true
                }
                .id(key)
            }
            content
        }
        .onAppear { reload() }
        .task(id: eligible && phase == .active ? language : nil) {
            guard eligible, phase == .active else { return }
            let available = await OnDevicePostModel.shared.available(language: language)
            if !Task.isCancelled { supported = available }
        }
        // Both presentations are published together. Read after the main-queue update.
        .onReceive(post.$nestedRepliesSorted.dropFirst().receive(on: DispatchQueue.main)) { _ in reload() }
        .onChange(of: settings.nestedRepliesEnabled) { reload() }
        .onChange(of: settings.webOfTrustLevel) { reload() }
        .onReceive(WebOfTrust.shared.$allowedKeysCount.dropFirst().receive(on: DispatchQueue.main)) { _ in reload() }
        .onReceive(receiveNotification(.WoTReady).receive(on: DispatchQueue.main)) { _ in reload() }
        .onReceive(receiveNotification(.activeAccountChanged).receive(on: DispatchQueue.main)) { _ in reload() }
        .onReceive(receiveNotification(.mutedWordsChanged).receive(on: DispatchQueue.main)) { _ in reload() }
        .onReceive(receiveNotification(.blockListUpdated).receive(on: DispatchQueue.main)) { _ in reload() }
        .onReceive(receiveNotification(.muteListUpdated).receive(on: DispatchQueue.main)) { _ in reload() }
        .onReceive(ViewUpdates.shared.postDeleted.receive(on: DispatchQueue.main)) { deletion in
            guard post.id == deletion.toDeleteId || replies.contains(where: { $0.id == deletion.toDeleteId }) else { return }
            deleted.insert(deletion.toDeleteId)
            reload()
        }
    }

    private func reload() {
        var omitted = false
        replies = PostModelSelection.current(deleted: deleted).replies(for: post, nested: settings.nestedRepliesEnabled,
            onFiltered: { omitted = true }) { WebOfTrust.shared.membership(of: $0) }
        filtered = omitted
    }

    private func eligibleReplies() -> [NRPost] {
        PostModelSelection.current(deleted: deleted).replies(for: post, nested: settings.nestedRepliesEnabled) {
            WebOfTrust.shared.membership(of: $0)
        }
    }
}

@MainActor
struct PostModelSelection {
    static func current(deleted: Set<String> = []) -> Self {
        let state = AppState.shared.bgAppState
        return Self(blocked: state.blockedPubkeys, muted: state.mutedRootIds, deleted: deleted,
                    words: state.mutedWords, hashtags: state.blockedHashtags)
    }

    let blocked: Set<String>
    let muted: Set<String>
    let deleted: Set<String>
    let words: [String]
    let hashtags: Set<String>

    func allowed(_ item: any SummaryPost) -> Bool {
        !blockedOrMuted(item) && !item.unsuitableForSummary && !deleted.contains(item.id)
    }

    func blockedOrMuted(_ item: any SummaryPost) -> Bool {
        item.blocked || item.muted || blocked.contains(item.pubkey) || muted.contains(item.id)
        || muted.contains(item.replyToRootId ?? "") || muted.contains(item.replyToId ?? "")
        || !hashtags.isDisjoint(with: item.hashtags) || !notMutedWords(in: item.plainText, mutedWords: words)
    }

    func replies(for post: NRPost, nested: Bool, onFiltered: () -> Void = {},
                 membership: (Set<String>) -> WebOfTrust.Membership) -> [NRPost] {
        guard allowed(post) else { return [] }

        // Never pull in "Show more" branches or out-of-trust structural parents.
        var seen: Set<String> = [post.id]
        var candidates = [NRPost]()
        func add(_ reply: NRPost) {
            guard seen.insert(reply.id).inserted, reply.kind == 1 || reply.kind == 1111,
                  reply.plainText.contains(where: { !$0.isWhitespace }) else { return }
            guard allowed(reply) else {
                if blockedOrMuted(reply) { onFiltered() }
                return
            }
            candidates.append(reply)
        }
        if nested && (!post.nestedRepliesSorted.isEmpty || !post.nestedRepliesNotWoT.isEmpty) {
            func visit(_ node: NestedReplyNode) {
                add(node.nrPost)
                node.children.forEach(visit)
            }
            post.nestedRepliesSorted.forEach(visit)
        } else {
            for reply in post.groupedRepliesSorted {
                reply.postOrThreadAttributes.parentPosts.forEach(add)
                add(reply)
            }
        }
        // Feed visibility can fail open during onboarding. Require actual membership
        // for every input, including the original post supplied as model context.
        guard candidates.count >= ThreadSummaryInput.minimum else { return [] }
        var authors = Set(candidates.map(\.pubkey))
        authors.insert(post.pubkey)
        guard case .ready(let trusted) = membership(authors), trusted.contains(post.pubkey) else { return [] }
        let result = candidates.filter { trusted.contains($0.pubkey) }
        return result.count >= ThreadSummaryInput.minimum ? result : []
    }
}

@available(iOS 26, macCatalyst 26, *)
private struct ThreadSummaryPanel: View {
    let key: ThreadSummaryInput.Key
    let post: NRPost
    let replies: [NRPost]
    let filtered: Bool
    let stillEligible: () -> Bool
    @Environment(\.containerID) private var containerID
    @Environment(\.theme) private var theme
    @State private var summary: ThreadSummaryInput.Summary?
    @State private var expanded = false
    @State private var request: UUID?
    @State private var failure: PostModelIssue?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Button {
                    if request != nil {
                        request = nil
                    } else if summary != nil {
                        expanded.toggle()
                    } else {
                        start()
                    }
                } label: {
                    HStack(spacing: 7) {
                        if request != nil {
                            ProgressView().controlSize(.small)
                            Text("Cancel summary")
                        } else if summary != nil {
                            Label("Conversation summary", systemImage: expanded ? "chevron.up" : "chevron.down")
                        } else {
                            Label("Summarize conversation", systemImage: "sparkles")
                        }
                        Spacer()
                    }
                    .contentShape(Rectangle())
                }
                if expanded && summary != nil && request == nil {
                    SummaryInfoButton(omissions: .init(filtered: filtered, limited: (summary?.count ?? 0) < replies.count))
                    Button(action: start) { Image(systemName: "arrow.clockwise").padding(6) }
                        .accessibilityLabel("Regenerate summary")
                }
            }
            .foregroundColor(theme.accent)
            .font(.subheadline.weight(.medium))

            if let failure {
                Text(failure.message)
                    .foregroundColor(.secondary)
                    .font(.footnote)
            }
            if expanded, let summary {
                Text(verbatim: summary.topic)
                    .font(.body.weight(.medium))
                    .fixedSize(horizontal: false, vertical: true)
                Text(verbatim: [summary.responses, summary.discussion].compactMap { $0 }.joined(separator: " "))
                    .fixedSize(horizontal: false, vertical: true)

                Menu {
                    ForEach(summary.sourceIDs, id: \.self) { id in
                        if let reply = replies.first(where: { $0.id == id }) {
                            Button { navigateTo(reply, context: containerID) } label: {
                                Text(verbatim: reply.anyName)
                                Text(verbatim: String(reply.plainText.prefix(80)))
                            }
                        }
                    }
                } label: {
                    Label("Source replies", systemImage: "text.bubble")
                        .foregroundColor(theme.accent)
                        .font(.footnote.weight(.medium))
                }
                Group {
                    if summary.count == replies.count {
                        Text("Based on \(summary.count) replies")
                    } else {
                        Text("Based on \(summary.count) of \(replies.count) replies")
                    }
                }
                .font(.caption).foregroundColor(.secondary)
            }
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(theme.listBackground)
        .task(id: request) {
            guard let request else { return }
            await generate(request)
        }
        .onDisappear { request = nil }
    }

    private func start() {
        failure = nil
        request = UUID()
    }

    private func generate(_ token: UUID) async {
        guard stillEligible() else { return }
        func snapshot(_ item: NRPost) -> ThreadSummaryInput.Post {
            .init(id: item.id, author: item.pubkey, parent: item.replyToId, text: item.plainText)
        }
        let input = ThreadSummaryInput(key: key, root: snapshot(post),
                                       posts: replies.map(snapshot))
        do {
            let result = try await OnDevicePostModel.shared.generate(input, refresh: summary != nil)
            guard !Task.isCancelled, request == token else { return }
            guard stillEligible() else { return }
            summary = result
            expanded = true
        } catch {
            guard !Task.isCancelled, request == token else { return }
            failure = PostModelIssue(error)
        }
        request = nil
    }
}

struct SummaryOmissions: Equatable, Sendable {
    var filtered = false
    var limited = false
    var missing = false
    var excluded = false
}

@available(iOS 26, macCatalyst 26, *)
struct SummaryInfoButton: View {
    let omissions: SummaryOmissions
    var explanation = false
    @State private var showing = false
    @State private var read = false

    var body: some View {
        Button {
            showing = true
            read = true
        } label: {
            Image(systemName: "info.circle")
                .padding(6)
                .overlay(alignment: .topTrailing) {
                    if omissions.filtered && !read {
                        Text(verbatim: "1")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 15, height: 15)
                            .background(.red, in: Circle())
                            .offset(x: 2, y: -2)
                    }
                }
        }
        .accessibilityLabel(explanation ? "About this explanation" : "About this summary")
        .accessibilityValue(omissions.filtered && !read ? "One unread notice" : "")
        .onChange(of: omissions.filtered) { read = false }
        .popover(isPresented: $showing) {
            VStack(alignment: .leading, spacing: 10) {
                if omissions.filtered {
                    Text("Your block or mute settings excluded some posts from this summary.")
                        .fontWeight(.medium)
                }
                if omissions.missing { Text("Some earlier posts weren’t available.") }
                if omissions.excluded { Text("Some posts didn’t meet your trust or content settings.") }
                if omissions.limited { Text("Only part of the conversation fit in this summary.") }
                Text("Generated on device. Interpretations can be wrong.")
                    .foregroundStyle(.secondary)
            }
            .font(.subheadline)
            .fixedSize(horizontal: false, vertical: true)
            .frame(idealWidth: 240, maxWidth: 270)
            .padding()
            .presentationCompactAdaptation(.popover)
        }
    }
}

@available(iOS 26, macCatalyst 26, *)
struct FeedThreadSummaryButton: View {
    let post: NRPost
    let parents: [NRPost]
    let language: String
    @Environment(\.theme) private var theme
    @State private var showing = false

    var body: some View {
        if PostModelSelection.current().canExplain(post) {
            Button {
                showing = true
            } label: {
                Image(systemName: "sparkles")
                    .foregroundStyle(theme.footerButtons)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 12)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Summarize thread")
            .help("Summarize thread")
            .padding(.vertical, -12)
            .sheet(isPresented: $showing) {
                NavigationStack {
                    PostExplanationView(post: post, language: language, threadParents: parents)
                }
                .environment(\.theme, theme)
                .tint(theme.accent)
                .presentationDetents([.medium, .large])
            }
        }
    }
}
