//
//  AppSheets.swift
//  Nostur
//
//  Created by Fabian Lachman on 20/03/2025.
//

import SwiftUI
import NavigationBackport

class AppSheetsModel: ObservableObject {
    
    static let main = AppSheetsModel()
#if targetEnvironment(macCatalyst)
    // Existing actions use .shared at the point of interaction. Each window
    // observes its own model so switching focus keeps presented sheets in place.
    @MainActor static weak var activeWindow: AppSheetsModel?
    static var shared: AppSheetsModel {
        guard Thread.isMainThread else { return main }
        return MainActor.assumeIsolated { activeWindow ?? main }
    }
#else
    static let shared = main
#endif
    @Published var hiveTalk: HiveTalkSheet?
    @MainActor lazy var browser = NostrBrowserSession()
    
    @Published var readOnlySheetVisible: Bool = false
    @Published var askLoginInfo: AskLoginInfo? = nil
    @Published var postMenuContext: PostMenuContext? = nil
    @Published var relayFeedPreviewSheetInfo: RelayFeedPreviewInfo? = nil
    @Published var feedPreviewSheetInfo: FeedPreviewInfo? = nil
    @Published var addContactsToListInfo: AddContactsToListInfo? = nil
    @Published var emojiRR: EmojiPickerFor? = nil
    @Published var feedSettingsFeed: CloudFeed? = nil
    @Published var showReplyToSheet: ReplyTo? = nil
    @Published var newPostInfo: NewPostInfo? = nil
    @Published var showRelaysFromNotification: Bool = false
    
    // Workaround because .sheet / .fullScreenCover has some issues with NavigationBackPort where dismiss() doesn't work
    @MainActor func dismiss() {
        readOnlySheetVisible = false
        askLoginInfo = nil
        postMenuContext = nil
        feedPreviewSheetInfo = nil
        relayFeedPreviewSheetInfo = nil
        addContactsToListInfo = nil
        emojiRR = nil
        feedSettingsFeed = nil
        showReplyToSheet = nil
        newPostInfo = nil
        showRelaysFromNotification = false
    }
}

extension EnvironmentValues {
    @Entry var windowSheets: AppSheetsModel = .main
}

#if targetEnvironment(macCatalyst)
struct WindowFocusReader: UIViewRepresentable {
    @Environment(\.scenePhase) private var scenePhase
    let sheets: AppSheetsModel
    let columnID: UUID?
    let usesTitlebarRow: Bool
    @Binding var columnTitlebarHeight: CGFloat

