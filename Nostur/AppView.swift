//
//  AppView.swift
//  Nostur
//
//  Created by Fabian Lachman on 30/05/2023.
//

import SwiftUI
import Nuke
import AVKit

struct AppView: View {
    var windowColumn: Binding<MacColumnConfig?>?
    let streamSessionID: UUID?
    @StateObject private var sheets: AppSheetsModel

    init(windowColumn: Binding<MacColumnConfig?>? = nil, streamSessionID: UUID? = nil) {
        self.streamSessionID = streamSessionID
        self.windowColumn = windowColumn
        _sheets = StateObject(wrappedValue: windowColumn == nil && streamSessionID == nil ? .main : AppSheetsModel())
    }

#if targetEnvironment(macCatalyst)
    @State private var columnUsesTitlebarRow = false
    @State private var columnTitlebarHeight: CGFloat = 0

    // All windows must await the same database migration and relay startup.
    private static let startup = Task { @MainActor in
        migrateNotificationTimestampsIfNeeded()
        await startNosturing()
    }
#endif
    @Environment(\.scenePhase) private var scenePhase
    @EnvironmentObject private var accountsState: AccountsState
    @EnvironmentObject private var themes: Themes
    @State private var viewState: ViewState = .starting

    var body: some View {
#if DEBUG
        let _ = nxLogChanges(of: Self.self)
#endif
        ZStack {
            switch viewState {
            case .starting:
                themes.theme.listBackground
            case .onboarding:
                Onboarding()
            case .loggedIn(let loggedInAccount):
                NosturMainView(windowColumn: windowColumn, streamSessionID: streamSessionID)
                    .sheet(item: $sheets.hiveTalk) { meeting in
                        HiveTalkRoom(meeting: meeting.room, activity: meeting.activity, account: loggedInAccount.account)
                    }
                    .modifier(NostrBrowserPresentation(session: sheets.browser, account: loggedInAccount))
                    .background {
                        PostPreparationFailureAlert()
                    }
                    .environment(\.theme, themes.theme)
                    .tint(themes.theme.accent)
                    .accentColor(themes.theme.accent)
                    .environmentObject(loggedInAccount)
                    .onAppear {
                        guard windowColumn == nil && streamSessionID == nil else { return }
                        ImageDecoderRegistry.shared.register(ImageDecoders.Video.init)
                        NotificationsViewModel.shared.load(loggedInAccount.pubkey)
                        if #available(iOS 17.0, macOS 14.0, macCatalyst 17.0, *) {
                            FeedReadHistory.shared.refresh()
                        }
                    }
                    .onChange(of: scenePhase) { newScenePhase in
                        if !IS_CATALYST { Self.handleNewScenePhase(newScenePhase) }
                    }
                    .onReceive(AppState.shared.minuteTimer) { _ in
                        guard windowColumn == nil && streamSessionID == nil else { return }
                        NewPostNotifier.shared.runCheck()
                        WoTBackgroundRefresh.refreshOnMacIfNeeded()
                    }
                    .overlay {
                        if #available(iOS 16.0, *) {
                            AppReviewView()
                        }
                    }
                    .onOpenURL(perform: handleUrl)
            case .databaseError:
                DatabaseProblemView()
            }
        }
        .environment(\.windowSheets, sheets)
#if targetEnvironment(macCatalyst)
        // Extend the window content before Zoomable and the column measure their bounds.
        .environment(\.columnTitlebarHeight, columnTitlebarHeight)
        .ignoresSafeArea(.container, edges: columnUsesTitlebarRow ? .top : [])
        .onPreferenceChange(ColumnUsesTitlebarRow.self) { columnUsesTitlebarRow = $0 }
        .background {
            WindowFocusReader(sheets: sheets, columnID: streamSessionID ?? windowColumn?.wrappedValue?.id,
                              stopsPlaybackOnClose: streamSessionID != nil,
                              remembersFrame: streamSessionID == nil,
                              usesTitlebarRow: columnUsesTitlebarRow, columnTitlebarHeight: $columnTitlebarHeight)
                .allowsHitTesting(false)
        }
#endif
        .onChange(of: accountsState.loggedInAccount) { newLoggedInAccount in
            if newLoggedInAccount == nil { sheets.browser.close() }
            // Don't set to .loggedIn too soon, need to wait for startNosturing() to have finished or .connections will be empty (needed in MainFeedsScreen)
            guard AppState.shared.finishedTasks.contains(.didRunConnectAll) else { return }

            viewState = if let newLoggedInAccount {
                .loggedIn(newLoggedInAccount)
            } else {
                .onboarding
            }
        }
        .task {
            if DataProvider.shared().databaseProblem {
                viewState = .databaseError; return
            }
            
#if targetEnvironment(macCatalyst)
            await Self.startup.value
#else
            migrateNotificationTimestampsIfNeeded()
            await startNosturing()
#endif
            
            // viewState = .loggedIn makes NosturMainView() appear
            viewState = if let loggedInAccount = accountsState.loggedInAccount {
                .loggedIn(loggedInAccount)
            } else {
                .onboarding
            }
        }
        .preferredColorScheme(themes.preferredColorScheme)
    }
}

extension AppView {
    
    enum ViewState: Equatable {
        case starting
        case onboarding
        case loggedIn(LoggedInAccount)
        case databaseError
    }
    
    private func loadAccount() {
        if let loggedInAccount = AccountsState.shared.loggedInAccount {
            viewState = .loggedIn(loggedInAccount)
        }
        else {
            viewState = .onboarding
        }
    }
    
