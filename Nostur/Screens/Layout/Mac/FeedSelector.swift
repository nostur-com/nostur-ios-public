//
//  FeedSelector.swift
//  Nostur
//
//  Created by Fabian Lachman on 05/08/2023.
//

import SwiftUI
import NavigationBackport

extension CloudFeed {
    func feedIconName() -> String {
        switch self.feedType {
            case .following(_):
                return "person.circle"
            case .picture(_):
                return "photo"
            case .yak(_):
                return "waveform.circle"
            case .vine(_):
            if #available(iOS 27.0, *) {
                return "person.crop.square.badge.video"
            }
            else {
                return "video.bubble.left"
            }
            case .pubkeys(_):
                return "star"
            case .relays(_):
                return "star"
            case .followSet(_), .followPack(_):
                return "star"
            default:
                return "star"
        }
    }
    
    func feedTitle() -> String {
        switch self.feedType {
            case .following(_):
                return self.name_
            case .picture(_):
                return String(localized: "Photos")
            case .vine(_):
                return String(localized: "Divines")
            case .yak(_):
                return String(localized: "Yaks")
            case .pubkeys(_):
                return self.name_
            case .relays(_):
                return self.name_
            case .followSet(_), .followPack(_):
                return self.name_
            default:
                return self.name_
        }
    }
}

#if targetEnvironment(macCatalyst)
@available(macCatalyst 17.0, *)
private struct OpenColumnWindowButton: View {
    @Environment(\.openWindow) private var openWindow
    let type: MacColumnType
    let title: String?
    let width: CGFloat

    var body: some View {
        Button {
            openWindow(value: ColumnWindow.newConfiguration(type: type, title: title, width: width))
        } label: {
            Label("Open this column in new window", systemImage: "macwindow.badge.plus")
        }
    }
}
#endif

struct ColumnConfigToolbarMenu: ViewModifier {
    @Environment(\.availableWidth) private var columnWidth
    
    @AppStorage("enable_zapped_feed") private var enableZappedFeed: Bool = true
    @AppStorage("enable_hot_feed") private var enableHotFeed: Bool = true
    @AppStorage("enable_this_day_feed") private var enableThisDayFeed: Bool = true
    @AppStorage("enable_picture_feed") private var enablePictureFeed: Bool = true
    @AppStorage("enable_yak_feed") private var enableYakFeed: Bool = true
    @AppStorage("enable_vine_feed") private var enableVineFeed: Bool = true
    @AppStorage("enable_emoji_feed") private var enableEmojiFeed: Bool = true
    @AppStorage("enable_discover_feed") private var enableDiscoverFeed: Bool = true
    @AppStorage("enable_discover_lists_feed") private var enableDiscoverListsFeed: Bool = true
    @AppStorage("enable_streams_feed") private var enableStreamsFeed: Bool = true
    @AppStorage("enable_gallery_feed") private var enableGalleryFeed: Bool = true
    @AppStorage("enable_article_feed") private var enableArticleFeed: Bool = true
    @AppStorage("enable_explore_feed") private var enableExploreFeed: Bool = true
    
    @State private var editingHashtags = false
    private var hashtagSettings: (tags: [String], wotEnabled: Bool)? {
        guard case .hashtags(let tags, let enabled) = columnType else { return nil }
        return (tags, enabled == true)
    }

    let feeds: [CloudFeed]
    var columnTitle: String?
    @Binding var columnType: MacColumnType
    var title: String = "Select Feed" // need title here instead of on views to build the title menu for pre iOS 16
    
    func body(content: Content) -> some View {
        columnContent(content)
            .navigationBarTitleDisplayMode(.inline)
            .modifier {
                if #available(iOS 16.0, *) {
                    $0.navigationTitle(title)
                      .toolbar {
                          ToolbarTitleMenu {
                              menuItems
                          }
                    }
                }
                else {
                    $0
                        .toolbar {
                            ToolbarItem(placement: .title) {
                                Menu {
                                    menuItems
                                } label: {
                                    HStack {
                                        Text(title)
                                        Image(systemName: "chevron.down.circle.fill")
                                            .font(.footnote)
                                            .foregroundStyle(Color.secondary)
                                    }
                                }
                            }
                        }
                }
          }
          .sheet(isPresented: $editingHashtags) {
              HashtagColumnEditor(tags: hashtagSettings?.tags ?? [], wotEnabled: hashtagSettings?.wotEnabled ?? false) { tags, enabled in
                  columnType = .hashtags(tags, wotEnabled: enabled)
              }
          }
    }

    @ViewBuilder
    private func columnContent(_ content: Content) -> some View {
        if hashtagSettings == nil {
            content
        } else if #available(iOS 26.0, *) {
            content.toolbar { hashtagSettingsButton.sharedBackgroundVisibility(.hidden) }
        } else {
            content.toolbar { hashtagSettingsButton }
        }
    }

    @ToolbarContentBuilder
    private var hashtagSettingsButton: some ToolbarContent {
        ToolbarItem(placement: .navigationBarTrailing) {
            Button(String(localized: "Feed Settings", comment: "Menu item for toggling feed settings"), systemImage: "gearshape") {
                editingHashtags = true
            }
        }
    }

    @ViewBuilder
    private var menuItems: some View {
#if targetEnvironment(macCatalyst)
        if #available(macCatalyst 17.0, *), columnType != .unconfigured {
            OpenColumnWindowButton(type: columnType, title: columnTitle, width: columnWidth)
            Divider()
        }
