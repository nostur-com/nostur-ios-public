//
//  MacColumn.swift
//  Nostur
//
//  Created by Fabian Lachman on 10/10/2025.
//

import SwiftUI
import NavigationBackport

#if targetEnvironment(macCatalyst)
struct ColumnUsesTitlebarRow: PreferenceKey {
    static let defaultValue = false

    static func reduce(value: inout Bool, nextValue: () -> Bool) {
        value = value || nextValue()
    }
}
#endif

struct MacColumn: View {
    @ObservedObject private var vm: MacColumnsVM = .shared
    @Environment(\.theme) private var theme
    @Environment(\.containerID) private var containerID
    
    // Doesn't get updates propagated, so only use for initial setup
    var config: MacColumnConfig
    var onWindowChange: ((MacColumnConfig) -> Void)? = nil
    
    @State private var columnType = MacColumnType.unconfigured // use instead of config.type
    @AppStorage("activeAccountPublicKey") private var activeOwner = ""
    private var visibleFeeds: [CloudFeed] { CloudFeed.visibleFeeds(vm.availableFeeds, for: activeOwner) }

    private var selectedFeed: CloudFeed? {
        if case .cloudFeed(let cloudFeedId) = columnType {
            return visibleFeeds.first(where: { $0.id?.uuidString == cloudFeedId })
        }
        return nil
    }
    
    private var hiddenList: Bool {
        guard case .cloudFeed(let id) = columnType else { return false }
        return selectedFeed == nil && vm.availableFeeds.contains { $0.id?.uuidString == id }
    }

    private var selectedTitle: String {
        switch columnType {
        case .unconfigured:
            return "Select Feed"
        case .cloudFeed:
            return selectedFeed?.feedTitle() ?? "(Untitled)"
        case .hot:
            return String(localized: "For You", comment: "Feed title")
        case .thisDay:
            return String(localized: "This day on nostr")
        case .zapped:
            return String(localized: "Zapped", comment: "Feed title")
        case .emoji:
            return String(localized: "Funny", comment: "Feed title")
        case .articles:
            return String(localized: "Reads", comment: "Feed title")
        case .gallery:
            return String(localized: "Gallery", comment: "Feed title")
        case .discoverLists:
            return String(localized: "Lists & Follow Packs", comment: "Feed title")
        case .streams:
            return String(localized: "Live Streams", comment: "Feed title")
        case .explore:
            return String(localized: "Explore", comment: "Feed title")
        case .hashtags(let tags, _):
            let title = tags.prefix(2).map { "#" + $0 }.joined(separator: "  ")
            return tags.count > 2 ? "\(title)  +\(tags.count - 2)" : title
        case .search:
            return String(localized: "Search", comment: "Navigation title for Search screen")
        case .notifications:
            return String(localized: "Notifications", comment: "Feed title")
        case .following(_):
            return String(localized: "Following", comment: "Feed title")
        case .someoneElses(_):
            if let title = config.title {
                return String(localized: "\(title)'s Feed", comment: "(name)'s Feed")
            }
            else {
                return String(localized: "Someone's Feed", comment: "Feed title")
            }
        case .photos:
            return String(localized: "Photos", comment: "Feed title")
        case .yaks:
            return String(localized: "Yaks", comment: "Feed title")
        case .vines:
            return String(localized: "Divines", comment: "Feed title")
        case .mentions:
            return String(localized: "Mentions", comment: "Feed title")
        case .bookmarks:
            return String(localized: "Bookmarks", comment: "Feed title")
        case .DMs:
            return String(localized: "Messages", comment: "Feed title")
        case .DMConversation:
            return String(localized: "Conversation", comment: "Feed title")
        case .newPosts:
            return String(localized: "New Posts", comment: "Feed title")
        }
    }
    
    @State private var navPath = NBNavigationPath()
    
    var body: some View {
#if DEBUG
        let _ = nxLogChanges(of: Self.self)
#endif
        NBNavigationStack(path: $navPath) {
            root
                .withNavigationDestinations(navPath: $navPath)
                .onReceive(receiveNotification(.navigateTo)) { notification in
                    guard let destination = notification.object as? NavigationDestination,
                          destination.context == containerID else { return }
                    navPath.append(destination.destination)
                }
        }
#if targetEnvironment(macCatalyst)
        .preference(key: ColumnUsesTitlebarRow.self, value: onWindowChange != nil && navPath.count == 0)
#endif
    }

