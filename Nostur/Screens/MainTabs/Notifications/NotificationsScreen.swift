//
//  NotificationsView.swift
//  Nostur
//
//  Created by Fabian Lachman on 11/02/2023.
//

import SwiftUI
import CoreData
import NavigationBackport
import UserNotifications

struct NotificationsContainer: View {
    @Environment(\.theme) private var theme
    @EnvironmentObject var la: LoggedInAccount
    @State private var navPath = NBNavigationPath()
    
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.nativeSplitActive) private var nativeSplitActive
    
    var body: some View {
#if DEBUG
        let _ = nxLogChanges(of: Self.self)
#endif
        NBNavigationStack(path: $navPath) {
            NotificationsScreen(account: la.account, navPath: $navPath)
                .simultaneousGesture(TapGesture().onEnded({ _ in
                    AppState.shared.containerIDTapped = "Notifications"
                }))
                .background(theme.listBackground)
                .environmentObject(VideoPostPlaybackCoordinator())
                .nosturNavBgCompat(theme: theme) // <-- Needs to be inside navigation stack
                .withNavigationDestinations(navPath: $navPath)
                .environment(\.containerID, "Notifications")
                .onReceive(receiveNotification(.navigateTo)) { notification in
                    let destination = notification.object as! NavigationDestination
                    guard tabStackShouldPush(nativeSplitActive: nativeSplitActive, horizontalSizeClass: horizontalSizeClass) else { return }
                    guard destination.context == "Notifications" else { return }
                    navPath.append(destination.destination)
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
}

enum NotificationPage: String, CaseIterable {
    case mentions = "Mentions", newPosts = "New Posts", reactions = "Reactions"
    case reposts = "Reposts", zaps = "Zaps", followers = "Followers"

    init(storedTab: String) {
        // Older versions saved Mentions as "Posts".
        self = Self(rawValue: storedTab) ?? .mentions
    }

    var index: Int { Self.allCases.firstIndex(of: self)! }

    func adjacent(_ direction: Int) -> Self? {
        guard direction == -1 || direction == 1 else { return nil }
        let target = index + direction
        return Self.allCases.indices.contains(target) ? Self.allCases[target] : nil
    }

    var icon: String {
        switch self {
        case .mentions: "text.bubble"
        case .newPosts: "bell"
        case .reactions: "heart"
        case .reposts: "arrow.2.squarepath"
        case .zaps: "bolt"
        case .followers: "person.3"
        }
    }

    var title: LocalizedStringKey {
        switch self {
        case .mentions: "Mentions"
        case .newPosts: "New Posts"
        case .reactions: "Reactions"
        case .reposts: "Reposts"
        case .zaps: "Zaps"
        case .followers: "Followers"
        }
    }
}

struct NotificationsScreen: View {
    @ObservedObject public var account: CloudAccount
    
    @AppStorage("selected_notifications_tab") private var tab = "Mentions"

    @Binding public var navPath: NBNavigationPath
    
    @Environment(\.theme) private var theme
    @Environment(\.availableWidth) private var availableWidth
    @ObservedObject private var nvm: NotificationsViewModel = .shared
    @ObservedObject private var settings: SettingsStore = .shared
    
    @AppStorage("selected_tab") private var selectedTab = "Main"
    @State private var showNotificationSettings = false
    
    @State private var motion = FeedSwipeMotion()

    private var isVisible: Bool {
        selectedTab == "Notifications" && navPath.count == 0 && !showNotificationSettings
    }

    private func badge(for page: NotificationPage) -> (count: Int, muted: Bool) {
        switch page {
        case .mentions: (nvm.unreadMentions, false)
        case .newPosts: (nvm.unreadNewPosts, false)
        case .reactions: (nvm.unreadReactions_, nvm.muteReactions)
        case .reposts: (nvm.unreadReposts_, nvm.muteReposts)
        case .zaps: (nvm.unreadFailedZaps_ + (nvm.muteZaps ? 0 : nvm.unreadZaps_), nvm.muteZaps)
        case .followers: (nvm.unreadNewFollowers_, nvm.muteFollows)
        }
    }

    @ViewBuilder
    private func notifications(for page: NotificationPage) -> some View {
        switch page {
        case .mentions: NotificationsMentions(pubkey: account.publicKey, navPath: $navPath)
        case .newPosts: NotificationsNewPosts(navPath: $navPath)
        case .reactions: NotificationsReactions(pubkey: account.publicKey, navPath: $navPath)
        case .reposts: NotificationsReposts(pubkey: account.publicKey, navPath: $navPath)
        case .zaps: NotificationsZaps(pubkey: account.publicKey, navPath: $navPath)
        case .followers: NotificationsFollowers(pubkey: account.publicKey, navPath: $navPath)
        }
    }

    private func pages(selected: NotificationPage) -> some View {
        ZStack {
            ForEach(NotificationPage.allCases, id: \.rawValue) { page in
                Group {
                    if selected == page {
                        notifications(for: page)
                    } else if abs(page.index - selected.index) == 1 {
                        FeedLoadingPreview()
                    } else {
                        Color.clear
                    }
                }
                .modifier(FeedPagePosition(relativeIndex: page.index - selected.index, motion: motion))
            }
        }
        .modifier(FeedSwipeModifier(motion: motion, isEnabled: isVisible,
            canSwipeBackward: selected.adjacent(-1) != nil, canSwipeForward: selected.adjacent(1) != nil,
            onSwipe: { direction in
                guard isVisible, let destination = selected.adjacent(direction) else { return }
                tab = destination.rawValue
            }, pageCount: NotificationPage.allCases.count, selectedIndex: selected.index,
            selectionID: selected.rawValue))
    }

    var body: some View {
#if DEBUG
        let _ = nxLogChanges(of: Self.self)
#endif
        let selected = NotificationPage(storedTab: tab)
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack {
                        ForEach(NotificationPage.allCases, id: \.rawValue) { page in
                            let badge = badge(for: page)
                            TabButton(action: {
                                withAnimation { tab = page.rawValue }
                            }, systemIcon: page.icon, selected: selected == page,
                               unread: badge.count, muted: badge.muted)
                            .accessibilityLabel(Text(page.title))
                        }
                    }
                    .frame(minWidth: availableWidth)
                }
                .frame(width: availableWidth)
                .onAppear { proxy.scrollTo(selected.rawValue) }
                .onValueChange(selected) { _, page in
                    withAnimation { proxy.scrollTo(page.rawValue) }
                }
            }

            FollowingChangeNotice(owner: account.publicKey)
            PrivateFollowsNotice(owner: account.publicKey, navPath: $navPath)
                .id(account.publicKey)
            if selected != .followers {
                FollowingRemovalSummary(owner: account.publicKey, navPath: $navPath)
                    .id(account.publicKey)
            }
            NotificationPermissionBanner()
            RelayConfigNotOptimalBanner()
            
            // List/ScrollView must be the expanding primary scroller (no Spacer competing for height),
            // or tabBarMinimizeBehavior(.onScrollDown) will not attach on iOS 26.
            AvailableWidthContainer {
                if UIDevice.current.userInterfaceIdiom == .phone {
                    pages(selected: selected)
                } else {
                    notifications(for: selected)
                }
            }
            .padding(.top, GUTTER)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(theme.listBackground)
            
            AudioOnlyBarSpace()
        }
        .modifier(NotificationReadVisibility(nvm: nvm, pubkey: account.publicKey, tab: selected.rawValue,
                                             isVisible: isVisible))
        .overlay(alignment: .bottom) {
            if settings.statusBubble {
                ProcessingStatus()
                    .opacity(0.85)
                    .padding(.bottom, 10)
            }
        }
        .navigationTitle(String(localized: "Notifications"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Image(systemName: "gearshape")
                    .foregroundColor(theme.accent)
                    .onTapGesture {
                        showNotificationSettings.toggle()
                    }
                    .help("Notifications settings...")
            }
        }
        .sheet(isPresented: $showNotificationSettings, content: {
            NBNavigationStack {
                NotificationSettings()
                    .environment(\.theme, theme)
            }
            .nosturNavigationStackCompat()
        })
    }
}