    static func handleNewScenePhase(_ newScenePhase: ScenePhase) {
        switch newScenePhase {
        case .active:
            #if DEBUG
            RefreshDiagnostics.active()
            #endif
            if #available(iOS 17.0, macOS 14.0, macCatalyst 17.0, *) {
                FeedReadHistory.shared.refresh()
            }
            // Prevent auto-lock while playing
            UIApplication.shared.isIdleTimerDisabled = AnyPlayerModel.shared.isPlaying
            NewPostNotifier.shared.reload()
            
            AppState.shared.agoShouldUpdateSubject.send() // Update ago timestamps
            
            if !IS_CATALYST {
                // Keep share extension write-relay list in sync after relay edits (iOS only).
                AccountsState.shared.refreshShareExtensionAccountState()
            }
            
            // Catalyst used to resume on every .active (menu click, focus).
            // Only catch up after a real background, same as iOS. Socket
            // reconnects still nudge FeedsCoordinator.resumeFeeds().
            if AppState.shared.appIsInBackground { // if we were actually in background (from .background, not just a few seconds .inactive)
                AppState.shared.appIsInBackground = false // needs to set before we call other actions
                AppState.shared.lastForegroundedAt = Date()
                ConnectionPool.shared.connectAll()
                PrivateFollowsCoordinator.shared.schedule()
                sendNotification(.scenePhaseActive)
                Task { @MainActor in
                    FollowingGuardian.shared.refreshOwnList()
                    FollowingGuardian.shared.followingStore.refreshParallelCopy()
                }
                FeedsCoordinator.shared.resumeFeeds(afterForeground: true)
                DMsVM.restoreSubscriptions()
                ConversionVM.restoreSubscriptions()
                NotificationsViewModel.restoreSubscriptions()
                NotificationsViewModel.shared.checkImmediately(reason: "scenePhaseActive", force: true)
                RelayConfigHealth.checkInBackground()
                AppState.shared.startTaskTimers()
                if !IS_CATALYST {
                    enableAudioPlayback()
                }

                // NIP-40: promptly drop expired DM copies when returning from background
                Task { await Maintenance.purgeExpiredDMsNow() }
            }
            
            
        case .background:
            #if DEBUG
            RefreshDiagnostics.background()
            #endif
            if UIDevice.current.userInterfaceIdiom == .phone {
                BackgroundFeedRefresh.prepare(nil)
                ImageProcessing.trimForBackground()
            }
            if #available(iOS 17.0, macOS 14.0, macCatalyst 17.0, *) {
                FeedReadHistory.shared.flush()
            }
            AppState.shared.appIsInBackground = true
            AppState.shared.lastBackgroundedAt = Date()
            FeedsCoordinator.shared.saveFeedStates()
            ConnectionPool.shared.saveConnectionStats()
            if !IS_CATALYST {
                FeedsCoordinator.shared.pauseFeeds()
                scheduleDatabaseCleaningIfNeeded()
                WoTBackgroundRefresh.schedule()
            }
            if SettingsStore.shared.receiveLocalNotifications {
                guard let account = account() else { return }
                if account.lastSeenPostCreatedAt == 0 {
                    account.lastSeenPostCreatedAt = Int64(Date.now.timeIntervalSince1970)
                }
                let pubkey = account.publicKey
                UserDefaults.standard.setValue(Date.now.timeIntervalSince1970, forKey: accountSpecificKey(pubkey, forKey: "last_dm_local_notification_timestamp"))
                UserDefaults.standard.setValue(Date.now.timeIntervalSince1970, forKey: accountSpecificKey(pubkey, forKey: "last_local_notification_timestamp"))
                UserDefaults.standard.setValue(Date.now.timeIntervalSince1970, forKey: "last_new_posts_local_notification_timestamp")
            }
            if SettingsStore.shared.receiveLocalNotifications ||
                BackgroundFeedRefresh.pending(account: AccountsState.shared.activeAccountPublicKey) != nil ||
                BackgroundPreparation.forYouEnabled(account: AccountsState.shared.activeAccountPublicKey) {
                scheduleAppRefresh()
            }
            
            sendNotification(.scenePhaseBackground)
            Task { @MainActor in FollowingGuardian.shared.followingStore.flushParallelCopy() }
            
            let lastMaintenanceTimestamp = Date(timeIntervalSince1970: TimeInterval(SettingsStore.shared.lastMaintenanceTimestamp))
            let hoursAgo = Date(timeIntervalSinceNow: -432_000)
            let runNow = lastMaintenanceTimestamp < hoursAgo
            
            if IS_CATALYST || runNow { // macOS doesn't do background processing tasks, so we do it here instead of .scheduleDatabaseCleaningIfNeeded(). OR we do it if for whatever reason iOS has not run it for 5 days in background the processing task
                // 1. Clean up
                Task {
                    let didRun = await Maintenance.dailyMaintenance(context: bg())
                    if didRun {
                        await Importer.shared.preloadExistingIdsCache()
                    }
                    else {
                        DataProvider.shared().saveToDiskNow(.viewContext) // need to save to sync cloud for feed.lastRead
                    }
                }
            }
            else {
                DataProvider.shared().saveToDiskNow(.viewContext) // need to save to sync cloud for feed.lastRead
            }
        case .inactive:
            break
            
        default:
            break
        }
    }
}

#Preview("NosturMainView.loggedIn") {
    PreviewContainer {
        NosturMainView()
    }
}
