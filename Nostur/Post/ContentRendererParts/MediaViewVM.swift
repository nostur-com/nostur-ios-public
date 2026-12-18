//
//  MediaViewVM.swift
//  Nostur
//
//  Created by Fabian Lachman on 11/03/2025.
//

import SwiftUI
import NukeUI
import Nuke

@MainActor
class MediaViewVM: ObservableObject {
    private static let progressStep = 5
    private static let minimumProgressUpdateInterval: TimeInterval = 0.1

    @Published var state: MediaViewState = .initial
    private var task: ImageTask?
    
    @discardableResult
    public func load(
        _ url: URL,
        forceLoad: Bool = false,
        loadAnyway: Bool = false,
        generateIMeta: Bool = false,
        usePFPpipeline: Bool = false,
        targetSize: CGSize? = nil,
        cropToTarget: Bool = false,
        fullResolution: Bool = false,
        preserveCurrentImage: Bool = false,
        blossomAuthorPubkey: String? = nil,
        fallbackURLs: [URL] = [],
        encryptedFile: FileMessageInfo? = nil,
        encryptedFileCacheId: String? = nil,
        reportFailure: Bool = true
    ) async -> Bool {
        // Start discovery alongside the normal retry. If the original server is back,
        // it still wins without waiting for the author's kind-10063 response.
        let blossomCandidatesTask: Task<[URL], Never>? = if encryptedFile == nil, let blossomAuthorPubkey,
                                                               BlossomMediaRecovery.hash(from: url) != nil {
            Task {
                await BlossomMediaRecovery.candidateURLs(
                    originalURL: url,
                    authorPubkey: blossomAuthorPubkey
                )
            }
        }
        else {
            nil
        }

        if SettingsStore.shared.lowDataMode && !forceLoad {
            Task { @MainActor in
                state = .lowDataMode
            }
            return false
        }
        
        if url.absoluteString.prefix(7) == "http://" && !forceLoad {
            Task { @MainActor in
                state = .httpBlocked
            }
            return false
        }

        let loadURL: URL
        if let encryptedFile {
            do {
                loadURL = try await DMFileCache.shared.previewURL(
                    fileInfo: encryptedFile,
                    conversationId: encryptedFileCacheId ?? encryptedFile.originalHash ?? url.absoluteString
                )
            }
            catch {
                if reportFailure {
                    await MainActor.run {
                        state = .error("Failed to decrypt image")
                    }
                }
                return false
            }
        }
        else {
            loadURL = url
        }
        
        let request = makeImageRequest(
            loadURL,
            label: "MediaViewVM.load",
            overrideLowDataMode: forceLoad,
            targetSize: targetSize,
            contentMode: cropToTarget ? .aspectFill : .aspectFit,
            crop: cropToTarget,
            fullResolution: fullResolution
        )
        let pipeline = if url.scheme == "blossom" {
            ImageProcessing.shared.blossom
        }
        else if usePFPpipeline {
            ImageProcessing.shared.pfp
        }
        else if loadAnyway {
            ImageProcessing.shared.contentLoadAnyway
        }
        else {
            ImageProcessing.shared.content
        }
        self.task = pipeline.imageTask(with: usePFPpipeline ? pfpImageRequestFor(loadURL) : request)

        guard let task = self.task else {
            guard !preserveCurrentImage else { return false }
            if reportFailure {
                await MainActor.run {
                    state = .error("Failed to load image")
                }
            }
            return false
        }
        
        let initialProgress = await MainActor.run {
            if preserveCurrentImage {
                return 0
            }

            // resume from paused?
            let progress = if case .paused(let progress) = state { progress }
            else { 0 } // resume from 0
            state = .loading(progress)
            return progress
        }

        if !preserveCurrentImage {
            var lastPublishedProgress = initialProgress
            var lastProgressUpdateTime = -Double.infinity

            for await progress in task.progress {
                guard progress.fraction.isFinite else { continue }
                let fraction = min(max(progress.fraction, 0), 1)
                let rawProgress = Int(ceil(fraction * 100))
                let steppedProgress = min(
                    95,
                    (rawProgress / Self.progressStep) * Self.progressStep
                )

                guard steppedProgress >= lastPublishedProgress + Self.progressStep
                else { continue }

                let now = ProcessInfo.processInfo.systemUptime
                guard now - lastProgressUpdateTime >= Self.minimumProgressUpdateInterval
                else { continue }

                let didPublish = await MainActor.run {
                    guard case .loading(let currentProgress) = state,
                          steppedProgress > currentProgress
                    else { return false }

                    state = .loading(steppedProgress)
                    return true
                }

                if didPublish {
                    lastPublishedProgress = steppedProgress
                    lastProgressUpdateTime = now
                }
            }
        }
    
        do {
            let response = try await task.response
            if generateIMeta, encryptedFile == nil {
                Task { @MainActor in
                    let metadata = await PreviewMediaMetadata.image(url: loadURL, response: response, pipeline: pipeline)
                    sendNotification(.iMetaInfoForUrl, (url.absoluteString, metadata))
                }
            }
            let animationPolicy: ProfileImageSafety.Policy = loadAnyway && !usePFPpipeline ? .postLoadAnyway : .post
            // WebP: After the resize processor runs, Nuke reports type as PNG, not WebP.
            // Detect WebP by URL extension instead, then fetch raw bytes from the data cache.
            if loadURL.pathExtension.lowercased() == "webp" {
                var rawRequest = ImageRequest(url: loadURL)
                rawRequest.userInfo[.imageIdKey] = request.userInfo[.imageIdKey]
                let cachePipeline = loadURL.scheme == "blossom" ? pipeline : ImageProcessing.shared.content
                let cacheKey = cachePipeline.cache.makeDataCacheKey(for: rawRequest)
                let rawData = cachePipeline.configuration.dataCache?.cachedData(for: cacheKey)
                    ?? response.container.data
                if let rawData,
                   isAnimatedWebPData(rawData),
                   ProfileImageSafety.isSafeAnimatedImage(rawData, policy: animationPolicy) {
                    Task { @MainActor in
                        state = .gif(GifInfo(gifData: rawData, realDimensions: response.container.sourceDimensions))
                    }
                    return true
                }
            }
            if response.container.type == .gif,
               let gifData = response.container.data,
               ProfileImageSafety.isSafeAnimatedImage(gifData, policy: animationPolicy) {
                Task { @MainActor in
                    // Can't use withAnimation. Bug keeps sometimes stuck at loading %0
//                    withAnimation(.smooth(duration: 0.15)) {
                      state = .gif(GifInfo(gifData: gifData, realDimensions: response.container.sourceDimensions))
//                    }
                }
            }
            else {
                Task { @MainActor in
                    // Can't use withAnimation. Bug keeps sometimes stuck at loading %0
//                    withAnimation(.smooth(duration: 0.15)) {
                        state = .image(ImageInfo(uiImage: response.image, realDimensions: response.container.sourceDimensions))
#if NOSTUR_PERF
                        FeedBenchmark.shared.decodedImage(loadURL)
#endif
//                    }
                }
            }
            return true
        }
        catch {
            guard !preserveCurrentImage else { return false }
            if url.scheme == "blossom" {
                if reportFailure, case .loading = state { state = .error("Failed to load image") }
                return false
            }

            // A filename extension is only a hint. Use the failed download's
            // response to recognize webpages without another network request.
            if encryptedFile == nil, !usePFPpipeline, Self.isWebpageResponse(error) {
                guard !Task.isCancelled else { return false }
                if case .paused = state { return false }
                if reportFailure { state = .webpage }
                return false
            }

            // Explain local decoding and size errors directly instead of
            // presenting them as failed mirror searches.
            if let failureState = Self.sizeFailureState(for: error, loadAnyway: loadAnyway, usePFPpipeline: usePFPpipeline) {
                if reportFailure, case .loading = state {
                    state = failureState
                }
                return false
            }

            guard !Task.isCancelled else { return false }
            if case .paused = state { return false }

            var attemptedURLs: Set<URL> = [url]
            var triedCandidates: [URL] = []
            // NIP-92 fallbacks are complete file URLs and do not require a
            // Blossom filename hash or an author's server list.
            let declaredCandidates = encryptedFile == nil ? fallbackURLs : []
            for candidateSource in 0..<2 {
                let candidates = candidateSource == 0 ? declaredCandidates : await blossomCandidatesTask?.value ?? []
                for candidateURL in candidates {
                    guard !Task.isCancelled else { return false }
                    if case .paused = state { return false }
                    guard ["https", "http"].contains(candidateURL.scheme?.lowercased() ?? ""),
                          let host = candidateURL.host, !host.isEmpty,
                          candidateURL.scheme?.lowercased() != "http" || forceLoad,
                          attemptedURLs.insert(candidateURL).inserted
                    else { continue }
                    triedCandidates.append(candidateURL)
                    if await load(
                        candidateURL,
                        forceLoad: forceLoad,
                        loadAnyway: loadAnyway,
                        generateIMeta: generateIMeta,
                        usePFPpipeline: usePFPpipeline,
                        targetSize: targetSize,
                        cropToTarget: cropToTarget,
                        fullResolution: fullResolution,
                        preserveCurrentImage: false,
                        reportFailure: false
                    ) {
                        return true
                    }
                }
            }

            guard reportFailure else { return false }

            let finalFailureState: MediaViewState
            if blossomCandidatesTask != nil || !declaredCandidates.isEmpty {
                let mirrorCount = Self.mirrorCount(in: triedCandidates)
                if mirrorCount == 0 {
                    finalFailureState = .error("Failed to load image (no mirrors found)")
                }
                else {
                    let mirrorLabel = mirrorCount == 1 ? "mirror" : "mirrors"
                    finalFailureState = .error("Failed to load image (tried \(mirrorCount) more \(mirrorLabel))")
                }
            }
            else {
                finalFailureState = .error("Failed to load image")
            }

            await MainActor.run {
                // Paused is not error
                if case .paused(_) = state { return }
                state = finalFailureState
            }
            return false
        }
    }

