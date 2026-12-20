//
//  ImageProcessing.swift
//  Nostur
//
//  Created by Fabian Lachman on 08/03/2023.
//

import SwiftUI
import Nuke

/// Prevents profile-picture responses from growing without bound in Nuke's
/// in-memory download buffer. The Content-Length check is only an optimization;
/// `LimitedDataLoader` also counts the bytes actually received.
final class LimitedDataLoader: DataLoading, @unchecked Sendable {
    enum Error: Swift.Error, LocalizedError {
        case responseTooLarge(limit: Int)

        var errorDescription: String? {
            switch self {
            case .responseTooLarge(let limit):
                return "Image response exceeds the \(limit)-byte limit"
            }
        }
    }

    private let underlying: any DataLoading
    private let byteLimit: Int

    init(underlying: any DataLoading, byteLimit: Int) {
        self.underlying = underlying
        self.byteLimit = byteLimit
    }

    func loadData(
        with request: URLRequest,
        didReceiveData: @escaping (Data, URLResponse) -> Void,
        completion: @escaping (Swift.Error?) -> Void
    ) -> any Cancellable {
        let state = LimitedDataLoadState(byteLimit: byteLimit, completion: completion)
        let cancellable = underlying.loadData(with: request) { data, response in
            if state.accept(dataCount: data.count, response: response) {
                didReceiveData(data, response)
            }
            else {
                state.cancelUnderlying()
            }
        } completion: { error in
            state.finish(error)
        }
        state.setCancellable(cancellable)
        return LimitedDataLoadCancellable(state: state)
    }
}

private final class LimitedDataLoadState: @unchecked Sendable {
    private let lock = NSLock()
    private let byteLimit: Int
    private let completion: (Swift.Error?) -> Void
    private var receivedByteCount = 0
    private var isFinished = false
    private var cancellable: (any Cancellable)?

    init(byteLimit: Int, completion: @escaping (Swift.Error?) -> Void) {
        self.byteLimit = byteLimit
        self.completion = completion
    }

    func accept(dataCount: Int, response: URLResponse) -> Bool {
        lock.lock()
        guard !isFinished else {
            lock.unlock()
            return false
        }

        let declaredLength = response.expectedContentLength
        guard declaredLength <= 0 || declaredLength <= Int64(byteLimit) else {
            isFinished = true
            lock.unlock()
            completion(LimitedDataLoader.Error.responseTooLarge(limit: byteLimit))
            return false
        }

        let (newCount, overflow) = receivedByteCount.addingReportingOverflow(dataCount)
        guard !overflow, newCount <= byteLimit else {
            isFinished = true
            lock.unlock()
            completion(LimitedDataLoader.Error.responseTooLarge(limit: byteLimit))
            return false
        }
        receivedByteCount = newCount
        lock.unlock()
        return true
    }

    func finish(_ error: Swift.Error?) {
        lock.lock()
        guard !isFinished else {
            lock.unlock()
            return
        }
        isFinished = true
        lock.unlock()
        completion(error)
    }

    func setCancellable(_ cancellable: any Cancellable) {
        lock.lock()
        self.cancellable = cancellable
        let shouldCancel = isFinished
        lock.unlock()
        if shouldCancel {
            cancellable.cancel()
        }
    }

    func cancelUnderlying() {
        lock.lock()
        let cancellable = cancellable
        lock.unlock()
        cancellable?.cancel()
    }

    func cancel() {
        lock.lock()
        guard !isFinished else {
            lock.unlock()
            return
        }
        isFinished = true
        let cancellable = cancellable
        lock.unlock()
        cancellable?.cancel()
        completion(CancellationError())
    }
}

private final class LimitedDataLoadCancellable: Cancellable, @unchecked Sendable {
    private let state: LimitedDataLoadState

    init(state: LimitedDataLoadState) {
        self.state = state
    }

    func cancel() {
        state.cancel()
    }
}

struct LimitedImageDecoder: ImageDecoding {
    enum Error: Swift.Error {
        case unsafeImageDimensions
        case animationTooLarge
        case unreadableImage
    }

    let underlying: any ImageDecoding
    let policy: ProfileImageSafety.Policy

    var isAsynchronous: Bool { underlying.isAsynchronous }

