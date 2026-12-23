//
//  AnyPlayer.swift
//  Nostur
//
//  Created by Fabian Lachman on 21/01/2025.
//

import SwiftUI
import Combine
import AVKit
import NukeUI
import Nuke
import NukeVideo
import MediaPlayer
import UniformTypeIdentifiers

class AnyPlayerModel: ObservableObject {
    
    static let shared = AnyPlayerModel()
    
    // MARK: - State Variables
    @Published var player = AVPlayer()
    private var hlsResourceLoaderDelegate: CompatibleHLSResourceLoader?
    @Published var isPlaying = false
    @Published private(set) var playbackSessionReady = false
    private var playbackTask: Task<Void, Never>?
    private var playbackRequest: UUID?
    private var mediaLoadRequest: UUID?
    @Published private(set) var mediaSessionID = UUID() {
        didSet {
            detachedStreamID = nil
            streamWindowSession = nil
        }
    }
    @Published private(set) var detachedStreamID: UUID?
    /// Session the Mac stream window is showing. Set only while that window should own playback.
    private var streamWindowSession: UUID?

    @MainActor
    func attachStreamWindow(_ id: UUID) -> Bool {
        guard id == mediaSessionID, isShown, viewMode == .detailstream,
              !isNativePictureInPictureActive else { return false }
        detachedStreamID = id
        return true
    }

    /// Hands the open stream to the Mac window and returns the session that window must keep.
    /// A later close of an older session does not stop whatever replaced it.
    @MainActor
    func beginStreamWindow() -> UUID? {
        guard isShown else { return nil }
        // A stuck PiP flag hides every control and makes the new window bail out.
        if isNativePictureInPictureActive {
            preferRestoreAfterPictureInPictureStop = false
            isNativePictureInPictureActive = false
        }
        if viewMode != .detailstream {
            viewMode = .detailstream
        }
        let session = mediaSessionID
        streamWindowSession = session
        detachedStreamID = session
        return session
    }

    /// Stops playback when the Mac stream window goes away. Handing the stream back to the
    /// main window clears `streamWindowSession` first, so this does not stop that playback.
    @MainActor
    func closeDetachedStream(session: UUID) {
        guard streamWindowSession == session else { return }
        streamWindowSession = nil
        guard mediaSessionID == session else { return }
        close()
    }

    @MainActor
    func releaseStreamWindow(_ id: UUID) {
        guard detachedStreamID == id else { return }
        // Hands playback back to the main window. The stream window's red button does not
        // come through here; that path stops the session.
        if isNativePictureInPictureActive, stopNativePictureInPictureHandler != nil {
            preferRestoreAfterPictureInPictureStop = true
            stopNativePictureInPictureHandler?()
        } else {
            preferRestoreAfterPictureInPictureStop = false
        }
        isNativePictureInPictureActive = false
        if streamWindowSession == id {
            streamWindowSession = nil
        }
        detachedStreamID = nil
    }

    private var temporaryPlaybackFile: URL?
    @Published var didFinishPlaying = false // to show Like/Zap
    @Published var showsPlaybackControls = false
    @Published var timeControlStatus: AVPlayer.TimeControlStatus = .paused
    
    @Published var isLoading = false
    @Published var isShown = false
    /// System Picture in Picture is active (Mac Catalyst). Host stays mounted but chrome is hidden.
    @Published var isNativePictureInPictureActive = false
    /// The next system PiP stop should return to the inline player instead of ending playback.
    var preferRestoreAfterPictureInPictureStop = false
    
    public var aspect: CGFloat = 16/9
    public var isPortrait: Bool {
        aspect < 1
    }
    
    /// Wired by `AVPlayerViewControllerRepresentable` while the player host is mounted.
    weak var nativePictureInPictureHandlerOwner: AnyObject?
    var startNativePictureInPictureHandler: (() -> Bool)?
    var stopNativePictureInPictureHandler: (() -> Void)?
    
    @Published var viewMode: AnyPlayerViewMode = .overlay {
        didSet {
            if viewMode == .overlay || viewMode == .audioOnlyBar {
                detachedStreamID = nil
                streamWindowSession = nil
            }
            showsPlaybackControls = viewMode != .overlay
            if viewMode == .detailstream {
                LiveKitVoiceSession.shared.objectWillChange.send() // Force update
            }
        }
    }

    @Published var nrLiveEvent: NRLiveEvent? {
        didSet {
            if nrLiveEvent == nil {
                LiveKitVoiceSession.shared.visibleNest = nil
            }
        }
    }
    @Published var nrPost: NRPost? = nil
    @Published var isStream = false
    
    
    @Published var thumbnailUrl: URL? = nil
    
    public var availableViewModes: [AnyPlayerViewMode] = []
    
