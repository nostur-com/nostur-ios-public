//
//  FollowingAndExplore.swift
//  Nostur
//
//  Created by Fabian Lachman on 27/02/2023.
//

import SwiftUI
import Combine
import NavigationBackport
import NostrEssentials

let MAINFEEDS_TABS_HEIGHT = 42.0

struct MainFeedsScreen: View {
    
//    @EnvironmentObject private var vpc: VideoPostPlaybackCoordinator
    @EnvironmentObject private var la: LoggedInAccount
    @Environment(\.theme) private var theme
    @Environment(\.availableWidth) private var availableWidth
    @Binding var showingOtherContact: NRContact?
    @ObservedObject private var ss: SettingsStore = .shared
    @AppStorage("selected_tab") private var selectedTab = "Main"
    @AppStorage("selected_subtab") private var selectedSubTab = "Following"
    @AppStorage("selected_listId") private var selectedListId = ""
    @AppStorage("home_feed_order") private var storedFeedOrder = "[]"
    @State private var showingFeedOrder = false
    @State private var feedSwipeMotion = FeedSwipeMotion()
    
    @AppStorage("enable_zapped_feed") private var enableZappedFeed: Bool = true
    @AppStorage("enable_hot_feed") private var enableHotFeed: Bool = true
    @AppStorage("enable_this_day_feed") private var enableThisDayFeed: Bool = true
    @AppStorage("enable_picture_feed") private var enablePictureFeed: Bool = true
    @AppStorage("enable_yak_feed") private var enableYakFeed: Bool = true
    @AppStorage("enable_vine_feed") private var enableVineFeed: Bool = true
    @AppStorage("enable_emoji_feed") private var enableEmojiFeed: Bool = true
    @AppStorage("enable_discover_feed") private var enableDiscoverFeed: Bool = true
    @AppStorage("enable_discover_lists_feed") private var enableDiscoverListsFeed: Bool = true
    @AppStorage("enable_streams_feed") private var enableStreamsFeed: Bool = true
    @AppStorage("enable_gallery_feed") private var enableGalleryFeed: Bool = true
    @AppStorage("enable_article_feed") private var enableArticleFeed: Bool = true
    @AppStorage("enable_explore_feed") private var enableExploreFeed: Bool = true    
    
    @State private var noteCancellationId: UUID?
    @State private var didCreate = false
    
    
    // Fetch every CloudFeed. Hidden account-backed feeds also change through CloudKit and must
    // participate in reconciliation even though only pinned feeds are rendered as list tabs.
    @FetchRequest(sortDescriptors: [SortDescriptor(\CloudFeed.order, order: .forward)])
    private var cloudFeeds: FetchedResults<CloudFeed>
    private var lists: [CloudFeed] { cloudFeeds.filter(\.showAsTab) }
    private var cloudFeedChangeTokens: [CloudFeedChangeToken] { cloudFeeds.map(\.changeToken) }

    @FetchRequest(sortDescriptors: []) private var cloudAccounts: FetchedResults<CloudAccount>
    private var activeAccountFeedChangeToken: CloudAccountFeedChangeToken? {
        cloudAccounts.first(where: { $0.publicKey == la.account.publicKey })?.feedChangeToken
    }
    @State private var selectedList: CloudFeed?

    @StateObject private var zappedVM = ZappedViewModel()
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var hotVM = HotViewModel()
    @StateObject private var emojiVM = EmojiFeedViewModel()
//    @StateObject private var discoverVM = DiscoverViewModel()
    @StateObject private var discoverListsVM = DiscoverListsViewModel()
    @StateObject private var streamsVM = StreamsViewModel()
    @StateObject private var articlesVM = ArticlesFeedViewModel()
    @StateObject private var galleryVM = GalleryViewModel()

    @State private var didSend = false
    
    @State private var columnConfigs: [NXColumnConfig] = []
    @State private var followingConfig: NXColumnConfig?
    @State private var pictureConfig: NXColumnConfig?
    @State private var yakConfig: NXColumnConfig?
    @State private var vineConfig: NXColumnConfig?
    @State private var exploreConfig: NXColumnConfig?
    
    @State private var backlog = Backlog(backlogDebugName: "MainFeedsScreen")
    
    @AppStorage("feed_emoji_type") var emojiType: String = "😂"

    // If only the Following feed is enabled and all other feeds are disabled, we can hide the entire tab bar
    private var shouldHideTabBar: Bool {
        if (la.viewFollowingPublicKeys.count > 10 && enableZappedFeed) { return false }
        if (la.viewFollowingPublicKeys.count > 10 && enableHotFeed) { return false }
        if (la.viewFollowingPublicKeys.count > 10 && enableThisDayFeed) { return false }
        if (la.viewFollowingPublicKeys.count > 10 && enablePictureFeed) { return false }
        if (la.viewFollowingPublicKeys.count > 10 && enableYakFeed) { return false }
        if (la.viewFollowingPublicKeys.count > 10 && enableVineFeed) { return false }
        if (la.viewFollowingPublicKeys.count > 10 && enableEmojiFeed) { return false }
        if (la.viewFollowingPublicKeys.count > 10 && enableGalleryFeed) { return false }
//        if (la.viewFollowingPublicKeys.count > 10 && enableDiscoverFeed) { return false }
        if enableDiscoverListsFeed { return false }
        if (la.viewFollowingPublicKeys.count > 10 && enableStreamsFeed) { return false }
        if enableExploreFeed { return false }
        if (la.viewFollowingPublicKeys.count > 10 && enableArticleFeed) { return false }
        if lists.count > 0 { return false }
            
        return true
    }
    