    @ViewBuilder
    private var root: some View {
        if let detail = config.detail {
            switch detail {
            case .post(let id):
                NotePathDestination(path: NotePath(id: id), containerID: containerID)
            case .article(let id):
                ArticlePathDestination(path: ArticlePath(id: id), containerID: containerID)
            case .profile(let pubkey):
                ContactPathDestination(path: ContactPath(key: pubkey), containerID: containerID)
            }
        } else {
            ZStack {
                theme.listBackground
                
                switch columnType {
                    
                case .unconfigured:
                    Text("Unconfigured")
                    
                case .cloudFeed(_):
                    if let selectedFeed {
                        CloudFeedColumn(feed: selectedFeed)
                    }
                    else if hiddenList {
                        Text("This list is unavailable for this account.")
                    }
                    else {
                        ProgressView()
                    }
                    
                case .hot:
                    HotColumn()

                case .thisDay(let selection):
                    ThisDayColumn(selection: selection) { columnType = .thisDay($0) }
                    
                case .zapped:
                    ZappedColumn()
                    
                case .gallery:
                    GalleryColumn()
                    
                case .articles:
                    ArticlesColumn()
                    
                case .emoji:
                    EmojiColumn()
                    
                case .discoverLists:
                    DiscoverListsColumn()
                    
                case .streams:
                    StreamsColumn()
                    
                case .explore:
                    ExploreColumn()
                    
                case .hashtags(let tags, let wotEnabled):
                    HashtagColumn(tags: tags, wotEnabled: wotEnabled == true)
                        .id(tags)
                        .id(wotEnabled == true)

                case .search:
                    SearchColumn(containerID: config.id.uuidString)
                    
                case .notifications(let accountPubkey):
                    self.renderNotificationsColumn(accountPubkey, columnType: $columnType)
                    
                case .newPosts:
                    NotificationsNewPosts(navPath: $navPath)
                    
                case .following(let accountPubkey):
                    FollowingColumn(pubkey: accountPubkey, columnType: $columnType)
                    
                case .someoneElses(let pubkey):
                    FollowingColumn(pubkey: pubkey, columnType: $columnType, isSomeoneElsesFeed: true)
                    
                case .photos(let accountPubkey):
                    self.renderContentTypeColumn(accountPubkey, columnType: $columnType)
                    
                case .yaks(let accountPubkey):
                    self.renderContentTypeColumn(accountPubkey, columnType: $columnType)
                    
                case .vines(let accountPubkey):
                    self.renderContentTypeColumn(accountPubkey, columnType: $columnType)
                    
                case .mentions:
                    Text("mentions")
                    
                case .bookmarks(_):
                    BookmarksColumn(columnType: $columnType)
                    
                case .DMs(let accountPubkey):
                    self.renderDMsColumn(accountPubkey, columnType: $columnType)
                    
                case .DMConversation(let dmConversationInfo):
                    Text("Conversation column") // TODO: need to make parentDMsVM optional
                }
            }
            .environment(\.macColumnScrollEdgeEffectEnabled, true)
            .withColumnConfigToolbarMenu(feeds: visibleFeeds, columnType: $columnType, title: selectedTitle, columnTitle: hiddenList ? nil : config.title)
            
            .onAppear {
                columnType = config.type
            }
            
            .onValueChange(columnType, action: { oldColumnType, newColumnType in
                guard oldColumnType != newColumnType, config.type != newColumnType else { return }
                var updated = config
                updated.type = newColumnType
                if let onWindowChange {
                    onWindowChange(updated)
                } else {
                    vm.updateColumn(updated)
                }
            })
            
            .onChange(of: vm.availableFeeds) { newValue in
                guard case .cloudFeed(let id) = columnType else { return }
                if !newValue.contains(where: { $0.id?.uuidString == id }) {
                    columnType = .unconfigured
                }
            }
        }
    }

    @ViewBuilder
    private func renderNotificationsColumn(_ accountPubkey: String?, columnType: Binding<MacColumnType>) -> some View {
        if let accountPubkey {
            if !AccountsState.shared.activeAccountPublicKey.isEmpty, accountPubkey == AccountsState.shared.activeAccountPublicKey {
                MainNotificationsColumn(pubkey: AccountsState.shared.activeAccountPublicKey, navPath: $navPath, columnType: $columnType)
            }
            else {
                NotificationsColumn(pubkey: accountPubkey, navPath: $navPath, columnType: $columnType)
            }
        }
        else {
            ColumnAccountSelection { pubkey in
                columnType.wrappedValue = .notifications(pubkey)
            }
        }
    }
    
    @ViewBuilder
    private func renderContentTypeColumn(_ accountPubkey: String?, columnType: Binding<MacColumnType>) -> some View {
        if let accountPubkey {
            ContentTypeColumn(pubkey: accountPubkey, navPath: $navPath, columnType: $columnType)
        }
        else {
            ColumnAccountSelection { pubkey in
                switch columnType.wrappedValue {
                case .yaks:
                    columnType.wrappedValue = .yaks(pubkey)
                case .vines:
                    columnType.wrappedValue = .vines(pubkey)
                default: // .photos
                    columnType.wrappedValue = .photos(pubkey)
                }
            }
        }
    }
    
    
    @ViewBuilder
    private func renderDMsColumn(_ accountPubkey: String?, columnType: Binding<MacColumnType>) -> some View {
        if let accountPubkey {
            DMsColumn(pubkey: accountPubkey, navPath: $navPath, columnType: $columnType, config: config)
        }
        else {
            ColumnAccountSelection { pubkey in
                columnType.wrappedValue = .DMs(pubkey)
            }
        }
    }
}


/// Show the choices directly instead of making users open a navigation-link picker.
private struct ColumnAccountSelection: View {
    let onSelect: (String) -> Void

    @Environment(\.theme) private var theme
    @State private var accounts: [CloudAccount] = []

    var body: some View {
        NXForm {
            Section("Account") {
                ForEach(accounts) { account in
                    Button {
                        onSelect(account.publicKey)
                    } label: {
                        HStack {
                            PFP(pubkey: account.publicKey, account: account, size: 30)
                            Text(account.anyName)
                            Spacer()
                        }
                        .foregroundColor(theme.primary)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .onAppear {
            accounts = AccountsState.shared.accounts.sorted {
                $0.publicKey == AccountsState.shared.activeAccountPublicKey &&
                $1.publicKey != AccountsState.shared.activeAccountPublicKey
            }
        }
    }
}