    func decode(_ data: Data) throws -> ImageContainer {
        switch ProfileImageSafety.imageDimensionStatus(data, policy: policy) {
        case .valid:
            break
        case .tooLarge:
            throw Error.unsafeImageDimensions
        case .unreadable:
            throw Error.unreadableImage
        }
        guard ProfileImageSafety.isSafeAnimatedImage(data, policy: policy) else {
            throw Error.animationTooLarge
        }
        var container = try underlying.decode(data)
        // Preserve the rendered source canvas before resize/crop processors round its pixels.
        let image = container.image
        let pixelSize = image.cgImage.map { CGSize(width: $0.width, height: $0.height) }
            ?? CGSize(width: image.size.width * image.scale, height: image.size.height * image.scale)
        switch image.imageOrientation {
        case .left, .leftMirrored, .right, .rightMirrored:
            container.userInfo[.sourceDimensions] = CGSize(width: pixelSize.height, height: pixelSize.width)
        default:
            container.userInfo[.sourceDimensions] = pixelSize
        }
        return container
    }

    // Do not progressively decode untrusted image data before complete
    // dimensions and frame counts can be validated.
    func decodePartiallyDownloadedData(_ data: Data) -> ImageContainer? {
        nil
    }
}

extension ImageContainer.UserInfoKey {
    static let sourceDimensions: Self = "com.nostur.source-dimensions"
}

extension ImageContainer {
    var sourceDimensions: CGSize {
        userInfo[.sourceDimensions] as? CGSize ?? image.size
    }
}

class ImageProcessing {
    static let PFP_DOWNLOAD_SIZE_LIMIT = 15 * 1_048_576
    static let BANNER_DOWNLOAD_SIZE_LIMIT = 25 * 1_048_576
    static let CONTENT_DOWNLOAD_SIZE_LIMIT = 50 * 1_048_576
    static let CONTENT_LOAD_ANYWAY_SIZE_LIMIT = 250 * 1_048_576
    static let COMMUNITY_DOWNLOAD_SIZE_LIMIT = 10 * 1_048_576
    static let BADGE_DOWNLOAD_SIZE_LIMIT = 10 * 1_048_576
    static let EMOJI_DOWNLOAD_SIZE_LIMIT = 2 * 1_048_576

    // Disk cache size
    static let PFP_SIZE_MB = IS_CATALYST ? 3000 : 1500
    static let CONTENT_SIZE_MB = IS_CATALYST ? 1000 : 500
    static let BANNER_SIZE_MB = IS_CATALYST ? 500 : 250
    
    static public let shared = ImageProcessing()

    // Avoid constructing pipelines (and opening disk caches) on background-only launches.
    private static let trimNotification = Notification.Name("Nostur.trimImages")
    static func trimForBackground() {
        NotificationCenter.default.post(name: trimNotification, object: nil)
    }

    @objc private func trimImages(_ notification: Notification) {
        contentPrefetcher.stopPrefetching()
        pfpPrefetcher.stopPrefetching()
        let budgets = [(content, 6), (pfp, 4), (banner, 1), (communities, 1),
                       (badges, 0), (emoji, 1), (contentLoadAnyway, 0), (video, 0)]
        let caches = budgets.compactMap { pipeline, mib in
            (pipeline.configuration.imageCache as? ImageCache).map { ($0, mib * 1_048_576) }
        }
        DispatchQueue.global(qos: .utility).async {
            for (cache, budget) in caches { cache.trim(toCost: budget) }
            #if DEBUG
            RefreshDiagnostics.trimmed()
            #endif
        }
    }
    
    var pfp: ImagePipeline
    var banner: ImagePipeline
    var content: ImagePipeline
    @MainActor lazy var blossom: ImagePipeline = {
        // Isolate discovery/download work from ordinary post images. Only verified
        // bytes reach the existing decoder and resize processors.
        return ImagePipeline {
            $0.isProgressiveDecodingEnabled = false
            $0.dataLoadingQueue.maxConcurrentOperationCount = 2
            $0.dataLoader = BlossomDataLoader()
            $0.makeImageDecoder = Self.makeLimitedImageDecoder(policy: .post)
            // Share the exact cache instances (including pending writes) so
            // Settings' Post content size and Clear action cover Blossom too.
            $0.imageCache = self.content.configuration.imageCache
            $0.dataCache = self.content.configuration.dataCache
            $0.dataCachePolicy = .storeOriginalData
        }
    }()
    var contentLoadAnyway: ImagePipeline
    var communities: ImagePipeline
    var badges: ImagePipeline
    var emoji: ImagePipeline
    var video: ImagePipeline
    
