//
//  MainTabs.swift
//  Nostur
//
//  Created by Fabian Lachman on 29/08/2025.
//

import SwiftUI
import NavigationBackport

struct MainTabs15: View {
    @Environment(\.theme) private var theme
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @EnvironmentObject private var dm: DMsVM
    @State private var homePress = HomePressState()
    @AppStorage("selected_tab") private var selectedTab = "Main"
    @State private var unread: Int = 0
    
    var body: some View {
#if DEBUG
        let _ = nxLogChanges(of: Self.self)
#endif
        VStack {
            NoInternetConnectionBanner()
            TabView(selection: $selectedTab.onUpdate { oldTab, newTab in
                tabTapped(newTab, oldTab: oldTab)
            }) {
                HomeTab()
                    .background(HomeTabHold(press: homePress, isSelected: selectedTab == "Main"))
                    .environment(\.horizontalSizeClass, horizontalSizeClass)
                    .tabItem {
                        Image(systemName: "house")
                    }
                    .tag("Main")
                    .nosturTabsCompat(theme: theme)

                BookmarksTab()
                    .environment(\.horizontalSizeClass, horizontalSizeClass)
                    .tabItem {
                        Image(systemName: "bookmark")
                    }
                    .tag("Bookmarks")
                    .nosturTabsCompat(theme: theme)
                
                
                Search()
                    .environment(\.horizontalSizeClass, horizontalSizeClass)
                    .tabItem {
                        Image(systemName: "magnifyingglass")
                    }
                    .labelStyle(.iconOnly)
                    .tag("Search")
                    .nosturTabsCompat(theme: theme)
                
                NotificationsContainer()
                    .environment(\.horizontalSizeClass, horizontalSizeClass)
                    .tabItem {
                        Image(systemName: "bell.fill")
                    }
                    .labelStyle(.iconOnly)
                    .tag("Notifications")
                    .badge(unread)
                    .nosturTabsCompat(theme: theme)

                MainDMsTab()
                    .environment(\.horizontalSizeClass, horizontalSizeClass)
                    .tabItem {
                        Image(systemName: "envelope.fill")
                    }
                    .tag("Messages")
                    .badge((dm.unread + dm.unreadNewRequestsCount))
                    .nosturTabsCompat(theme: theme)
            }
            .environment(\.horizontalSizeClass, .compact)
            .withSheets() // Move .sheets to each (NB)NavigationStack?
//            .edgesIgnoringSafeArea(.all)
        }
        
        .onChange(of: selectedTab) { newValue in
            if newValue == "Notifications" {
                
                // If there is only one tab with unread notifications, go to that tab
                if NotificationsViewModel.shared.unread > 0 {
                    if NotificationsViewModel.shared.unreadMentions > 0 {
                        UserDefaults.standard.setValue("Mentions", forKey: "selected_notifications_tab")
                    }
                    else if NotificationsViewModel.shared.unreadNewPosts > 0 {
                        UserDefaults.standard.setValue("New Posts", forKey: "selected_notifications_tab")
                    }
                    else if NotificationsViewModel.shared.unreadReactions > 0 {
                        UserDefaults.standard.setValue("Reactions", forKey: "selected_notifications_tab")
                    }
                    else if NotificationsViewModel.shared.unreadZaps > 0 {
                        UserDefaults.standard.setValue("Zaps", forKey: "selected_notifications_tab")
                    }
                    else if NotificationsViewModel.shared.unreadReposts > 0 {
                        UserDefaults.standard.setValue("Reposts", forKey: "selected_notifications_tab")
                    }
                    else if NotificationsViewModel.shared.unreadNewFollowers > 0 {
                        UserDefaults.standard.setValue("Followers", forKey: "selected_notifications_tab")
                    }
                }
            }
        }
        
        .onReceive(NotificationsViewModel.shared.unreadPublisher) { unread in
            if unread != self.unread {
                self.unread = unread
            }
        }
    }
    
