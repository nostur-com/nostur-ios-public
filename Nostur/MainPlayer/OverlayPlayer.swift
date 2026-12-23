//
//  OverlayPlayer.swift
//  Nostur
//
//  Created by Fabian Lachman on 21/01/2025.
//

import SwiftUI
import NavigationBackport
@_spi(Advanced) import SwiftUIIntrospect
import AVKit
import Photos

let AUDIOONLYPILL_HEIGHT: CGFloat = 48.0
let CONTROLS_HEIGHT: CGFloat = 60.0
let FULLSCREEN_CONTROLS_HEIGHT: CGFloat = 86.0
let TOOLBAR_HEIGHT: CGFloat = 160.0 // TODO: Fix magic number 160 or make sure its correct. This fixes "close" button and toolbar missing because video height is too high

private struct ShareableVideo: Identifiable {
    let id = UUID()
    let url: URL
}

struct OverlayPlayer: View {
    @Environment(\.columnTitlebarHeight) private var columnTitlebarHeight
    
    @Environment(\.theme) private var theme
    @ObservedObject var vm: AnyPlayerModel = .shared
    var streamSessionID: UUID? = nil

    private var hostsPlayer: Bool {
        vm.isShown && vm.detachedStreamID == streamSessionID
    }
    
    private var videoHeight: CGFloat {
        if vm.viewMode == .detailstream {
            // 3rd of screen height or video height if smaller
            return min(ScreenSpace.shared.screenSize.height / 3, videoWidth / vm.aspect)
        }
        if vm.viewMode == .audioOnlyBar {
            return AUDIOONLYPILL_HEIGHT
        }
        
        return min(videoWidth / vm.aspect, ScreenSpace.shared.screenSize.height - TOOLBAR_HEIGHT)
    }
    
    private var videoWidth: CGFloat {
        if vm.viewMode == .audioOnlyBar {
            if IS_DESKTOP_COLUMNS() {
                return ScreenSpace.shared.columnWidth
            }
            return ScreenSpace.shared.mainTabSize.width
        }
        if vm.viewMode != .overlay {
            return ScreenSpace.shared.screenSize.width
        }
        return ScreenSpace.shared.screenSize.width * 0.45
    }
    
    private var avPlayerHeight: CGFloat {
        if vm.viewMode == .overlay {
            return videoHeight
        }
        if vm.viewMode == .audioOnlyBar {
            return AUDIOONLYPILL_HEIGHT
        }
        if vm.viewMode == .detailstream {
            // 3rd of screen height or video height if smaller
            return min(ScreenSpace.shared.screenSize.height / 3, videoWidth / vm.aspect)
        }
        return videoHeight
    }
    
    private var frameHeight: CGFloat {
        
        // AUDIO ONLY PILL HEIGHT
        if vm.viewMode == .audioOnlyBar {
            return AUDIOONLYPILL_HEIGHT
        }
        
        // OVERLAY HEIGHT
        if vm.viewMode == .overlay {
            return (min(videoHeight, ScreenSpace.shared.screenSize.height - CONTROLS_HEIGHT) * currentScale) + CONTROLS_HEIGHT
        }
        
        // STREAMDETAIL HEIGHT
        if vm.viewMode == .detailstream {
            return ScreenSpace.shared.screenSize.height
        }
        
        // FULLSCREEN 
        return ScreenSpace.shared.screenSize.height - TOOLBAR_HEIGHT
    }
    
    // State variables for dragging
    @State private var currentOffset = CGSize(width: ScreenSpace.shared.screenSize.width * 0.45, height: ScreenSpace.shared.screenSize.height - 280.0) // Initial Y offset
    @State private var dragOffset = CGSize(width: ScreenSpace.shared.screenSize.width * 0.45, height: .zero)
    
    // State variables for scaling
    @State private var currentScale: CGFloat = 1.0
    @State private var scale: CGFloat = 1.0
    @State private var nativeControlsVisible: Bool = false
    
    // State variables for custom playback controls
    @State private var isMuted = false
    // Start hidden so opening a playing video isn't covered by chrome.
    @State private var fullscreenControlsVisible = false
    @State private var fullscreenControlsHideTask: Task<Void, Never>?
    @State private var detailStreamControlsVisible = false
    @State private var detailStreamControlsHideTask: Task<Void, Never>?
    @State private var shouldRestoreDetailStreamAfterRotatedFullscreen = false
    @State private var isRotatedFullscreen = false
    /// Tracks real macOS window full screen (green button / `NSWindow.toggleFullScreen`).
    @State private var isNativeMacFullScreen = false
    /// True when this player session requested native Mac full screen (so we can restore on close).
    @State private var enteredNativeMacFullScreenFromPlayer = false
    
    private var videoAlignment: Alignment {
        if vm.viewMode == .fullscreen { return .center }
        return .topLeading
    }
        
    // State variables for saving video
    @State private var savingSession: UUID?
    @State private var savedSession: UUID?
    @State private var sharingSession: UUID?

    private var isSaving: Bool { savingSession == vm.mediaSessionID }
    private var didSave: Bool { savedSession == vm.mediaSessionID }
    private var isSharing: Bool { sharingSession == vm.mediaSessionID }
    @State private var shareableVideo: ShareableVideo?
    @State private var temporarySharedVideoURL: URL?
    @State private var bookmarkState = false
    
    private var hasSeekableDuration: Bool {
        let durationSeconds = vm.player.currentItem?.duration.seconds ?? 0
        return durationSeconds.isFinite && durationSeconds > 0
    }
    
    private var shouldShowDetailStreamVideoControls: Bool {
        guard vm.viewMode == .detailstream,
              detailStreamControlsVisible,
              !vm.didFinishPlaying,
              !shouldShowPlaybackSpinner else { return false }
        return vm.player.status != .failed && vm.player.currentItem?.status != .failed
    }

    private var shouldShowPlaybackSpinner: Bool {
        if vm.isLoading { return true }
        guard vm.isPlaying, !vm.didFinishPlaying else { return false }
        guard vm.player.status != .failed, vm.player.currentItem?.status != .failed else { return false }
        return vm.timeControlStatus != .playing
    }
    
    private var overlayControls: some View {
        HStack(spacing: 30) {
            controlButton(systemName: "gobackward.10", label: "Back 10 Seconds") {
                vm.seekBackward()
            }
            
            if vm.didFinishPlaying {
                controlButton(systemName: "memories", label: "Replay") {
                    vm.replay()
                }
            }
            else {
                controlButton(systemName: vm.isPlaying ? "pause.fill" : "play.fill", label: vm.isPlaying ? "Pause" : "Play") {
                    togglePlayPause()
                }
            }
            
            controlButton(systemName: "goforward.10", label: "Forward 10 Seconds") {
                vm.seekForward()
            }
            .opacity(vm.didFinishPlaying ? 0.0 : 1.0)
        }
        .frame(height: CONTROLS_HEIGHT)
        .background(Color.black)
    }
    
    @ViewBuilder
    private func fullscreenControls(isLandscape: Bool) -> some View {
        // Layout follows window aspect; on macOS the expand control toggles native
        // window full screen instead of iOS landscape rotation (see handleFullscreenExpandToggle).
        if isLandscape {
            landscapeFullscreenBottomControls()
        }
        else {
            portraitFullscreenControls()
        }
    }
    
    /// macOS: enter/exit based on real window full screen. iOS portrait: always "expand".
    private var portraitFullscreenExpandSystemName: String {
        if IS_CATALYST {
            return isNativeMacFullScreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right"
        }
        return "arrow.up.left.and.arrow.down.right"
    }
    
    private var portraitFullscreenExpandLabel: String {
        if IS_CATALYST {
            return isNativeMacFullScreen ? "Exit Full Screen" : "Enter Full Screen"
        }
        return "Rotate Full Screen"
    }
    
    /// macOS: enter/exit based on real window full screen. iOS landscape: always "exit".
    private var landscapeFullscreenExpandSystemName: String {
        if IS_CATALYST {
            return isNativeMacFullScreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right"
        }
        return "arrow.down.right.and.arrow.up.left"
    }
    