    private static func mirrorCount(in candidateURLs: [URL]) -> Int {
        Set(candidateURLs.map { url in
            var components = URLComponents()
            components.scheme = url.scheme
            components.host = url.host
            components.port = url.port
            return components.string ?? url.host ?? url.absoluteString
        }).count
    }

    static func isWebpageResponse(_ error: Swift.Error) -> Bool {
        guard let error = error as? ImagePipeline.Error else { return false }
        let context: ImageDecodingContext
        switch error {
        case .decodingFailed(_, let failedContext, _), .decoderNotRegistered(let failedContext):
            context = failedContext
        default:
            return false
        }
        let mimeType = context.urlResponse?.mimeType?.lowercased()
        if mimeType == "text/html" || mimeType == "application/xhtml+xml" {
            return true
        }
        // Some servers omit or mislabel Content-Type. Inspect only a small
        // prefix, and require an HTML document marker rather than arbitrary text.
        let prefix = String(decoding: context.data.prefix(1024), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{feff}")))
            .lowercased()
        return prefix.hasPrefix("<!doctype html") || prefix.hasPrefix("<html")
    }

    static func sizeFailureState(for error: Swift.Error, loadAnyway: Bool, usePFPpipeline: Bool = false) -> MediaViewState? {
        if error is LimitedDataLoader.Error {
            return loadAnyway || usePFPpipeline ? .mediaExceedsSafetyLimit : .imageTooLarge
        }
        if let pipelineError = error as? ImagePipeline.Error {
            if let loadingError = pipelineError.dataLoadingError {
                return sizeFailureState(for: loadingError, loadAnyway: loadAnyway, usePFPpipeline: usePFPpipeline)
            }
            if case .decodingFailed(_, _, let decodingError) = pipelineError {
                return sizeFailureState(for: decodingError, loadAnyway: loadAnyway, usePFPpipeline: usePFPpipeline)
            }
        }
        if let decodingError = error as? LimitedImageDecoder.Error {
            switch decodingError {
            case .animationTooLarge:
                return loadAnyway || usePFPpipeline ? .animationExceedsSafetyLimit : .animationTooLarge
            case .unsafeImageDimensions:
                return .mediaExceedsSafetyLimit
            case .unreadableImage:
                return .error(String(localized: "Could not read image."))
            }
        }
        return nil
    }
    
    @MainActor
    public func pause(_ atProgress: Int = 0) {
        task?.cancel()
        if case .loading(_) = state { // only if loading, could be already finished so don't reset to paused
            state = .paused(atProgress)
        }
    }
    
    deinit {
        task?.cancel()
        task = nil
    }
}

enum MediaViewState: Equatable {
    case webpage
    case initial
    case lowDataMode
    case loading(Int) // Progress percentage
    case paused(Int)
    case httpBlocked
    case dontAutoLoad
    case image(ImageInfo)
    case gif(GifInfo) // TODO: handle  if !dim.isScreenshot
    case imageTooLarge
    case animationTooLarge
    case animationExceedsSafetyLimit
    case mediaExceedsSafetyLimit
    case error(String) // error message
}

struct ImageInfo: Equatable {
    let id = UUID()
    let uiImage: UIImage
    let realDimensions: CGSize