    private func tabTapped(_ tabName: String, oldTab: String) {
        
        // Only do something if we are already on same the tab
        guard oldTab == tabName else { return }
        if tabName == "Main", homePress.isHolding { return }

        // For main, we scroll to first unread
        // but depends on condition with values only known in FollowingAndExplore
        sendNotification(.didTapTab, tabName)

        // pop navigation stack back to root
        sendNotification(.clearNavigation, tabName)
    }
}

@available(iOS 26.0, *)
struct MainTabs26: View {
    @Environment(\.theme) private var theme
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var homePress = HomePressState()
    @AppStorage("selected_tab") private var selectedTab = "Main"
    @AppStorage("selected_subtab") private var selectedSubTab = "Following"
    @State private var unread: Int = 0
    
    var body: some View {
#if DEBUG
        let _ = nxLogChanges(of: Self.self)
#endif
        VStack {
            NoInternetConnectionBanner()
            TabView(selection: Binding(
                get: { selectedTab },
                set: { newValue in
                    let oldTab = selectedTab
                    if newValue == "New Post" {
                        // Always switch to "Main" for the New Post
                        selectedTab = "Main"
                        
                        // Keeping note for old behavior where we didn't switch tabs here:
                        // Don't actually switch to the "New Post" tab. The brief tab switch
                        // deactivates the NavigationStack, corrupting its safe area state
                        // for all subsequently pushed views. See: nostur-com/nostur-ios-public#48
                    } else {
                        selectedTab = newValue
                    }
                    tabTapped(newValue, oldTab: oldTab)
                }
            )) {
                Tab(value: "Main") {
                    HomeTab()
                        .background(HomeTabHold(press: homePress, isSelected: selectedTab == "Main"))
                        .environment(\.horizontalSizeClass, horizontalSizeClass)
                } label: {
                    Label("Home", systemImage: "house")
                        .labelStyle(.iconOnly)
                }
                
                Tab(value: "Bookmarks") {
                    BookmarksTab()
                        .environment(\.horizontalSizeClass, horizontalSizeClass)
                } label: {
                    Label("Bookmarks", systemImage: "bookmark")
                        .labelStyle(.iconOnly)
                        .controlSize(.small)
                }
                
                Tab(value: "Search") {
                    Search()
                        .environment(\.horizontalSizeClass, horizontalSizeClass)
                } label: {
                    Label("Search", systemImage: "magnifyingglass")
                        .labelStyle(.iconOnly)
                }
                Tab(value: "Notifications") {
                    NotificationsContainer()
                        .environment(\.horizontalSizeClass, horizontalSizeClass)
                } label: {
                    Label("Notifications", systemImage: "bell.fill")
                        .labelStyle(.iconOnly)
                }
                .badge(unread)
                
                Tab(value: "New Post", role: .search) {
                    Spacer()
                } label: {
                    Label(String(localized:"New post", comment: "Button to create a new post"), systemImage: "plus")
                        .fontWeightBold()
                        .labelStyle(.iconOnly)
                        .foregroundStyle(theme.accent)
                        .tint(theme.accent)
                }
            }
            .tabBarMinimizeBehavior(.onScrollDown)
            .modifier(AudioOnlyTabAccessory())
            .environment(\.horizontalSizeClass, .compact)
            .withSheets() // Move .sheets to each (NB)NavigationStack?
            // Don't ignore leading/trailing: on iPhone Duo that covers the
            // vertical toolbar/tab bar and eats taps.
            .ignoresSafeArea(.container, edges: [.bottom])
            .toolbarBackground(.hidden, for: .bottomBar)
        }
        
        .onChange(of: selectedTab) { newValue in
            if newValue == "Notifications" {
                
                // If there is only one tab with unread notifications, go to that tab
                if NotificationsViewModel.shared.unread > 0 {
                    if NotificationsViewModel.shared.unreadMentions > 0 {
                        UserDefaults.standard.setValue("Mentions", forKey: "selected_notifications_tab")
                    }
                    else if NotificationsViewModel.shared.unreadNewPosts > 0 {
                        UserDefaults.standard.setValue("New Posts", forKey: "selected_notifications_tab")
                    }
                    else if NotificationsViewModel.shared.unreadReactions > 0 {
                        UserDefaults.standard.setValue("Reactions", forKey: "selected_notifications_tab")
                    }
                    else if NotificationsViewModel.shared.unreadZaps > 0 {
                        UserDefaults.standard.setValue("Zaps", forKey: "selected_notifications_tab")
                    }
                    else if NotificationsViewModel.shared.unreadReposts > 0 {
                        UserDefaults.standard.setValue("Reposts", forKey: "selected_notifications_tab")
                    }
                    else if NotificationsViewModel.shared.unreadNewFollowers > 0 {
                        UserDefaults.standard.setValue("Followers", forKey: "selected_notifications_tab")
                    }
                }
            }
        }
        
        .onReceive(NotificationsViewModel.shared.unreadPublisher) { unread in
            if unread != self.unread {
                self.unread = unread
            }
        }
    }
    
