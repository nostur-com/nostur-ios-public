//
//  ThreadReplies.swift
//  Nostur
//
//  Created by Fabian Lachman on 25/05/2023.
//

import SwiftUI
import Combine

/// Keeps outgoing direct replies visible while the saved reply lists catch up.
@MainActor
final class OutgoingThreadReplies: ObservableObject {
    @Published private(set) var rows: [NRPost]
    private var updates: AnyCancellable?

    init(parentID: String, previews: [NRPost]) {
        rows = previews
        updates = receiveNotification(.pendingProofPost)
            .merge(with: receiveNotification(.publishedProofPost))
            .merge(with: receiveNotification(.unpublishedNRPost))
            .sink { [weak self] notification in
                guard let self else { return }
                switch notification.object {
                case let pending as PendingProofPostPresentation:
                    guard pending.post.replyToPostOrZapId == parentID,
                          !rows.contains(where: { $0.id == pending.post.id }) else { return }
                    rows.insert(pending.post, at: 0)
                case let published as PublishedProofPost:
                    if let updated = published.replacingPendingPost(in: rows) {
                        rows = updated
                    }
                case let removed as NRPost:
                    if let index = rows.firstIndex(where: { $0.id == removed.id }) {
                        rows.remove(at: index)
                    }
                default:
                    break
                }
            }
    }

    func flatLists(primary: [NRPost], secondary: [NRPost]) -> (primary: [NRPost], secondary: [NRPost]) {
        guard !rows.isEmpty else { return (primary, secondary) }
        let localIDs = Set(rows.map(\.id))
        return (rows + primary.filter { !localIDs.contains($0.id) }, secondary.filter { !localIDs.contains($0.id) })
    }

    func nestedLists(primary: [NestedReplyNode], secondary: [NestedReplyNode]) -> (primary: [NestedReplyNode], secondary: [NestedReplyNode]) {
        guard !rows.isEmpty else { return (primary, secondary) }
        let localIDs = Set(rows.map(\.id))
        let localNodes = rows.map { post in
            // Direct replies are roots. Keep any descendants the saved reply tree found.
            let saved = primary.first { $0.id == post.id } ?? secondary.first { $0.id == post.id }
            return NestedReplyNode(nrPost: post, children: saved?.children ?? [])
        }
        return (localNodes + primary.filter { !localIDs.contains($0.id) }, secondary.filter { !localIDs.contains($0.id) })
    }
}

/// The model has already applied the viewer's WoT setting. A second
/// settings check here could leave a populated secondary list unreachable.
struct ShowMoreRepliesButton: View {
    @Environment(\.theme) private var theme
    @Binding var expanded: Bool

    var body: some View {
        Button {
            expanded = true
        } label: {
            Text("Show more")
                .foregroundColor(theme.accent)
                .padding(10)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.bottom, 30)
    }
}

struct ThreadReplies: View {
    @Environment(\.theme) private var theme
    @ObservedObject public var nrPost: NRPost
    @ObservedObject private var settings: SettingsStore = .shared
    @StateObject private var outgoing: OutgoingThreadReplies
    @State private var showNotWoT = false
    @State private var didLoad = false

    init(nrPost: NRPost) {
        self.nrPost = nrPost
        _outgoing = StateObject(wrappedValue: OutgoingThreadReplies(
            parentID: nrPost.id, previews: PostProofOfWorkOutbox.shared.previews(replyingTo: nrPost.id)
        ))
    }
    
    var body: some View {
#if DEBUG
        let _ = nxLogChanges(of: Self.self)
#endif
        Group {
            if settings.nestedRepliesEnabled {
                NestedThreadReplies(nrPost: nrPost, outgoing: outgoing, showNotWoT: $showNotWoT)
            }
            else {
                flatReplies
            }
        }
        .background(theme.listBackground)
        .onAppear {
            guard !didLoad else { return }
            guard !nrPost.plainTextOnly else { L.og.debug("plaintext enabled, probably spam") ; return }
            nrPost.loadGroupedReplies()
            didLoad = true
        }
        .onChange(of: settings.webOfTrustLevel) { _ in
            showNotWoT = false
            if didLoad { nrPost.loadGroupedReplies() }
        }
        .onChange(of: settings.nestedRepliesEnabled) { _ in
            showNotWoT = false
            // Both lists are filled together; no reload required to switch modes.
            // Still reload if one list is empty (e.g. toggled before first load finished).
            guard didLoad else { return }
            if nrPost.nestedRepliesSorted.isEmpty && nrPost.groupedRepliesSorted.isEmpty {
                nrPost.loadGroupedReplies()
            }
        }
        .onReceive(receiveNotification(.blockListUpdated)) { _ in
            nrPost.loadGroupedReplies()
        }
        .onReceive(receiveNotification(.muteListUpdated)) { _ in
            nrPost.loadGroupedReplies()
        }
    }
    
    @ViewBuilder
    private var flatReplies: some View {
        let lists = outgoing.flatLists(primary: nrPost.groupedRepliesSorted, secondary: nrPost.groupedRepliesNotWoT)
        LazyVStack(spacing: GUTTER) {
            if didLoad && lists.primary.isEmpty && lists.secondary.isEmpty {
                Color.clear
                    .frame(height: 30) // Keep the detail footer above the toolbar.
            }
            ForEach(lists.primary, id: \.feedRowID) { reply in
                PostOrThread(nrPost: reply, theme: theme, rootId: nrPost.id)
                    .id(reply.feedRowID)
                    .animation(Animation.spring(), value: nrPost.groupedRepliesSorted)
            }
            if !lists.secondary.isEmpty {
                Divider()
                if !showNotWoT {
                    ShowMoreRepliesButton(expanded: $showNotWoT)
                } else {
                    ForEach(lists.secondary) { reply in
                        PostOrThread(nrPost: reply, theme: theme, rootId: nrPost.id)
                            .id(reply.id)
                    }
                    .animation(Animation.spring(), value: nrPost.groupedRepliesNotWoT)
                }
            }
        }
    }
}

import NavigationBackport

#Preview("Grouped replies") {
    let exampleId = "2e7119c8135375060ab0f3e40646869f7337ab86de32574ab1bf57dcd2a93754"
    
    return PreviewContainer({ pe in
        pe.loadContacts()
        pe.loadPosts()
    }) {
        NBNavigationStack {
            if let nrPost = PreviewFetcher.fetchNRPost(exampleId, withReplies: true) {
                ScrollView {
                    ThreadReplies(nrPost: nrPost)
                        .environment(\.nxViewingContext, [.selectableText, .postReply, .detailPane])
                }
            }
        }
    }
}
