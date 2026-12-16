//
//  NXColumnView.swift
//  Nosturix
//
//  Created by Fabian Lachman on 01/08/2024.
//

import SwiftUI
import NavigationBackport

struct NXColumnView<HeaderContent: View>: View {
    
    @Environment(\.scenePhase) private var scenePhase
    @EnvironmentObject private var la: LoggedInAccount
    @Environment(\.theme) private var theme
    @Environment(\.containerID) private var containerID
    
    @StateObject private var viewModel = NXColumnViewModel()
    @StateObject private var speedTest = NXSpeedTest()
#if DEBUG
    @StateObject private var feedActionDebugLog = FeedActionDebugLog()
    @ObservedObject private var debugControls = FeedDebugControls.shared
#endif

    private var showYearReviewPrompt: Bool {
#if DEBUG
        debugControls.isVisible
#else
        YearReviewFeature.isEnabled
#endif
    }
    
    private var config: NXColumnConfig
    private var isVisible: Bool
    private var showLoadingPreview: Bool
    private var header: HeaderContent
    
    init(config: NXColumnConfig, isVisible: Bool, showLoadingPreview: Bool = false, @ViewBuilder header: () -> HeaderContent) {
        self.config = config
        self.isVisible = isVisible
        self.showLoadingPreview = showLoadingPreview
        self.header = header()
    }

    @State private var feedSettingsFeed: CloudFeed?
    @State private var didLoad = false
    @State private var relayInfoHiddenForFeed = false
    @State private var showDiscoverMoreInfo = false

    private var relayInfoDismissKey: String? {
        guard case .relays(let feed) = config.columnType,
              let feedId = feed.id?.uuidString
        else {
            return nil
        }
        return "relay_info_hidden_\(feedId)"
    }

    private var relayInfoUrl: String? {
        switch config.columnType {
        case .relayPreview(let relayData):
            return relayData.url
        case .relays(let feed):
            return feed.relaysData.count == 1 ? feed.relaysData.first?.url : nil
        default:
            return nil
        }
    }

    private var shouldShowRelayInfoCard: Bool {
        guard relayInfoUrl != nil else { return false }
        if case .relays(_) = config.columnType {
            return !relayInfoHiddenForFeed
        }
        return true
    }

    private var mediaLoadingMessage: String? {
        switch config.columnType {
        case .picture, .vine, .yak:
            switch viewModel.activeMediaFeedSource ?? .follows {
            case .follows:
                return String(localized: "Looking for posts from people you follow…")
            case .webOfTrust:
                return String(localized: "Looking for posts from your web of trust…")
            case .selectedRelays:
                return String(localized: "Looking for posts on the selected relays…")
            }
        default:
            return nil
        }
    }

    private var mediaEmptyMessage: String? {
        switch config.columnType {
        case .picture, .vine, .yak:
            break
        default:
            return nil
        }

        if viewModel.mediaSearchTimedOut {
            return String(localized: "Connection timed out")
        }

        switch viewModel.activeMediaFeedSource ?? .follows {
        case .follows:
            return String(localized: "Nothing new from your follows")
        case .webOfTrust:
            return String(localized: "Nothing found in your network")
        case .selectedRelays:
            return String(localized: "Nothing found on the selected relays")
        }
    }

    private var discoverMoreInfoMessage: String {
        switch viewModel.activeMediaFeedSource ?? .follows {
        case .follows:
            return String(localized: "Discover more temporarily searches your Web of Trust. If nothing is found there, it also searches the discovery relays configured in Feed Settings. Your saved feed setting does not change.")
        case .webOfTrust:
            return String(localized: "Discover more temporarily searches the discovery relays configured in Feed Settings. Your saved feed setting does not change.")
        case .selectedRelays:
            return String(localized: "Discover more temporarily searches additional sources without changing your saved feed setting.")
        }
    }

    private var connectionRelaysData: Set<RelayData> {
        switch config.columnType {
        case .relays(let feed):
            return feed.relaysData
        case .picture(let feed), .vine(let feed), .yak(let feed):
            return feed.mediaFeedSource == .selectedRelays ? feed.mediaDiscoveryRelays : []
        default:
            return []
        }
    }

    private func loadRelayInfoHiddenState() {
        guard let relayInfoDismissKey else {
            relayInfoHiddenForFeed = false
            return
        }
        relayInfoHiddenForFeed = UserDefaults.standard.bool(forKey: relayInfoDismissKey)
    }

    private func dismissRelayInfoCard() {
        guard let relayInfoDismissKey else { return }
        relayInfoHiddenForFeed = true
        UserDefaults.standard.setValue(true, forKey: relayInfoDismissKey)
    }
    