    private var landscapeFullscreenExpandLabel: String {
        if IS_CATALYST {
            return isNativeMacFullScreen ? "Exit Full Screen" : "Enter Full Screen"
        }
        return "Exit Full Screen"
    }
    
    /// macOS only: toggle real `NSWindow` full screen (not iOS orientation rotation).
    private func handleMacNativeFullscreenToggle() {
        guard IS_CATALYST else { return }
        let wasNativeFullScreen = isNativeMacFullScreen || isMacWindowInFullScreen()
        toggleNativeMacFullScreenFromPlayer()
        // Mirror iOS rotate-to-portrait: leaving expanded full screen returns to stream detail.
        if wasNativeFullScreen, shouldRestoreDetailStreamAfterRotatedFullscreen {
            shouldRestoreDetailStreamAfterRotatedFullscreen = false
            vm.viewMode = .detailstream
        }
    }
    
    private func portraitFullscreenControls() -> some View {
        VStack(spacing: 8) {
            fullscreenTimeline()
            
            HStack(spacing: 14) {
                fullscreenTransportControls(buttonSize: 36, iconFont: .system(size: 21, weight: .semibold), spacing: 18)
                
                Spacer(minLength: 12)
                
                fullscreenOutputControls()
                controlButton(systemName: portraitFullscreenExpandSystemName, label: portraitFullscreenExpandLabel) {
                    if IS_CATALYST {
                        handleMacNativeFullscreenToggle()
                    }
                    else {
                        rotateToLandscape()
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
        .frame(height: FULLSCREEN_CONTROLS_HEIGHT)
        .background(fullscreenBottomGradient)
    }
    
    private func landscapeFullscreenBottomControls() -> some View {
        VStack(spacing: 8) {
            HStack(spacing: 16) {
                Spacer()
                fullscreenOutputControls()
                controlButton(systemName: landscapeFullscreenExpandSystemName, label: landscapeFullscreenExpandLabel) {
                    if IS_CATALYST {
                        handleMacNativeFullscreenToggle()
                    }
                    else {
                        rotateToPortrait()
                    }
                }
            }
            
            fullscreenTimeline()
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 12)
        .background(fullscreenBottomGradient)
    }
    
    private func fullscreenOutputControls(buttonSize: CGFloat = 32, airPlaySize: CGFloat = 32, spacing: CGFloat = 16, iconFont: Font = .title3) -> some View {
        HStack(spacing: spacing) {
            controlButton(systemName: isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill", label: isMuted ? "Unmute" : "Mute", size: buttonSize, iconFont: iconFont) {
                toggleMute()
            }
            
            AirPlayRoutePicker()
                .frame(width: airPlaySize, height: airPlaySize)
                .accessibilityLabel("AirPlay and output")
            
            if vm.availableViewModes.contains(.overlay) || IS_CATALYST {
                controlButton(systemName: "pip.enter", label: "Picture-in-Picture", size: buttonSize, iconFont: iconFont) {
                    if IS_CATALYST {
                        // Exit Mac window full screen first so system PiP can float.
                        if isNativeMacFullScreen || isMacWindowInFullScreen() {
                            performMacWindowToggleFullScreen()
                            enteredNativeMacFullScreenFromPlayer = false
                        }
                        vm.enterPictureInPicture()
                    }
                    else {
                        rotateToPortrait()
                        withAnimation {
                            vm.toggleViewMode()
                        }
                    }
                }
            }
            
            // Mac: PiP no longer cycles through .overlay, so offer a direct path to the mini bar
            // (same control that lived on the custom overlay: rectangle.bottomthird.inset.filled).
            if IS_CATALYST, vm.availableViewModes.contains(.audioOnlyBar) {
                controlButton(systemName: "rectangle.bottomthird.inset.filled", label: "Audio only", size: buttonSize, iconFont: iconFont) {
                    if isNativeMacFullScreen || isMacWindowInFullScreen() {
                        performMacWindowToggleFullScreen()
                        enteredNativeMacFullScreenFromPlayer = false
                    }
                    shouldRestoreDetailStreamAfterRotatedFullscreen = false
                    withAnimation {
                        vm.viewMode = .audioOnlyBar
                    }
                }
            }
        }
    }
    
    private func fullscreenTimeline(
        onScrubStarted: (() -> Void)? = nil,
        onScrubEnded: (() -> Void)? = nil
    ) -> some View {
        FullscreenTimeline(
            player: vm.player,
            onScrubStarted: onScrubStarted ?? {
                fullscreenControlsHideTask?.cancel()
                fullscreenControlsHideTask = nil
                fullscreenControlsVisible = true
            },
            onScrubEnded: onScrubEnded ?? {
                scheduleFullscreenControlsAutoHide()
            }
        )
    }
    
    private func detailStreamCenterControls() -> some View {
        fullscreenTransportControls(buttonSize: 38, iconFont: .system(size: 22, weight: .semibold), spacing: 24)
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            .background(.black.opacity(0.28))
            .clipShape(Capsule())
    }
    
    private func detailStreamBottomControls() -> some View {
        HStack(spacing: 12) {
            fullscreenOutputControls(buttonSize: 28, airPlaySize: 28, spacing: 12, iconFont: .system(size: 17, weight: .semibold))
            controlButton(systemName: "arrow.up.left.and.arrow.down.right", label: "Full Screen", size: 28, iconFont: .system(size: 17, weight: .semibold)) {
                enterDetailStreamRotatedFullscreen()
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(fullscreenBottomGradient)
    }
    
    private func fullscreenCenterControls(isLandscape: Bool) -> some View {
        fullscreenTransportControls(
            buttonSize: isLandscape ? 58 : 44,
            iconFont: isLandscape ? .system(size: 34, weight: .semibold) : .system(size: 25, weight: .semibold),
            spacing: isLandscape ? 44 : 28
        )
        .padding(.horizontal, isLandscape ? 26 : 20)
        .padding(.vertical, isLandscape ? 18 : 14)
        .background(.black.opacity(0.28))
        .clipShape(Capsule())
    }
    
    private func fullscreenTransportControls(buttonSize: CGFloat, iconFont: Font, spacing: CGFloat) -> some View {
        HStack(spacing: spacing) {
            controlButton(systemName: "gobackward.10", label: "Back 10 Seconds", size: buttonSize, iconFont: iconFont) {
                vm.seekBackward()
            }
            .disabled(!hasSeekableDuration)
            .opacity(hasSeekableDuration ? 1.0 : 0.35)
            
            if vm.didFinishPlaying {
                controlButton(systemName: "memories", label: "Replay", size: buttonSize, iconFont: iconFont) {
                    vm.replay()
                }
            }
            else {
                controlButton(systemName: vm.isPlaying ? "pause.fill" : "play.fill", label: vm.isPlaying ? "Pause" : "Play", size: buttonSize, iconFont: iconFont) {
                    togglePlayPause()
                }
            }
            
            controlButton(systemName: "goforward.10", label: "Forward 10 Seconds", size: buttonSize, iconFont: iconFont) {
                vm.seekForward()
            }
            .disabled(!hasSeekableDuration || vm.didFinishPlaying)
            .opacity(hasSeekableDuration && !vm.didFinishPlaying ? 1.0 : 0.35)
        }
    }
    
    private var fullscreenBottomGradient: some View {
        LinearGradient(
            colors: [.clear, .black.opacity(0.7)],
            startPoint: .top,
            endPoint: .bottom
        )
    }
    
    private var fullscreenTopControls: some View {
        HStack(spacing: 16) {
            if streamSessionID == nil {
                controlButton(systemName: "xmark", label: "Close") {
                    rotateToPortrait()
                    withAnimation {
                        vm.close()
                    }
                }
            }
            
            Spacer()
            
            if vm.nrPost != nil, vm.availableViewModes.contains(.overlay) {
                controlButton(systemName: bookmarkState ? "bookmark.fill" : "bookmark", label: "Bookmark") {
                    bookmarkState.toggle()
                }
            }
            
            if !vm.isStream {
                controlButton(systemName: "square.and.arrow.up", label: "Share Video") {
                    shareVideo()
                }
                .overlay {
                    if isSharing {
                        ProgressView()
                            .tint(.white)
                    }
                }
                .disabled(isSaving || isSharing)
                .opacity(isSharing ? 0.7 : 1)

                Menu(content: {
                    Button("Save to Photo Library", systemImage: "square.and.arrow.down") {
                        saveAVAssetToPhotos()
                    }
                    .help("Save to Photo Library")
                    Button("Copy video URL", systemImage: "document.on.document") {
                        if let url = vm.currentlyPlayingUrl {
                            UIPasteboard.general.string = url
                            sendNotification(.anyStatus, ("Video URL copied to clipboard", "APP_NOTICE"))
                        }
                    }
                    .help("Copy video URL")
                }, label: {
                    if isSaving {
                        HStack(spacing: 4) {
                            ProgressView()
                            Text(vm.downloadProgress, format: .percent)
                                .font(.caption.monospacedDigit())
                        }
                        .foregroundColor(.white)
                        .tint(.white)
                        .frame(height: 32)
                    }
                    else if didSave {
                        Image(systemName: "square.and.arrow.down.badge.checkmark.fill")
                            .font(.title3)
                            .foregroundColor(.white)
                            .frame(width: 32, height: 32)
                    }
                    else {
                        Image(systemName: "square.and.arrow.down")
                            .font(.title3)
                            .foregroundColor(.white)
                            .frame(width: 32, height: 32)
                    }
                })
                .disabled(isSaving || isSharing)
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, IS_CATALYST ? max(36, columnTitlebarHeight) : 8)
        .padding(.bottom, 28)
        .background(
            LinearGradient(
                colors: [.black.opacity(0.7), .clear],
                startPoint: .top,
                endPoint: .bottom
            )
        )
    }
    
    /// Fullscreen chrome only — shares the single AVPlayerViewController from the main player slot.
    /// (A second AVPC for fullscreen was introduced with custom controls and broke device reopen.)
    private func fullscreenChromeOverlays(geometry: GeometryProxy) -> some View {
        let isLandscape = isRotatedFullscreen || geometry.size.width > geometry.size.height
        // Close / bookmark / download stay available after finish; transport chrome does not.
        let showTopChrome = fullscreenControlsVisible || vm.didFinishPlaying
        let showPlaybackChrome = fullscreenControlsVisible && !vm.didFinishPlaying
        
        return ZStack {
            // Surface gestures + center/bottom transport. Disabled when finished so the
            // finished-playback overlay (replay / like / zap) can receive taps.
            Color.clear
                .frame(width: geometry.size.width, height: geometry.size.height)
                .contentShape(Rectangle())
                .onTapGesture {
                    toggleFullscreenControls()
                }
                .overlay(alignment: .center) {
                    if showPlaybackChrome && !shouldShowPlaybackSpinner {
                        fullscreenCenterControls(isLandscape: isLandscape)
                    }
                }
                .overlay(alignment: .bottom) {
                    if showPlaybackChrome {
                        fullscreenControls(isLandscape: isLandscape)
                    }
                }
                .gesture(DragGesture(minimumDistance: 3.0, coordinateSpace: .local)
                    .onEnded({ value in
                        if value.translation.height > 0 {
                            rotateToPortrait()
                            vm.close()
                        }
                    }))
                .allowsHitTesting(!vm.didFinishPlaying)
            
            if showTopChrome {
                VStack(spacing: 0) {
                    fullscreenTopControls
                    Spacer(minLength: 0)
                }
            }
        }
        .frame(width: geometry.size.width, height: geometry.size.height)
    }
    
    private func controlButton(systemName: String, label: String, size: CGFloat = 32, iconFont: Font = .title3, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(iconFont)
                .foregroundColor(.white)
                .frame(width: size, height: size)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
    
    var body: some View {
#if DEBUG
        let _ = nxLogChanges(of: Self.self)
#endif
        GeometryReader { safeGeometry in
            GeometryReader { geometry in
            if hostsPlayer {
                ZStack(alignment: videoAlignment) {
                    VStack(spacing: 0) {
                        NRNavigationStack {
                            VStack(spacing: 0) {
                                // -- MARK: Actual video/stream — ONE AVPlayerViewController for all modes
                                // (Pre-custom-controls architecture. Dual AVPCs broke device reopen.)
                                // Keep a normal-sized AVPlayerLayer host during native PiP (do NOT
                                // shrink to 1×1 — that breaks resume after closing system PiP).
                                // Chrome is hidden via opacity/hitTesting; layer stays layout-valid.
                                Color.black
                                    .overlay {
                                        if !vm.isLoading {
                                            AVPlayerViewControllerRepresentable(player: $vm.player, isPlaying: $vm.isPlaying, showsPlaybackControls: $vm.showsPlaybackControls, viewMode: $vm.viewMode, startsPictureInPictureWhenInlineEnds: streamSessionID == nil)
                                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                        }
                                    }
                                    .overlay {
                                        if shouldShowPlaybackSpinner, !vm.isNativePictureInPictureActive {
                                            ProgressView()
                                                .tint(.white)
                                                .controlSize(.large)
                                                .allowsHitTesting(false)
                                        }
                                    }
                                    .frame(
                                        width: vm.viewMode == .fullscreen ? geometry.size.width : nil,
                                        height: vm.viewMode == .fullscreen ? geometry.size.height : nil
                                    )
                                    .frame(maxHeight: avPlayerHeight(geometry: geometry))
                                    .opacity(vm.isNativePictureInPictureActive ? 0 : 1)
                                    .allowsHitTesting(!vm.isNativePictureInPictureActive)
                                    .clipped()
                                    .ignoresSafeAreaIfFullscreen(vm.viewMode)
                                    .animation(.smooth, value: vm.viewMode)
                                    .overlay { // MARK: Overlay after finished playing
                                        if vm.didFinishPlaying {
                                            ZStack {
                                                Color.black.opacity(0.75)
                                                    .gesture(DragGesture(minimumDistance: 3.0, coordinateSpace: .local)
                                                        .onEnded({ value in
                                                            // close on swipe down
                                                            if value.translation.height > 0 {
                                                                if vm.viewMode == .fullscreen {
                                                                    rotateToPortrait()
                                                                }
                                                                vm.close()
                                                            }
                                                        }))
                                                    // Need high priority gesture, else cannot go from .overlay to .fullscreen
                                                    // but in .fullscreen we don't need high priority gesture because it interferes with playback controls
                                                    // so use custom .highPriorityGestureIf()
                                                    // put behind like button, else can't tap, see below again same code
                                                    .highPriorityGestureIf(condition: vm.viewMode == .overlay, gesture: TapGesture()
                                                        .onEnded {
                                                            withAnimation {
                                                                vm.toggleViewMode()
                                                            }
                                                        }
                                                    )
                                                
                                                VStack {
                                                    
                                                    if vm.viewMode != .overlay {
                                                        Image(systemName: "memories")
                                                            .resizable()
                                                            .scaledToFit()
                                                            .frame(width: 70, height: 70)
                                                            .foregroundColor(Color.white)
                                                            .contentShape(Rectangle())
                                                            .accessibilityHint("Replay")
                                                            .onTapGesture {
                                                                vm.replay()
                                                            }
                                                            .padding(.bottom, 30)
                                                    }
                                                    
                                                    if let nrPost = vm.nrPost {
                                                        HStack {
                                                            EmojiButton(nrPost: nrPost, isFirst: true, isLast: false, theme: theme)
                                                                .foregroundColor(theme.footerButtons)
                                                            if IS_NOT_APPSTORE { // Only available in non app store version
                                                                ZapButton(nrPost: nrPost, isFirst: false, isLast: false, theme: theme)
                                                                    .opacity(nrPost.contact.anyLud ? 1 : 0.3)
                                                                    .disabled(!nrPost.contact.anyLud)
                                                            }
                                                            else {
                                                                EmptyView()
                                                            }
                                                        }
                                                    }
                                                }
                                            }
                                        }
                                    }
                                    
                                    // Need high priority gesture, else cannot go from .overlay to .fullscreen
                                    // but in .fullscreen we don't need high priority gesture because it interferes with playback controls
                                    // so use custom .highPriorityGestureIf()
                                    // but with this cannot tap like button, so only do when  !vm.didFinishPlaying
//                                    .onTapGesture {
//                                        withAnimation {
//                                            vm.toggleViewMode()
//                                        }
//                                    }
                                    .highPriorityGestureIf(condition: vm.viewMode == .overlay && !vm.didFinishPlaying, gesture: TapGesture()
                                            .onEnded {
                                                withAnimation {
                                                    vm.toggleViewMode()
                                                }
                                        }
                                    )
                                
                                
                                    .overlay(alignment: .topLeading) {
                                        if vm.viewMode == .overlay {
                                            Image(systemName: "xmark")
                                                .font(.title2)
                                                .foregroundColor(Color.white)
                                                .opacity(0.8)
                                                .padding(5)
                                                .contentShape(Rectangle())
                                                .highPriorityGesture(
                                                    TapGesture()
                                                    .onEnded({ _ in
                                                        withAnimation {
                                                            vm.close()
                                                        }
                                                    }))
                                        }
                                    }
                                    .overlay(alignment: .bottomLeading) {
                                        if vm.viewMode == .overlay {
                                            Image(systemName: "rectangle.bottomthird.inset.filled")
                                                .frame(height: 28)
                                                .foregroundColor(Color.white)
                                                .opacity(0.8)
                                                .padding(5)
                                                .contentShape(Rectangle())
                                                .highPriorityGesture(
                                                    TapGesture()
                                                    .onEnded({ _ in
                                                        withAnimation {
                                                            vm.viewMode = .audioOnlyBar
                                                        }
                                                    }))
                                        }
                                    }
                                    // Transparent hit layer so taps reach SwiftUI even when AVPlayerViewController eats touches.
                                    // Control overlays below stay on top and remain interactive.
                                    // Skip when finished so the replay / like overlay can receive taps.
                                    .overlay {
                                        if vm.viewMode == .detailstream, !vm.didFinishPlaying {
                                            Color.clear
                                                .contentShape(Rectangle())
                                                .onTapGesture {
                                                    toggleDetailStreamControls()
                                                }
                                        }
                                    }
                                    .overlay(alignment: .center) {
                                        if shouldShowDetailStreamVideoControls {
                                            detailStreamCenterControls()
                                        }
                                    }
                                    .overlay(alignment: .bottomTrailing) {
                                        if shouldShowDetailStreamVideoControls {
                                            detailStreamBottomControls()
                                        }
                                    }
                                
                                    .onDisappear {
                                        // Restore normal idle behavior
                                        UIApplication.shared.isIdleTimerDisabled = false
                                        
                                        // Cancel any ongoing tasks when view disappears
                                        AnyPlayerModel.shared.nowPlayingThumbTask?.cancel()
                                    }
                                
                                if vm.viewMode == .detailstream, !vm.isNativePictureInPictureActive {
                                    if let nrLiveEvent = vm.nrLiveEvent {
                                        AvailableWidthContainer {
                                            StreamDetail(liveEvent: nrLiveEvent)
                                        }
                                    }
                                    else {
                                        EmptyView()
                                    }
                                }
                            }
                            .toolbar { // MARK: Toolbar for detailstream
                                // CLOSE BUTTON
                                ToolbarItem(placement: .topBarLeading) {
                                    if streamSessionID == nil, vm.viewMode == .detailstream, !vm.isNativePictureInPictureActive {
                                        Button("Close", systemImage: "xmark") {
                                            withAnimation {
                                                vm.close()
                                            }
                                        }
//                                        .buttonStyle(.borderless)
                                        .foregroundColor(theme.accent)
                                    }
                                }

#if targetEnvironment(macCatalyst)
                                ToolbarItem(placement: .topBarTrailing) {
                                    if #available(macCatalyst 17.0, *), vm.viewMode == .detailstream,
                                       streamSessionID == nil, !vm.isNativePictureInPictureActive {
                                        OpenStreamWindowButton(sessionID: vm.mediaSessionID)
                                            .foregroundColor(theme.accent)
                                    }
                                }
#endif
                                // SHARE BUTTON
                                ToolbarItem(placement: .topBarTrailing) {
                                    if !vm.isStream && vm.viewMode == .detailstream, !vm.isNativePictureInPictureActive {
                                        Button("Share Video", systemImage: "square.and.arrow.up") {
                                            shareVideo()
                                        }
                                        .disabled(isSaving || isSharing)
                                        .overlay {
                                            if isSharing {
                                                ProgressView()
                                                    .tint(theme.accent)
                                            }
                                        }
                                        .foregroundColor(theme.accent)
                                    }
                                }
                                
                                // SAVE BUTTON
                                ToolbarItem(placement: .topBarTrailing) {
                                    if !vm.isStream && vm.viewMode == .detailstream, !vm.isNativePictureInPictureActive {
                                        Menu(content: {
                                            Button("Save to Photo Library", systemImage: "square.and.arrow.down") {
                                                saveAVAssetToPhotos()
                                            }
                                            .tint(Color.white)
                                            .foregroundColor(theme.accent)
                                            
                                            Button("Copy video URL", systemImage: "document.on.document") {
                                                if let url = vm.currentlyPlayingUrl {
                                                    UIPasteboard.general.string = url
                                                    sendNotification(.anyStatus, ("Video URL copied to clipboard", "APP_NOTICE"))
                                                }
                                            }
                                            .foregroundColor(theme.accent)
                                            
                                        }, label: {
                                            if isSaving {
                                                HStack {
                                                    ProgressView()
                                                    Text(vm.downloadProgress, format: .percent)
                                                }
                                                .foregroundColor(Color.white)
                                                .tint(theme.accent)
                                                .padding(5)
                                            }
                                            else if didSave {
                                                Image(systemName: "square.and.arrow.down.badge.checkmark.fill")
                                                    .tint(theme.accent)
                                                    .foregroundColor(theme.accent)
                                                    .padding(5)
                                                    .offset(y: -2)
                                            }
                                            else {
                                                Image(systemName: "square.and.arrow.down")
                                                    .tint(theme.accent)
                                                    .foregroundColor(theme.accent)
                                                    .padding(5)
                                                    .offset(y: -6)
                                            }
                                        })
                                        .disabled(isSaving || isSharing)
                                        .font(.title2)
                                        .foregroundColor(theme.accent)
                                    }
                                }
                            }
                        }
                        .opacity(vm.viewMode == .audioOnlyBar ? 0 : 1)
                        .allowsHitTesting(vm.viewMode != .audioOnlyBar)
                        .introspect(.navigationStack, on: .iOS(.v16...)) {
                            $0.viewControllers.forEach { controller in
                                controller.view.backgroundColor = .clear
                            }
                        }
                        
                        // Keep the stream navigation bar clear of the Mac window buttons.
                        .padding(.top, vm.viewMode == .detailstream ? columnTitlebarHeight : 0)

                        // MARK: Custom video controls
                        if !vm.isNativePictureInPictureActive {
                            if vm.viewMode == .overlay {
                                overlayControls
                            }
                            else if vm.viewMode == .audioOnlyBar, !AudioOnlyBar.usesTabAccessory {
                                AudioOnlyBar()
                            }
                        }
                    }
                    .ultraThinMaterialIfDetail(vm.viewMode, theme: theme)
                    .frame(
                        width: frameWidth(geometry: geometry),
                        height: frameHeight(geometry: geometry)
                    )
                    // Keep real layout size during native PiP so the player layer can resume.
                    // Hide visually and let hits pass through to the app underneath.
                    .opacity(vm.isNativePictureInPictureActive ? 0 : 1)
                    .allowsHitTesting(!vm.isNativePictureInPictureActive)
                    .ignoresSafeAreaIfFullscreen(vm.viewMode)
                    .ignoresBottomSafeAreaIfDetail(vm.viewMode)
                    .offset(
                        x: clampedOffsetX(geometry: geometry),
                        y: clampedOffsetY(geometry: geometry) - (vm.viewMode == .overlay ? CONTROLS_HEIGHT : 0)
                    )
                    .highPriorityGestureIf(condition: vm.viewMode == .overlay, gesture:
                        DragGesture()
                            .onChanged { value in
                                guard vm.viewMode == .overlay else { return }
                                self.dragOffset = value.translation
                            }
                            .onEnded { value in
                                guard vm.viewMode == .overlay else { return }
                                let newOffsetX = currentOffset.width + value.translation.width
                                let newOffsetY = currentOffset.height + value.translation.height
                                
                                // Update currentOffset with clamped values
                                currentOffset.width = clamp(
                                    value: newOffsetX,
                                    min: 0,
                                    max: geometry.size.width - (videoWidth * currentScale + 2)
                                )
                                currentOffset.height = clamp(
                                    value: newOffsetY,
                                    min: 0,
                                    max: geometry.size.height - (videoHeight * currentScale)
                                )
                                dragOffset = .zero
                            }
                        
                        
                        // Combine Drag and Magnification Gestures
//                        SimultaneousGesture(
//                            DragGesture()
//                                .onChanged { value in
//                                    guard vm.viewMode == .overlay else { return }
//                                    self.dragOffset = value.translation
//                                }
//                                .onEnded { value in
//                                    guard vm.viewMode == .overlay else { return }
//                                    let newOffsetX = currentOffset.width + value.translation.width
//                                    let newOffsetY = currentOffset.height + value.translation.height
//                                    
//                                    // Update currentOffset with clamped values
//                                    currentOffset.width = clamp(
//                                        value: newOffsetX,
//                                        min: 0,
//                                        max: geometry.size.width - (videoWidth * currentScale + 2)
//                                    )
//                                    currentOffset.height = clamp(
//                                        value: newOffsetY,
//                                        min: 0,
//                                        max: geometry.size.height - (videoHeight * currentScale)
//                                    )
//                                    dragOffset = .zero
//                                },
//                            MagnificationGesture()
//                                .onChanged { value in
//                                    guard vm.viewMode == .overlay else { return }
//                                    let delta = value / self.scale
//                                    self.scale = value
//                                    var newScale = self.currentScale * delta
//                                    
//                                    // Calculate maximum and minimum scales based on geometry
//                                    let maxScaleWidth = geometry.size.width / videoWidth
//                                    let maxScaleHeight = geometry.size.height / videoHeight
//                                    let maxScale = min(maxScaleWidth, maxScaleHeight, 3.0) // 3.0 is an arbitrary upper limit
//                                    let minScale: CGFloat = 0.5 // 50% of original size
//                                    
//                                    // Clamp the new scale
//                                    newScale = clamp(value: newScale, min: minScale, max: maxScale)
//                                    
//                                    self.currentScale = newScale
//                                    
//                                    // Adjust currentOffset to ensure the video stays within bounds after scaling
//                                    currentOffset.width = clamp(
//                                        value: currentOffset.width,
//                                        min: 0,
//                                        max: geometry.size.width - (videoWidth * currentScale + 2)
//                                    )
//                                    currentOffset.height = clamp(
//                                        value: currentOffset.height,
//                                        min: 0,
//                                        max: geometry.size.height - (videoHeight * currentScale)
//                                    )
//                                }
////                                .onEnded { _ in
////                                    guard vm.viewMode == .overlay else { return }
////                                    self.scale = 1.0
////                                }
                    )
                .onChange(of: vm.viewMode) { _ in
                    if vm.viewMode != .overlay && scale != 1.0 {
                        scale = 1.0
                    }
                    if vm.viewMode == .fullscreen {
                        cancelDetailStreamControlsAutoHide()
                        applyFullscreenControlsForPlaybackState()
                    }
                    else {
                        fullscreenControlsHideTask?.cancel()
                        fullscreenControlsHideTask = nil
                        fullscreenControlsVisible = false
                        restoreAllowedOrientations()
                        if vm.viewMode == .detailstream {
                            applyDetailStreamControlsForPlaybackState()
                        }
                        else {
                            cancelDetailStreamControlsAutoHide()
                            detailStreamControlsVisible = false
                        }
                    }
                }
                .onChange(of: vm.isPlaying) { _ in
                    applyChromeForActualPlayback()
                }
                .onChange(of: vm.timeControlStatus) { _ in
                    applyChromeForActualPlayback()
                }
                .onChange(of: vm.isLoading) { _ in
                    if !vm.isLoading {
                        applyFullscreenControlsForPlaybackState()
                        applyDetailStreamControlsForPlaybackState()
                    }
                    else {
                        hideFullscreenControls()
                        hideDetailStreamControls()
                    }
                }
                .onChange(of: vm.didFinishPlaying) { _ in
                    if vm.didFinishPlaying {
                        // Keep top chrome (close / bookmark / download) reachable; center and
                        // bottom transport stay suppressed by `showPlaybackChrome` in the view.
                        showFullscreenControls()
                        hideDetailStreamControls()
                    }
                    else {
                        applyFullscreenControlsForPlaybackState()
                        applyDetailStreamControlsForPlaybackState()
                    }
                }
                
                
                .onAppear {
                    syncMutedState()
                    applyFullscreenControlsForPlaybackState()
                    applyDetailStreamControlsForPlaybackState()
                    if IS_CATALYST {
                        syncNativeMacFullScreenState()
                    }
                    
                    guard let nrPost = vm.nrPost else {
                        bookmarkState = false
                        return
                    }
                    if let accountCache = accountCache(), accountCache.getBookmarkColor(nrPost.id) != nil {
                        bookmarkState = true
                    }
                    else if Bookmark.hasBookmark(eventId: nrPost.id, context: viewContext()) {
                        bookmarkState = true
                    }
                    else {
                        bookmarkState = false
                    }
                }
                .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("NSWindowDidEnterFullScreenNotification"))) { _ in
                    guard IS_CATALYST else { return }
                    isNativeMacFullScreen = true
                }
                .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("NSWindowDidExitFullScreenNotification"))) { _ in
                    guard IS_CATALYST else { return }
                    isNativeMacFullScreen = false
                    enteredNativeMacFullScreenFromPlayer = false
                    // ESC / traffic-light exit only leaves native window full screen; restore
                    // detail stream when we had entered fullscreen from that mode (otherwise
                    // viewMode stays .fullscreen = in-app fullscreen chrome).
                    if shouldRestoreDetailStreamAfterRotatedFullscreen {
                        shouldRestoreDetailStreamAfterRotatedFullscreen = false
                        if vm.viewMode == .fullscreen {
                            vm.viewMode = .detailstream
                        }
                    }
                }
                .onDisappear {
                    fullscreenControlsHideTask?.cancel()
                    fullscreenControlsHideTask = nil
                    cancelDetailStreamControlsAutoHide()
                    shouldRestoreDetailStreamAfterRotatedFullscreen = false
                    if vm.viewMode == .fullscreen {
                        rotateToPortrait()
                    }
                    else {
                        restoreAllowedOrientations()
                        // Leaving non-fullscreen modes should still restore Mac window if we fullscreened it.
                        exitNativeMacFullScreenFromPlayerIfNeeded()
                    }
                }
                .onChange(of: bookmarkState) { [bookmarkState] newState in
                    guard let nrPost = vm.nrPost else { return }
                    guard bookmarkState != newState else { return } // don't add or remove if already done
                    
                    let didHaveBookMark = Bookmark.hasBookmark(eventId: nrPost.id, context: viewContext())
                    
                    if newState && !didHaveBookMark {
                        Bookmark.addBookmark(nrPost)
                    }
                    else if !newState && didHaveBookMark {
                        Bookmark.removeBookmark(nrPost)
                    }
                }
                .onChange(of: vm.nrPost) { newNRPost in
                    guard let newNRPost else {
                        bookmarkState = false
                        return
                    }
                    if let accountCache = accountCache(), accountCache.getBookmarkColor(newNRPost.id) != nil {
                        bookmarkState = true
                    }
                    else if Bookmark.hasBookmark(eventId: newNRPost.id, context: viewContext()) {
                        bookmarkState = true
                    }
                    else {
                        bookmarkState = false
                    }
                }
                .onReceive(vm.$mediaSessionID) { _ in
                    shareableVideo = nil
                    cleanupSharedVideo()
                }
                .sheet(item: $shareableVideo, onDismiss: cleanupSharedVideo) { video in
                    ActivityView(activityItems: [video.url])
                }
            }
        }
            }
            // Preserve the media/mini-player coordinate space while keeping
            // fullscreen controls inside the independently measured safe region.
            .ignoresSafeArea(.container, edges: IS_CATALYST ? .bottom : .all)
            .overlay {
                if hostsPlayer, vm.viewMode == .fullscreen, !vm.isNativePictureInPictureActive {
                    fullscreenChromeOverlays(geometry: safeGeometry)
                }
            }
    }
    }
    
    /// Clamps a value between a minimum and maximum.
    private func clamp(value: CGFloat, min: CGFloat, max: CGFloat) -> CGFloat {
        return Swift.max(min, Swift.min(max, value))
    }
    
    private func frameWidth(geometry: GeometryProxy) -> CGFloat {
        if vm.viewMode == .fullscreen || vm.viewMode == .detailstream {
            return geometry.size.width
        }
        return videoWidth * currentScale
    }
    
    private func frameHeight(geometry: GeometryProxy) -> CGFloat {
        if vm.viewMode == .fullscreen || vm.viewMode == .detailstream {
            return geometry.size.height
        }
        return frameHeight
    }
    
    private func avPlayerHeight(geometry: GeometryProxy) -> CGFloat {
        if vm.viewMode == .fullscreen {
            return geometry.size.height
        }
        if vm.viewMode == .detailstream, streamSessionID != nil {
            return min(geometry.size.height / 3, geometry.size.width / vm.aspect)
        }
        return avPlayerHeight
    }
    
    /// Calculates the clamped X offset to ensure the video stays within horizontal bounds.
    private func clampedOffsetX(geometry: GeometryProxy) -> CGFloat {
        if vm.viewMode == .detailstream { return 0 }
        if vm.viewMode == .fullscreen { return 0 }
        if vm.viewMode == .audioOnlyBar {
            if IS_DESKTOP_COLUMNS() {
                return SIDEBAR_WIDTH
            }
            return 0
        }
        
        let totalWidth = videoWidth * currentScale + 2
        let maxOffsetX = geometry.size.width - totalWidth
        return clamp(value: currentOffset.width + dragOffset.width, min: 0, max: maxOffsetX)
    }
    
    /// Calculates the clamped Y offset to ensure the video stays within vertical bounds.
    private func clampedOffsetY(geometry: GeometryProxy) -> CGFloat {
        if vm.viewMode == .detailstream { return 0 }
        if vm.viewMode == .fullscreen { return 0 }
        if vm.viewMode == .audioOnlyBar {
            if IS_DESKTOP_COLUMNS() {
                return ScreenSpace.shared.mainTabSize.height - AUDIOONLYPILL_HEIGHT
            }
            return ScreenSpace.shared.screenSize.height - 98.0
        }
        
        let maxOffsetY = geometry.size.height - (videoHeight * currentScale)
        // The floating player is offset upward by CONTROLS_HEIGHT after clamping.
        let minimumY = columnTitlebarHeight > 0 && clampedOffsetX(geometry: geometry) < 100
            ? columnTitlebarHeight + CONTROLS_HEIGHT : 0
        return clamp(value: currentOffset.height + dragOffset.height, min: minimumY, max: maxOffsetY)
    }
    
    private func togglePlayPause() {
        if vm.isPlaying {
            vm.pauseVideo()
            showFullscreenControls()
            showDetailStreamControls()
        }
        else {
            vm.playVideo()
            // Chrome hides once timeControlStatus becomes .playing
        }
    }
    
    /// Hide chrome only when the player is actually playing, not merely when play was requested.
    /// Otherwise a stuck autoplay leaves controls hidden and pause/play unreachable.
    private func applyChromeForActualPlayback() {
        if vm.isLoading {
            hideFullscreenControls()
            hideDetailStreamControls()
            return
        }
        if vm.didFinishPlaying {
            // Top chrome remains available after finish; transport is suppressed in the view.
            showFullscreenControls()
            hideDetailStreamControls()
            return
        }
        if vm.timeControlStatus == .playing {
            hideFullscreenControls()
            hideDetailStreamControls()
        }
        else {
            showFullscreenControls()
            showDetailStreamControls()
        }
    }
    
    private func toggleFullscreenControls() {
        // Finished state always shows top chrome; ignore toggles that would hide close/etc.
        guard !vm.didFinishPlaying else { return }
        fullscreenControlsVisible.toggle()
        if fullscreenControlsVisible {
            scheduleFullscreenControlsAutoHide()
        }
        else {
            hideFullscreenControls()
        }
    }
    
    /// Hide chrome while loading or playing. After finish, keep top chrome available
    /// (close / bookmark / download); center/bottom transport is suppressed in the view.
    private func applyFullscreenControlsForPlaybackState() {
        guard vm.viewMode == .fullscreen else { return }
        if vm.didFinishPlaying {
            showFullscreenControls()
            return
        }
        if vm.isLoading || vm.timeControlStatus == .playing {
            hideFullscreenControls()
        }
        else {
            showFullscreenControls()
        }
    }
    
    private func showFullscreenControls() {
        guard vm.viewMode == .fullscreen else { return }
        fullscreenControlsVisible = true
        scheduleFullscreenControlsAutoHide()
    }
    
    private func hideFullscreenControls() {
        fullscreenControlsHideTask?.cancel()
        fullscreenControlsHideTask = nil
        fullscreenControlsVisible = false
    }
    
    private func scheduleFullscreenControlsAutoHide() {
        fullscreenControlsHideTask?.cancel()
        // Auto-hide in any fullscreen orientation (portrait + landscape), not only after rotate button.
        guard vm.viewMode == .fullscreen, fullscreenControlsVisible, vm.isPlaying, !vm.didFinishPlaying else { return }
        fullscreenControlsHideTask = Task {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                if vm.viewMode == .fullscreen, vm.isPlaying, !vm.didFinishPlaying {
                    fullscreenControlsVisible = false
                }
            }
        }
    }
    
    private func toggleDetailStreamControls() {
        detailStreamControlsVisible.toggle()
        if detailStreamControlsVisible {
            scheduleDetailStreamControlsAutoHide()
        }
        else {
            hideDetailStreamControls()
        }
    }
    
    /// Hide transport chrome while loading, playing, or finished (toolbar still has close/save).
    private func applyDetailStreamControlsForPlaybackState() {
        guard vm.viewMode == .detailstream else { return }
        if vm.isLoading || vm.didFinishPlaying || vm.timeControlStatus == .playing {
            hideDetailStreamControls()
        }
        else {
            showDetailStreamControls()
        }
    }
    
    private func showDetailStreamControls() {
        guard vm.viewMode == .detailstream else { return }
        detailStreamControlsVisible = true
        scheduleDetailStreamControlsAutoHide()
    }
    
    private func hideDetailStreamControls() {
        detailStreamControlsHideTask?.cancel()
        detailStreamControlsHideTask = nil
        detailStreamControlsVisible = false
    }
    
    private func scheduleDetailStreamControlsAutoHide() {
        detailStreamControlsHideTask?.cancel()
        guard vm.viewMode == .detailstream, detailStreamControlsVisible, vm.isPlaying, !vm.didFinishPlaying else { return }
        detailStreamControlsHideTask = Task {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                if vm.viewMode == .detailstream, vm.isPlaying, !vm.didFinishPlaying {
                    detailStreamControlsVisible = false
                }
            }
        }
    }
    
    private func cancelDetailStreamControlsAutoHide() {
        detailStreamControlsHideTask?.cancel()
        detailStreamControlsHideTask = nil
    }
    
    private func enterDetailStreamRotatedFullscreen() {
        shouldRestoreDetailStreamAfterRotatedFullscreen = true
        vm.viewMode = .fullscreen
        if IS_CATALYST {
            // Real macOS window full screen — not iOS landscape rotation.
            enterNativeMacFullScreenFromPlayer()
        }
        else {
            rotateToLandscape()
        }
    }
    
    private func rotateToLandscape() {
        if IS_CATALYST {
            // Orientation APIs are iOS-only; on Mac use native window full screen.
            if vm.viewMode != .fullscreen, vm.availableViewModes.contains(.fullscreen) {
                vm.viewMode = .fullscreen
            }
            enterNativeMacFullScreenFromPlayer()
            return
        }
        if vm.viewMode != .fullscreen, vm.availableViewModes.contains(.fullscreen) {
            vm.viewMode = .fullscreen
        }
        isRotatedFullscreen = true
        applyFullscreenControlsForPlaybackState()
        
        AppDelegate.supportedOrientations = .landscapeRight
        refreshSupportedOrientations()
        UIDevice.current.setValue(UIInterfaceOrientation.landscapeRight.rawValue, forKey: "orientation")
        UINavigationController.attemptRotationToDeviceOrientation()
        
        guard let windowScene = activeWindowScene() else { return }
        
        if #available(iOS 16.0, *) {
            windowScene.requestGeometryUpdate(.iOS(interfaceOrientations: .landscapeRight)) { error in
#if DEBUG
                L.og.debug("Landscape rotation request failed: \(error.localizedDescription)")
#endif
            }
        }
    }
    
    private func rotateToPortrait() {
        isRotatedFullscreen = false
        if vm.viewMode == .fullscreen {
            applyFullscreenControlsForPlaybackState()
        }
        else {
            hideFullscreenControls()
        }
        
        if IS_CATALYST {
            exitNativeMacFullScreenFromPlayerIfNeeded()
        }
        else {
            AppDelegate.supportedOrientations = .portrait
            refreshSupportedOrientations()
            UIDevice.current.setValue(UIInterfaceOrientation.portrait.rawValue, forKey: "orientation")
            UINavigationController.attemptRotationToDeviceOrientation()
            
            if let windowScene = activeWindowScene(), #available(iOS 16.0, *) {
                windowScene.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait)) { error in
#if DEBUG
                    L.og.debug("Portrait rotation request failed: \(error.localizedDescription)")
#endif
                }
            }
        }
        
        if shouldRestoreDetailStreamAfterRotatedFullscreen {
            shouldRestoreDetailStreamAfterRotatedFullscreen = false
            vm.viewMode = .detailstream
        }
    }
    
    private func restoreAllowedOrientations() {
        if IS_CATALYST {
            isRotatedFullscreen = false
            return
        }
        isRotatedFullscreen = false
        AppDelegate.supportedOrientations = .portrait
        refreshSupportedOrientations()
    }
    
    private func activeWindowScene() -> UIWindowScene? {
        UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive })
    }
    
    private func refreshSupportedOrientations() {
        if #available(iOS 16.0, *) {
            activeWindowScene()?.windows.first(where: { $0.isKeyWindow })?.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
        }
        else {
            UINavigationController.attemptRotationToDeviceOrientation()
        }
    }
    
    // MARK: - Native macOS window full screen (Mac Catalyst)
    
    /// NSWindow.StyleMask.fullScreen raw value (`1 << 14`).
    private static let nsWindowFullScreenStyleMask: UInt = 1 << 14
    
    private func keyMacNSWindow() -> NSObject? {
        guard IS_CATALYST else { return nil }
        guard let appClass = NSClassFromString("NSApplication") as? NSObject.Type else { return nil }
        let sharedSelector = NSSelectorFromString("sharedApplication")
        guard appClass.responds(to: sharedSelector),
              let nsApp = appClass.perform(sharedSelector)?.takeUnretainedValue() as? NSObject
        else { return nil }
        
        if let keyWindow = nsApp.value(forKey: "keyWindow") as? NSObject {
            return keyWindow
        }
        if let mainWindow = nsApp.value(forKey: "mainWindow") as? NSObject {
            return mainWindow
        }
        return (nsApp.value(forKey: "windows") as? [NSObject])?.first
    }
    
    private func isMacWindowInFullScreen() -> Bool {
        guard let window = keyMacNSWindow(),
              let styleMask = window.value(forKey: "styleMask") as? UInt
        else { return false }
        return styleMask & Self.nsWindowFullScreenStyleMask != 0
    }
    
    private func performMacWindowToggleFullScreen() {
        guard let window = keyMacNSWindow() else { return }
        let selector = NSSelectorFromString("toggleFullScreen:")
        guard window.responds(to: selector) else { return }
        window.perform(selector, with: nil)
    }
    
    private func syncNativeMacFullScreenState() {
        guard IS_CATALYST else { return }
        isNativeMacFullScreen = isMacWindowInFullScreen()
        if !isNativeMacFullScreen {
            enteredNativeMacFullScreenFromPlayer = false
        }
    }
    
    private func enterNativeMacFullScreenFromPlayer() {
        guard IS_CATALYST else { return }
        syncNativeMacFullScreenState()
        guard !isNativeMacFullScreen else { return }
        enteredNativeMacFullScreenFromPlayer = true
        performMacWindowToggleFullScreen()
        // Notifications update state; also resync shortly after the animation starts.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            syncNativeMacFullScreenState()
        }
    }
    
    private func exitNativeMacFullScreenFromPlayerIfNeeded() {
        guard IS_CATALYST else { return }
        syncNativeMacFullScreenState()
        guard enteredNativeMacFullScreenFromPlayer, isNativeMacFullScreen else { return }
        performMacWindowToggleFullScreen()
        enteredNativeMacFullScreenFromPlayer = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            syncNativeMacFullScreenState()
        }
    }
    
    private func toggleNativeMacFullScreenFromPlayer() {
        guard IS_CATALYST else { return }
        syncNativeMacFullScreenState()
        if isNativeMacFullScreen {
            // Exit whether we or the user entered full screen — explicit toggle.
            if enteredNativeMacFullScreenFromPlayer {
                exitNativeMacFullScreenFromPlayerIfNeeded()
            }
            else {
                performMacWindowToggleFullScreen()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                    syncNativeMacFullScreenState()
                }
            }
        }
        else {
            enterNativeMacFullScreenFromPlayer()
        }
    }
    
    private func syncMutedState() {
        isMuted = vm.player.isMuted
    }
    
    private func toggleMute() {
        vm.player.isMuted.toggle()
        syncMutedState()
    }
    
    func saveAVAssetToPhotos() {
        guard !didSave, !isSaving, !isSharing else { return }
        let session = vm.mediaSessionID
        savingSession = session
        vm.downloadProgress = 0

        Task { @MainActor in
            guard vm.mediaSessionID == session else { return }
            guard let avAsset = await vm.downloadVideo() else {
                guard vm.mediaSessionID == session else { return }
                sendNotification(.anyStatus, ("Failed to get video", "APP_NOTICE"))
                savingSession = nil
                return
            }
            exportAsset(avAsset) { exportedURL in
                DispatchQueue.main.async {
                    guard let url = exportedURL else {
                        guard vm.mediaSessionID == session else { return }
                        sendNotification(.anyStatus, ("Failed to export video", "APP_NOTICE"))
                        savingSession = nil
                        return
                    }

                    // Finish an already requested save even if the viewer has moved on.
                    requestPhotoLibraryAccess { granted in
                        if granted {
                            saveVideoToPhotoLibrary(videoURL: url) { success, error in
                                guard vm.mediaSessionID == session else { return }
                                if success {
                                    savedSession = session
                                    sendNotification(.anyStatus, ("Saved to Photo Library", "APP_NOTICE"))
                                } else {
                                    sendNotification(.anyStatus, ("Failed to save video: \(error?.localizedDescription ?? "Unknown error")", "APP_NOTICE"))
                                }
                                savingSession = nil
                            }
                        } else {
                            try? FileManager.default.removeItem(at: url)
                            guard vm.mediaSessionID == session else { return }
                            sendNotification(.anyStatus, ("Photo Library access was denied.", "APP_NOTICE"))
                            savingSession = nil
                        }
                    }
                }
            }
        }
    }

    private func shareVideo() {
        guard !isSaving, !isSharing else { return }
        let session = vm.mediaSessionID
        sharingSession = session
        vm.downloadProgress = 0

        Task { @MainActor in
            guard vm.mediaSessionID == session else { return }
            guard let avAsset = await vm.downloadVideo() else {
                guard vm.mediaSessionID == session else { return }
                sendNotification(.anyStatus, ("Failed to get video", "APP_NOTICE"))
                sharingSession = nil
                return
            }

            exportAsset(avAsset) { exportedURL in
                DispatchQueue.main.async {
                    guard vm.mediaSessionID == session else {
                        if let exportedURL {
                            try? FileManager.default.removeItem(at: exportedURL)
                        }
                        return
                    }
                    guard let exportedURL else {
                        sendNotification(.anyStatus, ("Failed to export video", "APP_NOTICE"))
                        sharingSession = nil
                        return
                    }
                    temporarySharedVideoURL = exportedURL
                    shareableVideo = ShareableVideo(url: exportedURL)
                    sharingSession = nil
                }
            }
        }
    }

    private func cleanupSharedVideo() {
        guard let url = temporarySharedVideoURL else { return }
        try? FileManager.default.removeItem(at: url)
        temporarySharedVideoURL = nil
    }
}


