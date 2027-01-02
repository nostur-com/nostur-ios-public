//
//  Hot.swift
//  Nostur
//
//  Created by Fabian Lachman on 07/09/2023.
//

import SwiftUI
import NavigationBackport

// Scoped to one SwiftUI feed identity. A new date creates a new visit via .id(window).
struct HotFeedAppearance {
    private var checked = false

    mutating func beginVisit() -> Bool {
        guard !checked else { return false }
        checked = true
        return true
    }

    mutating func leaveFeed() {
        checked = false
    }
}

enum ForYouHomeAction {
    case scrollToTop, refresh

    static func tap(refreshAvailable: Bool, offsetY: CGFloat, topInset: CGFloat) -> Self {
        refreshAvailable && offsetY + topInset <= 0.5 ? .refresh : .scrollToTop
    }
}

struct Hot: View {
    @Environment(\.theme) private var theme
    var isColumn = false
    var chooseDate: (() -> Void)? = nil
    @ObservedObject var settings: SettingsStore = .shared
    @EnvironmentObject var hotVM: HotViewModel
    @StateObject private var speedTest = NXSpeedTest()
    @State private var showSettings = false
    
    @Weak private var collectionView: UICollectionView?    
    @Weak private var tableView: UITableView?
    
    @AppStorage("selected_tab") private var selectedTab = "Main"
    @AppStorage("selected_subtab") private var selectedSubTab = "Hot"
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.containerID) private var containerID
    @StateObject private var observer = ForYouObserver()
    @State private var onScreen = false
    /// iPhone For You and the Mac column. Posts below the fold stay unseen.
    private var tracksViews: Bool {
        hotVM.day == nil && ((!isColumn && UIDevice.current.userInterfaceIdiom == .phone) || IS_CATALYST)
    }
    private var viewingFeed: Bool {
        tracksViews && onScreen && isSelected && !showSettings && scenePhase == .active
    }
    private var tracking: Bool { viewingFeed && !hotVM.refreshing }

    @State private var appearance = HotFeedAppearance()

    /// Hot scrolls only on its own tab. A dated feed scrolls on the iPhone This day tab.
    private var showsThisFeed: Bool {
        if hotVM.day == nil {
            return selectedSubTab == "Hot"
        }
        return selectedSubTab == "ThisDay"
    }
    
    private var isSelected: Bool {
        isColumn || (selectedTab == "Main" && showsThisFeed)
    }

    private var showsRefreshButton: Bool {
        hotVM.buttonFeedback != .checking && hotVM.hasPreparedRanking && !hotVM.refreshing && !hotVM.hotPosts.isEmpty
    }

    private func refreshFromButton() {
        Task { await hotVM.refresh(fromButton: true) }
    }

    var body: some View {
#if DEBUG
        let _ = nxLogChanges(of: Self.self)
#endif
        Container {
            switch hotVM.state {
            case .initializing, .loading:
                CenteredProgressView()
            case .fetchingFromFollows:
                ZStack(alignment: .center) {
                    theme.listBackground
                        .overlay(alignment: .bottom) {
                            if hotVM.day == nil {
                                Text("Checking what your follows reposted or reacted to...")
                                    .pulseEffect()
                                    .multilineTextAlignment(.center)
                                    .padding(15)
                                    .padding(.bottom, 75)
                            }
                        }
                    FetchingAnimationView()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .ready:
                List {
                    ForEach(hotVM.hotPosts) { nrPost in
                        ZStack { // <-- added because "In Lists, the Top-Level Structure Type _ConditionalContent Can Break Lazy Loading" (https://fatbobman.com/en/posts/tips-and-considerations-for-using-lazy-containers-in-swiftui/)
                            PostOrThread(nrPost: nrPost, theme: theme)
                                .environment(\.thisDayQuoteID, hotVM.day == nil ? nil : nrPost.id)
                                .task {
                                    // SettingsStore.shared.fetchCounts should be true for below to work
                                    hotVM.prefetch(nrPost)
                                }
                        }
                        .background {
                            if tracksViews { ForYouRowMarker(id: nrPost.id, observer: observer) }
                        }
                        .listRowSeparator(.hidden)
                        .listRowBackground(theme.listBackground)
                        .listRowInsets(.init(top: 0, leading: 0, bottom: 0, trailing: 0))
                    }
                }
                .id(hotVM.refreshID)
                .environment(\.defaultMinListRowHeight, 0)
                .listStyle(.plain)
                .refreshable {
                    await hotVM.refresh()
                }
                .introspect(.list, on: .iOS(.v15)) { view in
                    DispatchQueue.main.async {
                      self.tableView = view
                      if tracksViews { observer.attach(view, model: hotVM) }
                    }
                }
                .introspect(.list, on: .iOS(.v16...)) { view in
                    DispatchQueue.main.async {
                      self.collectionView = view
                      if tracksViews { observer.attach(view, model: hotVM) }
                    }
                }
                .onReceive(receiveNotification(.shouldScrollToTop)) { _ in
                    guard selectedTab == "Main", showsThisFeed else { return }
                    self.scrollTo(index: 0)
                }
                .onReceive(receiveNotification(.shouldScrollToFirstUnread)) { _ in
                    guard selectedTab == "Main", showsThisFeed else { return }
                    let list: UIScrollView? = collectionView ?? (tableView as UIScrollView?)
                    if let list, !isColumn, hotVM.day == nil,
                       ForYouHomeAction.tap(refreshAvailable: showsRefreshButton,
                                            offsetY: list.contentOffset.y,
                                            topInset: list.adjustedContentInset.top) == .refresh {
                        refreshFromButton()
                    } else {
                        scrollTo(index: 0)
                    }
                }
                .padding(0)
            case .timeout:
                if let chooseDate {
                    VStack(spacing: 12) {
                        Image(systemName: "calendar").font(.largeTitle).foregroundStyle(theme.accent)
                        Text("No posts found for this day").font(.headline)
                        Button("Choose another date", action: chooseDate)
                            .buttonStyle(.bordered)
                    }
                    .multilineTextAlignment(.center)
                    .padding()
                    .centered()
                } else {
                    VStack {
                        Text("Time-out while loading feed")
                        Button("Try again") { hotVM.reload() }
                    }
                    .centered()
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(theme.listBackground)
        .overlay(alignment: .top) {
            LoadingBar(loadingBarViewState: $speedTest.loadingBarViewState)
        }
        .overlay(alignment: .top) {
            if hotVM.buttonFeedback == .checking {
                ProgressView()
                    .padding(12)
                    .background(.regularMaterial, in: Circle())
                    .padding(.top, 6)
                    .allowsHitTesting(false)
            } else if showsRefreshButton {
                Button(action: refreshFromButton) {
                    Label("Refresh", systemImage: "arrow.clockwise")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 4)
                }
                .buttonStyleGlassProminent(tint: theme.accent)
                .buttonBorderShape(.capsule)
                .shadow(color: .black.opacity(0.14), radius: 5, y: 2)
                .frame(minHeight: 44)
                .padding(.top, 6)
            } else if hotVM.buttonFeedback == .unchanged {
                Text("No change to For You")
                    .font(.subheadline.weight(.medium))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(.regularMaterial, in: Capsule())
                    .padding(.top, 8)
                    .allowsHitTesting(false)
                    .task {
                        do { try await Task.sleep(nanoseconds: 2_000_000_000) } catch { return }
                        hotVM.clearRefreshNotice()
                    }
            }
        }
        .onAppear {
            onScreen = true
            guard IS_CATALYST, !isColumn, hotVM.day == nil else { return }
            MacForYouRefreshTarget.shared.model = hotVM
        }
        .onChange(of: viewingFeed) { visible in
            if !visible { hotVM.cancelRefresh() }
        }
        .task(id: tracking) {
            observer.reset()
            guard tracking else { return }
            while !Task.isCancelled {
                hotVM.recordViewed(observer.sample())
                do { try await Task.sleep(nanoseconds: 200_000_000) } catch { return }
            }
        }
        .onReceive(receiveNotification(.navigateTo)) { notification in
            guard tracking, let path = notification.object as? NavigationDestination,
                  path.context == containerID, let post = path.destination as? NRPost,
                  observer.visible(opened: post.id).contains(post.id) else { return }
            hotVM.recordViewed([post.id])
        }
        .onReceive(receiveNotification(.activeAccountChanged)) { _ in
            hotVM.invalidate()
            if isSelected { hotVM.load(speedTest: speedTest) }
        }
        .task(id: isSelected) {
            guard isSelected else {
                appearance.leaveFeed()
                return
            }
            if hotVM.day != nil {
                // A cancelled date change must not consume the first load.
                do { try await Task.sleep(nanoseconds: 250_000_000) } catch { return }
            }
            guard !Task.isCancelled, appearance.beginVisit() else { return }
            hotVM.load(speedTest: speedTest)
        }
        .onDisappear {
            // A push keeps For You selected, so the corner menu's neighbor stays.
            if !isSelected, MacForYouRefreshTarget.shared.model === hotVM {
                MacForYouRefreshTarget.shared.model = nil
            }
            hotVM.cancelRefresh()
            onScreen = false
            observer.reset()
            // A navigation push leaves the feed selected. A tab switch ends the visit.
            if !isSelected { appearance.leaveFeed() }
        }
        .onReceive(receiveNotification(.scenePhaseActive)) { _ in
            guard hotVM.day == nil, !IS_CATALYST else { return }
            guard selectedTab == "Main" && selectedSubTab == "Hot" else { return }
            hotVM.load(speedTest: speedTest, resume: true)
        }
        .onReceive(receiveNotification(.showFeedToggles)) { _ in
            guard hotVM.day == nil else { return }
            showSettings = true
        }
        .sheet(isPresented: $showSettings) {
            NBNavigationStack {
                HotFeedSettings(hotVM: hotVM)
                    .environment(\.theme, theme)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Dismiss", systemImage: "xmark") {
                                showSettings = false
                            }
                        }
                    }
            }
            .nbUseNavigationStack(.never)
            .presentationBackgroundCompat(theme.listBackground)
        }
    }
}

