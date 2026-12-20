//
//  Search.swift
//  Nostur
//
//  Created by Fabian Lachman on 07/02/2023.
//

import SwiftUI
import Combine
import NostrEssentials
import NavigationBackport

@MainActor
struct Search: View {
    @Environment(\.showSidebar) @Binding var showSidebar: Bool
    @EnvironmentObject private var la: LoggedInAccount
    @Environment(\.theme) private var theme
    @State var nrPosts: [NRPost] = []
    @State var contacts: [NRContact] = []
    @State var searching = false
    @State var searchError: String? = nil
    @State private var navPath = NBNavigationPath()

    @State private var searchText = ""
    @State private var showProfileScanner = false
    @State private var scannedProfile: ScannedProfile?
    @State private var scanError = false
    @State private var pendingScanError = false
    @State var searchTask: Task<Void, Never>? = nil
    @State var searchID = UUID()
    @State var neventSearchSession: NeventSearchSession? = nil
    @State var searchCancellationToken: SearchCancellationToken? = nil
    @State var searchPostResults: [SearchPostResult] = []
    @State var unfilteredContacts: [NRContact] = []
    @State var unfilteredSearchPostResults: [SearchPostResult] = []
    @State var contactResultsQuery = ""
    @State var postResultsQuery = ""
    @State var rawSearchText = ""
    @State var materializedSearchPosts: [PostID: NRPost] = [:]
    @State var materializingSearchPostIDs = Set<PostID>()
    @State var searchMaterializationTask: Task<Void, Never>? = nil
    @State var backlog = Backlog(timeout: 12, backlogDebugName: "Search")
    @ObservedObject var settings: SettingsStore = .shared
    @ObservedObject private var searchNavigation = SearchNavigationModel.shared

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.nativeSplitActive) private var nativeSplitActive
    let containerID: String
    private let showsNavigationTitle: Bool

    init(containerID: String = "Search", showsNavigationTitle: Bool = true) {
        self.containerID = containerID
        self.showsNavigationTitle = showsNavigationTitle
    }

    private var isSearchingHashtag: Bool {
        let term = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        return isHashtag(term)
    }

    var body: some View {
#if DEBUG
        let _ = nxLogChanges(of: Self.self)
#endif
        NBNavigationStack(path: $navPath) {
            VStack(spacing: 0) {
                Box { // @FocusState doesn't work when TextField is in ToolBarItem sigh...
                    SearchBox(
                        prompt: String(localized: "Search...", comment: "Placeholder text in a search input box"),
                        text: $searchText,
                        debounceDelay: searchDebounceDelay,
                        onImmediateTextChange: refineDisplayedSearchResults,
                        onScan: { showProfileScanner = true }
                    )
                        .padding(10)
                }
                GeometryReader { viewport in
                    ScrollView {
                        let room = HiveTalkAccess.current.room(rawSearchText)
                        if let meeting = room {
                            Button {
                                AppSheetsModel.shared.hiveTalk = HiveTalkSheet(room: meeting)
                            } label: {
                                Label("HiveTalk: \(meeting.id)", systemImage: "headphones")
                            }
                            .buttonStyle(.borderedProminent)
                            .padding()
                        }
                        if isSearchingHashtag {
                            FollowHashtagTile(hashtag:String(searchText.trimmingCharacters(in: .whitespacesAndNewlines).dropFirst(1)), account:la.account)
                                .padding([.top, .horizontal], 10)
                        }
                        if room == nil && contacts.isEmpty && nrPosts.isEmpty && searchPostResults.isEmpty && searching {
                            CenteredProgressView()
                        }
                        else if contacts.isEmpty,
                                nrPosts.isEmpty,
                                searchPostResults.isEmpty,
                                let searchError {
                            VStack(spacing: 8) {
                                Image(systemName: "exclamationmark.magnifyingglass")
                                    .font(.title2)
                                Text(searchError)
                                    .multilineTextAlignment(.center)
                                if case .nevent1(let term) = typeOfSearch(searchText) {
                                    Button("Try again") {
                                        neventSearchSession?.cancel()
                                        backlog.clear()
                                        let nextID = UUID()
                                        searchID = nextID
                                        self.searchError = nil
                                        neventSearch(term, searchID: nextID)
                                    }
                                    .buttonStyle(.bordered)
                                }
                            }
                            .foregroundStyle(.secondary)
                            .padding(20)
                            .frame(maxWidth: .infinity)
                        }
                        LazyVStack(spacing: GUTTER) {
                            ForEach(contacts) { nrContact in
                                VStack {
                                    NRContactSearchResultRow(nrContact: nrContact, onSelect: {
                                        navigateTo(NRContactPath(nrContact: nrContact), context: containerID)
                                    }, showFollowButton: true)

                                    HStack {
                                        Spacer()
                                        LazyFollowedBy(pubkey: nrContact.pubkey, alignment: .trailing, minimal: true)
                                    }
                                }
                                .padding(10)
                                .background(theme.listBackground)
                                .overlay(alignment: .bottom) {
                                    theme.background.frame(height: GUTTER)
                                }
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    navigateTo(NRContactPath(nrContact: nrContact), context: containerID)
                                }
                            }
                            ForEach(nrPosts) { nrPost in
                                fullPostResultRow(nrPost)
                            }
                            ForEach(searchPostResults) { result in
                                if let nrPost = materializedSearchPosts[result.id] {
                                    fullPostResultRow(nrPost)
                                }
                                else {
                                    SearchPostPreviewRow(
                                        result: result,
                                        theme: theme,
                                        onSelect: {
                                            openSearchPost(result)
                                        }
                                    )
                                    .onAppear {
                                        materializeSearchPosts(startingAt: result.id)
                                    }
                                }
                            }
                        }

                        .modifier {
                            if !IS_DESKTOP_COLUMNS() {
                                // iOS 15 cannot resolve the newer ToolbarContent type inside a shared builder.
                                if #available(iOS 26.0, *) {
                                    $0.toolbar {
                                        ToolbarItem(placement: .navigationBarLeading) {
                                            accountMenuAvatar
                                        }
                                        .sharedBackgroundVisibility(.hidden)
                                    }
                                    .toolbarNavigationBackgroundVisible()
                                } else {
                                    $0.toolbar {
                                        ToolbarItem(placement: .navigationBarLeading) {
                                            accountMenuAvatar
                                        }
                                    }
                                    .toolbarNavigationBackgroundVisible()
                                }
                            }
                            else {
                                $0
                            }
                        }
                    }
                    .frame(width: viewport.size.width)
                    .environment(\.availableWidth, viewport.size.width)
                    .scrollDismissesKeyboardCompat()
                    .onTapGesture {
                        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder),
                                                            to: nil, from: nil, for: nil)
                    }
                }

                AudioOnlyBarSpace()
            }
            .overlay(alignment: .bottom) {
                if settings.statusBubble {
                    ProcessingStatus()
                        .opacity(0.85)
                        .padding(.bottom, 10)
                }
            }
            .background(theme.listBackground)
            .environmentObject(VideoPostPlaybackCoordinator())
            .nosturNavBgCompat(theme: theme) // <-- Needs to be inside navigation stack
            .withNavigationDestinations(navPath: $navPath)
            .nbNavigationDestination(for: ScannedProfile.self) { profile in
                ScannedProfileView(profile: profile)
            }
            .sheet(isPresented: $showProfileScanner, onDismiss: {
                if let scannedProfile {
                    navPath.append(scannedProfile)
                    self.scannedProfile = nil
                }
                scanError = pendingScanError
                pendingScanError = false
            }) {
                if #available(iOS 16.0, *) {
                    ProfileScannerSheet(onScan: receiveProfileScan)
                } else {
                    NBNavigationStack {
                        NWCQRScannerSheet(instruction: String(localized: "Point your camera at a Nostr profile QR code"), onScan: receiveProfileScan)
                    }.nbUseNavigationStack(.never)
                }
            }
            .alert("No profile found", isPresented: $scanError) {
                Button("OK", role: .cancel) { }
            } message: {
                Text("Scan a Nostr npub or nprofile QR code.")
            }
            .environment(\.containerID, containerID)
            .simultaneousGesture(TapGesture().onEnded({ _ in
                AppState.shared.containerIDTapped = containerID
            }))
            .modifier {
                if showsNavigationTitle {
                    $0
                        .navigationTitle(String(localized:"Search", comment: "Navigation title for Search screen"))
                        .navigationBarTitleDisplayMode(.inline)
                }
                else {
                    $0
                }
            }
            .onChange(of: searchText) { searchInput in
                neventSearchSession?.cancel()
                neventSearchSession = nil
                searchTask?.cancel()
                searchTask = nil
                searchMaterializationTask?.cancel()
                searchMaterializationTask = nil
                searchCancellationToken?.cancel()
                searchCancellationToken = nil
                backlog.clear()

                let newSearchID = UUID()
                searchID = newSearchID
                searching = false
                searchError = nil

                navPath.removeLast(navPath.count)
                let searchType = typeOfSearch(searchInput)
                let meeting = HiveTalkAccess.current.room(searchInput)
                if case .other(let term) = searchType, !term.isEmpty, meeting == nil {
                    nrPosts = []
                }
                else {
                    nrPosts = []
                    contacts = []
                    searchPostResults = []
                    unfilteredContacts = []
                    unfilteredSearchPostResults = []
                    contactResultsQuery = ""
                    postResultsQuery = ""
                    materializedSearchPosts = [:]
                    materializingSearchPostIDs = []
                }

                guard meeting == nil else { return }
                switch searchType {
                case .nprofile1(let term):
                    nprofileSearch(term, searchID: newSearchID)
                case .naddr1(let term):
                    naddrSearch(term, searchID: newSearchID)
                case .nevent1(let term):
                    neventSearch(term, searchID: newSearchID)
                case .npub1(let term):
                    npubSearch(term, searchID: newSearchID)
                case .nametag(let term):
                    nametagSearch(term, searchID: newSearchID)
                case .hashtag(let term):
                    hashtagSearch(term, searchID: newSearchID)
                case .note1(let term):
                    note1Search(term, searchID: newSearchID)
                case .hexId(let term):
                    hexIdSearch(term, searchID: newSearchID)
                case .nip05(let nip05parts):
                    nip05Search(nip05parts, searchID: newSearchID)
                case .url(let term):
                    urlSearch(term, searchID: newSearchID)
                case .other(let term):
                    guard !term.isEmpty else { return }
                    otherSearch(term, searchID: newSearchID)
                }
            }
            .onReceive(Importer.shared.importedMessagesFromSubscriptionIds.receive(on: RunLoop.main)) { [weak backlog] subscriptionIds in
                bg().perform {
                    guard let backlog else { return }
                    let reqTasks = backlog.tasks(with: subscriptionIds)
                    reqTasks.forEach { task in
                        task.process()
                    }
                }
            }
            .onAppear {
                applyPendingSearchNavigationRequest(searchNavigation.pendingRequest)
            }
            .onChange(of: searchNavigation.pendingRequest) { request in
                applyPendingSearchNavigationRequest(request)
            }
            .onReceive(receiveNotification(.navigateTo)) { notification in
                let destination = notification.object as! NavigationDestination
                guard tabStackShouldPush(nativeSplitActive: nativeSplitActive, horizontalSizeClass: horizontalSizeClass) else { return }
                guard destination.context == containerID else { return }

                if (type(of: destination.destination) == HashtagPath.self) {
                    navPath.removeLast(navPath.count)
                    let hashtag = (destination.destination as! HashtagPath).hashTag
                    searchText = "#\(hashtag)"
                }
                else if (type(of: destination.destination) == Nevent1Path.self) {
                    navPath.removeLast(navPath.count)
                    let nevent1 = (destination.destination as! Nevent1Path).nevent1
                    searchText = nevent1
                }
                else if (type(of: destination.destination) == Nprofile1Path.self) {
                    navPath.removeLast(navPath.count)
                    let nprofile1 = (destination.destination as! Nprofile1Path).nprofile1
                    searchText = nprofile1
                }
                else {
//                    navPath.removeLast(navPath.count)
                    navPath.append(destination.destination)
                }
            }
            .onReceive(receiveNotification(.clearNavigation)) { notification in
                navPath.removeLast(navPath.count)
            }
            .tabBarSpaceCompat()
        }
        .nosturNavigationStackCompat()