    private var cancellables = Set<AnyCancellable>()
    private var playerItemReadinessCancellables = Set<AnyCancellable>()
#if DEBUG
    private var playbackItemDebugCancellables = Set<AnyCancellable>()
    private var playbackDebugStartedAt = Date()
#endif
    
    public var currentlyPlayingUrl: String? = nil // when loading EmbeddedVideoView, check if we are currently playing the same already
    public var cachedFirstFrame: CachedFirstFrame? = nil // to restore .playingInPIP view back to first frame
    
    private init() {
        setupRemoteControl()
        player.preventsDisplaySleepDuringVideoPlayback = true
        player.actionAtItemEnd = .pause
        setupPlayerItemReadiness()
#if DEBUG
        setupPlaybackDebugging()
#endif
        
        // IMPORTANT: do NOT assign `rate != 0` → isPlaying.
        // While buffering (esp. live HLS on device reopen), rate stays 0 for several seconds.
        // The old assign flipped isPlaying to false, then AVPlayerViewControllerRepresentable
        // saw !isPlaying && status == .waitingToPlay… and called pause(), killing startup.
        // Fullscreen "fixed" it by forcing a fresh updateUIView + play once the item was ready.
        // isPlaying is playback *intent*, set by playVideo/pauseVideo only (plus rate>0 confirm).
        // Live HLS can keep a non-zero rate after pause. Ignore that once the player is closed,
        // or this observer turns the audio back on with no controls.
        player.publisher(for: \.rate, options: [.new])
            .receive(on: DispatchQueue.main)
            .sink { [weak self] rate in
                guard let self, self.isShown, rate != 0 else { return }
                if !self.isPlaying {
                    self.isPlaying = true
                }
            }
            .store(in: &cancellables)
        
        player
            .publisher(for: \.timeControlStatus, options: [.initial, .new])
            .receive(on: DispatchQueue.main)
            .sink { [weak self] newStatus in
                guard let self else { return }
                self.timeControlStatus = newStatus
#if DEBUG
                self.playbackDebugLog("timeControl=\(self.debugTimeControlStatus(newStatus)) rate=\(self.player.rate)")
#endif
                // Do not call play() again while waiting. Every repeated request makes AVPlayer
                // restart its buffering-rate evaluation and can prevent live HLS from starting.
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: .AVPlayerItemDidPlayToEndTime)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] notification in
                guard let self, !self.didFinishPlaying else { return }
                if let ended = notification.object as? AVPlayerItem,
                   ended !== self.player.currentItem {
                    return
                }
                self.didFinishPlaying = true
                self.isPlaying = false
            }
            .store(in: &cancellables)
    }

    private func setupPlayerItemReadiness() {
        player.publisher(for: \.currentItem, options: [.initial, .new])
            .receive(on: DispatchQueue.main)
            .sink { [weak self] item in
                guard let self else { return }
                self.playerItemReadinessCancellables.removeAll()
                guard let item else { return }

                item.publisher(for: \.status, options: [.initial, .new])
                    .receive(on: DispatchQueue.main)
                    .filter { $0 == .readyToPlay }
                    .prefix(1)
                    .sink { [weak self, weak item] _ in
                        guard let self, item === self.player.currentItem else { return }
                        guard self.isShown, self.isPlaying, self.playbackSessionReady, !self.didFinishPlaying,
                              self.player.timeControlStatus != .playing else { return }
#if DEBUG
                        self.playbackDebugLog("item became ready; resuming intended playback once")
#endif
                        if self.isStream {
                            self.player.playImmediately(atRate: 1.0)
                        }
                        else {
                            self.player.play()
                        }
                    }
                    .store(in: &self.playerItemReadinessCancellables)
            }
            .store(in: &cancellables)
    }
    
    // LIVE EVENT STREAM
    @MainActor
    public func loadLiveEvent(nrLiveEvent: NRLiveEvent, availableViewModes: [AnyPlayerViewMode] = [.detailstream, .overlay, .fullscreen, .audioOnlyBar], nrPost: NRPost? = nil) async {
#if DEBUG
        playbackDebugStartedAt = Date()
        playbackDebugLog("loadLiveEvent mode=\(availableViewModes.first ?? .detailstream) ended=\(nrLiveEvent.streamHasEnded)")
#endif
        
        let loadRequest = UUID()
        mediaLoadRequest = loadRequest
        mediaSessionID = loadRequest
        pauseVideo()
        // View updates
        sendNotification(.stopPlayingVideo)
        self.nrPost = nil
        self.didFinishPlaying = false
        self.isLoading = true
        self.isShown = true
        self.nrLiveEvent = nrLiveEvent
        self.aspect = 16/9 // reset
        self.availableViewModes = availableViewModes
        self.cachedFirstFrame = nil
        self.thumbnailUrl = nrLiveEvent.thumbUrl
        // Don't reuse existing viewMode
        self.viewMode = availableViewModes.first ?? .detailstream
        
        if nrLiveEvent.streamHasEnded, let recordingUrl = nrLiveEvent.recordingUrl, let url = URL(string: recordingUrl) {
            isStream = false
            self.currentlyPlayingUrl = url.absoluteString
            
            Task.detached(priority: .userInitiated) {
                let playerItem = AVPlayerItem(url: url)
                Task { @MainActor in
                    // Mount the view first so AVPC exists, then play (device needs the layer attached).
                    guard self.mediaLoadRequest == loadRequest, self.isShown else { return }
                    self.replacePlayerItem(with: playerItem)
                    self.setupRemoteControl()
                    self.isLoading = false
                    self.playVideo()
                }
            }
            
        }
        else if let url = nrLiveEvent.url {
            isStream = true
            player.automaticallyWaitsToMinimizeStalling = false
            self.currentlyPlayingUrl = url.absoluteString
            Task.detached(priority: .userInitiated) {
                let playerItem = await MainActor.run {
                    self.makePlayerItem(for: url)
                }
                Task { @MainActor in
                    guard self.mediaLoadRequest == loadRequest, self.isShown else { return }
                    self.replacePlayerItem(with: playerItem)
                    self.setupRemoteControl()
                    self.isLoading = false
                    self.playVideo()
                }
            }
        }
        
        Task {
            await setupNowPlayingInfo(artist: nrPost?.anyName, title: nrLiveEvent.title, mediaType: .anyVideo, thumbUrl: nrLiveEvent.thumbUrl, pfpUrl: nrPost?.contact.pictureUrl, isLive: !nrLiveEvent.streamHasEnded)
        }
    }
    
    // VIDEO URL
    @MainActor
    public func loadVideo(url: String, availableViewModes: [AnyPlayerViewMode] = [.fullscreen, .overlay, .audioOnlyBar], nrPost: NRPost? = nil, cachedFirstFrame: CachedFirstFrame? = nil) async {
        guard let url = URL(string: url) else { return }
        
        let loadRequest = UUID()
        mediaLoadRequest = loadRequest
        mediaSessionID = loadRequest
        pauseVideo()
        // View updates
        sendNotification(.stopPlayingVideo)
        self.nrPost = nrPost
        self.didFinishPlaying = false
        self.isLoading = true
        self.nrLiveEvent = nil
        self.aspect = 16/9 // reset
        self.availableViewModes = availableViewModes
        self.isStream = url.absoluteString.suffix(4) == "m3u8" || url.absoluteString.suffix(3) == "m4a" || url.absoluteString.suffix(3) == "mp3"
        self.currentlyPlayingUrl = url.absoluteString
        
        self.viewMode = availableViewModes.first ?? .fullscreen
        self.isShown = true
        
        
        // Avoid hangs, do rest here
        Task.detached(priority: .medium) {
            self.cachedFirstFrame = cachedFirstFrame
            
            if self.isStream {
                let playerItem = await MainActor.run {
                    self.makePlayerItem(for: url)
                }
                Task { @MainActor in
                    guard self.mediaLoadRequest == loadRequest, self.isShown else { return }
                    self.replacePlayerItem(with: playerItem)
                    self.setupRemoteControl()
                    self.isLoading = false
                    self.playVideo()
                }
            }
            else {
                
                if let cachedFirstFrame {
                    if let dimensions = cachedFirstFrame.dimensions {
                        Task { @MainActor in
                            self.aspect = dimensions.width / dimensions.height
                        }
                    }
                }
                
                if url.host?.contains("twimg.com") == true { // Add playback hack for twitter videos. Download first instead of stream
                    // Create a URLRequest with proper headers
                    var request = URLRequest(url: url)
                    request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15", forHTTPHeaderField: "User-Agent")
                    request.setValue("*/*", forHTTPHeaderField: "Accept")
                    request.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")
                    request.setValue("https://twitter.com", forHTTPHeaderField: "Origin")
                    request.setValue("https://twitter.com/", forHTTPHeaderField: "Referer")
                    
                    do {
                        let (data, response) = try await URLSession.shared.data(for: request)
                        
                        guard let httpResponse = response as? HTTPURLResponse,
                              httpResponse.statusCode == 200 else {
#if DEBUG
                                L.og.debug("Failed to fetch video: \(response)")
#endif
                            return
                        }
                        
                        // Create a temporary file to store the video data
                        let tempFile = TemporaryMediaFiles.shared.makeURL(extension: "mp4")
                        try data.write(to: tempFile)
                        
                        // Create AVPlayerItem from the local file
                        let playerItem = AVPlayerItem(url: tempFile)
                        
                        if cachedFirstFrame == nil {
                            let asset = AVAsset(url: tempFile)
                            if let track = asset.tracks(withMediaType: .video).first {
                                let size = track.naturalSize.applying(track.preferredTransform)
                                let dimensions = CGSize(width: abs(size.width), height: abs(size.height))
                                await MainActor.run {
                                    guard self.mediaLoadRequest == loadRequest else { return }
                                    self.aspect = dimensions.width / dimensions.height
                                }
                            }
                        }
                        
                        let adopted = await MainActor.run {
                            guard self.mediaLoadRequest == loadRequest, self.isShown else { return false }
                            self.replacePlayerItem(with: playerItem, temporaryFile: tempFile)
                            self.setupRemoteControl()
                            self.isLoading = false
                            self.playVideo()
                            return true
                        }
                        if !adopted {
                            try? FileManager.default.removeItem(at: tempFile)
                        }
                    } catch {
#if DEBUG
                        L.og.debug("Error loading video: \(error)")
#endif
                        Task { @MainActor in
                            guard self.mediaLoadRequest == loadRequest else { return }
                            self.isLoading = false
                        }
                    }
                }
                else { // Normal video stream
                    let asset = AVAsset(url: url)
                    if cachedFirstFrame == nil {
                        guard let track = asset.tracks(withMediaType: .video).first else { return }
                        let size = track.naturalSize.applying(track.preferredTransform)
                        let dimensions = CGSize(width: abs(size.width), height: abs(size.height))
                        Task { @MainActor in
                            self.aspect = dimensions.width / dimensions.height
                        }
                    }
                    let playerItem = await AVPlayerItem(asset: asset)
                    Task { @MainActor in
                        guard self.mediaLoadRequest == loadRequest, self.isShown else { return }
                        self.replacePlayerItem(with: playerItem)
                        self.setupRemoteControl()
                        self.isLoading = false
                        self.playVideo()
                    }
                }
            }
        }
        
        Task {
            await setupNowPlayingInfo(artist: nrPost?.anyName, mediaType: .anyVideo, duration: cachedFirstFrame?.duration?.seconds, pfpUrl: nrPost?.contact.pictureUrl, thumb: cachedFirstFrame?.uiImage )
        }
    }

    @MainActor
    private func makePlayerItem(for url: URL) -> AVPlayerItem {
        guard CompatibleHLSResourceLoader.canLoad(url) else {
            hlsResourceLoaderDelegate = nil
            return AVPlayerItem(url: url)
        }

        let resourceLoaderDelegate = CompatibleHLSResourceLoader()
        hlsResourceLoaderDelegate = resourceLoaderDelegate
        let asset = AVURLAsset(url: resourceLoaderDelegate.interceptedURL(for: url))
        asset.resourceLoader.setDelegate(resourceLoaderDelegate, queue: resourceLoaderDelegate.queue)
        return AVPlayerItem(asset: asset)
    }
    
    func setupRemoteControl() {
        let commandCenter = MPRemoteCommandCenter.shared()
        
       
        commandCenter.togglePlayPauseCommand.isEnabled = true
        commandCenter.playCommand.isEnabled = true
        commandCenter.pauseCommand.isEnabled = true
        commandCenter.nextTrackCommand.isEnabled = false
        commandCenter.previousTrackCommand.isEnabled = false
        commandCenter.changePlaybackRateCommand.isEnabled = false
        commandCenter.skipForwardCommand.isEnabled = false
        commandCenter.skipBackwardCommand.isEnabled = false
        commandCenter.ratingCommand.isEnabled = false
        commandCenter.likeCommand.isEnabled = false
        commandCenter.dislikeCommand.isEnabled = false
        commandCenter.bookmarkCommand.isEnabled = false
        commandCenter.changeRepeatModeCommand.isEnabled = false
        commandCenter.changeShuffleModeCommand.isEnabled = false
        
        commandCenter.playCommand.removeTarget(nil)
        commandCenter.pauseCommand.removeTarget(nil)
        commandCenter.togglePlayPauseCommand.removeTarget(nil)


        commandCenter.playCommand.addTarget { (_) -> MPRemoteCommandHandlerStatus in
            self.isPlaying = true
            return .success
        }
        

        commandCenter.pauseCommand.addTarget { (_) -> MPRemoteCommandHandlerStatus in
            self.isPlaying = false
            return .success
        }
        
        commandCenter.togglePlayPauseCommand.addTarget { (_) -> MPRemoteCommandHandlerStatus in
            self.isPlaying = !self.isPlaying
            return .success
        }
      }
    
    func setupNowPlayingInfo(artist: String? = nil, title: String? = nil, mediaType: MPMediaType = .anyVideo, duration: TimeInterval? = nil, thumbUrl: URL? = nil, pfpUrl: URL? = nil, thumb: UIImage? = nil, isLive: Bool = false) async {
            
  
            
        var nowPlayingInfo: [String: Any] = [
            MPMediaItemPropertyMediaType: NSNumber(value: mediaType.rawValue),
            MPNowPlayingInfoPropertyIsLiveStream: NSNumber(value: isLive),
        ]
        
        if let artist {
            nowPlayingInfo[MPMediaItemPropertyArtist] = artist
        }
        
        if let title {
            nowPlayingInfo[MPMediaItemPropertyTitle] = title
        }
        
        if let duration {
            nowPlayingInfo[MPMediaItemPropertyPlaybackDuration] = duration
        }
        
        if let thumb {
            let mediaArtwork = MPMediaItemArtwork(boundsSize: thumb.size) { (size: CGSize) -> UIImage in
                return thumb
            }
            nowPlayingInfo[MPMediaItemPropertyArtwork] = mediaArtwork
        }
        
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nowPlayingInfo
            
        if thumb == nil {
            if let thumbUrl, let thumbUIImage: UIImage = await getNowPlayingThumb(thumbUrl, usePFPpipeline: false) {
                let mediaArtwork = MPMediaItemArtwork(boundsSize: thumbUIImage.size) { (size: CGSize) -> UIImage in
                    return thumbUIImage
                }
                nowPlayingInfo[MPMediaItemPropertyArtwork] = mediaArtwork
                MPNowPlayingInfoCenter.default().nowPlayingInfo = nowPlayingInfo
            }
            else if let pfpUrl, let thumbUIImage: UIImage = await getNowPlayingThumb(pfpUrl, usePFPpipeline: true) {
                let mediaArtwork = MPMediaItemArtwork(boundsSize: thumbUIImage.size) { (size: CGSize) -> UIImage in
                    return thumbUIImage
                }
                nowPlayingInfo[MPMediaItemPropertyArtwork] = mediaArtwork
                MPNowPlayingInfoCenter.default().nowPlayingInfo = nowPlayingInfo
            }
        }
    }
    
    @MainActor
    public func toggleViewMode() {
        let viewModes = viewMode == .audioOnlyBar ? availableViewModes : availableViewModes.filter({ $0 != .audioOnlyBar }) // never include audio bar in rotation
        if let index = viewModes.firstIndex(of: viewMode) {
            let nextIndex = (index + 1) % viewModes.count
            viewMode = viewModes[nextIndex]
            
            if viewMode == .detailstream {
                LiveKitVoiceSession.shared.objectWillChange.send() // Force update
            }
        }
    }
    
    /// Prefer native system PiP on Mac; custom `.overlay` everywhere else (and as Mac fallback).
    @MainActor
    public func enterPictureInPicture() {
        if IS_CATALYST {
            let started = startNativePictureInPictureHandler?() ?? false
            if started {
                return
            }
#if DEBUG
            L.og.debug("Native PiP start unavailable — falling back to overlay")
#endif
        }
        guard availableViewModes.contains(.overlay) else { return }
        withAnimation {
            viewMode = .overlay
        }
    }
    
    @MainActor
    func playVideo() {
        cancelPendingPlayback()
        let request = UUID()
        playbackRequest = request
        let item = player.currentItem
        let shouldRestartFromBeginning = didFinishPlaying || isAtEndOfCurrentItem
        didFinishPlaying = false
        isPlaying = true
        playbackTask = Task { @MainActor [weak self] in
            do {
                try await AudioSessionController.shared.prepare(.playback, owner: request)
                try Task.checkCancellation()
                guard let self, self.playbackRequest == request,
                      self.isPlaying, self.player.currentItem === item else { return }
                self.playbackSessionReady = true
                self.playbackTask = nil
                UIApplication.shared.beginReceivingRemoteControlEvents()
                UIApplication.shared.isIdleTimerDisabled = true
                if shouldRestartFromBeginning {
                    self.player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero, completionHandler: { _ in })
                }
#if DEBUG
                self.playbackDebugLog("audio session ready; applying playback intent")
#endif
                if self.isStream {
                    self.player.automaticallyWaitsToMinimizeStalling = false
                    self.player.playImmediately(atRate: 1.0)
                } else {
                    self.player.automaticallyWaitsToMinimizeStalling = true
                    self.player.play()
                }
#if os(macOS)
                MPNowPlayingInfoCenter.default().playbackState = .playing
#endif
            } catch {
                guard let self, self.playbackRequest == request else { return }
                self.playbackTask = nil
                self.playbackRequest = nil
                self.isPlaying = false
                if !(error is CancellationError) {
                    L.og.error("Failed to activate video audio: \(error.localizedDescription)")
                }
            }
        }
    }

    private var isAtEndOfCurrentItem: Bool {
        guard let duration = player.currentItem?.duration.seconds, duration.isFinite, duration > 0 else { return false }
        let currentTime = player.currentTime().seconds
        guard currentTime.isFinite else { return false }
        return currentTime >= duration - 0.05
    }
    
    @MainActor
    private func cancelPendingPlayback() {
        playbackTask?.cancel()
        playbackTask = nil
        playbackSessionReady = false
        if let playbackRequest {
            AudioSessionController.shared.abandon(owner: playbackRequest)
        }
        playbackRequest = nil
    }

    @MainActor
    func pauseVideo() {
        cancelPendingPlayback()
#if DEBUG
        playbackDebugLog("pause() requested")
#endif
        isPlaying = false
        player.pause()
#if os(macOS)
        MPNowPlayingInfoCenter.default().playbackState = .paused
#endif
    }
    
    @MainActor
    func seekForward() {
        let currentTime = player.currentTime()
        let newTime = CMTimeAdd(currentTime, CMTimeMake(value: 10, timescale: 1))
        player.seek(to: newTime)
    }
        
    @MainActor
    func seekBackward() {
        let currentTime = player.currentTime()
        let newTime = CMTimeSubtract(currentTime, CMTimeMake(value: 10, timescale: 1))
        let clampedTime = CMTimeClampToRange(newTime, range: CMTimeRange(start: .zero, duration: player.currentItem?.duration ?? CMTime.indefinite))
        player.seek(to: clampedTime)
        didFinishPlaying = false
    }
    
    @MainActor
    func replay() {
        didFinishPlaying = false
        player.seek(to: .zero)
        self.playVideo()
        self.setupRemoteControl()
    }
    
    @MainActor
    public func close() {
        // Drop intent before pausing. Live HLS often stays at a non-zero rate, and the rate
        // observer would otherwise mark the player as playing again.
        isPlaying = false
        isShown = false
        isLoading = false
        mediaLoadRequest = nil
        cancelPendingPlayback()
        streamWindowSession = nil
        mediaSessionID = UUID()
#if DEBUG
        playbackDebugLog("close()")
#endif
        preferRestoreAfterPictureInPictureStop = false
        stopNativePictureInPictureHandler?()
        isNativePictureInPictureActive = false
        
        if let currentlyPlayingUrl {
            sendNotification(.didEndPIP, (currentlyPlayingUrl, self.cachedFirstFrame))
        }
        
        self.player.pause()
        
        // Clean up properties
        self.currentlyPlayingUrl = nil
        self.nrLiveEvent = nil
        self.nrPost = nil
        self.aspect = 16/9 // reset
        self.didFinishPlaying = false

#if targetEnvironment(macCatalyst)
        // Catalyst draws with its own AVPlayerLayer, and live HLS keeps outputting audio
        // until the item is removed. Waiting on AVPlayerViewController here leaves the audio up.
        replacePlayerItem(with: nil)
#endif
        
        // On iOS, give AVPlayerViewController a moment to tear down before dropping the item.
        // Skip if a new stream was opened in the meantime.
        Task {
            try? await Task.sleep(nanoseconds: 100_000_000) // 0.1 seconds
            await MainActor.run {
                guard !self.isShown else { return }
                self.replacePlayerItem(with: nil)
            }
        }
        
#if os(macOS)
        MPNowPlayingInfoCenter.default().playbackState = .stopped
#endif
        // Restore normal idle behavior
        UIApplication.shared.isIdleTimerDisabled = false
    }