/// The phone-style Mac window owns the corner menu. For You publishes its model so that window can place Refresh to the menu's left.
@MainActor
final class MacForYouRefreshTarget: ObservableObject {
    static let shared = MacForYouRefreshTarget()
    @Published var model: HotViewModel?
}

struct Hot_Previews: PreviewProvider {
    static var previews: some View {
        Hot()
            .environmentObject(HotViewModel())
            .environmentObject(Themes.default)
    }
}


@_spi(Advanced) import SwiftUIIntrospect
extension Hot {
    
    // Scroll instantly instead of waiting to finish scrolling before it works (when using ScrollViewProxy)
    private func scrollTo(index: Int) {

        if #available(iOS 16.0, *) { // iOS 16+ UICollectionView
            if let collectionView,
               let rows = collectionView.dataSource?.collectionView(collectionView, numberOfItemsInSection: 0),
               rows > index
            {
                collectionView.scrollToItem(at: .init(row: index, section: 0), at: .top, animated: true)
            }
        }
        else { // iOS 15 UITableView
            if let tableView,
               let rows = tableView.dataSource?.tableView(tableView, numberOfRowsInSection: 0),
               rows > index
            {
                tableView.scrollToRow(at: .init(row: index, section: 0), at: .top, animated: true)
            }
        }
    }
}