func exportAsset(_ asset: AVAsset, completion: @escaping (URL?) -> Void) {
    guard let exportSession = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetHighestQuality) else {
        completion(nil)
        return
    }

    let exportURL = TemporaryMediaFiles.shared.makeURL(extension: "mp4")

    exportSession.outputURL = exportURL
    exportSession.outputFileType = .mp4

    exportSession.exportAsynchronously {
        switch exportSession.status {
        case .completed:
            completion(exportURL)
        case .failed:
            print("Export failed: \(String(describing: exportSession.error))")
            completion(nil)
        case .cancelled:
            print("Export cancelled")
            completion(nil)
        default:
            print("Export other status: \(exportSession.status)")
            completion(nil)
        }
    }
}

func requestPhotoLibraryAccess(completion: @escaping (Bool) -> Void) {
    let status = PHPhotoLibrary.authorizationStatus()

    switch status {
    case .authorized, .limited:
        completion(true)
    case .notDetermined:
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { newStatus in
            DispatchQueue.main.async {
                completion(newStatus == .authorized || newStatus == .limited)
            }
        }
    default:
        completion(false)
    }
}

func saveVideoToPhotoLibrary(videoURL: URL, completion: @escaping (Bool, Error?) -> Void) {
    PHPhotoLibrary.shared().performChanges({
        PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: videoURL)
    }) { success, error in
        DispatchQueue.main.async {
            // Optionally delete the temporary file
            try? FileManager.default.removeItem(at: videoURL)
            completion(success, error)
        }
    }
}