    private func tabTapped(_ tabName: String, oldTab: String) {
        if tabName == "New Post" {
            // No need to revert selectedTab - binding already prevents the switch
            guard isFullAccount() else { showReadOnlyMessage(); return }

            if oldTab == "Main" && selectedSubTab == "Picture" {
                AppSheetsModel.shared.newPostInfo = NewPostInfo(kind: .picture)
            }
            else if oldTab == "Main" && selectedSubTab == "Yak" {
                AppSheetsModel.shared.newPostInfo = NewPostInfo(kind: .shortVoiceMessage)
            }
            else if oldTab == "Main" && selectedSubTab == "Vine" {
                AppSheetsModel.shared.newPostInfo = NewPostInfo(kind: .shortVideos)
            }
            else {
                if selectedSubTab != "Following" {  selectedSubTab = "Following" }
                AppSheetsModel.shared.newPostInfo = NewPostInfo(kind: .textNote)
            }
            return // Don't process double-tap logic for "New Post"
        }

        // Only do something if we are already on same the tab
        guard oldTab == tabName else { return }
        if tabName == "Main", homePress.isHolding { return }

        // For main, we scroll to first unread
        // but depends on condition with values only known in FollowingAndExplore
        sendNotification(.didTapTab, tabName)

        // pop navigation stack back to root
        sendNotification(.clearNavigation, tabName)
    }
}

@available(iOS 27.1, *)
struct MainTabs27: View {
    @Environment(\.theme) private var theme
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var homePress = HomePressState()
    @AppStorage("selected_tab") private var selectedTab = "Main"
    @AppStorage("selected_subtab") private var selectedSubTab = "Following"
    @State private var unread: Int = 0
    @StateObject private var detailTabs = DetailTabsModel()
    
