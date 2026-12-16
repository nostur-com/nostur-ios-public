//
//  ProfilePostsView.swift
//  Nostur
//
//  Created by Fabian Lachman on 17/09/2023.
//

import SwiftUI

struct ProfilePostsView: View {
    @Environment(\.theme) private var theme
    @ObservedObject private var settings: SettingsStore = .shared
    @StateObject private var vm: ProfilePostsViewModel
    @State var showMore = true
    @State var lastFetchAtId = ""
    
    init(pubkey: String, type: ProfilePostsViewModel.ProfilePostsType) {
        _vm = StateObject(wrappedValue: ProfilePostsViewModel(pubkey, type: type))
    }
    
    var body: some View {
#if DEBUG
        let _ = nxLogChanges(of: Self.self)
#endif
        Group {
            switch vm.state {
            case .initializing, .loading:
                ProgressView()
                    .padding(10)
                    .frame(maxWidth: .infinity, minHeight: 700.0, alignment: .center)
                    .onAppear { vm.load() }
            case .ready:
                ForEach(Array(vm.posts.enumerated()), id: \.element.feedRowID) { index, nrPost in
                    ZStack { // <-- added because "In Lists, the Top-Level Structure Type _ConditionalContent Can Break Lazy Loading" (https://fatbobman.com/en/posts/tips-and-considerations-for-using-lazy-containers-in-swiftui/)
                        Box(nrPost: nrPost) {
                            PostRowDeletable(nrPost: nrPost, missingReplyTo: true, fullWidth: settings.fullWidthImages, ignoreBlock: true, theme: theme)
                        }
                    }
                    .task {
                        // SettingsStore.shared.fetchCounts should be true for below to work
                        vm.prefetch(nrPost, at: index)

                        // on iPhone we can use vm.posts.last but on macOS it only works on second to last?? wtf!
                        guard nrPost.id == vm.posts[safe: vm.posts.count - 2]?.id else { return }

                        guard lastFetchAtId != nrPost.id else { return }
                        // There is no way to query just root posts separate from replies
                        // So if we want to find root posts we increase the limit to increase the chance of getting enough root posts. (There could be many replies included in the response and we don't need them, unless we are querying for replies)
                        let requestLimit = vm.type == .posts ? 40 : 20

                        vm.fetchMore(after: nrPost, amount: requestLimit)
                        lastFetchAtId = nrPost.id
                    }
                    .frame(maxHeight: DIMENSIONS.POST_MAX_ROW_HEIGHT)
                }
            case .timeout:
                VStack(alignment: .center) {
                    Text("Unable to fetch posts")
                        .frame(maxWidth: .infinity, alignment: .center)
                    Button("Try again") { vm.reload() }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .center)
            }
        }
    }
}

#Preview { 
    let pubkey = "84dee6e676e5bb67b4ad4e042cf70cbd8681155db535942fcc6a0533858a7240"
    //        let pubkey = "84dee6e676e5bb67b4ad4e042cf70cbd8681155db535942fcc6a0533858a7240"
    //        let pubkey = "9be0be0e64d38a29a9cec9a5c8ef5d873c2bfa5362a4b558da5ff69bc3cbb81e"
            
    return PreviewContainer({ pe in
        pe.loadContacts()
        pe.loadPosts()
    }) {
        ScrollView {
            LazyVStack {
                ProfilePostsView(pubkey: pubkey, type: .posts)
            }
        }
    }
}

@MainActor
struct ProfileSearchResults: View {
    let pubkey: Pubkey
    let query: String
    @StateObject private var history: ProfileSearchHistory

    init(pubkey: Pubkey, query: String) {
        self.pubkey = pubkey
        self.query = query
        _history = StateObject(wrappedValue: ProfileSearchHistory(author: pubkey))
    }

    var body: some View {
        ZStack {
            // Keep the search session alive while the field is empty, without
            // drawing progress or intercepting touches on the profile.
            Color.clear.allowsHitTesting(false)
            if !query.isEmpty {
                ProfileSearchMatches(pubkey: pubkey, query: query, history: history)
                    .id(query)
            }
        }
        .onAppear { history.resume() }
        .onDisappear { history.stop() }
    }
}

private struct ProfileSearchMatches: View {
    let pubkey: Pubkey
    let query: String
    @ObservedObject var history: ProfileSearchHistory
    @State private var ids: [PostID]?
    @State private var failed = false

    var body: some View {
        NXList(plain: true) {
            ForEach(ids ?? [], id: \.self) { id in
                ProfileSearchRow(id: id)
            }
            VStack(spacing: 8) {
                if failed {
                    Text("Unable to fetch posts")
                }
                else if ids == nil {
                    ProgressView()
                }
                else if ids?.isEmpty == true && !history.loading {
                    Text("No matching posts or replies on this device")
                }
                ProfileSearchFooter(history: history)
            }
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .padding()
        }
        .task(id: history.revision) {
            do {
                if ids == nil { try await Task.sleep(nanoseconds: 200_000_000) }
                let matches = try await SearchModel.profilePostIDs(pubkey: pubkey, query: query)
                guard !Task.isCancelled else { return }
                failed = false
                if ids != matches { ids = matches }
            }
            catch {
                if !Task.isCancelled { failed = true }
            }
        }
    }
}

private struct ProfileSearchFooter: View {
    @ObservedObject var history: ProfileSearchHistory

    var body: some View {
        HStack {
            if history.loading {
                ProgressView()
                Text("Searching \(history.window.month.formatted(.dateTime.month(.wide).year()))…")
            }
            else if history.failed {
                Text("Unable to fetch posts")
                Button("Try again") { history.resume() }
            }
            else {
                Button("Search older posts") { history.older() }
            }
        }
        .font(.subheadline)
        .buttonStyle(.borderless)
        .padding(.vertical, 10)
    }
}

private struct ProfileSearchRow: View {
    let id: PostID
    @Environment(\.theme) private var theme
    @State private var post: NRPost?

    var body: some View {
        ZStack {
            if let post {
                Box(nrPost: post) {
                    PostRowDeletable(nrPost: post, missingReplyTo: true, fullWidth: SettingsStore.shared.fullWidthImages, ignoreBlock: true, theme: theme)
                }
            }
            else {
                ProgressView().frame(maxWidth: .infinity, minHeight: 100)
            }
        }
        .frame(maxHeight: DIMENSIONS.POST_MAX_ROW_HEIGHT)
        .task(id: id) {
            guard post == nil else { return }
            let token = SearchCancellationToken()
            await withTaskCancellationHandler {
                post = await SearchModel.loadPosts(ids: [id], cancellationToken: token).first
            } onCancel: {
                token.cancel()
            }
        }
    }
}