#if targetEnvironment(macCatalyst)
        .modifier(MainColumnBackButtonInset(isAtRoot: navPath.count == 0))
#endif
    }

    private var accountMenuAvatar: some View {
        PFP(pubkey: la.account.publicKey, account: la.account, size: 30)
            .onTapGesture { showSidebar = true }
            .accessibilityLabel("Account menu")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { showSidebar = true }
            .overlay(alignment: .topTrailing) {
                AccountNotificationBadge(pubkey: la.account.publicKey, combinesAccounts: true)
            }
    }

    private func receiveProfileScan(_ value: String) {
        if let profile = ScannedProfile.parse(value) {
            scannedProfile = profile
        } else { pendingScanError = true }
    }

    @ViewBuilder
    private var replyButton: some View {
        Image("ReplyIcon")
        Text("Comments")
    }

    private func applyPendingSearchNavigationRequest(_ request: SearchNavigationRequest?) {
        // Search columns have their own container IDs. Only the primary Search
        // tab should consume app-wide search navigation.
        guard containerID == "Search", let request else { return }
        navPath.removeLast(navPath.count)
        searchText = request.query
        searchNavigation.acknowledge(request)
    }

    @ViewBuilder
    private func fullPostResultRow(_ nrPost: NRPost) -> some View {
        Box(nrPost: nrPost) {
            if nrPost.kind == 443 {
                VStack {
                    PostRowDeletable(
                        nrPost: nrPost,
                        missingReplyTo: true,
                        fullWidth: settings.fullWidthImages,
                        theme: theme
                    )
                    HStack(spacing: 0) {
                        self.replyButton
                            .foregroundColor(theme.footerButtons)
                            .padding(.leading, 10)
                            .padding(.vertical, 5)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                navigateTo(nrPost, context: containerID)
                            }
                        Spacer()
                    }
                }
            }
            else {
                PostRowDeletable(
                    nrPost: nrPost,
                    missingReplyTo: true,
                    fullWidth: settings.fullWidthImages,
                    theme: theme
                )
            }
        }
        .frame(maxHeight: DIMENSIONS.POST_MAX_ROW_HEIGHT)
    }
}