    var body: some View {
#if DEBUG
        let _ = nxLogChanges(of: Self.self)
#endif
        Zoomable {
            NativePhoneSplit(detailTabs: detailTabs) {
                tabsContent
            }
                .withLightningEffect()
                .overlay(alignment: .center) {
                    OverlayPlayer()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
        }
    }

    private var tabsContent: some View {
        VStack {
            NoInternetConnectionBanner()
            TabView(selection: Binding(
                get: { selectedTab },
                set: { newValue in
                    let oldTab = selectedTab
                    if newValue == "New Post" {
                        // Always switch to "Main" for the New Post
                        selectedTab = "Main"
                        
                        // Keeping note for old behavior where we didn't switch tabs here:
                        // Don't actually switch to the "New Post" tab. The brief tab switch
                        // deactivates the NavigationStack, corrupting its safe area state
                        // for all subsequently pushed views. See: nostur-com/nostur-ios-public#48
                    } else {
                        selectedTab = newValue
                    }
                    tabTapped(newValue, oldTab: oldTab)
                }
            )) {
                Tab(value: "Main") {
                    HomeTabNative()
                        .background(HomeTabHold(press: homePress, isSelected: selectedTab == "Main"))
                } label: {
                    Label("Home", systemImage: "house")
                        .labelStyle(.iconOnly)
                }
                
                Tab(value: "Bookmarks") {
                    BookmarksTab()
                } label: {
                    Label("Bookmarks", systemImage: "bookmark")
                        .labelStyle(.iconOnly)
                        .controlSize(.small)
                }
                
                Tab(value: "Search") {
                    Search()
                } label: {
                    Label("Search", systemImage: "magnifyingglass")
                        .labelStyle(.iconOnly)
                }
                Tab(value: "Notifications") {
                    NotificationsContainer()
                } label: {
                    Label("Notifications", systemImage: "bell.fill")
                        .labelStyle(.iconOnly)
                }
                .badge(unread)
                
                Tab(value: "New Post", role: .search) {
                    Spacer()
                } label: {
                    Label(String(localized:"New post", comment: "Button to create a new post"), systemImage: "plus")
                        .fontWeightBold()
                        .labelStyle(.iconOnly)
                        .foregroundStyle(theme.accent)
                        .tint(theme.accent)
                }
            }
            .tabBarMinimizeBehavior(.onScrollDown)
            .modifier(AudioOnlyTabAccessory())
            .withSheets()
            .tabViewStyle(.sidebarAdaptable)
            .environment(\.nativeSplitActive, horizontalSizeClass == .regular)
            .environment(\.nativeNavigationEnabled, true)
        }
        
        .onChange(of: selectedTab) { newValue in
            if newValue == "Notifications" {
                
                // If there is only one tab with unread notifications, go to that tab
                if NotificationsViewModel.shared.unread > 0 {
                    if NotificationsViewModel.shared.unreadMentions > 0 {
                        UserDefaults.standard.setValue("Mentions", forKey: "selected_notifications_tab")
                    }
                    else if NotificationsViewModel.shared.unreadNewPosts > 0 {
                        UserDefaults.standard.setValue("New Posts", forKey: "selected_notifications_tab")
                    }
                    else if NotificationsViewModel.shared.unreadReactions > 0 {
                        UserDefaults.standard.setValue("Reactions", forKey: "selected_notifications_tab")
                    }
                    else if NotificationsViewModel.shared.unreadZaps > 0 {
                        UserDefaults.standard.setValue("Zaps", forKey: "selected_notifications_tab")
                    }
                    else if NotificationsViewModel.shared.unreadReposts > 0 {
                        UserDefaults.standard.setValue("Reposts", forKey: "selected_notifications_tab")
                    }
                    else if NotificationsViewModel.shared.unreadNewFollowers > 0 {
                        UserDefaults.standard.setValue("Followers", forKey: "selected_notifications_tab")
                    }
                }
            }
        }
        
        .onReceive(NotificationsViewModel.shared.unreadPublisher) { unread in
            if unread != self.unread {
                self.unread = unread
            }
        }
    }

    private func tabTapped(_ tabName: String, oldTab: String) {
        if tabName == "New Post" {
            // No need to revert selectedTab - binding already prevents the switch
            guard isFullAccount() else { showReadOnlyMessage(); return }

            if oldTab == "Main" && selectedSubTab == "Picture" {
                AppSheetsModel.shared.newPostInfo = NewPostInfo(kind: .picture)
            }
            else if oldTab == "Main" && selectedSubTab == "Yak" {
                AppSheetsModel.shared.newPostInfo = NewPostInfo(kind: .shortVoiceMessage)
            }
            else if oldTab == "Main" && selectedSubTab == "Vine" {
                AppSheetsModel.shared.newPostInfo = NewPostInfo(kind: .shortVideos)
            }
            else {
                if selectedSubTab != "Following" {  selectedSubTab = "Following" }
                AppSheetsModel.shared.newPostInfo = NewPostInfo(kind: .textNote)
            }
            return // Don't process double-tap logic for "New Post"
        }

        // Only do something if we are already on same the tab
        guard oldTab == tabName else { return }
        if tabName == "Main", homePress.isHolding { return }

        // For main, we scroll to first unread
        // but depends on condition with values only known in FollowingAndExplore
        sendNotification(.didTapTab, tabName)

        // pop navigation stack back to root
        sendNotification(.clearNavigation, tabName)
    }
}

#Preview {
    PreviewContainer {
        NBNavigationStack {
            MainTabs15()
        }
    }
}