    final class Reader: UIView {
        weak var sheets: AppSheetsModel?
        var columnID: UUID?
        private var isColumnWindow: Bool { columnID != nil }
        private(set) var frameObserver: MacWindowFrameObserver?
        var usesTitlebarRow = false
        var columnTitlebarHeight: Binding<CGFloat>?
        private var lastHeight: CGFloat = 0

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard let scene = window?.windowScene else { return }
            // Let the SwiftUI navigation bar share the top row with the Mac window controls.
            scene.titlebar?.titleVisibility = .hidden
            if isColumnWindow {
                scene.titlebar?.toolbar = nil
            }
            // Apply the limits to this column's scene, never the main window.
            if isColumnWindow, let limits = scene.sizeRestrictions {
                limits.minimumSize = ColumnWindow.minimumSize
                limits.maximumSize = CGSize(width: CGFloat.greatestFiniteMagnitude,
                                            height: CGFloat.greatestFiniteMagnitude)
            }
            if #available(macCatalyst 16.0, *), frameObserver == nil {
                frameObserver = MacWindowFrameObserver(scene: scene, columnID: columnID)
                setNeedsLayout()
            }
            updateTitlebarInset()
            updateFocus()
        }

        override func willMove(toWindow newWindow: UIWindow?) {
            if #available(macCatalyst 16.0, *), newWindow == nil {
                frameObserver?.saveNow()
            }
            super.willMove(toWindow: newWindow)
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            if #available(macCatalyst 16.0, *), let window {
                frameObserver?.layout(in: window)
            }
        }

        override func safeAreaInsetsDidChange() {
            super.safeAreaInsetsDidChange()
            updateTitlebarInset()
        }

        func updateTitlebarInset() {
            guard let window, let root = window.rootViewController else { return }
            // Some window configurations report zero after the native title is hidden.
            let height = usesTitlebarRow ? max(36, window.safeAreaInsets.top) : 0
            if height != lastHeight {
                lastHeight = height
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.lastHeight == height else { return }
                    self.columnTitlebarHeight?.wrappedValue = height
                }
            }
            // Catalyst can keep the traffic-light inset even after hiding the title.
            // Measure the window itself so this adjustment never feeds back into the measurement.
            let top = usesTitlebarRow ? -window.safeAreaInsets.top : 0
            if root.additionalSafeAreaInsets.top != top {
                root.additionalSafeAreaInsets.top = top
            }
        }

        override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
            super.traitCollectionDidChange(previousTraitCollection)
            updateFocus()
        }

        func updateFocus() {
            guard window != nil, traitCollection.activeAppearance == .active else { return }
            AppSheetsModel.activeWindow = sheets
        }
    }

    func makeUIView(context: Context) -> Reader {
        let reader = Reader()
        reader.columnID = columnID
        return reader
    }
    func updateUIView(_ view: Reader, context: Context) {
        view.sheets = sheets
        view.columnTitlebarHeight = $columnTitlebarHeight
        view.usesTitlebarRow = usesTitlebarRow
        // The first layout can precede activation, when Catalyst cannot yet resize the scene.
        if scenePhase == .active, view.frameObserver?.needsInitialLayout == true { view.setNeedsLayout() }
        view.updateTitlebarInset()
        view.updateFocus()
    }
}
#endif

struct WithAppSheets: ViewModifier {
    
    public var la: LoggedInAccount
    @Environment(\.theme) private var theme
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var asm: AppSheetsModel
    
