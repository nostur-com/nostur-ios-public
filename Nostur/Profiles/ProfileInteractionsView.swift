//
//  ProfileInteractionsView.swift
//  Nostur
//
//  Created by Fabian Lachman on 26/02/2025.
//

import SwiftUI
import NostrEssentials
import Combine

struct ProfileInteractionsView: View {
    @Environment(\.theme) private var theme
    @ObservedObject private var settings: SettingsStore = .shared
    @ObservedObject private var nrContact: NRContact

    @StateObject private var conversationsVM: ProfileInteractionsConversationsVM
    @StateObject private var reactionsVM: ProfileInteractionsReactionsVM
    @StateObject private var zapsVM: ProfileInteractionsZapsVM
    @StateObject private var repostsVM: ProfileInteractionsRepostsVM


    let kind: Kind

    enum Kind: CaseIterable, Hashable, Identifiable {
        case conversations, reactions, zaps, reposts

        var id: Self { self }

        var shortTitle: Text {
            switch self {
            case .conversations: Text("Conversations", comment: "Filter for conversations with you on a profile")
            case .reactions: Text("Reactions", comment: "Filter for reactions to your posts on a profile")
            case .zaps: Text("Zaps", comment: "Filter for zaps to you on a profile")
            case .reposts: Text("Reposts", comment: "Filter for reposts of your posts on a profile")
            }
        }

        var accessibilityTitle: Text {
            switch self {
            case .conversations: Text("Conversations", comment: "Accessibility label for conversations with you on a profile")
            case .reactions: Text("Reactions to your posts", comment: "Accessibility label for reactions to your posts on a profile")
            case .zaps: Text("Zaps to you", comment: "Accessibility label for zaps to you on a profile")
            case .reposts: Text("Reposts of your posts", comment: "Accessibility label for reposts of your posts on a profile")
            }
        }
    }

    init(nrContact: NRContact, kind: Kind) {
        self.nrContact = nrContact
        self.kind = kind
        _conversationsVM = StateObject(wrappedValue: ProfileInteractionsConversationsVM(nrContact.pubkey))
        _reactionsVM = StateObject(wrappedValue: ProfileInteractionsReactionsVM(nrContact.pubkey))
        _zapsVM = StateObject(wrappedValue: ProfileInteractionsZapsVM(nrContact.pubkey))
        _repostsVM = StateObject(wrappedValue: ProfileInteractionsRepostsVM(nrContact.pubkey))
    }