private struct FullscreenTimeline: View {
    let player: AVPlayer
    let onScrubStarted: () -> Void
    let onScrubEnded: () -> Void
    
    @State private var currentTime: Double = 0
    @State private var duration: Double = 0
    @State private var isScrubbing = false
    @State private var timeObserverToken: Any?
    
    private var hasSeekableDuration: Bool {
        duration.isFinite && duration > 0
    }
    
    private var remainingTime: Double {
        guard hasSeekableDuration else { return 0 }
        return max(duration - currentTime, 0)
    }
    
    var body: some View {
        HStack(spacing: 8) {
            Text(formatPlaybackTime(currentTime))
                .font(.caption.monospacedDigit())
                .foregroundColor(.white.opacity(0.85))
                .frame(width: 46, alignment: .leading)
            
            Slider(
                value: Binding(
                    get: { min(currentTime, max(duration, 0)) },
                    set: { newValue in
                        isScrubbing = true
                        currentTime = newValue
                    }
                ),
                in: 0...max(duration, 1),
                onEditingChanged: { editing in
                    isScrubbing = editing
                    if editing {
                        onScrubStarted()
                    }
                    else {
                        seek(to: currentTime)
                        onScrubEnded()
                    }
                }
            )
            .tint(.white)
            .disabled(!hasSeekableDuration)
            
            Text(hasSeekableDuration ? "-\(formatPlaybackTime(remainingTime))" : "--:--")
                .font(.caption.monospacedDigit())
                .foregroundColor(.white.opacity(0.85))
                .frame(width: 52, alignment: .trailing)
        }
        .onAppear {
            syncPlaybackValues()
            setupTimeObserver()
        }
        .onDisappear {
            removeTimeObserver()
        }
    }
    