    private var availableFeeds: [FeedSwipeSelection] {
        let hasFollowing = la.viewFollowingPublicKeys.count > 10
        var tabs = ["Following"]
        if hasFollowing && enablePictureFeed { tabs.append("Picture") }
        if hasFollowing && enableYakFeed { tabs.append("Yak") }
        if hasFollowing && enableVineFeed { tabs.append("Vine") }
        // Match the title menu on current iOS and the tab strip on older iOS.
        if AVAILABLE_26 && hasFollowing && enableStreamsFeed { tabs.append("Streams") }
        var feeds = tabs.map { FeedSwipeSelection(tab: $0) }
        feeds += lists.map { FeedSwipeSelection(tab: "List", listId: $0.subscriptionId) }
        if hasFollowing && enableEmojiFeed { feeds.append(.init(tab: "Emoji")) }
        if hasFollowing && enableZappedFeed { feeds.append(.init(tab: "Zapped")) }
        if hasFollowing && enableHotFeed { feeds.append(.init(tab: "Hot")) }
        if hasFollowing && enableThisDayFeed { feeds.append(.init(tab: "ThisDay")) }
        if enableDiscoverListsFeed { feeds.append(.init(tab: "DiscoverLists")) }
        if !AVAILABLE_26 && hasFollowing && enableStreamsFeed { feeds.append(.init(tab: "Streams")) }
        if hasFollowing && enableGalleryFeed { feeds.append(.init(tab: "Gallery")) }
        if enableExploreFeed { feeds.append(.init(tab: "Explore")) }
        if hasFollowing && enableArticleFeed { feeds.append(.init(tab: "Articles")) }
        return feeds
    }

    private var orderedFeeds: [FeedSwipeSelection] {
        FeedMenuOrder(rawValue: storedFeedOrder).ordered(availableFeeds)
    }

    private var customFeedNames: [String: String] {
        lists.reduce(into: [:]) { $0[$1.subscriptionId] = $1.name_ }
    }

    private var selectedFeed: FeedSwipeSelection {
        FeedSwipeSelection(tab: selectedSubTab,
                           listId: selectedSubTab == "List" ? selectedList?.subscriptionId ?? selectedListId : nil)
    }

    private func swipeFeed(by offset: Int) {
        guard selectedTab == "Main",
              let next = selectedFeed.adjacent(in: orderedFeeds, offset: offset) else { return }
        selectFeed(next)
    }

    private struct ForYouActivity: Equatable {
        let account: String
        let tab: String
    }

    private var forYouActivity: ForYouActivity? {
        guard UIDevice.current.userInterfaceIdiom == .phone, scenePhase == .active,
              selectedTab == "Main", enableHotFeed, la.viewFollowingPublicKeys.count > 10 else { return nil }
        return ForYouActivity(account: la.account.publicKey, tab: selectedSubTab)
    }

    private var discoveryFeeds: [FeedSwipeSelection] {
        availableFeeds.filter { ["Emoji", "Zapped", "Hot", "ThisDay", "Articles", "Gallery"].contains($0.tab) }
    }

    private func discoveryFeedIsLoading(_ tab: String) -> Bool {
        switch tab {
        case "Hot": hotVM.state == .initializing || hotVM.state == .loading
        case "Zapped": zappedVM.state == .initializing || zappedVM.state == .loading
        case "Emoji": emojiVM.state == .initializing || emojiVM.state == .loading
        case "Gallery": galleryVM.state == .initializing || galleryVM.state == .loading
        case "Streams": streamsVM.state == .initializing || streamsVM.state == .loading
        case "DiscoverLists": discoverListsVM.state == .initializing || discoverListsVM.state == .loading
        case "Articles": articlesVM.articles.isEmpty && !articlesVM.nothingFound
        default: false
        }
    }

    private func selectFeed(_ feed: FeedSwipeSelection) {
        if feed.tab == "Gallery" && IS_CATALYST {
            navigateOnDetail(ViewPath.Gallery(vm: galleryVM))
            return
        }
        if let listId = feed.listId {
            selectedList = lists.first { $0.subscriptionId == listId }
            selectedListId = listId
        }
        selectedSubTab = feed.tab
    }
    