    /// Compare source pixels, not UIImage points or the unzoomed display frame.
    var needsFullResolution: Bool {
        var pixels = uiImage.cgImage.map { CGSize(width: $0.width, height: $0.height) }
            ?? CGSize(width: uiImage.size.width * uiImage.scale, height: uiImage.size.height * uiImage.scale)
        switch uiImage.imageOrientation {
        case .left, .leftMirrored, .right, .rightMirrored:
            pixels = CGSize(width: pixels.height, height: pixels.width)
        default:
            break
        }
        return pixels.width + 1 < realDimensions.width || pixels.height + 1 < realDimensions.height
    }
}

struct GifInfo: Equatable {
    let id = UUID()
    let gifData: Data
    let realDimensions: CGSize
}

// Need context
// Are we in screenshot? to disable gif animation
// Full width needed here or not?


#Preview("PNG") {
    VStack {
        let galleryItem = GalleryItem(url: URL(string: "https://m.primal.net/Pbct.jpg")!)
        
        MediaContentView(
            galleryItem: galleryItem,
            availableWidth: 360
        )
        .border(Color.blue)
        .frame(width: 360, height: 360)
        
        
        MediaContentView(
            galleryItem: galleryItem,
            availableWidth: 360,
            contentMode: .fill
        )
        .border(Color.blue)
        .frame(width: 360, height: 160)
        
        Button("Clear cache") {
            ImageProcessing.shared.content.cache.removeAll()
        }
    }
}