#if DEBUG
    private func setupPlaybackDebugging() {
        player.publisher(for: \.currentItem, options: [.initial, .new])
            .receive(on: DispatchQueue.main)
            .sink { [weak self] item in
                guard let self else { return }
                self.playbackItemDebugCancellables.removeAll()
                guard let item else {
                    self.playbackDebugLog("currentItem=nil")
                    return
                }

                self.playbackDebugLog("currentItem attached status=\(self.debugItemStatus(item.status))")
                item.publisher(for: \.status, options: [.initial, .new])
                    .receive(on: DispatchQueue.main)
                    .sink { [weak self, weak item] status in
                        guard let self else { return }
                        let error = item?.error?.localizedDescription ?? "none"
                        self.playbackDebugLog("itemStatus=\(self.debugItemStatus(status)) error=\(error)")
                    }
                    .store(in: &self.playbackItemDebugCancellables)

                NotificationCenter.default.publisher(for: .AVPlayerItemPlaybackStalled, object: item)
                    .receive(on: DispatchQueue.main)
                    .sink { [weak self] _ in self?.playbackDebugLog("playback stalled") }
                    .store(in: &self.playbackItemDebugCancellables)

                NotificationCenter.default.publisher(for: .AVPlayerItemFailedToPlayToEndTime, object: item)
                    .receive(on: DispatchQueue.main)
                    .sink { [weak self] notification in
                        let error = notification.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
                        self?.playbackDebugLog("failed to play: \(error?.localizedDescription ?? "unknown error")")
                    }
                    .store(in: &self.playbackItemDebugCancellables)

                NotificationCenter.default.publisher(for: .AVPlayerItemNewAccessLogEntry, object: item)
                    .receive(on: DispatchQueue.main)
                    .sink { [weak self, weak item] _ in
                        guard let event = item?.accessLog()?.events.last else { return }
                        self?.playbackDebugLog("accessLog bitrate=\(Int(event.observedBitrate)) indicated=\(Int(event.indicatedBitrate)) stalls=\(event.numberOfStalls) transfer=\(String(format: "%.2f", event.transferDuration))s")
                    }
                    .store(in: &self.playbackItemDebugCancellables)
            }
            .store(in: &cancellables)

        player.publisher(for: \.reasonForWaitingToPlay, options: [.initial, .new])
            .receive(on: DispatchQueue.main)
            .sink { [weak self] reason in
                self?.playbackDebugLog("waitingReason=\(reason?.rawValue ?? "none")")
            }
            .store(in: &cancellables)
    }

    private func playbackDebugLog(_ message: String) {
        let elapsed = Date().timeIntervalSince(playbackDebugStartedAt)
        L.og.debug("🎬 Player +\(String(format: "%.3f", elapsed))s \(message)")
    }

    private func debugItemStatus(_ status: AVPlayerItem.Status?) -> String {
        switch status {
        case .unknown: "unknown"
        case .readyToPlay: "readyToPlay"
        case .failed: "failed"
        case nil: "nil"
        @unknown default: "unknown-future"
        }
    }

    private func debugPlayerStatus(_ status: AVPlayer.Status) -> String {
        switch status {
        case .unknown: "unknown"
        case .readyToPlay: "readyToPlay"
        case .failed: "failed"
        @unknown default: "unknown-future"
        }
    }

    private func debugTimeControlStatus(_ status: AVPlayer.TimeControlStatus) -> String {
        switch status {
        case .paused: "paused"
        case .waitingToPlayAtSpecifiedRate: "waiting"
        case .playing: "playing"
        @unknown default: "unknown-future"
        }
    }