@available(iOS 26.0, *)
#Preview("Custom Tab Bar") {
    @Previewable @Environment(\.theme) var theme
    @Previewable @State var selectedTab = "Main"
    
    HStack {
        DesktopTabButton(action: {
            selectedTab = "Main"
        }, title: "Home", systemImage: "house", isActive: selectedTab == "Main")

        
        DesktopTabButton(action: {
            selectedTab = "Bookmarks"
        }, title: "Bookmarks", systemImage: "bookmark", isActive: selectedTab == "Bookmarks")
        
        DesktopTabButton(action: {
            selectedTab = "Search"
        }, title: "Search", systemImage: "magnifyingglass", isActive: selectedTab == "Search")
      
        DesktopTabButton(action: {
            selectedTab = "Notifications"
        }, title: "Notifications", systemImage: "bell.fill", isActive: selectedTab == "Notifications")
        .badgeCompat(5)
        
        DesktopTabButton(action: {
            selectedTab = "Messages"
        }, title: "Messages", systemImage: "envelope.fill", isActive: selectedTab == "Messages")
        .badgeCompat(9)
    }
    .foregroundStyle(Color.white)
    .padding(5)
    .background(
        theme.listBackground
            .glassEffect(.clear)
            .clipShape(Capsule())
            .shadow(color: theme.accent.opacity(0.5), radius: 10)
    )
    
    .padding(.bottom, 10)
}

extension Notification.Name {
    static let didHoldHome = Notification.Name("didHoldHome")
}

private final class HomePressState {
    var isHolding = false
}

// SwiftUI extracts tab labels, so a gesture on the label never sees the touch.
private struct HomeTabHold: UIViewControllerRepresentable {
    let press: HomePressState
    let isSelected: Bool

    func makeUIViewController(context: Context) -> Controller { Controller() }

    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.press = press
        controller.hold.isEnabled = isSelected
    }

    static func dismantleUIViewController(_ controller: Controller, coordinator: ()) {
        controller.hold.view?.removeGestureRecognizer(controller.hold)
    }

    final class Controller: UIViewController, UIGestureRecognizerDelegate {
        weak var press: HomePressState?
        lazy var hold = UILongPressGestureRecognizer(target: self, action: #selector(held))

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            guard let bar = tabBarController?.tabBar, hold.view !== bar else { return }
            hold.delegate = self
            bar.addGestureRecognizer(hold)
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            guard let bar = gestureRecognizer.view as? UITabBar else { return false }

            // Use actual button frames because the compose button can sit separately.
            let buttons = controls(in: bar)
            let rtl = bar.effectiveUserInterfaceLayoutDirection == .rightToLeft
            let first = buttons.min {
                let x = $0.convert($0.bounds, to: bar).midX
                let y = $1.convert($1.bounds, to: bar).midX
                return rtl ? x > y : x < y
            }
            guard let first else { return false }
            return first.bounds.contains(touch.location(in: first))
        }

        private func controls(in view: UIView) -> [UIControl] {
            view.subviews.flatMap { child -> [UIControl] in
                guard !child.isHidden, child.alpha > 0, child.isUserInteractionEnabled else { return [] }
                if let button = child as? UIControl { return [button] }
                return controls(in: child)
            }
        }

        // The native tab bar starts tracking selection before the hold completes.
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            other.view === gestureRecognizer.view
        }

        @objc private func held() {
            switch hold.state {
            case .began:
                press?.isHolding = true
                sendNotification(.didHoldHome)
            case .ended, .cancelled, .failed:
                // Ignore the tab re-selection UIKit can deliver on touch-up.
                DispatchQueue.main.async { [weak press] in press?.isHolding = false }
            default:
                break
            }
        }
    }
}