    var body: some View {
#if DEBUG
        let _ = nxLogChanges(of: Self.self)
#endif
        ZStack {
            switch(viewModel.viewState) {
            case .loading:
                if showLoadingPreview {
                    FeedLoadingPreview(message: mediaLoadingMessage) {
                        Text(verbatim: config.name)
                    }
                } else {
                    ZStack(alignment: .center) {
                        theme.listBackground
                        VStack(spacing: 14) {
                            CenteredProgressView()
                            if let mediaLoadingMessage {
                                Text(mediaLoadingMessage)
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                                    .multilineTextAlignment(.center)
                            }
                        }
                    }
                }
            case .posts(let nrPosts):
                VStack(spacing: 0) {
                    header
                    if #available(iOS 16.0, *), showYearReviewPrompt, case .following(_) = config.columnType,
                       config.accountPubkey == la.pubkey {
                        YearReviewSeasonalPrompt(owner: la.pubkey, containerID: containerID,
                            feedState: viewModel.vmInner,
                            isVisible: isVisible && !viewModel.isHidingFeedForRestore)
                    }
                    if let relayInfoUrl, shouldShowRelayInfoCard {
                        RelayInformationCard(
                            relayUrl: relayInfoUrl,
                            showDismissButton: relayInfoDismissKey != nil,
                            onDismiss: dismissRelayInfoCard
                        )
                    }
                    if case .vine(_) = config.columnType {
                        NXVinesFeed(vm: viewModel, posts: nrPosts, isVisible: isVisible)
                            .modifier {
                                if #available(iOS 16.0, *) {
                                    $0.ignoresSafeArea()
                                }
                                else {
                                    $0
                                }
                            }
                    } else {
                        NXPostsFeed(vm: viewModel, posts: nrPosts)
                    }
                }
            case .timeout:
                ZStack(alignment: .center) {
                    theme.listBackground
                    VStack(spacing: 20) {
                        if case .hashtags = config.columnType {
                            Image(systemName: "number")
                                .font(.largeTitle)
                                .foregroundStyle(theme.accent)
                            Text("No posts found for these hashtags.")
                                .multilineTextAlignment(.center)
                        }
                        else {
                            Text(mediaEmptyMessage ?? String(localized: "Nothing here :("))
                                .multilineTextAlignment(.center)
                        }
                        if mediaEmptyMessage != nil && viewModel.canExploreMore {
                            HStack(spacing: 8) {
                                Button("Discover more", systemImage: "sparkles") {
                                    viewModel.exploreMore(config)
                                }
                                .buttonStyle(.borderedProminent)

                                Button {
                                    showDiscoverMoreInfo = true
                                } label: {
                                    Image(systemName: "info.circle")
                                }
                                .buttonStyle(.plain)
                                .foregroundColor(theme.accent)
                                .accessibilityLabel("About Discover more")
                            }
                        }
                        HStack(spacing: 20) {
                            Button("Retry", systemImage: "arrow.clockwise") {
                                viewModel.reload(config)
                            }
                            if mediaEmptyMessage != nil, let feed = config.feed {
                                Button("Feed Settings", systemImage: "gearshape") {
                                    AppSheetsModel.shared.feedSettingsFeed = feed
                                }
                            }
                        }
                        .foregroundColor(theme.accent)
                    }
                    .centered()
                }
                .overlay(alignment: .bottom) {
                    if mediaEmptyMessage != nil && viewModel.mediaUpdatesAvailable {
                        Button("Show new posts", systemImage: "arrow.up") {
                            viewModel.showAvailableMediaUpdates(config)
                        }
                        .buttonStyle(.borderedProminent)
                        .padding(.bottom, 24)
                    }
                }
            case .error(let errorMessage):
                ZStack(alignment: .center) {
                    theme.listBackground
                    VStack(spacing: 20) {
                        Text(errorMessage)
                        Button(action: {
                            viewModel.reload(config)
                        }) {
                            Label("Retry", systemImage: "arrow.clockwise")
                                .labelStyle(.iconOnly)
                                .foregroundColor(theme.accent)
                        }
                    }
                    .centered()
                }
                
            }
        }
        .safeAreaInset(edge: .top, alignment: .leading, spacing: 0) {
            LoadingBar(loadingBarViewState: $speedTest.loadingBarViewState)
        }
#if DEBUG
        .overlay(alignment: .bottomTrailing) {
            if debugControls.isVisible && !feedActionDebugLog.isVisible {
                HStack(spacing: 6) {
                    FeedJumpCopyButton(
                        log: feedActionDebugLog,
                        feedName: config.name,
                        currentState: { viewModel.feedActionDebugJumpState() }
                    )
                    Button {
                        feedActionDebugLog.show()
                    } label: {
                        Text("FEED LOG")
                    }
                    .accessibilityLabel("Show feed action log")
                }
                .font(.caption2.weight(.bold).monospaced())
                .buttonStyle(.plain)
                .foregroundStyle(.white)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(Color.black.opacity(0.55), in: Capsule())
                .padding(.trailing, 8)
                .padding(.bottom, 10)
            }
        }
        .overlay(alignment: .bottom) {
            if debugControls.isVisible && feedActionDebugLog.isVisible {
                FeedActionDebugOverlay(
                    log: feedActionDebugLog,
                    feedName: config.name,
                    currentState: { viewModel.feedActionDebugState() },
                    jumpState: { viewModel.feedActionDebugJumpState() }
                )
            }
        }
#endif
        .alert("Discover more", isPresented: $showDiscoverMoreInfo) {
            Button("OK", role: .cancel) { }
        } message: {
            Text(discoverMoreInfoMessage)
        }
        
//        .overlay(alignment: .top) {
//            LoadingBar(loadingBarViewState: $speedTest.loadingBarViewState)
//        }
        .onAppear {
#if DEBUG
            L.og.debug("☘️☘️ \(config.name) .onAppear -[LOG]-")
            // The relay-by-relay fetch overlay was useful for fetch timing but is too
            // expensive for scroll-jump capture. Keep it off while the lightweight
            // action log records only meaningful feed mutations.
            FeedFetchDebug.shared.setEnabled(false)
            viewModel.feedActionDebugRecord = { message in
                feedActionDebugLog.record(message)
            }
            if isVisible {
                feedActionDebugLog.beginFirstRenderMeasurement(
                    currentPostCount: viewModel.feedActionDebugPostCount,
                    kind: config.continue ? .firstUnread : .firstPosts
                )
            }
            if feedActionDebugLog.entries.isEmpty {
                feedActionDebugLog.record("action logger attached · \(viewModel.feedActionDebugState())")
            }
#endif
            viewModel.isVisible = isVisible
            loadRelayInfoHiddenState()
            
            if isVisible {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { // This should always be a bit delayed else it will be cancelled out by other feeds .onChange(of: isVisible)
                    if case .relays(let feed) = config.columnType, feed.relaysData.count == 1 {
                        Drafts.shared.lockToThisRelay = feed.relaysData.first
                    }
                    else {
                        Drafts.shared.lockToThisRelay = nil
                    }
                }
            }
            
            guard !didLoad else { return }
            didLoad = true
            if isVisible {
                let relaysData = connectionRelaysData
                
                // prepare auth
                for relayData in relaysData {
                    // A) if .auth==true then relayData is from app relays and auth should be done with logged in account
                    // B) if .auth==false then auth may be done if feed.accountPubkey is set (is set when adding relay-feed)
                    if !relayData.auth, let accountPubkey = config.feed?.accountPubkey {
                        // for B) we cache the pubkey to auth with
                        ConnectionPool.shared.queue.async(flags: .barrier) {
                            ConnectionPool.shared.relayFeedAuthPubkeyMap[relayData.id] = accountPubkey
                        }
                    }
                }
                
                for relay in relaysData {
                    ConnectionPool.shared.addConnection(relay) { conn in
                        conn.connect()
                    }
                }
            }
            viewModel.initialize(config, speedTest: speedTest)
        }
        .onChange(of: config.id) { _ in
            loadRelayInfoHiddenState()
        }
        .onChange(of: isVisible) { newValue in
#if DEBUG
            L.og.debug("☘️☘️ \(config.name) .onChange(of: isVisible) newValue: \(newValue) -[LOG]-")
#endif
            
            if newValue {
#if DEBUG
                feedActionDebugLog.beginFirstRenderMeasurement(
                    currentPostCount: viewModel.feedActionDebugPostCount,
                    kind: config.continue ? .firstUnread : .firstPosts
                )
#endif
                if isVisible {
                    let relaysData = connectionRelaysData
                    for relay in relaysData {
                        ConnectionPool.shared.addConnection(relay) { conn in
                            conn.connect()
                        }
                    }
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { // This should always be a bit delayed else it will be cancelled out by other feeds .onChange(of: isVisible)
                    if case .relays(let feed) = config.columnType, feed.relaysData.count == 1 {
                        Drafts.shared.lockToThisRelay = feed.relaysData.first
                    }
                    else {
                        Drafts.shared.lockToThisRelay = nil
                    }
                }
            }
            
            guard viewModel.isVisible != newValue else { return }
            viewModel.isVisible = newValue
        }
        .onValueChange(config, action: { oldConfig, newConfig in
#if DEBUG
            L.og.debug("☘️☘️ \(oldConfig.name) .onChange(of: config) -[LOG]-")
#endif
            guard viewModel.config != newConfig else { return }
            loadRelayInfoHiddenState()
            let relaysData: Set<RelayData>
            switch newConfig.columnType {
            case .relays(let feed):
                relaysData = feed.relaysData
            case .picture(let feed), .vine(let feed), .yak(let feed):
                relaysData = feed.mediaFeedSource == .selectedRelays ? feed.mediaDiscoveryRelays : []
            default:
                relaysData = []
            }
            if !relaysData.isEmpty {
                for relay in relaysData {
                    ConnectionPool.shared.addConnection(relay) { conn in
                        conn.connect()
                    }
                }
            }

            viewModel.viewState = .loading
#if DEBUG
            if isVisible {
                feedActionDebugLog.beginFirstRenderMeasurement(
                    currentPostCount: 0,
                    kind: newConfig.continue ? .firstUnread : .firstPosts
                )
            }
#endif
            viewModel.initialize(newConfig, speedTest: speedTest)
            
            // Fix feed paused by NXPostsFeed.onDisappear
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                viewModel.resume()
            }
        })
        .onReceive(receiveNotification(.showFeedToggles)) { _ in
            guard viewModel.isVisible, let config = viewModel.config else { return }
            AppSheetsModel.shared.feedSettingsFeed = config.feed
        }
    }
    
    private func dismissSheet(_ feed: CloudFeed) {
        DataProvider.shared().saveToDiskNow(.viewContext)
        feedSettingsFeed = nil
        
        if feed.type == CloudFeedType.relays.rawValue {
            sendNotification(.listRelaysChanged, NewRelaysForList(subscriptionId: feed.subscriptionId, relays: feed.relaysData, wotEnabled: feed.wotEnabled))
        }
    }
    
}