    private func setupTimeObserver() {
        guard timeObserverToken == nil else { return }
        let interval = CMTime(seconds: 0.25, preferredTimescale: CMTimeScale(NSEC_PER_SEC))
        timeObserverToken = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { _ in
            syncPlaybackValues()
        }
    }
    
    private func removeTimeObserver() {
        guard let timeObserverToken else { return }
        player.removeTimeObserver(timeObserverToken)
        self.timeObserverToken = nil
    }
    
    private func syncPlaybackValues() {
        let currentSeconds = player.currentTime().seconds
        if !isScrubbing, currentSeconds.isFinite {
            currentTime = max(currentSeconds, 0)
        }
        
        let durationSeconds = player.currentItem?.duration.seconds ?? 0
        duration = durationSeconds.isFinite && durationSeconds > 0 ? durationSeconds : 0
    }
    
    private func seek(to seconds: Double) {
        guard hasSeekableDuration else { return }
        let clampedSeconds = min(max(seconds, 0), duration)
        AnyPlayerModel.shared.didFinishPlaying = false
        player.seek(to: CMTime(seconds: clampedSeconds, preferredTimescale: CMTimeScale(NSEC_PER_SEC)))
    }
    
    private func formatPlaybackTime(_ seconds: Double) -> String {
        guard seconds.isFinite && seconds >= 0 else { return "0:00" }
        let totalSeconds = Int(seconds.rounded(.down))
        let hours = totalSeconds / 3600
        let minutes = (totalSeconds % 3600) / 60
        let seconds = totalSeconds % 60
        
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds)
        }
        return String(format: "%d:%02d", minutes, seconds)
    }
}