    var contentPrefetcher: ImagePrefetcher
    var pfpPrefetcher: ImagePrefetcher
    
    private init() {
        var sharedConfiguration = ImagePipeline.Configuration.withDataCache
        sharedConfiguration.dataLoader = Self.makeLimitedDataLoader(
            byteLimit: Self.CONTENT_DOWNLOAD_SIZE_LIMIT
        )
        sharedConfiguration.makeImageDecoder = Self.makeLimitedImageDecoder(policy: .post)
        ImagePipeline.shared = ImagePipeline(configuration: sharedConfiguration)
        
#if NOSTUR_RECORD
        let observer: (any ImagePipelineDelegate)? = OpeningImageObserver.shared
#else
        let observer: (any ImagePipelineDelegate)? = nil
#endif
        pfp = ImagePipeline(delegate: observer) {
//            $0.isUsingPrepareForDisplay = true
//            $0.isProgressiveDecodingEnabled = true
            $0.dataLoader = Self.makeLimitedDataLoader(byteLimit: Self.PFP_DOWNLOAD_SIZE_LIMIT)
            $0.makeImageDecoder = Self.makeLimitedImageDecoder(policy: .profilePicture)

            let dataCache = Self.makeDataCache(name: "com.nostur.image.pfp", sizeLimit: 1_048_576 * Self.PFP_SIZE_MB)

            $0.imageCache = ImageCache(costLimit: 104_857_600)
            $0.dataCache = dataCache
//            $0.dataCachePolicy = .storeEncodedImages
            $0.dataCachePolicy = .automatic
        }
        
        banner = ImagePipeline {
//            $0.isUsingPrepareForDisplay = true
            $0.dataLoader = Self.makeLimitedDataLoader(byteLimit: Self.BANNER_DOWNLOAD_SIZE_LIMIT)
            $0.makeImageDecoder = Self.makeLimitedImageDecoder(policy: .banner)
            
            let dataCache = Self.makeDataCache(name: "com.nostur.image.banner", sizeLimit: 1_048_576 * Self.BANNER_SIZE_MB)
            
            $0.imageCache = ImageCache(costLimit: 10_485_760)
            $0.dataCache = dataCache
            $0.dataCachePolicy = .automatic
        }
        
        let contentDataCache = Self.makeDataCache(name: "com.nostur.image.content", sizeLimit: 1_048_576 * Self.CONTENT_SIZE_MB)
        content = ImagePipeline(delegate: observer) {
//            $0.isUsingPrepareForDisplay = true
            $0.isProgressiveDecodingEnabled = false
            $0.dataLoader = Self.makeLimitedDataLoader(byteLimit: Self.CONTENT_DOWNLOAD_SIZE_LIMIT)
            $0.makeImageDecoder = Self.makeLimitedImageDecoder(policy: .post)
            
            $0.imageCache = ImageCache(costLimit: 104_857_600, countLimit: 1000)
            $0.dataCache = contentDataCache
            // storeOriginalData ensures raw bytes are always preserved in the data cache,
            // even when processors (e.g. resize) run. This is required so animated WebP
            // detection can read the original bytes via the data cache.
            $0.dataCachePolicy = .storeOriginalData
        }

        // User-initiated override for post media that exceeds the normal 50 MB
        // limit. Keep a higher hard ceiling so a malicious URL still can't grow
        // Nuke's in-memory buffer without bound.
        contentLoadAnyway = ImagePipeline {
            $0.isProgressiveDecodingEnabled = false
            $0.dataLoader = Self.makeLimitedDataLoader(
                byteLimit: Self.CONTENT_LOAD_ANYWAY_SIZE_LIMIT
            )
            $0.makeImageDecoder = Self.makeLimitedImageDecoder(policy: .postLoadAnyway)
            $0.imageCache = ImageCache(costLimit: 104_857_600, countLimit: 1000)
            // Share the instance, including its pending writes, so an override
            // can reuse bytes immediately after automatic decoding rejects them.
            $0.dataCache = contentDataCache
            $0.dataCachePolicy = .storeOriginalData
        }
        
        communities = ImagePipeline {
//            $0.isUsingPrepareForDisplay = true
            $0.isProgressiveDecodingEnabled = true
            $0.dataLoader = Self.makeLimitedDataLoader(byteLimit: Self.COMMUNITY_DOWNLOAD_SIZE_LIMIT)
            $0.makeImageDecoder = Self.makeLimitedImageDecoder(policy: .badge)
            
            let dataCache = Self.makeDataCache(name: "com.nostur.image.communities", sizeLimit: 524_288_000)
            
            $0.imageCache = ImageCache(costLimit: 104_857_600, countLimit: 1000)
            $0.dataCache = dataCache
            $0.dataCachePolicy = .automatic
        }
        
        badges = ImagePipeline {
            $0.isProgressiveDecodingEnabled = true
            $0.dataLoader = Self.makeLimitedDataLoader(byteLimit: Self.BADGE_DOWNLOAD_SIZE_LIMIT)
            $0.makeImageDecoder = Self.makeLimitedImageDecoder(policy: .badge)
            
            let dataCache = Self.makeDataCache(name: "com.nostur.image.badges", sizeLimit: 104_857_600)
            
            $0.imageCache = ImageCache(costLimit: 26_214_400, countLimit: 200)  // 100 MB
            $0.dataCache = dataCache
            $0.dataCachePolicy = .automatic
        }

        emoji = ImagePipeline {
            $0.dataLoader = Self.makeLimitedDataLoader(byteLimit: Self.EMOJI_DOWNLOAD_SIZE_LIMIT)
            $0.makeImageDecoder = Self.makeLimitedImageDecoder(policy: .emoji)
            $0.imageCache = ImageCache(costLimit: 10_485_760, countLimit: 500)
            let dataCache = Self.makeDataCache(name: "com.nostur.image.emoji", sizeLimit: 20_971_520)
            $0.dataCache = dataCache
            $0.dataCachePolicy = .storeOriginalData
        }
        
        video = ImagePipeline {
            $0.dataLoader = DataLoader(configuration: {
                // Disable disk caching built into URLSession
                let conf = DataLoader.defaultConfiguration
                conf.urlCache = nil
                return conf
            }())
            
            let dataCache = Self.makeDataCache(name: "com.nostur.video.content", sizeLimit: 209_715_200)
            
//            $0.imageCache = ImageCache(costLimit: 1024 * 1024 * 50, countLimit: 100)  // 100 MB
            $0.dataCache = dataCache
            $0.dataCachePolicy = .storeOriginalData
        }
     
        contentPrefetcher = ImagePrefetcher(pipeline: content)
        contentPrefetcher.priority = .normal
        
        pfpPrefetcher = ImagePrefetcher(pipeline: pfp)
        pfpPrefetcher.priority = .high
        NotificationCenter.default.addObserver(self, selector: #selector(trimImages(_:)), name: Self.trimNotification, object: nil)

        // Retire the separate cache created by the initial BUD-10 build.
        // File-system cleanup must not delay startup or image requests.
        Task.detached(priority: .utility) {
            guard let root = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return }
            let legacyCache = root.appendingPathComponent("com.nostur.image.blossom", isDirectory: true)
            guard FileManager.default.fileExists(atPath: legacyCache.path) else { return }
            do {
                try FileManager.default.removeItem(at: legacyCache)
            } catch {
                L.og.error("Could not remove retired Blossom cache: \(error.localizedDescription)")
            }
        }
    }