#Preview("Single column") {
    PreviewContainer({ pe in
        pe.loadContacts()
        pe.loadPosts()
        pe.loadCloudFeeds(1)
    }) {
        
        if let list = PreviewFetcher.fetchCloudFeed() {
            let config = NXColumnConfig(id: list.id?.uuidString ?? "?", columnType: .pubkeys(list), accountPubkey: "9be0be0e64d38a29a9cec9a5c8ef5d873c2bfa5362a4b558da5ff69bc3cbb81e", name: "Following")
            NXColumnView(config: config, isVisible: true)
                .environmentObject(VideoPostPlaybackCoordinator())
        }
    }
}


#Preview("3 columns") {
    PreviewContainer({ pe in
        pe.loadContacts()
        pe.loadPosts()
        pe.loadCloudFeeds(3)
    }) {
        FeedListViewTester()
    }
}



struct FeedListViewTester: View {
    @EnvironmentObject var la: LoggedInAccount
    
    @State private var columnConfigs: [NXColumnConfig] = []
    
    var body: some View {
        HStack {
            ForEach(columnConfigs) { config in
                ZStack { // <-- added because "In Lists, the Top-Level Structure Type _ConditionalContent Can Break Lazy Loading" (https://fatbobman.com/en/posts/tips-and-considerations-for-using-lazy-containers-in-swiftui/)
                    AvailableWidthContainer {
                        NXColumnView(config: config, isVisible: true)
                            .environmentObject(VideoPostPlaybackCoordinator())
                    }
                }
            }
        }
        .onAppear {
            generateTestColumns()
        }
    }
    
