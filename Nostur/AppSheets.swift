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
    /// True only for the live-stream window. Closing a column or the main window must not stop playback.
    let stopsPlaybackOnClose: Bool
    /// Stream windows must not read or write the saved window frame. Catalyst otherwise keeps one
    /// frame for every scene, and the next launch opens the main window at the stream size.
    let remembersFrame: Bool
    let usesTitlebarRow: Bool
    @Binding var columnTitlebarHeight: CGFloat

    final class Reader: UIView {
        static let streamWindowTitle = "Nostur Live Stream"

        weak var sheets: AppSheetsModel?
        var columnID: UUID?
        var stopsPlaybackOnClose = false
        var remembersFrame = true
        private var isColumnWindow: Bool { columnID != nil }
        private(set) var frameObserver: MacWindowFrameObserver?
        var usesTitlebarRow = false
        var columnTitlebarHeight: Binding<CGFloat>?
        private var lastHeight: CGFloat = 0
        private var armedScene: UIWindowScene?
        private var sceneDisconnectObserver: NSObjectProtocol?
        private var windowCloseObserver: NSObjectProtocol?
        private var windowKeyObserver: NSObjectProtocol?
        private var capturedWindowNumber: Int?
        private var closeTask: Task<Void, Never>?
        private weak var ownedNSWindow: NSObject?
        private var didAssignStreamFrameAutosave = false
        /// A name with no saved frame. The shared Catalyst name is what copies this
        /// window's size onto the main window.
        private let streamFrameAutosaveName = "Nostur.Stream.\(UUID().uuidString)"

        deinit {
            let center = NotificationCenter.default
            if let sceneDisconnectObserver { center.removeObserver(sceneDisconnectObserver) }
            if let windowCloseObserver { center.removeObserver(windowCloseObserver) }
            if let windowKeyObserver { center.removeObserver(windowKeyObserver) }
            closeTask?.cancel()
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            // A real close also calls this with no window. Cancelling here would drop the stop.
            if window != nil {
                closeTask?.cancel()
                closeTask = nil
            }
            guard let scene = window?.windowScene else { return }
            if stopsPlaybackOnClose {
                scene.title = Self.streamWindowTitle
                assignStreamFrameAutosave()
            }
            // Let the SwiftUI navigation bar share the top row with the Mac window controls.
            scene.titlebar?.titleVisibility = .hidden
            if isColumnWindow {
                scene.titlebar?.toolbar = nil
            }
            // Apply the limits to this column's scene, never the main window or a stream window.
            if remembersFrame, isColumnWindow, let limits = scene.sizeRestrictions {
                limits.minimumSize = ColumnWindow.minimumSize
                limits.maximumSize = CGSize(width: CGFloat.greatestFiniteMagnitude,
                                            height: CGFloat.greatestFiniteMagnitude)
            }
            if remembersFrame, #available(macCatalyst 16.0, *), frameObserver == nil {
                frameObserver = MacWindowFrameObserver(scene: scene, columnID: columnID, windowNumber: currentKeyWindowNumber())
                setNeedsLayout()
            }
            armStreamCloseWatch(scene)
            updateTitlebarInset()
            updateFocus()
        }

        override func willMove(toWindow newWindow: UIWindow?) {
            if #available(macCatalyst 16.0, *), newWindow == nil {
                frameObserver?.saveNow()
            }
            if newWindow == nil, stopsPlaybackOnClose {
                holdFramesForStreamClose()
                scheduleStreamStopIfSceneCloses()
            }
            super.willMove(toWindow: newWindow)
        }

        func armStreamCloseWatch(_ scene: UIWindowScene) {
            guard stopsPlaybackOnClose else { return }
            scene.title = Self.streamWindowTitle
            scene.titlebar?.titleVisibility = .hidden
            assignStreamFrameAutosave()
            let center = NotificationCenter.default
            if armedScene !== scene {
                if let sceneDisconnectObserver { center.removeObserver(sceneDisconnectObserver) }
                armedScene = scene
                sceneDisconnectObserver = center.addObserver(
                    forName: UIScene.didDisconnectNotification, object: scene, queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated { self?.stopOwnedStream() }
                }
            }
            if windowCloseObserver == nil {
                windowCloseObserver = center.addObserver(
                    forName: Notification.Name("NSWindowWillCloseNotification"), object: nil, queue: .main
                ) { [weak self] note in
                    MainActor.assumeIsolated { self?.handleWindowWillClose(note) }
                }
                windowKeyObserver = center.addObserver(
                    forName: Notification.Name("NSWindowDidBecomeKeyNotification"), object: nil, queue: .main
                ) { [weak self] note in
                    MainActor.assumeIsolated { self?.handleDidBecomeKey(note) }
                }
            }
        }

        private func scheduleStreamStopIfSceneCloses() {
            let scene = window?.windowScene
            closeTask?.cancel()
            closeTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 200_000_000)
                guard !Task.isCancelled, self.window == nil else { return }
                // Moving the view between windows keeps the scene active. A real close does not.
                let state = scene?.activationState
                guard state == nil || state == .unattached || state == .background else { return }
                self.stopOwnedStream()
            }
        }

        private func handleDidBecomeKey(_ note: Notification) {
            // The main window becomes key as this one closes, and its UIWindow can still
            // report isKeyWindow. Only the stream window's own NSWindow is updated here.
            guard stopsPlaybackOnClose, let object = note.object as? NSObject,
                  let ours = claimStreamWindow(), Self.sameWindow(ours, object) else { return }
            if let number = Self.windowNumber(of: object) {
                capturedWindowNumber = number
            }
            Self.stampStreamTitle(object)
            window?.windowScene?.title = Self.streamWindowTitle
        }

        private func handleWindowWillClose(_ note: Notification) {
            guard stopsPlaybackOnClose, let object = note.object as? NSObject else { return }
            let number = Self.windowNumber(of: object)
            let numberMatches = number != nil && number == capturedWindowNumber
            let titleMatches = Self.title(of: object) == Self.streamWindowTitle
            let ownedMatches = claimStreamWindow().map { Self.sameWindow($0, object) } ?? false
            // The red button closes whichever window is key. Match that window directly so a
            // missed title or window number still stops the stream.
            let closingOurKeyWindow: Bool = {
                guard window?.isKeyWindow == true, let key = Self.keyNSWindow() else { return false }
                if key === object { return true }
                guard let number, let keyNumber = Self.windowNumber(of: key) else { return false }
                return keyNumber == number
            }()
            guard numberMatches || titleMatches || ownedMatches || closingOurKeyWindow else { return }
            if numberMatches || titleMatches || ownedMatches {
                holdFramesForStreamClose()
            }
            stopOwnedStream()
        }

        /// Remember the other scenes before AppKit applies this window's frame to them.
        private func holdFramesForStreamClose() {
            let scene = window?.windowScene ?? armedScene
            guard let scene else { return }
            if #available(macCatalyst 16.0, *) {
                MacSceneFrameHold.beginClose(of: scene)
            }
        }

        /// The NSWindow in this view's responder chain. Never NSApp.keyWindow: during close
        /// that is the main window, and renaming it applies the stream frame immediately.
        private func claimStreamWindow() -> NSObject? {
            if let ownedNSWindow { return ownedNSWindow }
            guard let found = Self.nsWindow(from: self) else { return nil }
            ownedNSWindow = found
            return found
        }

        private func assignStreamFrameAutosave() {
            guard stopsPlaybackOnClose, !didAssignStreamFrameAutosave, let nsWindow = claimStreamWindow() else { return }
            let selector = NSSelectorFromString("setFrameAutosaveName:")
            guard nsWindow.responds(to: selector) else { return }
            _ = nsWindow.perform(selector, with: streamFrameAutosaveName as NSString)
            didAssignStreamFrameAutosave = true
            if let number = Self.windowNumber(of: nsWindow) {
                capturedWindowNumber = number
            }
            Self.stampStreamTitle(nsWindow)
        }

        private static func nsWindow(from view: UIView) -> NSObject? {
            var responder: UIResponder? = view
            while let current = responder {
                let object = current as NSObject
                if NSStringFromClass(type(of: current)).contains("NSWindow"),
                   object.responds(to: NSSelectorFromString("setFrameAutosaveName:")) {
                    return object
                }
                responder = current.next
            }
            return nil
        }

        private static func sameWindow(_ lhs: NSObject, _ rhs: NSObject) -> Bool {
            if lhs === rhs { return true }
            guard let left = windowNumber(of: lhs), let right = windowNumber(of: rhs) else { return false }
            return left == right
        }

        private func stopOwnedStream() {
            guard stopsPlaybackOnClose, let session = columnID else { return }
            AnyPlayerModel.shared.closeDetachedStream(session: session)
        }

        private static func keyNSWindow() -> NSObject? {
            guard let appClass = NSClassFromString("NSApplication") as? NSObject.Type else { return nil }
            let shared = NSSelectorFromString("sharedApplication")
            guard appClass.responds(to: shared),
                  let app = appClass.perform(shared)?.takeUnretainedValue() as? NSObject,
                  let key = app.value(forKey: "keyWindow") as? NSObject
            else { return nil }
            return key
        }

        private static func windowNumber(of object: NSObject) -> Int? {
            guard object.responds(to: NSSelectorFromString("windowNumber")) else { return nil }
            return object.value(forKey: "windowNumber") as? Int
        }

        private static func title(of object: NSObject) -> String? {
            guard object.responds(to: NSSelectorFromString("title")) else { return nil }
            return object.value(forKey: "title") as? String
        }

        private static func stampStreamTitle(_ object: NSObject) {
            guard object.responds(to: NSSelectorFromString("setTitle:")) else { return }
            object.setValue(streamWindowTitle, forKey: "title")
        }

        private func currentKeyWindowNumber() -> Int? {
            guard window?.isKeyWindow == true, let nsWindow = Self.keyNSWindow() else { return nil }
            return Self.windowNumber(of: nsWindow)
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            if stopsPlaybackOnClose {
                assignStreamFrameAutosave()
            }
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
            if remembersFrame, let number = currentKeyWindowNumber() {
                frameObserver?.noteWindowNumber(number)
            }
        }
    }

    func makeUIView(context: Context) -> Reader {
        let reader = Reader()
        reader.columnID = columnID
        reader.stopsPlaybackOnClose = stopsPlaybackOnClose
        reader.remembersFrame = remembersFrame
        return reader
    }
    func updateUIView(_ view: Reader, context: Context) {
        view.sheets = sheets
        view.columnID = columnID
        view.stopsPlaybackOnClose = stopsPlaybackOnClose
        view.remembersFrame = remembersFrame
        view.columnTitlebarHeight = $columnTitlebarHeight
        view.usesTitlebarRow = usesTitlebarRow
        if let scene = view.window?.windowScene {
            view.armStreamCloseWatch(scene)
        }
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