struct AirPlayRoutePicker: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let routePickerView = AVRoutePickerView()
        routePickerView.prioritizesVideoDevices = true
        routePickerView.tintColor = .white
        routePickerView.activeTintColor = .white
        routePickerView.backgroundColor = .clear
        return routePickerView
    }
    
    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {
        uiView.tintColor = .white
        uiView.activeTintColor = .white
    }
}

extension View {
    
    @ViewBuilder
    func ignoresSafeAreaIfFullscreen(_ viewMode: AnyPlayerViewMode) -> some View {
        if viewMode == .fullscreen {
            self.ignoresSafeArea()
        }
        else {
            self
        }
    }
    
    @ViewBuilder
    func ignoresBottomSafeAreaIfDetail(_ viewMode: AnyPlayerViewMode) -> some View {
        if viewMode == .detailstream {
            self.ignoresSafeArea(.container, edges: .bottom)
        }
        else {
            self
        }
    }
    
    @ViewBuilder
    func ultraThinMaterialIfDetail(_ viewMode: AnyPlayerViewMode, theme: Theme) -> some View {
        if viewMode == .detailstream {
            // On Mac, nested ultraThinMaterial under video/chat redraws causes chat
            // background flicker; use solid fill. iOS keeps frosted material.
            if IS_CATALYST {
                self.background(theme.listBackground)
            }
            else {
                self.background(.ultraThinMaterial)
            }
        }
        else {
            self.background(viewMode == .audioOnlyBar ? Color.clear : Color.black)
        }
    }
}