    var body: some View {
        // Decode/sort once per screen update, never once per page or pan sample.
        let feedOrder = orderedFeeds
        let selection = selectedFeed
        let selectedIndex = feedOrder.firstIndex(of: selection)
        let pagePositions = feedOrder.enumerated().reduce(into: [String: Int]()) { positions, entry in
            if let selectedIndex { positions[entry.element.id] = entry.offset - selectedIndex }
        }
        let pagePosition = { (feed: FeedSwipeSelection) in
            pagePositions[feed.id] ?? (feed == selection ? 0 : 1_000)
        }
        let canSwipeBackward = selectedIndex.map { $0 > 0 } ?? false
        let canSwipeForward = selectedIndex.map { $0 + 1 < feedOrder.count } ?? false
#if DEBUG
        let _ = nxLogChanges(of: Self.self)
#endif
        VStack(spacing: 0) {
            if #available(iOS 26.0, *) {
                // Moved to .toolbar in iOS 26
            }
            else {
                ScrollViewReader { proxy in
                    ZStack {
                        if !shouldHideTabBar {
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 0) {
                                    TabButton(
                                        action: { selectedSubTab = "Following" },
                                        title: String(localized:"Following", comment:"Tab title for feed of people you follow"),
                                        selected: selectedSubTab == "Following")
                                    .id("Following")
                                    Spacer()
                                    
                                    if la.viewFollowingPublicKeys.count > 10 && enablePictureFeed {
                                        TabButton(
                                            action: { selectedSubTab = "Picture" },
                                            systemIcon: "photo",
                                            selected: selectedSubTab == "Picture")
                                        .id("Picture")
                                        Spacer()
                                    }
                                    
                                    if la.viewFollowingPublicKeys.count > 10 && enableYakFeed {
                                        TabButton(
                                            action: { selectedSubTab = "Yak" },
                                            systemIcon: "waveform.circle",
                                            selected: selectedSubTab == "Yak")
                                        .id("Yak")
                                        Spacer()
                                    }
                                    
                                    if la.viewFollowingPublicKeys.count > 10 && enableVineFeed {
                                        if #available(iOS 17.0, *) {
                                            TabButton(
                                                action: { selectedSubTab = "Vine" },
                                                systemIcon: "person.crop.square.badge.video",
                                                selected: selectedSubTab == "Vine")
                                            .id("Vine")
                                        } else {
                                            TabButton(
                                                action: { selectedSubTab = "Vine" },
                                                systemIcon: "video.bubble.left",
                                                selected: selectedSubTab == "Vine")
                                            .id("Vine")
                                        }
                                        Spacer()
                                    }
                                    
                                    ForEach(lists) { list in
                                        TabButton(
                                            action: {
                                                selectedSubTab = "List"
                                                selectedList = list
                                                selectedListId = list.subscriptionId
                                            },
                                            title: list.name_,
                                            selected: selectedSubTab == "List" && selectedList == list )
                                        .id(list.id)
                                        Spacer()
                                    }
                                    
                                    if la.viewFollowingPublicKeys.count > 10 && enableEmojiFeed {
                                        TabButton(
                                            action: { selectedSubTab = "Emoji" },
                                            imageName: emojiType == "😂" ? "LaughterIcon" : "RageIcon",
                                            secondaryText: String(format: "%ih", emojiVM.ago),
                                            selected: selectedSubTab == "Emoji")
                                        .id("Emoji")
                                        Spacer()
                                    }
                                    
                                    if la.viewFollowingPublicKeys.count > 10 && enableZappedFeed {
                                        TabButton(
                                            action: { selectedSubTab = "Zapped" },
                                            title: String(localized:"Zapped", comment:"Tab title for feed of most zapped posts"),
                                            secondaryText: String(format: "%ih", zappedVM.ago),
                                            selected: selectedSubTab == "Zapped")
                                        .id("Zapped")
                                        Spacer()
                                    }
                                    
                                    if la.viewFollowingPublicKeys.count > 10 && enableHotFeed {
                                        TabButton(
                                            action: { selectedSubTab = "Hot" },
                                            title: String(localized: "For You", comment: "Feed title"),
                                            secondaryText: String(format: "%ih", hotVM.ago),
                                            selected: selectedSubTab == "Hot")
                                        .id("Hot")
                                        Spacer()
                                    }

                                    if la.viewFollowingPublicKeys.count > 10 && enableThisDayFeed {
                                        TabButton(
                                            action: { selectedSubTab = "ThisDay" },
                                            title: String(localized: "This day on nostr"),
                                            selected: selectedSubTab == "ThisDay")
                                        .id("ThisDay")
                                        Spacer()
                                    }
                                    
                                    if enableDiscoverListsFeed {
                                        TabButton(
                                            action: { selectedSubTab = "DiscoverLists" },
                                            title: String(localized: "Discover", comment:"Tab title for Discover Lists feed"),
                                            selected: selectedSubTab == "DiscoverLists")
                                        .id("DiscoverLists")
                                        Spacer()
                                    }
                                    
                                    if la.viewFollowingPublicKeys.count > 10 && enableStreamsFeed {
                                        TabButton(
                                            action: { selectedSubTab = "Streams" },
                                            title: String(localized: "Live Streams", comment:"Tab title for Live Streams feed"),
                                            selected: selectedSubTab == "Streams")
                                        .id("DiscoverLists")
                                        Spacer()
                                    }
                                    
            //                        else if la.viewFollowingPublicKeys.count > 10 && enableDiscoverFeed {
            //                            TabButton(
            //                                action: { selectedSubTab = "Discover" },
            //                                title: String(localized: "Discover", comment:"Tab title for Discover feed"),
            //                                secondaryText: String(format: "%ih", discoverVM.ago),
            //                                selected: selectedSubTab == "Discover")
        //                                .id("Discover")
            //                            Spacer()
            //                        }
                                    
                                    if la.viewFollowingPublicKeys.count > 10 && enableGalleryFeed {
                                        TabButton(
                                            action: {
                                                if IS_CATALYST { // On macOS we open the Gallery in the detail pane
                                                    navigateOnDetail(ViewPath.Gallery(vm: galleryVM))
                                                }
                                                else {
                                                    selectedSubTab = "Gallery"
                                                }
                                            },
                                            title: String(localized:"Gallery", comment:"Tab title for gallery feed"),
                                            secondaryText: String(format: "%ih", galleryVM.ago),
                                            selected: selectedSubTab == "Gallery")
                                        .id(IS_CATALYST ? "GalleryMac" : "Gallery")
                                        Spacer()
                                    }
                                    
                                    if enableExploreFeed {
                                        TabButton(
                                            action: { selectedSubTab = "Explore" },
                                            title: String(localized:"Explore", comment:"Tab title for the Explore feed"),
                                            selected: selectedSubTab == "Explore")
                                        .id("Explore")
                                    }
                                    
                                    if la.viewFollowingPublicKeys.count > 10 && enableArticleFeed {
                                        Spacer()
                                        TabButton(
                                            action: { selectedSubTab = "Articles" },
                                            title: String(localized: "Reads", comment:"Tab title for feed of articles"),
                //                            secondaryText: articlesVM.agoText,
                                            selected: selectedSubTab == "Articles"
                                        )
                                        .id("Articles")
                                    }
                                }
                                .frame(minWidth: availableWidth)
                            }
                            .frame(width: availableWidth, height: MAINFEEDS_TABS_HEIGHT)
                        }
                    }
                    .onAppear {
                        
                        // Make sure selected tab is visible at launch
                        if selectedSubTab == "List" {
                            if let selectedList {
                                proxy.scrollTo(selectedList.id, anchor: .trailing)
                            }
                        }
                        else {
                            proxy.scrollTo(selectedSubTab, anchor: .trailing)
                        }
                    }
                }
                
                if selectedSubTab != "Vine" {
                    LiveEventsBanner()
                }
            }
            
            ZStack {
                theme.listBackground // needed to give this ZStack and parents size, else everything becomes weird small
                
                // FOLLOWING
                if (showingOtherContact == nil && la.viewFollowingPublicKeys.count <= 1 && !didSend) {
                    VStack {
                        Spacer()
                        if la.hasFailedLoadingFollowingList {
                            Text("Couldn’t load your following list.", comment: "Shown when fetching the signed-in account’s following list times out")
                                .multilineTextAlignment(.center)
                                .padding(30)
                            Button("Try again") {
                                la.loadFollowingList(retrying: true)
                            }
                            .buttonStyle(NRButtonStyle(style: .borderedProminent))
                        }
                        else if !la.hasLoadedFollowingList {
                            ProgressView {
                                Text("Loading your following list…", comment: "Loading message while fetching an existing account's follows after login")
                            }
                            .padding(30)
                        }
                        else {
                            Text("You are not following anyone yet, visit the Explore tab and follow some people")
                                .multilineTextAlignment(.center)
                                .padding(.all, 30.0)
                        }

                        if la.hasLoadedFollowingList || la.hasFailedLoadingFollowingList {
                            Button {
                                enableExploreFeed = true
                                selectedSubTab = "Explore"
                            } label: {
                                Text("Explore", comment: "Button to go to the Explore tab")
                            }
                            .buttonStyle(NRButtonStyle(style: .borderedProminent))
                        }
                        Spacer()
                    }
                    .onReceive(receiveNotification(.didSend)) { _ in
                        didSend = true
                    }
                    .modifier(FeedPagePosition(relativeIndex: pagePosition(.init(tab: "Following")), motion: feedSwipeMotion))
                }
                else {
                    if let followingConfig {
                        AvailableWidthContainer {
                            NXColumnView(config: followingConfig, isVisible: selectedTab == "Main" && selectedSubTab == "Following", showLoadingPreview: true)
                        }
                        // Keep inactive columns mounted, but only the visible one may receive scroll/hits
                        // so tabBarMinimizeBehavior can bind to a single primary scroller.
                        .modifier(FeedPagePosition(relativeIndex: pagePosition(.init(tab: "Following")), motion: feedSwipeMotion))
                        .allowsHitTesting(selectedSubTab == "Following")
                        .zIndex(selectedSubTab == "Following" ? 1 : 0)
                    }
                }
                
                if let pictureConfig, la.viewFollowingPublicKeys.count > 10  {
                    AvailableWidthContainer {
                        NXColumnView(config: pictureConfig, isVisible: selectedTab == "Main" && selectedSubTab == "Picture", showLoadingPreview: true)
                    }
                    .modifier(FeedPagePosition(relativeIndex: pagePosition(.init(tab: "Picture")), motion: feedSwipeMotion))
                    .allowsHitTesting(selectedSubTab == "Picture")
                    .zIndex(selectedSubTab == "Picture" ? 1 : 0)
                }
                
                if let yakConfig, la.viewFollowingPublicKeys.count > 10  {
                    AvailableWidthContainer {
                        NXColumnView(config: yakConfig, isVisible: selectedTab == "Main" && selectedSubTab == "Yak", showLoadingPreview: true)
                    }
                    .modifier(FeedPagePosition(relativeIndex: pagePosition(.init(tab: "Yak")), motion: feedSwipeMotion))
                    .allowsHitTesting(selectedSubTab == "Yak")
                    .zIndex(selectedSubTab == "Yak" ? 1 : 0)
                }
                
                if let vineConfig, la.viewFollowingPublicKeys.count > 10  {
                    AvailableWidthContainer {
                        NXColumnView(config: vineConfig, isVisible: selectedTab == "Main" && selectedSubTab == "Vine", showLoadingPreview: true)
                    }
                    .modifier(FeedPagePosition(relativeIndex: pagePosition(.init(tab: "Vine")), motion: feedSwipeMotion))
                    .allowsHitTesting(selectedSubTab == "Vine")
                    .zIndex(selectedSubTab == "Vine" ? 1 : 0)
                }
                
                // LISTS
                ForEach(columnConfigs) { config in
                    let isActiveList = selectedTab == "Main" && selectedSubTab == "List" && selectedList?.subscriptionId == config.id
                    AvailableWidthContainer {
                        NXColumnView(config: config, isVisible: isActiveList, showLoadingPreview: true)
                    }
                    .id(config.id)
                    .modifier(FeedPagePosition(relativeIndex: pagePosition(.init(tab: "List", listId: config.id)), motion: feedSwipeMotion))
                    .allowsHitTesting(isActiveList)
                    .zIndex(isActiveList ? 1 : 0)
                }
                
                // EXPLORE
                if enableExploreFeed, let exploreConfig = exploreConfig {
                    AvailableWidthContainer {
                        NXColumnView(config: exploreConfig, isVisible: selectedTab == "Main" && selectedSubTab == "Explore", showLoadingPreview: true)
                    }
                    .id(exploreConfig.id)
                    .modifier(FeedPagePosition(relativeIndex: pagePosition(.init(tab: "Explore")), motion: feedSwipeMotion))
                    .allowsHitTesting(selectedSubTab == "Explore")
                    .zIndex(selectedSubTab == "Explore" ? 1 : 0)
                }
                
                AvailableWidthContainer {
                    if selectedSubTab == "DiscoverLists" {
                        DiscoverLists().environmentObject(discoverListsVM)
                            .overlay {
                                if discoveryFeedIsLoading("DiscoverLists") {
                                    FeedLoadingPreview { FeedMenuLabel(feed: .init(tab: "DiscoverLists")) }
                                }
                            }
                    } else {
                        FeedLoadingPreview {
                            FeedMenuLabel(feed: .init(tab: "DiscoverLists"))
                        }
                    }
                }
                .modifier(FeedPagePosition(relativeIndex: pagePosition(.init(tab: "DiscoverLists")), motion: feedSwipeMotion))

                AvailableWidthContainer {
                    if selectedSubTab == "Streams" {
                        Streams().environmentObject(streamsVM)
                            .overlay {
                                if discoveryFeedIsLoading("Streams") {
                                    FeedLoadingPreview { FeedMenuLabel(feed: .init(tab: "Streams")) }
                                }
                            }
                    } else {
                        FeedLoadingPreview {
                            FeedMenuLabel(feed: .init(tab: "Streams"))
                        }
                    }
                }
                .modifier(FeedPagePosition(relativeIndex: pagePosition(.init(tab: "Streams")), motion: feedSwipeMotion))

                // Only instantiate discovery content after selection, as before.
                // An inactive page previews its name without starting network work.
                ForEach(discoveryFeeds) { feed in
                    GeometryReader { geometry in
                        Group {
                            if selectedSubTab == feed.tab {
                                switch feed.tab {
                                case "Emoji": EmojiFeed().environmentObject(emojiVM)
                                case "Zapped": Zapped().environmentObject(zappedVM)
                                case "Hot": Hot().environmentObject(hotVM)
                                case "ThisDay": ThisDayHomeFeed()
                                case "Articles": ArticlesFeed().environmentObject(articlesVM)
                                case "Gallery": Gallery().environmentObject(galleryVM)
                                default: EmptyView()
                                }
                            } else {
                                FeedLoadingPreview {
                                    FeedMenuLabel(feed: feed)
                                }
                            }
                        }
                        .environment(\.availableWidth, geometry.size.width)
                        .overlay {
                            if selectedSubTab == feed.tab && discoveryFeedIsLoading(feed.tab) {
                                FeedLoadingPreview { FeedMenuLabel(feed: feed) }
                            }
                        }
                    }
                    .modifier(FeedPagePosition(relativeIndex: pagePosition(feed), motion: feedSwipeMotion))
                }
            }
            .modifier(FeedSwipeModifier(motion: feedSwipeMotion, isEnabled: selectedTab == "Main", canSwipeBackward: canSwipeBackward, canSwipeForward: canSwipeForward, onSwipe: swipeFeed, pageCount: selectedIndex == nil ? 1 : feedOrder.count, selectedIndex: selectedIndex ?? 0, selectionID: selection.id))
            .modifier {
    
                // On 26.0 the new post button is integrated in the new tab bar (or in the custom tabbar on Tahoe)
                if !AVAILABLE_26 {
                    $0.overlay(alignment: .bottomTrailing) {
                        NewPostButton(action: {
                            let newPostKind: NEventKind = if selectedSubTab == "Picture" {
                                .picture
                            } else if selectedSubTab == "Yak" {
                                .shortVoiceMessage
                            } else if selectedSubTab == "Vine" {
                                .shortVideos
                            } else {
                                .textNote
                            }
                            AppSheetsModel.shared.newPostInfo = NewPostInfo(kind: newPostKind)
                        })
                        .padding([.top, .leading, .bottom], 10)
                        .padding([.trailing], 25)
                        .buttonStyleGlassProminent()
                    }
                }
                else {
                    $0
                }
            }
                   
            AudioOnlyBarSpace()
        }
        
        .safeAreaInset(edge: .top, alignment: .leading, spacing: 0) {
            if #available(iOS 26.0, *) {
                if selectedSubTab != "Vine" { // <-- this if condition
                    LiveEventsBanner()
                }
            }
        }

        .task(id: forYouActivity) {
            guard let activity = forYouActivity else { return }
            if activity.tab == "Hot" {
                // Skimming past the page during a swipe does not count as a visit.
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard !Task.isCancelled else { return }
                ForYouUsage.record(account: activity.account)
            } else if ForYouUsage.recent(account: activity.account) {
                try? await Task.sleep(nanoseconds: 6_000_000_000)
                while !Task.isCancelled {
                    hotVM.preloadIfUseful()
                    try? await Task.sleep(nanoseconds: 60_000_000_000)
                }
            }
        }
        .onChange(of: forYouActivity) { activity in
            if activity == nil { hotVM.stopPreload() }
        }
        .sheet(isPresented: $showingFeedOrder) {
            FeedOrderSheet(storedOrder: $storedFeedOrder,
                           availableFeeds: availableFeeds,
                           customFeedNames: customFeedNames)
                .environment(\.theme, theme)
        }

        .onAppear {
            ScreenSpace.shared.mainTabSize = CGSize(width: availableWidth, height: ScreenSpace.shared.screenSize.height)
            if selectedSubTab == "List" {
                if let list = lists.first(where: { $0.subscriptionId == selectedListId }) {
                    selectedList = list
                }
                else {
                    selectedList = lists.first
                }
            }
            
            guard !didCreate else { return }
            didCreate = true
            refreshFeedsAfterStoreChange()
  
        }
        
        .onChange(of: selectedListId) { newListId in
            if !columnConfigs.contains(where: { $0.id == newListId }) {
                loadColumnConfigs()
            }
            if let list = lists.first(where: { $0.subscriptionId == newListId }) {
                selectedList = list
            }
        }