#endif
        
        if enableHotFeed {
            Button("For You", systemImage: "sparkles") {
                columnType = .hot
            }
        }

        if enableThisDayFeed {
            Button("This day on nostr", systemImage: "calendar") {
                columnType = .thisDay(.yearAgo)
            }
        }

        if enableEmojiFeed {
            Button { columnType = .emoji } label: {
                Label {
                    Text("Funny")
                } icon: {
                    Image("LaughterIcon")
                        .renderingMode(.template)
                }
            }
        }
        
        if enableZappedFeed {
            Button("Zapped", systemImage: "bolt") {
                columnType = .zapped
            }
        }
        
        if enableArticleFeed {
            Button("Reads", systemImage: "newspaper") {
                columnType = .articles
            }
        }
        
        if enableGalleryFeed {
            Button("Gallery", systemImage: "photo.on.rectangle.angled") {
                columnType = .gallery
            }
        }
        
        if enableDiscoverListsFeed {
            Button("Follow Packs & Lists", systemImage: "person.2.crop.square.stack") {
                columnType = .discoverLists
            }
        }
        
        Button("Notifications", systemImage: "bell") {
            columnType = .notifications(nil)
        }
        
        Button("DMs", systemImage: "envelope") {
            columnType = .DMs(nil)
        }
        
        Button("New Posts", systemImage: "bell") {
            columnType = .newPosts
        }
        
        Button("Bookmarks", systemImage: "bookmark") {
            columnType = .bookmarks(Set(BOOKMARK_COLORS))
        }
        
        Button("Hashtags…", systemImage: "number") {
            editingHashtags = true
        }

        Button("Search", systemImage: "magnifyingglass") {
            columnType = .search
        }
        
        if enableExploreFeed {
            Button("Explore", systemImage: "binoculars") {
                columnType = .explore
            }
        }
        
        Divider()
        
        if enableStreamsFeed {
            Button("Live Streams", systemImage: "dot.radiowaves.left.and.right") {
                columnType = .streams
            }
        }
        
        if enableYakFeed {
            Button("Yaks", systemImage: "waveform.circle") {
                columnType = .yaks(Nostur.account()?.publicKey)
            }
        }
        
        if enableVineFeed {
            if #available(iOS 17.0, *) {
                Button("Divines", systemImage: "person.crop.square.badge.video") {
                    columnType = .vines(Nostur.account()?.publicKey)
                }
            } else {
                Button("Divines", systemImage: "video.bubble.left") {
                    columnType = .vines(Nostur.account()?.publicKey)
                }
            }
        }
        
        if enablePictureFeed {
            Button("Photos", systemImage: "photo") {
                columnType = .photos(Nostur.account()?.publicKey)
            }
        }
        
        if (enableYakFeed || enableVineFeed || enablePictureFeed) {
            Divider()
        }

        ForEach(feeds) { feed in
            Button(feed.feedTitle(), systemImage: feed.feedIconName()) {
                guard let feedId = feed.id?.uuidString else { return }
                columnType = .cloudFeed(feedId)
            }
        }
    }
}

extension View {
    func withColumnConfigToolbarMenu(feeds: [CloudFeed], columnType: Binding<MacColumnType>, title: String = "Select Feed", columnTitle: String? = nil) -> some View {
        modifier(ColumnConfigToolbarMenu(feeds: feeds, columnTitle: columnTitle, columnType: columnType, title: title))
    }
}


@available(iOS 17.0, *)
#Preview {
    @Previewable @State var columnType = MacColumnType.hot
    
    @Previewable @State var feeds: [CloudFeed] = []
    @Previewable @State var selected: CloudFeed? = nil
    
    PreviewContainer({ pe in
        pe.loadContacts()
        pe.loadCloudFeeds()
    }) {
        NBNavigationStack {
            Color.red
                .frame(width: 300, height: 600)
                .withColumnConfigToolbarMenu(feeds: feeds, columnType: $columnType)
                .onAppear {
                    feeds = PreviewFetcher.fetchLists()
                    print("feeds: \(feeds.count)")
                }
        }
    }
}
