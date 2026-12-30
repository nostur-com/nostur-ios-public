//
//  NosturApp.swift
//  Nostur
//
//  Created by Fabian Lachman on 05/01/2023.
//

import SwiftUI
import NostrEssentials
import NavigationBackport
import AVKit

#if !NOSTUR_PERF
@main
#endif
struct AppLoader {
    static func main() {
        if isXcodePreviewCanvas() {
            TestApp.main() // XCODE PREVIEW CANVAS
        }
        else if isTestRun() { // TEST RUN
            TestApp.main()
        }
        else { // NORMAL APP
#if DEBUG
            let diagnostic = CommandLine.arguments.dropFirst().first ?? ""
            if ["--private-follows-test", "--following-parallel-copy", "--following-compare", "--following-compare-cache"].contains(diagnostic)
                || CommandLine.arguments.contains("--following-sync-test") {
                FollowingSyncTestApp.main()
                return
            }
#endif
            iOSApp.main()
        }
    }
    
    private static func isTestRun() -> Bool {
         return NSClassFromString("XCTestCase") != nil
    }
    
    private static func isXcodePreviewCanvas() -> Bool {
#if DEBUG
        if ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PREVIEWS"] == "1" {
            return true
        }
#endif
        return false
    }
}

struct iOSApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    private let appState = AppState.shared
    private let accountsState = AccountsState.shared
    private let wot = WebOfTrust.shared
    private let nsecBunker = RemoteSignerManager.shared
    private let feedsCoordinator = FeedsCoordinator.shared
    private let deduplicator = Deduplicator.shared
    private let unpublisher = Unpublisher.shared
    
    private let dataProvider = DataProvider.shared()
    private let ceb: NRContentElementBuilder = .shared
    private let cp: ConnectionPool = .shared
    private let npn: NewPostNotifier = .shared
    private let ss: SettingsStore = .shared
    private let live: LiveEventsModel = .shared
    
    // There is a NotificationsViewModel for every notifications column as @StateObject. (for example multiple accounts in columns)
    // But this .shared is the main one for the currently logged in account
    private let nvm: NotificationsViewModel = .shared
    
    private let mainDMsVM: DMsVM = .shared
    private let networkMonitor: NetworkMonitor = .shared
    private let importer: Importer = .shared
    private let backlog: Backlog = .shared
    private let cloudSyncManager: CloudSyncManager = .shared
    private let vmc: ViewModelCache = .shared
    
    private let puc: LRUCache2<String, String> = PubkeyUsernameCache.shared
    private let nrcc: LRUCache2<String, NRContact> = NRContactCache.shared
    private let evc: LRUCache2<String, Event> = EventCache.shared
    private let lpc: LinkPreviewCache = .shared
    
    private let dlm: DownloadManager = .shared
    
    private let nwcRequestQueue: NWCRequestQueue = .shared
    private let nwcZapQueue: NWCZapQueue = .shared
    
    private let regexes = NostrRegexes.default
    
    private let themes: Themes = .default
    
    init() {
        let temporaryMedia = TemporaryMediaFiles.shared
        Task.detached(priority: .utility) {
            temporaryMedia.cleanUpAbandonedFiles()
        }
        // Also sweep when no account is logged in (the onboarding screen).
        Task { @MainActor in
            await Maintenance.cleanUpInactiveWoTFiles()
        }
    }

    @Environment(\.scenePhase) private var appPhase

    var body: some Scene {
        WindowGroup {
            AppView()
                .environmentObject(themes)
                .environmentObject(accountsState)
                .environment(\.managedObjectContext, DataProvider.shared().container.viewContext)
                .onAppear {
                    enableAudioPlayback()
#if DEBUG
                    // Log connection counts after a short delay to see startup state
                    DispatchQueue.main.asyncAfter(deadline: .now() + 5.0) {
                        ConnectionPool.shared.logConnectionCounts()
                    }
                    // And again after 30 seconds to see normal operation state
                    DispatchQueue.main.asyncAfter(deadline: .now() + 30.0) {
                        ConnectionPool.shared.logConnectionCounts()
                    }
#endif
                }
        }
#if targetEnvironment(macCatalyst)
        .onChange(of: appPhase) { phase in
            guard accountsState.loggedInAccount != nil else { return }
            AppView.handleNewScenePhase(phase)
        }
#endif

#if targetEnvironment(macCatalyst)
        if #available(macCatalyst 17.0, *) {
            WindowGroup(for: MacColumnConfig.self) { $column in
                AppView(windowColumn: $column)
                    .frame(minWidth: ColumnWindow.minimumSize.width, maxWidth: .infinity,
                           minHeight: ColumnWindow.minimumSize.height, maxHeight: .infinity)
                    .environmentObject(themes)
                    .environmentObject(accountsState)
                    .environment(\.managedObjectContext, DataProvider.shared().container.viewContext)
            }
            .defaultSize(width: 480, height: 840)
            .windowResizability(.contentMinSize)
            .commandsRemoved()

            WindowGroup(for: StreamWindowID.self) { $stream in
                StreamWindow(id: stream)
                    .frame(minWidth: ColumnWindow.minimumSize.width, maxWidth: .infinity,
                           minHeight: ColumnWindow.minimumSize.height, maxHeight: .infinity)
                    .environmentObject(themes)
                    .environmentObject(accountsState)
                    .environment(\.managedObjectContext, DataProvider.shared().container.viewContext)
            }
            .defaultSize(width: 640, height: 840)
            .windowResizability(.contentMinSize)
            .commandsRemoved()
        }
#endif
    }
}

@MainActor
func enableAudioPlayback() {
    Task {
        do {
            try await AudioSessionController.shared.prepareDefaultPlayback()
        } catch is CancellationError {
        } catch {
            L.og.error("Failed to prepare audio playback: \(error.localizedDescription)")
        }
    }
}

@MainActor
struct TestApp: App {
    // Match iOSApp startup before tests or previews create posts on a background
    // context. AppState's initial preference fetches use the main context.
    private let appState = AppState.shared

    var body: some Scene {
        WindowGroup { }
    }
}