//        .onChange(of: selectedSubTab) { newSelectedSubTab in
//            if newSelectedSubTab != "Vine" {
//                vpc.mostVisiblePostID = nil
//            }
//        }
        .onChange(of: la.account) { [oldAccount = la.account] newAccount in
            guard oldAccount != newAccount else { return }
#if DEBUG
            L.og.info("Account changed from: \(oldAccount.name)/\(oldAccount.publicKey) to \(newAccount.name)/\(newAccount.publicKey)")
#endif
            if SettingsStore.shared.appWideSeenTracker {
                Deduplicator.shared.onScreenSeen = []
            }
            createFollowingFeed(newAccount)
            createPictureFeed(newAccount)
            createYakFeed(newAccount)
            createVineFeed(newAccount)
        }
        .navigationTitle(homeTabNavigationTitle(self.selectedList))
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: cloudFeedChangeTokens) { _ in
            guard didCreate else { return }
            refreshFeedsAfterStoreChange()
        }
        .onChange(of: activeAccountFeedChangeToken) { _ in
            guard didCreate else { return }
            la.applyCloudAccountFeedChange()
            createFollowingFeed(la.account)
            createPictureFeed(la.account)
            createYakFeed(la.account)
            createVineFeed(la.account)
        }
        .onChange(of: enableThisDayFeed) { enabled in
            if !enabled && selectedSubTab == "ThisDay" {
                selectedSubTab = "Following"
            }
        }
        .onChange(of: shouldHideTabBar) { newValue in
            // We we disable all feeds, the tab bar disappears but does not auto switch to the Following feed, leaving an empty screen, this fixes that:
            if newValue && selectedSubTab != "Following"  {
                selectedSubTab = "Following"
            }
        }
        .onReceive(receiveNotification(.showingSomeoneElsesFeed)) { notification in
            let nrContact = notification.object as! NRContact
            if SettingsStore.shared.appWideSeenTracker {
                Deduplicator.shared.onScreenSeen = []
            }
            createSomeoneElsesFeed(nrContact.pubkey)
        }
        .onReceive(receiveNotification(.revertToOwnFeed)) { _ in
            if SettingsStore.shared.appWideSeenTracker {
                Deduplicator.shared.onScreenSeen = []
            }
            createFollowingFeed(la.account)
            createPictureFeed(la.account)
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
        .modifier {
            if #available(iOS 26.0, *) {
                $0.toolbar {
                    ToolbarTitleMenu {
                        ForEach(feedOrder) { feed in
                            Button {
                                selectFeed(feed)
                            } label: {
                                FeedMenuLabel(feed: feed, customName: customFeedNames[feed.listId ?? ""])
                            }
                        }
                        Divider()
                        Button {
                            showingFeedOrder = true
                        } label: {
                            Label("Reorder Feeds…", systemImage: "arrow.up.arrow.down")
                        }
                    }
                  }
            }
            else {
                $0
            }
        }
    }

    
    private func refreshFeedsAfterStoreChange() {
        let context = viewContext()
        let didReconcile = CloudFeed.reconcileDuplicates(in: context)
        if didReconcile { context.processPendingChanges() }
        loadColumnConfigs()
        createFollowingFeed(la.account)
        createPictureFeed(la.account)
        createYakFeed(la.account)
        createVineFeed(la.account)
        createExploreFeed()

        if let list = lists.first(where: { $0.subscriptionId == selectedListId }) {
            selectedList = list
        }
        else if selectedSubTab == "List" {
            selectedList = lists.first
            selectedListId = selectedList?.subscriptionId ?? ""
            if selectedList == nil { selectedSubTab = "Following" }
        }

        if didReconcile {
#if DEBUG
            L.cloud.debug("Reconciled duplicate CloudFeeds")
#endif
            DataProvider.shared().saveToDiskNow(.viewContext)
        }
    }
    
    private func loadColumnConfigs() {
        columnConfigs = lists
            .filter {
                switch $0.feedType {
                    case .picture(_), .vine(_), .yak(_):
                        return false
                    case .pubkeys(_):
                        return true
                    case .relays(_):
                        return true
                    case .followSet(_), .followPack(_):
                        return true
                    default:
                        return false
                }
            }
            .map { list in
                return NXColumnConfig(id: list.subscriptionId, columnType: list.feedType, accountPubkey: list.accountPubkey, name: list.name_)
            }
        
        self.checkForListUpdates()
    }
    
    private func checkForListUpdates() {
        let followSetConfigs: [NXColumnConfig] = columnConfigs.filter {
            if case .followSet(_) = $0.columnType {
                return true
            }
            if case .followPack(_) = $0.columnType {
                return true
            }
            return false
        }
        
        for config in followSetConfigs {
            guard let aTag = config.feed?.aTag else { continue }
            let since: Int? = config.feed?.newestMarkedReadAt.map { Int($0.timeIntervalSince1970) }
            let subscriptionId = config.feed?.subscriptionId ?? String(UUID().uuidString.prefix(48))
            
#if DEBUG
            L.og.debug("☘️☘️ \(config.name) loadColumnConfigs: Checking list update -[LOG]-")
#endif
            
            let reqTask = ReqTask(
                debounceTime: 3.0,
                subscriptionId: "KIND-30000-\(subscriptionId)",
                reqCommand: { taskId in
                    nxReq(
                        Filters(
                            authors: [aTag.pubkey],
                            kinds: [30000,39089],
                            tagFilter: TagFilter(tag: "d", values: [aTag.definition]),
                            since: since,
                            limit: 5
                        ),
                        subscriptionId: taskId,
                        isActiveSubscription: false
                    )
                },
                processResponseCommand: { (taskId, _, _) in
                    bg().perform {
                        if let kind3000Event = Event.fetchReplacableEvent(aTag: aTag, context: bg()) {
                            let latestPubkeys = Set(kind3000Event.fastPs.map { $0.1 })
                            Task { @MainActor in
#if DEBUG
                                L.og.debug("☘️☘️ \(config.name) loadColumnConfigs: Updating pubkeys to: \(latestPubkeys) -[LOG]-")
#endif
                                config.feed?.contactPubkeys = latestPubkeys
                            }
                        }
                    }
                },
                timeoutCommand: { taskId in
#if DEBUG
                    L.og.debug("☘️☘️ \(config.name) loadColumnConfigs: no update needed -[LOG]-")
#endif
                })
            
            backlog.add(reqTask)
            reqTask.fetch()
        }
    }
    
    private func createFollowingFeed(_ account: CloudAccount) {
        let result = CloudFeed.reconciledAccountFeed(
            type: .following,
            accountPubkey: account.publicKey,
            accountName: account.anyName,
            context: viewContext()
        )
        followingConfig = NXColumnConfig(id: result.feed.subscriptionId, columnType: .following(result.feed), accountPubkey: account.publicKey, name: "Following")
        if result.didChange { DataProvider.shared().saveToDiskNow(.viewContext) }
    }
    
    private func createPictureFeed(_ account: CloudAccount) {
        let result = CloudFeed.reconciledAccountFeed(type: .picture, accountPubkey: account.publicKey, accountName: account.anyName, context: viewContext())
        pictureConfig = NXColumnConfig(id: result.feed.subscriptionId, columnType: .picture(result.feed), accountPubkey: account.publicKey, name: result.feed.feedTitle())
        if result.didChange { DataProvider.shared().saveToDiskNow(.viewContext) }
    }
    
    private func createYakFeed(_ account: CloudAccount) {
        let result = CloudFeed.reconciledAccountFeed(type: .yak, accountPubkey: account.publicKey, accountName: account.anyName, context: viewContext())
        yakConfig = NXColumnConfig(id: result.feed.subscriptionId, columnType: .yak(result.feed), accountPubkey: account.publicKey, name: result.feed.feedTitle())
        if result.didChange { DataProvider.shared().saveToDiskNow(.viewContext) }
    }
    
    private func createVineFeed(_ account: CloudAccount) {
        let result = CloudFeed.reconciledAccountFeed(type: .vine, accountPubkey: account.publicKey, accountName: account.anyName, context: viewContext())
        vineConfig = NXColumnConfig(id: result.feed.subscriptionId, columnType: .vine(result.feed), accountPubkey: account.publicKey, name: result.feed.feedTitle())
        if result.didChange { DataProvider.shared().saveToDiskNow(.viewContext) }
    }
    
    private func createSomeoneElsesFeed(_ pubkey: String) {
        
        // Switch to main tab
        setSelectedTab("Main")
        setSelectedSubTab("Following")
        
        followingConfig = NXColumnConfig(id: "List-\(pubkey.prefix(18))", columnType: .someoneElses(pubkey), name: "Other feed")
    }
    
    // Copy paste of createFollowingFeed
    private func createExploreFeed() {
        let result = CloudFeed.reconciledAccountFeed(type: .following, accountPubkey: EXPLORER_PUBKEY, accountName: "Explore", context: viewContext())
        exploreConfig = NXColumnConfig(id: result.feed.subscriptionId, columnType: .following(result.feed), accountPubkey: EXPLORER_PUBKEY, name: "Explore")
        if result.didChange { DataProvider.shared().saveToDiskNow(.viewContext) }
    }
}

