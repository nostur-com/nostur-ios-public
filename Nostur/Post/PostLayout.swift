//
//  PostLayout.swift
//  Nostur
//
//  Created by Fabian Lachman on 15/03/2025.
//

import SwiftUI

private struct NestedReplyPFPHiddenKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var nestedReplyPFPHidden: Bool {
        get { self[NestedReplyPFPHiddenKey.self] }
        set { self[NestedReplyPFPHiddenKey.self] = newValue }
    }
}

/// Shared by live posts and read-only snapshots, without requiring an NRPost.
enum PostColumns {
    static func reply<A: View, C: View>(@ViewBuilder avatar: () -> A, @ViewBuilder content: () -> C) -> some View {
        HStack(alignment: .top, spacing: 10) {
            avatar()
            VStack(alignment: .leading, spacing: 3, content: content)
        }
    }

    static func detail<H: View, C: View>(@ViewBuilder header: () -> H, @ViewBuilder content: () -> C) -> some View {
        VStack(spacing: 10) {
            HStack(alignment: .center, spacing: 10, content: header)
            VStack(alignment: .leading, spacing: 3, content: content)
        }
    }
}

struct PostLayout<Content: View, TitleContent: View>: View {
    
    @ObservedObject private var settings: SettingsStore = .shared
    @Environment(\.postTranslation) private var translation
    @Environment(\.nestedReplyPFPHidden) private var nestedReplyPFPHidden
    private let nrPost: NRPost
    @ObservedObject private var nrContact: NRContact
    @State private var showFooter = false
    
    private let hideFooter: Bool // For rendering in NewReply
    private let missingReplyTo: Bool // For rendering in thread
    private var connect: ThreadConnectDirection? = nil // For thread connecting line between profile pics in thread
    private let isReply: Bool // is reply on PostDetail
    private let isDetail: Bool
    private let fullWidth: Bool
    private let forceAutoload: Bool
    private let isItem: Bool  // true to put more emphasis on the item when it is not a text post
    private let showsFooterForItem: Bool
    
    private let THREAD_LINE_OFFSET = 24.0
    
    private var imageWidth: CGFloat {
        // FULL WIDTH IS OFF
        
        // LIST OR LIST PARENT
        if !isDetail { return fullWidth ? (availableWidth - 20) : DIMENSIONS.availableNoteRowWidth(availableWidth) }
        
        // DETAIL
        if isDetail && !isReply { return fullWidth ? DIMENSIONS.availablePostDetailRowImageWidth(availableWidth) : availableWidth }
        
        // DETAIL PARENT OR REPLY
        return DIMENSIONS.availablePostDetailRowImageWidth(availableWidth)
    }
    
    private var isOlasGeneric: Bool { (nrPost.kind == 1 && (nrPost.kTag ?? "") == "20") }
    private let content: Content
    private let titleContent: TitleContent
    
    private var nxViewingContext: Set<NXViewingContextOptions>
    private var containerID: String
    private var theme: Theme
    private var availableWidth: CGFloat
    
    init(nrPost: NRPost, hideFooter: Bool = true, missingReplyTo: Bool = false, connect: ThreadConnectDirection? = nil,
         isReply: Bool = false, isDetail: Bool = false, fullWidth: Bool = true, forceAutoload: Bool = false, isItem: Bool = false,
         showsFooterForItem: Bool = false,
         nxViewingContext: Set<NXViewingContextOptions> = [], containerID: String, theme: Theme, availableWidth: CGFloat, @ViewBuilder content: () -> Content, @ViewBuilder title: () -> TitleContent) {
        self.nrPost = nrPost
        self.nrContact = nrPost.contact
        self.hideFooter = hideFooter
        self.missingReplyTo = missingReplyTo
        self.connect = connect
        self.isReply = isReply
        self.fullWidth = fullWidth
        self.isDetail = isDetail
        self.forceAutoload = forceAutoload
        self.isItem = isItem
        self.showsFooterForItem = showsFooterForItem
        self.content = content()
        self.titleContent = title()
        
        self.nxViewingContext = nxViewingContext
        self.containerID = containerID
        self.theme = theme
        self.availableWidth = availableWidth
    }
    