    var body: some View {
        switch kind {
        case .conversations:
            switch conversationsVM.state {
            case .initializing, .loading:
                ProgressView()
                    .padding(10)
                    .frame(maxWidth: .infinity, minHeight: 700.0, alignment: .top)
                    .onAppear {
                        if conversationsVM.state == .initializing {
                            conversationsVM.load()
                        }
                    }
                    .task(id: "profileInteractions") {
                        do {
                            try await Task.sleep(nanoseconds: UInt64(10) * NSEC_PER_SEC)

                            Task { @MainActor in
                                if conversationsVM.state == .loading || conversationsVM.state == .initializing {
                                    conversationsVM.state = .timeout
                                }
                            }
                        } catch { }
                    }
            case .ready:
                ForEach(conversationsVM.posts) { nrPost in
                    ZStack { // <-- added because "In Lists, the Top-Level Structure Type _ConditionalContent Can Break Lazy Loading" (https://fatbobman.com/en/posts/tips-and-considerations-for-using-lazy-containers-in-swiftui/)
                        Box(nrPost: nrPost) {
                            PostRowDeletable(nrPost: nrPost, missingReplyTo: true, fullWidth: settings.fullWidthImages, theme: theme)
                        }
                    }
                    //                    .id(nrPost.id)
                    .onAppear {
                        // SettingsStore.shared.fetchCounts should be true for below to work
                        conversationsVM.prefetch(nrPost)
                    }
                    .frame(maxHeight: DIMENSIONS.POST_MAX_ROW_HEIGHT)
                    .listRowSeparator(.hidden)
                    .listRowBackground(theme.listBackground)
                    .listRowInsets(.init(top: 0, leading: 0, bottom: 0, trailing: 0))
                }
            case .timeout:
                VStack(alignment: .center) {
                    Text("Nothing found")
                    Button("Reload") { conversationsVM.reload() }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .center)
            }
        case .reactions:
            switch reactionsVM.state {
            case .initializing, .loading:
                ProgressView()
                    .padding(10)
                    .frame(maxWidth: .infinity, minHeight: 700.0, alignment: .top)
                    .onAppear {
                        if reactionsVM.state == .initializing {
                            reactionsVM.load()
                        }
                    }
                    .task(id: "profileInteractions") {
                        do {
                            try await Task.sleep(nanoseconds: UInt64(10) * NSEC_PER_SEC)

                            Task { @MainActor in
                                if reactionsVM.state == .loading || reactionsVM.state == .initializing {
                                    reactionsVM.state = .timeout
                                }
                            }
                        } catch { }
                    }
            case .ready:
                ForEach(reactionsVM.posts) { nrPost in
                    ZStack { // <-- added because "In Lists, the Top-Level Structure Type _ConditionalContent Can Break Lazy Loading" (https://fatbobman.com/en/posts/tips-and-considerations-for-using-lazy-containers-in-swiftui/)
                        Box(nrPost: nrPost) {
                            PostRowDeletable(nrPost: nrPost, missingReplyTo: true, fullWidth: settings.fullWidthImages, theme: theme)
                        }
                    }
                    //                    .id(nrPost.id)
                    .onAppear {
                        // SettingsStore.shared.fetchCounts should be true for below to work
                        reactionsVM.prefetch(nrPost)
                    }
                    .frame(maxHeight: DIMENSIONS.POST_MAX_ROW_HEIGHT)
                    .overlay(alignment: .topLeading) {
                        if let reaction = reactionsVM.reactionsMap[nrPost.id] {
                            Text(reaction == "+" ? "❤️" : reaction)
                                .padding(.top, 5)
                                .padding(.leading, 5)
                        }
                    }
                    .listRowSeparator(.hidden)
                    .listRowBackground(theme.listBackground)
                    .listRowInsets(.init(top: 0, leading: 0, bottom: 0, trailing: 0))
                }
            case .timeout:
                VStack(alignment: .center) {
                    Text("Nothing found")
                    Button("Reload") { reactionsVM.reload() }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .center)
            }
        case .reposts:
            switch repostsVM.state {
            case .initializing, .loading:
                ProgressView()
                    .padding(10)
                    .frame(maxWidth: .infinity, minHeight: 700.0, alignment: .top)
                    .onAppear {
                        if repostsVM.state == .initializing {
                            repostsVM.load()
                        }
                    }
                    .task(id: "profileInteractions") {
                        do {
                            try await Task.sleep(nanoseconds: UInt64(10) * NSEC_PER_SEC)

                            Task { @MainActor in
                                if repostsVM.state == .loading || repostsVM.state == .initializing {
                                    repostsVM.state = .timeout
                                }
                            }
                        } catch { }
                    }
            case .ready:
                ForEach(repostsVM.posts) { nrPost in
                    ZStack { // <-- added because "In Lists, the Top-Level Structure Type _ConditionalContent Can Break Lazy Loading" (https://fatbobman.com/en/posts/tips-and-considerations-for-using-lazy-containers-in-swiftui/)
                        Box(nrPost: nrPost) {
                            PostRowDeletable(nrPost: nrPost, missingReplyTo: true, fullWidth: settings.fullWidthImages, theme: theme)
                        }
                    }
                    //                    .id(nrPost.id)
                    .onAppear {
                        // SettingsStore.shared.fetchCounts should be true for below to work
                        repostsVM.prefetch(nrPost)
                    }
                    .frame(maxHeight: DIMENSIONS.POST_MAX_ROW_HEIGHT)
                    .listRowSeparator(.hidden)
                    .listRowBackground(theme.listBackground)
                    .listRowInsets(.init(top: 0, leading: 0, bottom: 0, trailing: 0))
                }
            case .timeout:
                VStack(alignment: .center) {
                    Text("Nothing found")
                    Button("Reload") { repostsVM.reload() }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .center)
            }
        case .zaps:
            switch zapsVM.state {
            case .initializing, .loading:
                ProgressView()
                    .padding(10)
                    .frame(maxWidth: .infinity, minHeight: 700.0, alignment: .top)
                    .onAppear {
                        if zapsVM.state == .initializing {
                            zapsVM.load()
                        }
                    }
                    .task(id: "profileInteractions") {
                        do {
                            try await Task.sleep(nanoseconds: UInt64(10) * NSEC_PER_SEC)

                            Task { @MainActor in
                                if zapsVM.state == .loading || zapsVM.state == .initializing {
                                    zapsVM.state = .timeout
                                }
                            }
                        } catch { }
                    }
            case .ready:
                ForEach(zapsVM.posts) { nrPost in
                    ZStack { // <-- added because "In Lists, the Top-Level Structure Type _ConditionalContent Can Break Lazy Loading" (https://fatbobman.com/en/posts/tips-and-considerations-for-using-lazy-containers-in-swiftui/)
                        Box(nrPost: nrPost) {
                            PostRowDeletable(nrPost: nrPost, missingReplyTo: true, fullWidth: settings.fullWidthImages, theme: theme)
                                .padding(.top, 20) // bit more padding so we have some space to put zap
                        }
                    }
                    //                    .id(nrPost.id)
                    .task {
                        // SettingsStore.shared.fetchCounts should be true for below to work
                        zapsVM.prefetch(nrPost)
                    }
                    .frame(maxHeight: DIMENSIONS.POST_MAX_ROW_HEIGHT)
                    .overlay(alignment: .topLeading) {
                        if let zap = zapsVM.zapsMap[nrPost.id] {
                            HStack(spacing: 5) {
                                Circle()
                                    .foregroundColor(randomColor(seed: nrContact.pubkey))
                                    .frame(width: 20.0, height: 20.0)
                                    .overlay {
                                        if let pfpURL = nrContact.pictureUrl {
                                            MiniPFP(pictureUrl: pfpURL, size: 20.0)
                                                .animation(.easeIn, value: pfpURL)
                                        }
                                    }
                                Image(systemName: "bolt.fill")
                                    .foregroundColor(.yellow)

                                Text(zap.0, format: .number.notation((.compactName)))
                                    .foregroundColor(.white)
                                    .fontWeightBold()

                                if let content = zap.1 {
                                    Text(content)
                                        .foregroundColor(.white)
                                        .font(.footnote)
                                        .lineLimit(1)
                                }
                            }
                            .padding(4)
                            .background(theme.accent)
                            .clipShape(Capsule())
                        }
                    }
                    .listRowSeparator(.hidden)
                    .listRowBackground(theme.listBackground)
                    .listRowInsets(.init(top: 0, leading: 0, bottom: 0, trailing: 0))
                }
            case .timeout:
                VStack(alignment: .center) {
                    Text("Nothing found")
                    Button("Reload") { zapsVM.reload() }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .center)
            }
        }
    }
}