#Preview {
    PreviewContainer {
        NBNavigationStack {
            MainFeedsScreen(showingOtherContact: .constant(nil))
        }
    }
}


#Preview("with Posts") {
    PreviewContainer({ pe in
        pe.loadContacts()
        pe.loadPosts()
        pe.loadFollows()
    }) {
        NBNavigationStack {
            MainFeedsScreen(showingOtherContact: .constant(nil))
        }
    }
}

#Preview("with Live Banner") {
    PreviewContainer({ pe in
        pe.parseMessages([
            
            // host profile info
            ###"["EVENT", "contact", {"kind":0,"id":"763a7412148cca4074e9e68a0bc16e5bd1821524bdc5593cb178de199e42fcc6","pubkey":"9a470d841f9aa3f87891cd76a2e14a3441d015dbd8fc2b270b5ac8a9d9566e85","created_at":1719904036,"tags":[],"content":"{\"name\":\"ZapLamp\",\"picture\":\"https://nostrver.se/sites/default/files/2024-07/IMG_1075.jpeg\",\"about\":\"A side-project of @npub1qe3e5wrvnsgpggtkytxteaqfprz0rgxr8c3l34kk3a9t7e2l3acslezefe Send some sats with a zap to see the lamp flash on the livestream\",\"website\":\"https://nostrver.se\",\"lud16\":\"sebastian@lnd.sebastix.com\",\"display_name\":\"ZapLamp ⚡💜\",\"displayName\":\"ZapLamp ⚡💜\",\"nip05\":\"zaplamp@nostrver.se\",\"pubkey\":\"9a470d841f9aa3f87891cd76a2e14a3441d015dbd8fc2b270b5ac8a9d9566e85\"}","sig":"e1266f8131cae6a457791114cda171031b79538f8bd710fbef45a2c36265045eb641914719b949509dcbf725c2b1f8522dffb5556b3e3f7d4db9d039a9e6daa0"}]"###,
            
            // live event
            ###"["EVENT","LIVEEVENT-LIVE2",{"kind":30311,"id":"03082afe5364b086293a60c3fc982d5265083af66b726cecd0978d3f0d5be1e0","pubkey":"cf45a6ba1363ad7ed213a078e710d24115ae721c9b47bd1ebf4458eaefb4c2a5","created_at":9720098927,"tags":[["d","569180c5-adec-40a6-a41b-513f39ded13a"],["title",""],["summary","Send a zap to flash the lamp! There is a ~15 sec between your zap and the stream."],["image","https://dvr.zap.stream/zap-stream-dvr/569180c5-adec-40a6-a41b-513f39ded13a/thumb.jpg?AWSAccessKeyId=2gmV0suJz4lt5zZq6I5J\u0026Expires=33277007695\u0026Signature=Zqbwvwam70uT9UKRBW0fmHHzLrI%3D"],["status","live"],["p","9a470d841f9aa3f87891cd76a2e14a3441d015dbd8fc2b270b5ac8a9d9566e85","","host"],["relays","wss://relay.snort.social","wss://nos.lol","wss://relay.damus.io","wss://relay.nostr.band","wss://nostr.land","wss://nostr-pub.wellorder.net","wss://nostr.wine","wss://relay.nostr.bg","wss://nostr.oxtr.dev"],["starts","1719911364"],["service","https://api.zap.stream/api/nostr"],["streaming","https://data.zap.stream/stream/569180c5-adec-40a6-a41b-513f39ded13a.m3u8"],["current_participants","0"],["t","zaplamp"],["t","lnbits"],["t","zapathon"],["t","internal:art"],["goal","66d73e8f3de742e70e3f5b1c30ff2a028fae0d4f1efad53089172e5c05563579"]],"content":"","sig":"4321619ff3aa63387aefc7403baea01317a7c408cfa2547546046e354e4a765af886ee9c509f1ca6043be7cf01bdff696cf521261316c5261a2a42eed87e5289"}]"###,
            
            // profile
            ###"["EVENT", "x", {"kind":0,"id":"63617e02e87940abf6ecc93368330adae663538237d171d4e5177465f5208eba","pubkey":"cf45a6ba1363ad7ed213a078e710d24115ae721c9b47bd1ebf4458eaefb4c2a5","created_at":9712224322,"tags":[],"content":"{\"nip05\":\"_@zap.stream\",\"name\":\"zap.stream\",\"picture\":\"https://zap.stream/logo.png\",\"website\":\"https://zap.stream\",\"about\":\"Keep 100% of your tips when you stream with http://zap.stream! Powered by #bitcoin \u0026 #nostr\"}","sig":"316c38e1b67d4757bf152ec3c4756a1c9f3d47218fef8b06c5bacf7c96c27e1ce6297caf7a7c7887f9b01f6c92f2d4b26722722062b2243f44c252d0d432eefc"}]"###,
            
            // live event
            ###"["EVENT", "LIVEEVENT-LIVE", {"kind":30311,"id":"8619e382aec444d046fbea90c4ee1b791d9a6e509deb6e6328f7a050dc54f601","pubkey":"cf45a6ba1363ad7ed213a078e710d24115ae721c9b47bd1ebf4458eaefb4c2a5","created_at":9720103970,"tags":[["d","34846ce3-d0f7-4ac9-bbb0-1a7a453acd2f"],["title","BTC Sessions LIVE"],["summary","You are the DJ on Noderunners Radio!"],["image","https://dvr.zap.stream/zap-stream-dvr/34846ce3-d0f7-4ac9-bbb0-1a7a453acd2f/thumb.jpg?AWSAccessKeyId=2gmV0suJz4lt5zZq6I5J\u0026Expires=33277012770\u0026Signature=n4l1GWDFvBLm8ZtAp%2BIss%2BjmBUk%3D"],["status","live"],["p","3f770d65d3a764a9c5cb503ae123e62ec7598ad035d836e2a810f3877a745b24","","speaker"],["p","e774934cb65e2b29e3b34f8b2132df4492bc346ba656cc8dc2121ff407688de0","","host"],["p","2edbcea694d164629854a52583458fd6d965b161e3c48b57d3aff01940558884","","speaker"],["p","eab0e756d32b80bcd464f3d844b8040303075a13eabc3599a762c9ac7ab91f4f","","speaker"],["relays","wss://relay.snort.social","wss://nos.lol","wss://relay.damus.io","wss://relay.nostr.band","wss://nostr.land","wss://nostr-pub.wellorder.net","wss://nostr.wine","wss://relay.nostr.bg","wss://nostr.oxtr.dev"],["starts","1720089226"],["service","https://api.zap.stream/api/nostr"],["streaming","https://data.zap.stream/stream/34846ce3-d0f7-4ac9-bbb0-1a7a453acd2f.m3u8"],["current_participants","2"],["t","Jukebox"],["t","Music"],["t","Radio"],["t","24/7"],["t","Pleb-Rule"],["goal","1b8460c1f1590aecd340fcb327c21fb466f46800aba7bd7b6ac6b0a2257f7789"]],"content":"","sig":"d3b07150e70a36009a97c0953d8c2c759b364301e92433cb0a31d5dcfffc2dabcc6d6f330054a2cae30a7ecc16dbd8ddf1e05f9b7553c88a5d9dece18a2000bc"}]"###
        ])
        pe.loadContacts()
        pe.loadPosts()
        pe.loadFollows()
    }) {
        NBNavigationStack {
            MainFeedsScreen(showingOtherContact: .constant(nil))
        }
    }
}