struct NotificationPermissionBanner: View {
    private static let dismissedUntilKey = "notification_permission_banner_dismissed_until"
    
    @Environment(\.theme) private var theme
    @ObservedObject private var settings: SettingsStore = .shared
    @State private var authorizationStatus: UNAuthorizationStatus?
    @State private var dismissedUntil = UserDefaults.standard.double(forKey: Self.dismissedUntilKey)
    
    private var shouldShowBanner: Bool {
        guard Date.now.timeIntervalSince1970 >= dismissedUntil else { return false }
        guard let authorizationStatus else { return false }
        return (authorizationStatus == .notDetermined && settings.receiveLocalNotifications) || authorizationStatus == .denied
    }
    
    private var message: LocalizedStringKey {
        authorizationStatus == .denied
            ? "Notifications are disabled in iOS Settings."
            : "Enable notifications so Nostur can alert you about new activity."
    }
    
    private var buttonTitle: LocalizedStringKey {
        authorizationStatus == .denied ? "Open Settings" : "Enable"
    }
    
    var body: some View {
        Group {
            if shouldShowBanner {
                HStack(spacing: 12) {
                    Image(systemName: "bell.badge")
                        .foregroundColor(theme.accent)
                    
                    Text(message)
                        .font(.footnote)
                        .foregroundColor(theme.primary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    
                    Button(buttonTitle) {
                        handleButtonTap()
                    }
                    .buttonStyle(NRButtonStyle(style: .borderedProminent))
                    
                    Button {
                        dismissBanner()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.caption.weight(.semibold))
                            .foregroundColor(theme.secondary)
                            .frame(width: 24, height: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text("Hide"))
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(theme.secondaryBackground)
            }
        }
        .task {
            refreshAuthorizationStatus()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            refreshAuthorizationStatus()
        }
    }
    
    private func handleButtonTap() {
        switch authorizationStatus {
        case .notDetermined:
            requestNotificationPermission()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                refreshAuthorizationStatus()
            }
        case .denied:
            openAppSettings()
        default:
            break
        }
    }
    
    private func dismissBanner() {
        let dismissedUntilDate = Calendar.current.date(byAdding: .month, value: 3, to: .now) ?? Date.now.addingTimeInterval(90 * 24 * 60 * 60)
        dismissedUntil = dismissedUntilDate.timeIntervalSince1970
        UserDefaults.standard.set(dismissedUntil, forKey: Self.dismissedUntilKey)
    }
    
    private func openAppSettings() {
        guard let appSettings = URL(string: UIApplication.openSettingsURLString) else { return }
        guard UIApplication.shared.canOpenURL(appSettings) else { return }
        UIApplication.shared.open(appSettings)
    }
    
    private func refreshAuthorizationStatus() {
        UNUserNotificationCenter.current().getNotificationSettings { notificationSettings in
            DispatchQueue.main.async {
                authorizationStatus = notificationSettings.authorizationStatus
            }
        }
    }
}

struct NotificationsView_Previews: PreviewProvider {
    static var previews: some View {
        PreviewContainer({ pe in
            pe.loadContacts()
            pe.loadPosts()
            pe.loadRepliesAndReactions()
            pe.loadZaps()
        }) {
            NotificationsContainer()
        }
    }
}

// A mounted feed may be hidden behind another tab or a navigation destination.
// Keep refreshes independent of read progress, including in detached Mac windows.
struct NotificationReadVisibility: ViewModifier {
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject var nvm: NotificationsViewModel
    let pubkey: String
    let tab: String
    let isVisible: Bool
    @State private var keyWindow = !IS_CATALYST