    var body: some View {
//#if DEBUG
//        let _ = nxLogChanges(of: Self.self)
//#endif
        if isDetail || fullWidth {
            fullWidthLayout
                .modifier {
                    if #available(iOS 26.0, *) {
                        $0.simultaneousGesture(longPressFooterGesture)
                    }
                    else {
                        $0
                    }
                }
//                .background(theme.listBackground)
        }
        else {
            normalLayout
                .modifier {
                    if #available(iOS 26.0, *) {
                        $0.simultaneousGesture(longPressFooterGesture)
                    }
                    else {
                        $0
                    }
                }
//                .background(theme.listBackground)
        }
    }
    
    private var longPressFooterGesture: some Gesture {
        LongPressGesture(minimumDuration: 0.35)
            .onEnded { _ in
                withAnimation {
                    showFooter = true
                }
            }
    }
    
    @ViewBuilder
    private var normalLayout: some View {
        PostColumns.reply {
            if !isItem { animatedRegularPFP }
        } content: {
            if isItem {
                titleContent
            }
            else {
                HStack(alignment: .top) { // name + reply + context menu
                    NRPostHeaderContainer(nrPost: nrPost, isDetail: isDetail)
                    Spacer()
                    PostMenuButton(nrPost: nrPost, theme: theme)
                }
            }

            content

            if isItem {
                bottomAuthorInfo
            }
            // No need for DetailFooterFragment here because .isDetail will always be in .fullWidthLayout

            // No reply/repost/like/zap/bookmark for live chat messages (kind 1311)
            if showsInteractionFooter {
                CustomizableFooterFragmentView(nrPost: nrPost, isItem: isItem, theme: theme)
                    .background(nrPost.kind == 30023 ? theme.secondaryBackground : theme.listBackground)
                    .drawingGroup(opaque: true)
            }
        }
        .background(alignment: .leading) {
            if connect == .bottom || connect == .both {
                theme.lineColor
                    .frame(width: 1)
                    .offset(x: THREAD_LINE_OFFSET, y: 10)
            }
        }
    }
    
    @ViewBuilder private var translationCaption: some View {
        if let translation, translation.event == nrPost.id, let source = translation.source {
            HStack(spacing: 5) {
                Text("Translated from \(source)")
                    .foregroundColor(.secondary)
                Button("Show original", action: translation.toggle)
                    .buttonStyle(.plain)
                    .foregroundColor(theme.accent)
            }
            .font(.caption)
        }
    }

    /// Footer interaction buttons (reply/repost/like/zap/bookmark) — not for chat messages
    private var showsInteractionFooter: Bool {
        ((!hideFooter || showFooter) && settings.rowFooterEnabled) && (!isItem || showsFooterForItem) && !nrPost.isLiveChatMessage
    }
    
    @ViewBuilder
    private var fullWidthLayout: some View {
        PostColumns.detail {
            if isItem {
                titleContent
            }
            else {
                animatedRegularPFP
                NRPostHeaderContainer(nrPost: nrPost, singleLine: false, isDetail: isDetail)
            }

            if !isItem || isDetail {
                Spacer()
                PostMenuButton(nrPost: nrPost, theme: theme)
            }
        } content: {
            content
            if isDetail { translationCaption }

            if isItem {
                bottomAuthorInfo
                if (isDetail) {
                    Text(nrPost.createdAt.formatted(date: .abbreviated, time: .shortened))
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                        .layoutPriority(3)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
            }

            if isDetail && !nrPost.isLiveChatMessage {
                DetailFooterFragment(nrPost: nrPost)
                    .padding(.top, 10)
            }

            // Interaction footer for normal posts only (not live chat)
            if (isDetail || showsInteractionFooter) && !nrPost.isLiveChatMessage {
                CustomizableFooterFragmentView(nrPost: nrPost, isDetail: isDetail, isItem: isItem, theme: theme)
                    .background(nrPost.kind == 30023 ? theme.secondaryBackground : theme.listBackground)
                    .drawingGroup(opaque: true)
            }
        }
    }

    @ViewBuilder
    private var animatedRegularPFP: some View {
        regularPFP
            .opacity(nestedReplyPFPHidden ? 0 : 1)
    }
    
    
    @ViewBuilder
    private var regularPFP: some View {
        if SettingsStore.shared.enableLiveEvents && LiveEventsModel.shared.livePubkeys.contains(nrPost.pubkey) {
            LiveEventPFP(pubkey: nrPost.pubkey, size: DIMENSIONS.POST_ROW_PFP_WIDTH, forceFlat: nxViewingContext.contains(.screenshot))
                .frame(width: DIMENSIONS.POST_ROW_PFP_DIAMETER, height: DIMENSIONS.POST_ROW_PFP_DIAMETER)
                .background(alignment: .top) {
                    if connect == .top || connect == .both {
                        theme.lineColor
                            .frame(width: 1, height: 10)
                            .offset(x: -0.5, y: -10)
                    }
                }
                .onTapGesture {
                    guard !nxViewingContext.contains(.preview) else { return }
                    if let liveEvent = LiveEventsModel.shared.nrLiveEvents.first(where: { $0.pubkey == nrPost.pubkey || $0.participantsOrSpeakers.map { $0.pubkey }.contains(nrPost.pubkey) }) {
                        if let status = liveEvent.status, status == "planned" {
                            navigateTo(liveEvent, context: containerID)
                        }
                        else if liveEvent.isLiveKit && (IS_CATALYST || IS_IPAD) { // Always do nests in tab on ipad/desktop
                            navigateTo(liveEvent, context: containerID)
                        }
                        else {
                            // LOAD NEST
                            if liveEvent.isLiveKit {
                                LiveKitVoiceSession.shared.activeNest = liveEvent
                            }
                            // ALREADY PLAYING IN .OVERLAY, TOGGLE TO .DETAILSTREAM
                            else if AnyPlayerModel.shared.nrLiveEvent?.id == liveEvent.id {
                                AnyPlayerModel.shared.viewMode = .detailstream
                            }
                            // LOAD NEW .DETAILSTREAM
                            else {
                                Task {
                                    await AnyPlayerModel.shared.loadLiveEvent(nrLiveEvent: liveEvent, availableViewModes: [.detailstream, .overlay, .audioOnlyBar])
                                }
                            }
                        }
                    }
                }
        }
        else {
            ZappablePFP(pubkey: nrPost.pubkey, size: DIMENSIONS.POST_ROW_PFP_WIDTH, zapEtag: nrPost.id, zapAtag: nrPost.aTag, forceFlat: nxViewingContext.contains(.screenshot))
                .frame(width: DIMENSIONS.POST_ROW_PFP_DIAMETER, height: DIMENSIONS.POST_ROW_PFP_DIAMETER)
                .background(alignment: .top) {
                    if connect == .top || connect == .both {
                        theme.lineColor
                            .frame(width: 1, height: 10)
                            .offset(x: -0.5, y: -10)
                    }
                }
                .onTapGesture {
                    guard !nxViewingContext.contains(.preview) else { return }
                    navigateToContact(pubkey: nrPost.pubkey, nrPost: nrPost,  context: containerID)
                }
        }
    }
    
    @ViewBuilder
    private var itemPFP: some View { // No live event animation for item PFP
        ZappablePFP(pubkey: nrPost.pubkey, size: 20.0, zapEtag: nrPost.id, zapAtag: nrPost.aTag, forceFlat: nxViewingContext.contains(.screenshot))
            .frame(width: 20.0, height: 20.0)
            .onTapGesture {
                navigateToContact(pubkey: nrPost.pubkey, nrPost: nrPost, context: containerID)
            }
    }
    
    
    @ViewBuilder
    private var bottomAuthorInfo: some View {
        HStack(spacing: 3) {
            Spacer(minLength: 0)
            
            Text("by")
                .foregroundColor(theme.secondary)
                .padding(.trailing, 5)
            
            itemPFP
            
            
            Text(nrContact.anyName)
                .foregroundColor(.primary)
                .fontWeight(.bold)
                .lineLimit(1)
                .layoutPriority(2)
                .onTapGesture {
                    guard !nxViewingContext.contains(.preview) else { return }
                    navigateTo(nrPost, context: containerID)
                }
                .onAppear {
                    guard !nrPost.missingPs.isEmpty else { return }
                    bg().perform {
                        EventRelationsQueue.shared.addAwaitingEvent(nrPost.event, debugInfo: "ArticleView.001")
                        QueuedFetcher.shared.enqueue(pTag: nrPost.pubkey)
                    }
                }
                .onDisappear {
                    guard !nrPost.missingPs.isEmpty else { return }
                    QueuedFetcher.shared.dequeue(pTag: nrPost.pubkey)
                }
            
            if nrContact.nip05verified, let nip05 = nrContact.nip05 {
                NostrAddress(nip05: nip05, shortened: nrContact.anyName.lowercased() == nrContact.nip05nameOnly?.lowercased())
                    .layoutPriority(3)
                    .lineLimit(1)
            }
        }
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .trailing)
        .lineLimit(1)
    }
}

// Makes optional title possible in: PostLayout { } title: { }

extension PostLayout where TitleContent == EmptyView {
    
    init(nrPost: NRPost, hideFooter: Bool = true, missingReplyTo: Bool = false, connect: ThreadConnectDirection? = nil,
         isReply: Bool = false, isDetail: Bool = false, fullWidth: Bool = true, forceAutoload: Bool = false,
         isItem: Bool = false, showsFooterForItem: Bool = false, nxViewingContext: Set<NXViewingContextOptions>, containerID: String, theme: Theme, availableWidth: CGFloat, @ViewBuilder content: () -> Content) {
     
        self.init(nrPost: nrPost, hideFooter: hideFooter, missingReplyTo: missingReplyTo, connect: connect,
                  isReply: isReply, isDetail: isDetail, fullWidth: fullWidth, forceAutoload: forceAutoload, isItem: isItem,
                  showsFooterForItem: showsFooterForItem,
                  nxViewingContext: nxViewingContext, containerID: containerID, theme: theme, availableWidth: availableWidth,
                  content: content, title: { EmptyView() })
        
    }
}