#Preview("GM") {
    VStack {
        let galleryItem = GalleryItem(url: URL(string: "https://m.primal.net/Pbct.jpg")!, dimensions: CGSize(
            width: 1024,
            height: 768
        ))
        
        MediaContentView(
            galleryItem: galleryItem,
            availableWidth: 381,
            contentMode: .fit
        )
        .border(Color.blue)
        //             .clipped()
        .frame(width: 381, height: 600)
        //             .clipped()
        
        
        .overlay(alignment: .bottom) {
            Text("360x660")
                .foregroundColor(.white)
                .background(Color.blue)
        }
        
        
        
        
        Button("Clear cache") {
            ImageProcessing.shared.content.cache.removeAll()
        }
    }
}


#Preview("Good night") {
    VStack {
        let galleryItem = GalleryItem(url: URL(string: "https://i.nostr.build/3ZAA1HdMP7doa8nv.jpg")!, dimensions: CGSize(
            width: 1776,
            height: 1184
        ))
        
        MediaContentView(
            galleryItem: galleryItem,
            availableWidth: 360,
            contentMode: .fit
        )
        .border(Color.blue)
        //             .clipped()
        .frame(width: 360, height: 5000)
        //             .clipped()
        
        
        .overlay(alignment: .bottom) {
            Text("360x5000")
                .foregroundColor(.white)
                .background(Color.blue)
        }
        
        
        
        
        Button("Clear cache") {
            ImageProcessing.shared.content.cache.removeAll()
        }
    }
}


#Preview("GIF") {
    VStack {
        let galleryItem = GalleryItem(url: URL(string: "https://media.tenor.com/8ZwnfDCNcUoAAAAC/doctor-dr.gif")!)
        
        MediaContentView(
            galleryItem: galleryItem,
            availableWidth: 360,
            contentMode: .fill
        )
        .border(Color.blue)
        .frame(width: 360, height: 360)
        
        MediaContentView(
            galleryItem: galleryItem,
            availableWidth: 360
        )
        .border(Color.blue)
        .frame(width: 360, height: 360)
        
        Button("Clear cache") {
            ImageProcessing.shared.content.cache.removeAll()
        }
    }
}