    func body(content: Content) -> some View {
        content
            .sheet(item: $asm.addContactsToListInfo, content: { info in
                NRSheetNavigationStack {
                    AddContactsToListSheet(preSelectedContactPubkeys: info.pubkeys, rootDismiss: { dismiss() })
                        .presentationDetentsLarge()
                }
                .environmentObject(la)
            })
            .sheet(isPresented: $asm.readOnlySheetVisible) {
                NRSheetNavigationStack {
                    ReadOnlyAccountInformationSheet()
                        .presentationDetentsLarge()
                }
                .environmentObject(la)
            }
            .sheet(item: $asm.askLoginInfo, content: { askLoginInfo in
                NBNavigationStack { // Note: Can't use NRSheetNavigationStack here but forgot why
                    AppEnvironment(la: la) {
                        AskLoginSheet(askLoginInfo: askLoginInfo, account: la.account)
                    }
                }
                .nbUseNavigationStack(.never)
                .presentationDetents250medium()
                .presentationBackgroundCompat(theme.listBackground)
            })
        
            .sheet(item: $asm.newPostInfo, content: { newPostInfo in
                NBNavigationStack {
                    if la.account.isNC {
                        WithNSecBunkerConnection {
                            ComposePost(directMention: newPostInfo.directMention, onDismiss: { asm.newPostInfo = nil }, kind: newPostInfo.kind, initialText: newPostInfo.initialText, initialImages: newPostInfo.initialImages, startsInPreview: newPostInfo.startsInPreview)
                                .environmentObject(la)
                                .presentationBackgroundCompat(theme.listBackground)
                        }
                        .environment(\.theme, theme)
                    }
                    else {
                        ComposePost(directMention: newPostInfo.directMention, onDismiss: { asm.newPostInfo = nil }, kind: newPostInfo.kind, initialText: newPostInfo.initialText, initialImages: newPostInfo.initialImages, startsInPreview: newPostInfo.startsInPreview)
                            .environmentObject(la)
                            .environment(\.theme, theme)
                            .presentationBackgroundCompat(theme.listBackground)
                    }
                }
                .composerNavigationStackCompat()
                .presentationBackgroundCompat(theme.listBackground)
            })
        
            .sheet(item: $asm.postMenuContext, content: { postMenuContext in
                NRSheetNavigationStack {
                    PostMenu(postMenuContext: postMenuContext)
                }
                .environmentObject(la)
            })

            .sheet(item: $asm.feedSettingsFeed, content: { feed in
                FeedSettingsSheet(feed: feed, onClose: {
                    asm.feedSettingsFeed = nil
                })
                .environmentObject(la)
            })
        
            .sheet(isPresented: $asm.showRelaysFromNotification) {
                NBNavigationStack {
                    RelaysView(openedFromNotification: true)
                        .environment(\.theme, theme)
                        .presentationBackgroundCompat(theme.listBackground)
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button("Close", systemImage: "xmark") {
                                    asm.showRelaysFromNotification = false
                                }
                            }
                        }
                }
                .nbUseNavigationStack(.never)
            }
        
            .sheet(item: $asm.showReplyToSheet, content: { replyToInfo in
                NRSheetNavigationStack {
                    CommentsDetail(nrPost: replyToInfo.nrPost)
                        .navigationTitle("Comments")
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button("Close", systemImage: "xmark") {
                                    asm.showReplyToSheet = nil
                                }
                            }
                        }
                }
                .environmentObject(la)
            })
        
        
            // List/Follow Pack feed preview
            .fullScreenCover(item: $asm.feedPreviewSheetInfo) { feedPreviewSheetInfo in
                NRSheetNavigationStack {
                    ZStack(alignment: .center) {
                        if !IS_IPHONE {
                            Color.black.opacity(0.5)
                        }
                        AvailableWidthContainer {
                            FollowPackPreviewSheet(nrPost: feedPreviewSheetInfo.nrPost, config: feedPreviewSheetInfo.config)
                        }
                        .frame(maxWidth: !IS_IPHONE ? 560 : .infinity) // Don't make very wide feed on Desktop
                    }
                }
                .environmentObject(la)
            }
        
            // New relay feed configure connection and preview
            .fullScreenCover(item: $asm.relayFeedPreviewSheetInfo) { relayFeedPreviewSheetInfo in
                NRSheetNavigationStack {
                    
                    ZStack(alignment: .center) {
                        if !IS_IPHONE {
                            Color.black.opacity(0.5)
                        }
                        RelayPreviewFeedSheet(prefillAddress: relayFeedPreviewSheetInfo.relayUrl)
                            .frame(maxWidth: !IS_IPHONE ? 560 : .infinity) // Don't make very wide feed on Desktop
                    }
                }
                .environment(\.theme, theme)
                .environmentObject(la)
            }
        
            .background {
                MCEmojiPickerRepresentableController(
                    presentationMode: Binding(
                        get: { asm.emojiRR != nil ? .sheet : .none },
                        set: { if $0 != .sheet { asm.emojiRR = nil  } }
                    ),
                    selectedEmoji: Binding(get: {
                        if let emojiRR = asm.emojiRR {
                            return emojiRR.selectedEmoji.wrappedValue
                        }
                        return ""
                    }, set: { newValue in
                        if let emojiRR = asm.emojiRR {
                            emojiRR.selectedEmoji.wrappedValue = newValue
                        }
                    }),
                )
                .allowsHitTesting(false)
            }
    }
}

extension View {
    func withAppSheets(la: LoggedInAccount, sheets: AppSheetsModel) -> some View {
        modifier(WithAppSheets(la: la, asm: sheets))
    }
}

func showReadOnlyMessage() {
    AppSheetsModel.shared.readOnlySheetVisible = true
}
