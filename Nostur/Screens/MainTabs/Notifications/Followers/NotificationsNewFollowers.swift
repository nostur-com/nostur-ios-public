//
//  NotificationsNewFollowers.swift
//  Nostur
//
//  Created by Fabian Lachman on 26/09/2023.
//

import SwiftUI
import CoreData
import Combine
import NavigationBackport

// Copy pasta from old NotificationsPosts, only using the new follower parts.
struct NotificationsFollowers: View {
    @Environment(\.theme) private var theme
    @ObservedObject private var settings:SettingsStore = .shared
    @StateObject private var fl = FastLoader()
    @State private var backlog = Backlog(backlogDebugName: "NotificationsFollowers")
    @State private var didLoad = false
    @Binding private var navPath: NBNavigationPath
    private let pubkey: String
    private let showRemovals: Bool

    private enum Row: Identifiable {
        case followers(PersistentNotification)
        case removal(FollowingRemovalGroup)
        var id: String {
            switch self {
            case .followers(let notice): return notice.id.uuidString
            case .removal(let group): return group.id
            }
        }
        var date: Date {
            switch self {
            case .followers(let notice): return notice.createdAt
            case .removal(let group): return group.date
            }
        }
    }
    
    private var selectedNotificationsTab: String {
        get { UserDefaults.standard.string(forKey: "selected_notifications_tab") ?? "Followers" }
        set { setSelectedNotificationsTab(newValue) }
    }
    
    @FetchRequest
    private var notifications:FetchedResults<PersistentNotification>
    
    init(pubkey: String, navPath: Binding<NBNavigationPath>, showRemovals: Bool = true) {
        self.pubkey = pubkey
        self.showRemovals = showRemovals
        _navPath = navPath
        let fr = PersistentNotification.fetchRequest()
        fr.sortDescriptors = [NSSortDescriptor(keyPath: \PersistentNotification.createdAt, ascending: false)]
        fr.predicate = NSPredicate(format: "pubkey == %@ AND type_ == %@ AND NOT id == nil", pubkey, PNType.newFollowers.rawValue)
        _notifications = FetchRequest(fetchRequest: fr)
    }
    
    var body: some View {
#if DEBUG
        let _ = nxLogChanges(of: Self.self)
#endif
        if showRemovals {
            FollowingRemovalTimeline(owner: pubkey) { groups in
                timeline(groups)
            }.id(pubkey)
        } else {
            timeline([])
        }
    }

    private func follower(_ notification: PersistentNotification) -> some View {
        NewFollowersNotificationView(notification: notification)
            .padding(10)
            .background(theme.listBackground)
            .overlay(alignment: .bottom) {
                theme.background.frame(height: GUTTER)
            }
    }

    @ObservedObject private var followingStore = FollowingGuardian.shared.followingStore

    private func mergedRows(_ groups: [FollowingRemovalGroup]) -> [Row] {
        let visible = groups
        // Keep the normal fetched-results path lazy when there are no removals.
        guard !visible.isEmpty else { return [] }
        var rows: [Row] = notifications.map(Row.followers)
        rows.append(contentsOf: visible.map(Row.removal))
        rows.sort { $0.date > $1.date }
        return rows
    }

    @ViewBuilder
    private func contentRows(_ rows: [Row]) -> some View {
        if rows.isEmpty {
            ForEach(notifications) { notification in
                follower(notification).id(notification.id.uuidString)
            }
        } else {
            ForEach(rows) { row in
                switch row {
                case .removal(let group):
                    FollowingRemovalCard(group: group, navPath: $navPath)
                case .followers(let notification):
                    follower(notification)
                }
            }
        }
    }

    private func timeline(_ groups: [FollowingRemovalGroup]) -> some View {
        let rows = mergedRows(groups)
        let topID = rows.first?.id ?? notifications.first?.id.uuidString
        return ScrollViewReader { proxy in
            ZStack {
                if !notifications.isEmpty || !rows.isEmpty {
                    theme.listBackground // List background, not toolbar / screen
                    ScrollView {
                        LazyVStack(spacing: GUTTER) {
                            contentRows(rows)
                        }
                    }
                } else {
                    Text("New follower notifications will show up here")
                        .centered()
                }
            }
            .onReceive(receiveNotification(.didTapTab)) { notification in
                guard selectedNotificationsTab == "Followers" else { return }
                guard let tabName = notification.object as? String, tabName == "Notifications" else { return }
                if navPath.count == 0, let topId = topID {
                    withAnimation {
                        proxy.scrollTo(topId)
                    }
                }
            }
        }
        .background(theme.listBackground) // Screen / toolbar background
        .onReceive(receiveNotification(.activeAccountChanged)) { notification in
            let account = notification.object as! CloudAccount
            notifications.nsPredicate = NSPredicate(format: "pubkey == %@ AND type_ == %@ AND NOT id == nil", account.publicKey, PNType.newFollowers.rawValue)
        }
    }

}

#Preview("Notifications Followers") {
    let pubkey = "9be0be0e64d38a29a9cec9a5c8ef5d873c2bfa5362a4b558da5ff69bc3cbb81e"
    return PreviewContainer({ pe in
        pe.loadContacts()
        pe.loadNewFollowersNotification()
    }) {
        VStack {
            NotificationsFollowers(pubkey: pubkey, navPath: .constant(NBNavigationPath()))
        }
    }
}