    static func makeDataCache(name: String, sizeLimit: Int,
                              create: (String) throws -> DataCache = { try DataCache(name: $0) }) -> DataCache? {
        do {
            let cache = try create(name)
            cache.sizeLimit = sizeLimit
            return cache
        } catch {
            L.og.error("Disk cache unavailable for \(name); continuing without it: \(error.localizedDescription)")
            return nil
        }
    }

    private static func makeLimitedDataLoader(byteLimit: Int) -> LimitedDataLoader {
        let configuration = DataLoader.defaultConfiguration
#if NOSTUR_PERF
        configuration.protocolClasses = [ReplayImageProtocol.self] + (configuration.protocolClasses ?? [])
#endif
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 60
        return LimitedDataLoader(
            underlying: DataLoader(configuration: configuration),
            byteLimit: byteLimit
        )
    }

    private static func makeLimitedImageDecoder(
        policy: ProfileImageSafety.Policy
    ) -> @Sendable (ImageDecodingContext) -> (any ImageDecoding)? {
        { context in
            guard context.isCompleted,
                  let decoder = ImageDecoderRegistry.shared.decoder(for: context) else {
                return nil
            }
            return LimitedImageDecoder(underlying: decoder, policy: policy)
        }
    }
}


// Force processing to 50x50 so we always get the same from cache and not redownload, do scaling down to 20x20 (or other) in SwiftUI if needed (.resizable())
func pfpImageRequestFor(_ pictureUrl: URL, overrideLowDataMode: Bool = false) -> ImageRequest {
#if DEBUG
    L.og.debug("pfpImageRequestFor: \(pictureUrl.absoluteString) -[LOG]-")
#endif
    //    thumbOptions.createThumbnailFromImageAlways = true
    //    thumbOptions.shouldCacheImmediately = true
    let options: ImageRequest.Options = (SettingsStore.shared.lowDataMode || overrideLowDataMode) ? [.returnCacheDataDontLoad] : []

    if !SettingsStore.shared.animatedPFPenabled || pictureUrl.absoluteString.suffix(4) != ".gif" {
        return ImageRequest(url: pictureUrl,
//                            userInfo: [.thumbnailKey: thumbOptions],
                            processors: [
                                .resize(size: CGSize(width: 50, height: 50), unit: .points, contentMode: .aspectFill,
                                        crop: true,
                                        upscale: true)
                            ],
                            options: options,
                            userInfo: [.scaleKey: UIScreen.main.scale]
//                            userInfo: [.scaleKey: 1, .thumbnailKey: thumbOptions]
//                            userInfo: [.scaleKey: UIScreen.main.scale, .thumbnailKey: thumbOptions]
        )
    }
    return ImageRequest(url: pictureUrl)
}


