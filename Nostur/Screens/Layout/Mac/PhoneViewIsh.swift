//
//  PhoneViewIsh.swift
//  Nostur
//
//  Created by Fabian Lachman on 26/09/2025.
//

import SwiftUI
import NavigationBackport

// Copy pasta from MainFeedsScreen, removed "Explore" and other stuff, just keep "Following" feed
struct PhoneViewIsh: View {
    let isSelected: Bool
    @ObservedObject private var settings: SettingsStore = .shared
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.availableWidth) private var availableWidth
    @EnvironmentObject private var la: LoggedInAccount
    @Environment(\.theme) private var theme
    @ObservedObject private var ss: SettingsStore = .shared
    
    @State private var didCreate = false
    @State var didSend = false
    
    
    @State var followingConfig: NXColumnConfig?

    @FetchRequest(
        sortDescriptors: [],
        predicate: NSPredicate(format: "type == %@", CloudFeedType.following.rawValue)
    ) private var followingFeeds: FetchedResults<CloudFeed>
    private var followingFeedChangeTokens: [CloudFeedChangeToken] { followingFeeds.map(\.changeToken) }

    @FetchRequest(sortDescriptors: []) private var cloudAccounts: FetchedResults<CloudAccount>
    private var activeAccountFeedChangeToken: CloudAccountFeedChangeToken? {
        cloudAccounts.first(where: { $0.publicKey == la.account.publicKey })?.feedChangeToken
    }
    
    @State private var navPath = NBNavigationPath()
    @State private var lastPathPostId: String? = nil // Need to track .id of last added to navigation stack so we can remove on undo send if needed
    
    var body: some View {
#if DEBUG
        let _ = nxLogChanges(of: Self.self)
#endif
        NBNavigationStack(path: $navPath) {
            VStack(spacing: 0) {
                ZStack {
                    theme.listBackground // needed to give this ZStack and parents size, else weird startup animation sometimes
                    // FOLLOWING
                    if let followingConfig {
                        AvailableWidthContainer {
                            NXColumnView(config: followingConfig, isVisible: isSelected)
                                .modifier {
                                    if #available(iOS 26.0, *) {
                                        $0.toolbar {
                                            settingsButton(followingConfig)
                                                .sharedBackgroundVisibility(.hidden)
                                        }
                                    }
                                    else {
                                        $0.toolbar {
                                            settingsButton(followingConfig)
                                        }
                                    }
                                }
                                .environmentObject(VideoPostPlaybackCoordinator())
                        }
                    }
                }
                
                AudioOnlyBarSpace()
            }
            .environment(\.containerID, "Default")
            .simultaneousGesture(TapGesture().onEnded({ _ in
                AppState.shared.containerIDTapped = "Default"
            }))
            .navigationTitle("Following")
            .navigationBarTitleDisplayMode(.inline)
            .withNavigationDestinations(navPath: $navPath)
            .overlay(alignment: .bottom) {
                VStack {
                    AnyStatus(filter: "APP_NOTICE")
#if DEBUG
                    AnyStatus(filter: "RELAY_NOTICE")
#endif
                    if settings.statusBubble {
                        ProcessingStatus()
                            .opacity(0.85)
                            .padding(.bottom, 10)
                    }
                }
            }
            .safeAreaInset(edge: .top, alignment: .leading, spacing: 0) {
                if #available(iOS 26.0, *) {
                    LiveEventsBanner()
                }
            }
        }
        .nbUseNavigationStack(.never)
#if targetEnvironment(macCatalyst)
        .modifier(MainColumnBackButtonInset(isAtRoot: navPath.count == 0))
#endif
        .onAppear {
            ScreenSpace.shared.mainTabSize = CGSize(width: availableWidth, height: ScreenSpace.shared.screenSize.height)
            guard !didCreate else { return }
            didCreate = true
            createFollowingFeed(la.account)
        }
        .onChange(of: la.account) { [oldAccount = la.account] newAccount in
            guard oldAccount != newAccount else { return }
#if DEBUG
            L.og.info("Account changed from: \(oldAccount.name)/\(oldAccount.publicKey) to \(newAccount.name)/\(newAccount.publicKey)")
#endif
            if SettingsStore.shared.appWideSeenTracker {
                Deduplicator.shared.onScreenSeen = []
            }
            createFollowingFeed(newAccount)
        }
        .onChange(of: followingFeedChangeTokens) { _ in
            guard didCreate else { return }
            createFollowingFeed(la.account)
        }
        .onValueChange(activeAccountFeedChangeToken) { previous, current in
            guard didCreate else { return }
            la.applyCloudAccountFeedChange()
            guard previous?.configuration != current?.configuration else { return }
            createFollowingFeed(la.account)
        }
        .onReceive(receiveNotification(.navigateTo)) { notification in
            let destination = notification.object as! NavigationDestination
//            guard selectedTab() == "Main" else { return }
            guard destination.context == "Default" else { return }

            navPath.append(destination.destination)
            
            // We need to know which .id is last added the stack (for undo), but we can't get from .navPath (private / internal)
            // So we track it separately in .lastPathPostId
            if (type(of: destination.destination) == NRPost.self) {
                let lastPath = destination.destination as! NRPost
                lastPathPostId = lastPath.id
            }
        }
        .onReceive(receiveNotification(.navigateToOnMain)) { notification in
            let destination = notification.object as! NavigationDestination
            navPath.append(destination.destination)
            
            
            // We need to know which .id is last added the stack (for undo), but we can't get from .navPath (private / internal)
            // So we track it separately in .lastPathPostId
            if (type(of: destination.destination) == NRPost.self) {
                let lastPath = destination.destination as! NRPost
                lastPathPostId = lastPath.id
            }
        }
    }
    
    @ToolbarContentBuilder
    private func settingsButton(_ config: NXColumnConfig) -> some ToolbarContent {
        ToolbarItem(placement: .navigationBarTrailing) {
            Button(String(localized: "Feed Settings", comment: "Menu item for toggling feed settings"), systemImage: "gearshape") {
                AppSheetsModel.shared.feedSettingsFeed = config.feed
            }
        }
    }
    
    private func createFollowingFeed(_ account: CloudAccount) {
        let result = CloudFeed.reconciledAccountFeed(type: .following, accountPubkey: account.publicKey, accountName: account.anyName, context: viewContext())
        followingConfig = NXColumnConfig(id: result.feed.subscriptionId, columnType: .following(result.feed), accountPubkey: account.publicKey, name: "Following")
        if result.didChange { DataProvider.shared().saveToDiskNow(.viewContext) }
    }
}