    func generateTestColumns() {
        columnConfigs =  (PreviewFetcher.fetchLists().map { list in
            NXColumnConfig(id: list.id?.uuidString ?? "?", columnType: .pubkeys(list), accountPubkey: "9be0be0e64d38a29a9cec9a5c8ef5d873c2bfa5362a4b558da5ff69bc3cbb81e", name: "Following")
        }) + [
//            ColumnConfig(id: "pubkeys", columnType: .pubkeys, accountPubkey: "9be0be0e64d38a29a9cec9a5c8ef5d873c2bfa5362a4b558da5ff69bc3cbb81e"),
//            ColumnConfig(id: "mentions", columnType: .mentions, accountPubkey: "9be0be0e64d38a29a9cec9a5c8ef5d873c2bfa5362a4b558da5ff69bc3cbb81e"),
//            ColumnConfig(id: "reactions", columnType: .reactions, accountPubkey: "9be0be0e64d38a29a9cec9a5c8ef5d873c2bfa5362a4b558da5ff69bc3cbb81e")
        ]
    }
}


// Makes optional title possible in: PostLayout { } title: { }

extension NXColumnView where HeaderContent == EmptyView {
    
    init(config: NXColumnConfig, isVisible: Bool, showLoadingPreview: Bool = false) {
        self.init(config: config, isVisible: isVisible, showLoadingPreview: showLoadingPreview, header: { EmptyView() })
    }
}