private struct SearchPostPreviewRow: View {
    let result: SearchPostResult
    let theme: Theme
    let onSelect: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            if let author = result.author {
                ObservedPFP(nrContact: author, size: 40)
            }
            else {
                PFP(pubkey: result.pubkey, size: 40)
            }

            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    if let author = result.author {
                        SearchPostPreviewAuthor(author: author)
                    }
                    else {
                        Text(String(result.pubkey.suffix(11)))
                            .font(.headline)
                            .lineLimit(1)
                    }
                    Spacer()
                    Text(result.createdAt, style: .relative)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                Text(result.content)
                    .foregroundColor(.primary)
                    .lineLimit(6)
                    .multilineTextAlignment(.leading)
            }
        }
        .padding(10)
        .background(theme.listBackground)
        .overlay(alignment: .bottom) {
            theme.background.frame(height: GUTTER)
        }
        .contentShape(Rectangle())
        .onTapGesture(perform: onSelect)
    }
}

private struct SearchPostPreviewAuthor: View {
    @ObservedObject var author: NRContact

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(author.anyName)
                .font(.headline)
                .lineLimit(1)
            if author.similarToPubkey == nil,
               author.nip05verified,
               let nip05 = author.nip05 {
                NostrAddress(
                    nip05: nip05,
                    shortened: author.anyName.lowercased() == author.nip05nameOnly?.lowercased()
                )
                .layoutPriority(3)
                .lineLimit(1)
            }
        }
    }
}

public final class DebounceObject: ObservableObject {
    @Published var text: String = ""
    @Published var debouncedText: String = ""
    private var bag = Set<AnyCancellable>()

    public init(delayProvider: @escaping (String) -> TimeInterval = { _ in 0.5 }) {
        $text
            .removeDuplicates()
            .filter { $0.count > 1 || $0 == "" }
            .map { value in
                Just(value)
                    .delay(
                        for: .seconds(delayProvider(value)),
                        scheduler: DispatchQueue.main
                    )
            }
            .switchToLatest()
            .sink(receiveValue: { [weak self] value in
                self?.debouncedText = value
            })
            .store(in: &bag)
    }

    public convenience init(dueTime: TimeInterval) {
        self.init(delayProvider: { _ in dueTime })
    }
}

import NavigationBackport

struct Search_Previews: PreviewProvider {
    static var previews: some View {
        PreviewContainer({ pe in
            pe.loadPosts()
            pe.loadContacts()
        }) {
            NBNavigationStack {
                if let lia = AccountsState.shared.loggedInAccount {
                    Search()
                        .environmentObject(lia)
                }
            }
        }
    }
}