/// Uses coarse width buckets so small layout differences inside a feed row
/// still resolve to the exact same processed-image cache key as prefetching.
func feedImageRequestTargetSize(
    for availableWidth: CGFloat,
    availableHeight: CGFloat
) -> CGSize {
    let widthStep: CGFloat = 200
    let width = ceil(max(1, availableWidth) / widthStep) * widthStep
    let height = min(
        DIMENSIONS.MAX_MEDIA_ROW_HEIGHT,
        max(1, availableHeight)
    )
    return CGSize(width: width, height: height)
}

/// Grid cells are square. Feed widths are bucketed in 200-point steps, so
/// dividing the bucket produces a stable target shared by rendering and prefetching.
func gridImageRequestTargetSize(for feedTargetSize: CGSize, columnCount: Int = 2) -> CGSize {
    let side = max(100, feedTargetSize.width / CGFloat(columnCount))
    return CGSize(width: side, height: side)
}

// Use this function to make sure the image request is same in SingleImageViewer, SmoothList prefetch and SmoothList cancel prefetch.
// else Nuke will prefetch wrong request
func makeImageRequest(
    _ url: URL,
    label: String = "",
    overrideLowDataMode: Bool = false,
    targetSize: CGSize? = nil,
    contentMode: ImageProcessingOptions.ContentMode = .aspectFit,
    crop: Bool = false,
    fullResolution: Bool = false
) -> ImageRequest {
#if DEBUG
    L.og.debug("ImageRequest: \(url.absoluteString), \(label) -[LOG]-")
#endif
    let options: ImageRequest.Options = (!overrideLowDataMode && SettingsStore.shared.lowDataMode) ? [.returnCacheDataDontLoad] : []
    let targetSize = targetSize ?? ScreenSpace.shared.screenSize
    var userInfo: [ImageRequest.UserInfoKey: Any] = [.scaleKey: UIScreen.main.scale]
    if url.scheme == "blossom", let uri = BlossomURI(url.absoluteString) {
        userInfo[.imageIdKey] = "blossom:" + uri.hash
    }
    return ImageRequest(url: url,
                 processors: fullResolution ? [] : [
                    .resize(
                        size: CGSize(
                            width: max(1, targetSize.width),
                            height: max(1, targetSize.height)
                        ),
                        contentMode: contentMode,
                        crop: crop,
                        upscale: false
                    )
                 ],
                options: options,
                userInfo: userInfo
    )
}