    func body(content: Content) -> some View {
        let target = NotificationReadTarget.resolve(
            active: scenePhase == .active, keyWindow: keyWindow, visible: isVisible,
            pubkey: pubkey, tab: tab, needsRead: nvm.needsRead(forTab: tab),
            relayUnread: nvm.unreadRelayConfig
        )
        content
#if targetEnvironment(macCatalyst)
            .background(NotificationWindowObserver(isKey: $keyWindow))
#endif
            .task(id: target) { @MainActor in
                guard let target else { return }
                // Allow automatic tab selection to settle. Changing tabs or losing
                // focus cancels this task before it can clear the previous tab.
                try? await Task.sleep(nanoseconds: 150_000_000)
                guard !Task.isCancelled, UIApplication.shared.applicationState == .active else { return }
                nvm.markVisibleNotificationsAsRead(target)
            }
    }
}

struct NotificationReadTarget: Equatable {
    let pubkey: String
    let tab: String
    let needsRead: Bool
    let relayUnread: Int

    static func resolve(active: Bool, keyWindow: Bool, visible: Bool, pubkey: String,
                        tab: String, needsRead: Bool, relayUnread: Int) -> Self? {
        guard active, keyWindow, visible, !pubkey.isEmpty, needsRead || relayUnread > 0 else { return nil }
        return Self(pubkey: pubkey, tab: tab, needsRead: needsRead, relayUnread: relayUnread)
    }
}

#if targetEnvironment(macCatalyst)
private struct NotificationWindowObserver: UIViewRepresentable {
    @Binding var isKey: Bool

    func makeUIView(context: Context) -> Probe {
        let probe = Probe()
        probe.changed = { isKey = $0 }
        return probe
    }

    func updateUIView(_ uiView: Probe, context: Context) {}

    final class Probe: UIView {
        var changed: ((Bool) -> Void)?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            let center = NotificationCenter.default
            center.removeObserver(self)
            if let window {
                for name in [UIWindow.didBecomeKeyNotification, UIWindow.didResignKeyNotification] {
                    center.addObserver(self, selector: #selector(updateKey), name: name, object: window)
                }
            }
            DispatchQueue.main.async { [weak self] in self?.updateKey() }
        }

        @objc private func updateKey() {
            changed?(window?.isKeyWindow == true)
        }
    }
}
#endif