struct LastInteractionRow: View {
    @Environment(\.theme) private var theme
    @Environment(\.containerID) private var containerID
    let author: String
    let recipient: String
    @State private var latest: Interaction?

    private struct Interaction {
        let date: Date
        let destination: String
        enum Icon {
            case symbol(String)
            case reaction(String?, [FastTag])
        }
        let icon: Icon
    }

    var body: some View {
        VStack(spacing: 0) {
            if let latest {
                Button {
                    navigateTo(NotePath(id: latest.destination), context: containerID)
                } label: {
                    HStack(spacing: 10) {
                        switch latest.icon {
                        case .symbol(let name):
                            Image(systemName: name)
                                .foregroundStyle(theme.accent)
                                .accessibilityHidden(true)
                        case .reaction(let content, let tags):
                            NIP30ReactionContentView(content: content, fastTags: tags, size: 18)
                                .lineLimit(1)
                                .frame(width: 22)
                        }
                        Text("Last interacted with you")
                            .foregroundStyle(theme.secondary)
                        Spacer(minLength: 0)
                        TimelineView(.periodic(from: .now, by: 60)) { _ in
                            Text(latest.date.formatted(.relative(presentation: .numeric)))
                                .fontWeight(.medium)
                        }
                        Image(systemName: "chevron.right")
                            .font(.caption2.bold())
                            .foregroundStyle(theme.secondary)
                            .accessibilityHidden(true)
                    }
                    .font(.subheadline)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .frame(minHeight: 48)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityElement(children: .combine)
                Divider()
            }
        }
        .task {
            guard author != recipient, !recipient.isEmpty else { return }
            let id = "LAST-INTERACTION-" + UUID().uuidString
            let updates = Importer.shared.importedMessagesFromSubscriptionIds
                .filter { $0.contains(id) }
                .debounce(for: .milliseconds(250), scheduler: RunLoop.main)
                .sink { _ in refresh() }
            defer {
                updates.cancel()
                ConnectionPool.shared.closeSubscription(id)
            }
            refresh()
            let target = TagFilter(tag: "p", values: [recipient])
            // Zap receipts are signed by the wallet. Uppercase P identifies the sender.
            let filters = [
                Filters(authors: [author], kinds: [1, 6, 7, 16, 1111, 1244], tagFilter: target, limit: 1),
                Filters(kinds: [9735], tagFilters: [target, TagFilter(tag: "P", values: [author])], limit: 1)
            ]
            if let message = NostrEssentials.ClientMessage(type: .REQ, subscriptionId: id, filters: filters).json() {
                req(message, accountPubkey: recipient)
                try? await Task.sleep(nanoseconds: 6 * NSEC_PER_SEC)
                if !Task.isCancelled { refresh() }
            }
        }
    }

    private func refresh() {
        let context = bg()
        context.perform { [author, recipient] in
            let request = Event.fetchRequest()
            request.predicate = NSPredicate(format: """
                deletedById == nil AND groupId == nil AND (
                    (pubkey == %@ AND ((kind IN {1,1111,1244} AND tagsSerialized CONTAINS %@)
                        OR (kind IN {6,7,16} AND otherPubkey == %@)))
                    OR (kind == 9735 AND fromPubkey == %@ AND otherPubkey == %@))
                """, author, serializedP(recipient), recipient, author, recipient)
            request.sortDescriptors = [NSSortDescriptor(key: "created_at", ascending: false)]
            request.fetchLimit = 1
            guard let event = try? context.fetch(request).first else { return }
            let interaction: Interaction
            switch event.kind {
            case 7:
                guard let target = event.reactionToId else { return }
                interaction = Interaction(date: event.date, destination: target, icon: .reaction(event.content, event.fastTags))
            case 6, 16:
                interaction = Interaction(date: event.date, destination: event.firstQuoteId ?? event.id, icon: .symbol("arrow.2.squarepath"))
            case 9735:
                interaction = Interaction(date: event.date, destination: event.id, icon: .symbol("bolt.fill"))
            default:
                interaction = Interaction(date: event.date, destination: event.id, icon: .symbol("bubble.left.fill"))
            }
            Task { @MainActor in
                latest = interaction
            }
        }
    }
}
