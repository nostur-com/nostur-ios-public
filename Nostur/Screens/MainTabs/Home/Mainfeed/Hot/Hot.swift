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
                        .listRowSeparator(.hidden)
                        .listRowBackground(theme.listBackground)
                        .listRowInsets(.init(top: 0, leading: 0, bottom: 0, trailing: 0))
                    }
                }
                .environment(\.defaultMinListRowHeight, 0)
                .listStyle(.plain)
                .refreshable {
                    await hotVM.refresh()
                }
                .introspect(.list, on: .iOS(.v15)) { view in
                    DispatchQueue.main.async {
                      self.tableView = view
                    }
                }
                .introspect(.list, on: .iOS(.v16...)) { view in
                    DispatchQueue.main.async {
                      self.collectionView = view
                    }
                }
                .onReceive(receiveNotification(.shouldScrollToTop)) { _ in
                    guard selectedTab == "Main", showsThisFeed else { return }
                    self.scrollTo(index: 0)
                }
                .onReceive(receiveNotification(.shouldScrollToFirstUnread)) { _ in
                    guard selectedTab == "Main", showsThisFeed else { return }
                    self.scrollTo(index: 0)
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
        .background(theme.listBackground)
        .overlay(alignment: .top) {
            LoadingBar(loadingBarViewState: $speedTest.loadingBarViewState)
        }
        .overlay(alignment: .top) {
            if hotVM.hasPreparedRanking && !hotVM.hotPosts.isEmpty {
                Button {
                    Task { await hotVM.refresh() }
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 12).padding(.vertical, 7)
                        .background(.regularMaterial, in: Capsule())
                }
                .buttonStyle(.plain)
                .padding(.top, 8)
            }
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
