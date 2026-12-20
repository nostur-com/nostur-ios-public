//
//  NosturRootMenu.swift
//  Nostur
//
//  Created by Fabian Lachman on 31/01/2023.
//

import SwiftUI
import NavigationBackport

struct NosturMainView: View {
    var windowColumn: Binding<MacColumnConfig?>? = nil
    var streamSessionID: UUID? = nil
    @Environment(\.windowSheets) private var sheets
    @ObservedObject private var ss: SettingsStore = .shared
    @EnvironmentObject private var la: LoggedInAccount
    @Environment(\.scenePhase) private var scenePhase
#if DEBUG
    @State private var firstNotificationMeasurementStart: Date?
    @State private var previousUnreadNotifications = 0
    @State private var wasInBackground = false
#endif
    @State private var badgeRefreshTrigger = 0
    
    var body: some View {
        AppEnvironment(la: la) {
            if let streamSessionID {
                Zoomable {
                    OverlayPlayer(streamSessionID: streamSessionID)
                        .withSheets()
                        .withLightningEffect()
                }
            } else if let windowColumn, let config = windowColumn.wrappedValue {
                ColumnWindow(config: config) { windowColumn.wrappedValue = $0 }
            } else {
                NosturProLayout(settings: ss) {
                    WithSidebar {
                        MacMainWindow()
                    }
                }
                normalContent: {
                    if #available(iOS 27.1, *), !IS_IPAD && !IS_CATALYST {
                        WithSidebar {
                            MainTabs27()
                        }
                        .environment(\.nativeNavigationEnabled, true)
                    }
                    else {
                        WithSidebar {
                            NosturTabsView()
                        }
                    }
                }
            }
        }
        .modifier(MacTextSizeEnvironmentModifier(textSize: ss.macTextSizeOption))
        .withAppSheets(la: la, sheets: sheets)
        .onAppear {
#if DEBUG
            startFirstNotificationMeasurement()
#endif
        }
        .task(id: "\(la.account.publicKey):\(badgeRefreshTrigger)", priority: .background) {
            await BadgeRefreshCoordinator.shared.refreshReceivedAfterDelay(pubkey: la.account.publicKey)
        }
        .onChange(of: scenePhase) { newPhase in
            if newPhase == .active {
                badgeRefreshTrigger += 1
            }
#if DEBUG
            if newPhase == .background {
                wasInBackground = true
            }
            else if newPhase == .active, wasInBackground {
                wasInBackground = false
                startFirstNotificationMeasurement()
            }
#endif
        }
        .onReceive(NotificationsViewModel.shared.unreadPublisher) { unread in
#if DEBUG
            if previousUnreadNotifications == 0, unread > 0, let firstNotificationMeasurementStart {
                let elapsed = Date().timeIntervalSince(firstNotificationMeasurementStart)
                let elapsedString = String(format: "%.3f", locale: Locale(identifier: "nl_NL"), elapsed)
                L.og.debug("⏱️⏱️ First new notification after \(elapsedString) sec")
                self.firstNotificationMeasurementStart = nil
            }
            previousUnreadNotifications = unread
#endif
        }
    }
    
#if DEBUG
    private func startFirstNotificationMeasurement() {
        firstNotificationMeasurementStart = Date()
        previousUnreadNotifications = NotificationsViewModel.shared.unread
        L.og.debug("⏱️⏱️ NosturMainView visible, starting measurement.")
    }
#endif
}

/// Applies the Mac in-app text size as SwiftUI Dynamic Type (Catalyst only).
private struct MacTextSizeEnvironmentModifier: ViewModifier {
    let textSize: SettingsStore.MacTextSizeOption
    
    func body(content: Content) -> some View {
        if IS_CATALYST {
            content.dynamicTypeSize(textSize.dynamicTypeSize)
        } else {
            content
        }
    }
}

struct FullScreenSizeEnvironmentKey: EnvironmentKey {
    static let defaultValue: CGSize = CGSize(width: UIScreen.main.bounds.width, height: UIScreen.main.bounds.height)
}

extension EnvironmentValues {
    var fullScreenSize: CGSize {
        get { self[FullScreenSizeEnvironmentKey.self] }
        set { self[FullScreenSizeEnvironmentKey.self] = newValue }
    }
}

#Preview("NosturMainView") {
    PreviewContainer {
        NosturMainView()
    }
}

#Preview("with Posts and Audio Only Bar") {
    PreviewContainer({ pe in
        pe.loadContacts()
        pe.loadPosts()
        pe.loadFollows()
    }) {
        NosturMainView()
        
            .task {
                await AnyPlayerModel
                    .shared
                    .loadVideo(
                        url: "https://data.zap.stream/stream/537a365c-f1ec-44ac-af10-22d14a7319fb.m3u8",
                        availableViewModes: [.audioOnlyBar])
            }
    }
}

/// Keep shell selection and the shared Pro checks on the same observed state.
/// The size class comes from the scene, outside the compact feed columns.
struct NosturProLayout<ProContent: View, NormalContent: View>: View {
    @ObservedObject var settings: SettingsStore
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @ViewBuilder let proContent: ProContent
    @ViewBuilder let normalContent: NormalContent

    var body: some View {
        Group {
            if settings.usesProColumns {
                proContent
            }
            else {
                normalContent
            }
        }
        .task(id: horizontalSizeClass) {
            if #available(iOS 27.1, *), IS_IPHONE {
                settings.updatePhoneLayout(isExpanded: horizontalSizeClass == .regular)
            }
        }
    }
}