#endif
    
    public var downloadTask: ImageTask? // "Save to library" task
    public var nowPlayingThumbTask: ImageTask?
    
//    private var task: AsyncImageTask?
    
    public func getNowPlayingThumb(_ url: URL, usePFPpipeline: Bool = false) async -> UIImage? {
        if SettingsStore.shared.lowDataMode || url.absoluteString.prefix(7) == "http://" { return nil }
  
        self.nowPlayingThumbTask = usePFPpipeline
            ? ImageProcessing.shared.pfp.imageTask(with: pfpImageRequestFor(url))
            : ImageProcessing.shared.content.imageTask(with: makeImageRequest(url, label: "getNowPlayingThumb"))
        
        guard let task = self.nowPlayingThumbTask else {
            return nil
        }
        
        do {
            let response = try await task.response
            if response.container.type == .gif {
                return nil
            }
            else {
                return response.image
            }
        }
        catch {
           return nil
        }
    }
    
    @Published var downloadProgress: Int = 0
    
    // Needed for "Save to library"
    @MainActor
    public func downloadVideo() async -> AVAsset? {
        guard let currentlyPlayingUrl, let videoUrl = URL(string: currentlyPlayingUrl) else { return nil }
        let session = mediaSessionID
        self.downloadTask = ImageProcessing.shared.video.imageTask(with: videoUrl)
        
        guard let downloadTask = self.downloadTask else { return nil }
        
        for await progress in downloadTask.progress {
            Task { @MainActor in
                guard self.mediaSessionID == session else { return }
                let progress = Int(ceil(progress.fraction * 100))
                if progress != 100 { // don't show 100, because at 100 still needs a few seconds to save to library
                    self.downloadProgress = progress
                }
            }
        }
        
        if let response = try? await downloadTask.response {
            if let type = response.container.type, type.isVideo, let asset = response.container.userInfo[.videoAssetKey] as? AVAsset {
                return asset
            }
            else {
                return nil
            }
        }
        
        return nil
    }
    
    @MainActor
    private func replacePlayerItem(with item: AVPlayerItem?, temporaryFile: URL? = nil) {
        let previousFile = temporaryPlaybackFile
        player.replaceCurrentItem(with: item)
        temporaryPlaybackFile = temporaryFile
        if let previousFile, previousFile != temporaryFile {
            Task.detached(priority: .utility) {
                try? FileManager.default.removeItem(at: previousFile)
            }
        }
    }

    deinit {
        if let file = temporaryPlaybackFile {
            Task.detached(priority: .utility) {
                try? FileManager.default.removeItem(at: file)
            }
        }
        // Cancel all Combine cancellables first
        cancellables.forEach { $0.cancel() }
        cancellables.removeAll()
        
        // Clean up player and its item to avoid KVO issues
        player.pause()
        player.replaceCurrentItem(with: nil)
        
        // Cancel any ongoing tasks
        downloadTask?.cancel()
        nowPlayingThumbTask?.cancel()
        
        // Clean up remote control
        let commandCenter = MPRemoteCommandCenter.shared()
        commandCenter.playCommand.removeTarget(nil)
        commandCenter.pauseCommand.removeTarget(nil)
        commandCenter.togglePlayPauseCommand.removeTarget(nil)
    }
}

enum AnyPlayerViewMode {
    case overlay
    case detailstream
    case fullscreen
    case audioOnlyBar
}

/// Makes malformed or unsupported LL-HLS output consumable by AVPlayer by
/// exposing complete segments as standard HLS. Standard HLS playlists pass
/// through unchanged, apart from URL interception.
private final class CompatibleHLSResourceLoader: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    static let interceptedPlainScheme = "nostur-hls-http"
    static let interceptedSecureScheme = "nostur-hls-https"
    let queue = DispatchQueue(label: "com.nostur.compatible-hls-loader", qos: .userInitiated)

    static func canLoad(_ url: URL) -> Bool {
        url.pathExtension.lowercased() == "m3u8"
            && (url.scheme == "http" || url.scheme == "https")
    }

    func interceptedURL(for url: URL) -> URL {
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        components.scheme = url.scheme == "http"
            ? Self.interceptedPlainScheme
            : Self.interceptedSecureScheme
        return components.url!
    }

    private func originURL(for url: URL) -> URL? {
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        switch url.scheme {
        case Self.interceptedSecureScheme:
            components?.scheme = "https"
        case Self.interceptedPlainScheme:
            components?.scheme = "http"
        default:
            return nil
        }
        return components?.url
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest
    ) -> Bool {
        guard let interceptedURL = loadingRequest.request.url,
              let originURL = originURL(for: interceptedURL) else {
            return false
        }

        // AVFoundation permits custom-scheme HLS playlists, but media segments
        // must be redirected back to HTTP(S). Returning their bytes directly
        // fails with CoreMedia -12881 ("custom url not redirect").
        guard originURL.pathExtension.lowercased() == "m3u8" else {
            loadingRequest.redirect = URLRequest(url: originURL)
            loadingRequest.response = HTTPURLResponse(
                url: interceptedURL,
                statusCode: 302,
                httpVersion: "HTTP/1.1",
                headerFields: ["Location": originURL.absoluteString]
            )
            loadingRequest.finishLoading()
            return true
        }

        var request = URLRequest(url: originURL)
        if let dataRequest = loadingRequest.dataRequest {
            let offset = max(dataRequest.currentOffset, dataRequest.requestedOffset)
            let end = offset + Int64(dataRequest.requestedLength) - 1
            request.setValue("bytes=\(offset)-\(end)", forHTTPHeaderField: "Range")
        }

        URLSession.shared.dataTask(with: request) { data, response, error in
            if let error {
                loadingRequest.finishLoading(with: error)
                return
            }
            guard let data, let response else {
                loadingRequest.finishLoading(with: URLError(.badServerResponse))
                return
            }

            var responseData = data
            if let playlist = String(data: data, encoding: .utf8) {
                responseData = Self.correctedPlaylist(playlist).data(using: .utf8) ?? data
            }

            if let contentInformation = loadingRequest.contentInformationRequest {
                contentInformation.contentType = response.mimeType
                    .flatMap { UTType(mimeType: $0)?.identifier }
                contentInformation.contentLength = Int64(responseData.count)
                contentInformation.isByteRangeAccessSupported = true
            }
            loadingRequest.dataRequest?.respond(with: responseData)
            loadingRequest.finishLoading()
        }.resume()
        return true
    }

    static func correctedPlaylist(_ playlist: String) -> String {
        let lowLatencyPrefixes = [
            "#EXT-X-PART-INF:",
            "#EXT-X-SERVER-CONTROL:",
            "#EXT-X-PART:",
            "#EXT-X-PRELOAD-HINT:",
            "#EXT-X-RENDITION-REPORT:"
        ]
        let corrected = playlist
            .split(separator: "\n", omittingEmptySubsequences: false)
            .filter { line in
                !lowLatencyPrefixes.contains { line.hasPrefix($0) }
            }
            .joined(separator: "\n")

        // Absolute child-playlist and segment URLs must keep going through this
        // loader; relative URLs automatically inherit the intercepted scheme.
        return corrected
            .replacingOccurrences(of: "https://", with: "\(interceptedSecureScheme)://")
            .replacingOccurrences(of: "http://", with: "\(interceptedPlainScheme)://")
    }
}
