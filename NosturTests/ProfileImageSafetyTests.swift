import XCTest
import ImageIO
import UniformTypeIdentifiers
import Nuke
@testable import Nostur

final class ProfileImageSafetyTests: XCTestCase {
    @MainActor
    func testHTMLBehindImageURLsIsRecognizedFromDownloadedResponse() async {
        let cases: [(String, String?, String)] = [
            ("https://commons.wikimedia.org/wiki/File:Internet_map_1024_-_transparent,_inverted.png", "text/html", "<!DOCTYPE html><html><body>File page</body></html>"),
            ("https://example.com/photo.jpg", "text/html", "<body>A webpage</body>"),
            ("https://another.example/download.png?token=123", "application/xhtml+xml", "<?xml version=\"1.0\"?><html/>"),
            ("https://example.com/photo.gif", nil, "\u{feff} \n<!doctype HTML><html></html>"),
            ("https://example.com/photo.webp", "image/webp", " \n<HTML lang=\"en\"></HTML>")
        ]
        for (urlString, mimeType, html) in cases {
            let url = URL(string: urlString)!
            let data = Data(html.utf8)
            let response = URLResponse(url: url, mimeType: mimeType, expectedContentLength: data.count, textEncodingName: "utf-8")
            let source = StubDataLoader(response: response, chunks: [data])
            var configuration = ImagePipeline.Configuration()
            configuration.dataLoader = source
            configuration.imageCache = nil
            configuration.dataCache = nil
            configuration.makeImageDecoder = { _ in
                LimitedImageDecoder(underlying: ImageDecoders.Default(), policy: .post)
            }
            let pipeline = ImagePipeline(configuration: configuration)
            do {
                _ = try await pipeline.imageTask(with: ImageRequest(url: url)).response
                XCTFail("HTML must not decode as an image")
            } catch {
                XCTAssertTrue(MediaViewVM.isWebpageResponse(error), urlString)
            }
            XCTAssertEqual(source.loadCount, 1)
        }
    }

    @MainActor
    func testCorruptImageIsNotTreatedAsWebpage() {
        let url = URL(string: "https://example.com/corrupt.png")!
        let decoder = LimitedImageDecoder(underlying: ImageDecoders.Default(), policy: .post)
        for mimeType in ["image/png", "application/octet-stream"] {
            let context = ImageDecodingContext(
                request: ImageRequest(url: url),
                data: Data("not an image".utf8),
                urlResponse: URLResponse(url: url, mimeType: mimeType, expectedContentLength: 12, textEncodingName: nil)
            )
            let error = ImagePipeline.Error.decodingFailed(decoder: decoder, context: context, error: LimitedImageDecoder.Error.unreadableImage)
            XCTAssertFalse(MediaViewVM.isWebpageResponse(error))
            guard case .error? = MediaViewVM.sizeFailureState(for: error, loadAnyway: false) else {
                return XCTFail("Corrupt images should retain their read error")
            }
        }
        XCTAssertFalse(MediaViewVM.isWebpageResponse(URLError(.notConnectedToInternet)))
    }

    func testRejectsInvalidAnimatedImageData() {
        XCTAssertFalse(ProfileImageSafety.isSafeAnimatedImage(Data("not an image".utf8), policy: .profilePicture))
    }

    @MainActor
    func testUnreadableDataIsNotReportedAsOversized() {
        let data = Data("not an image".utf8)
        let decoder = LimitedImageDecoder(underlying: ImageDecoders.Default(), policy: .post)
        XCTAssertThrowsError(try decoder.decode(data)) { error in
            guard case .unreadableImage? = error as? LimitedImageDecoder.Error else {
                return XCTFail("Unreadable image metadata must not be classified as oversized")
            }
            guard case .error? = MediaViewVM.sizeFailureState(for: error, loadAnyway: false) else {
                return XCTFail("Unreadable data should show a read error instead of a size error")
            }
        }
    }

    func testAcceptsSmallGIF() throws {
        let data = try makeGIF(width: 2, height: 2)
        XCTAssertTrue(ProfileImageSafety.isSafeAnimatedImage(data, policy: .profilePicture))
    }

    func testRejectsOversizedGIFDimensions() throws {
        let data = try makeGIF(width: ProfileImageSafety.Policy.profilePicture.maximumDimension + 1, height: 1)
        XCTAssertFalse(ProfileImageSafety.isSafeAnimatedImage(data, policy: .profilePicture))
    }

    func testRejectsTooManyAnimationFrames() throws {
        let data = try makeGIF(width: 2, height: 2, frameCount: 2)
        let oneFramePolicy = ProfileImageSafety.Policy(
            maximumDimension: 100,
            maximumPixelCount: 10_000,
            maximumAnimatedFrameCount: 1,
            maximumAnimatedPixelCount: 10_000
        )
        XCTAssertFalse(ProfileImageSafety.isSafeAnimatedImage(data, policy: oneFramePolicy))
    }

    func testPostPipelineAcceptsGIFWithReportedDimensions() async throws {
        // Regression: the Hivetalk GIF has 340 frames at 850 x 1080, exceeding
        // both the old 300-frame cap and the old 250-million-pixel cap.
        let data = try makeGIF(width: 850, height: 1080, frameCount: 340)
        XCTAssertTrue(ProfileImageSafety.isSafeAnimatedImage(data, policy: .post))
        XCTAssertTrue(ProfileImageSafety.isSafeAnimatedImage(data, policy: .postLoadAnyway))
        XCTAssertFalse(ProfileImageSafety.isSafeAnimatedImage(data, policy: .profilePicture))

        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).gif")
        try data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let response = try await ImageProcessing.shared.content.imageTask(with: ImageRequest(url: url)).response
        XCTAssertEqual(response.container.type, .gif)
        XCTAssertEqual(response.container.data, data)
        XCTAssertEqual(response.image.size.width, 850)
        XCTAssertEqual(response.image.size.height, 1080)
    }

    @MainActor
    func testGIFLayoutKeepsSourceDimensionsAfterResize() async throws {
        let data = try makeGIF(width: 1000, height: 2999, frameCount: 2)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).gif")
        try data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        // Reproduce the rounding that used to cross the feed's 1200-point limit.
        let request = ImageRequest(url: url, processors: [
            ImageProcessors.Resize(size: CGSize(width: 800, height: 1300), unit: .pixels, contentMode: .aspectFit)
        ])
        let response = try await ImageProcessing.shared.content.imageTask(with: request).response
        XCTAssertEqual(response.image.cgImage?.width, 433)
        XCTAssertEqual(response.image.cgImage?.height, 1300)
        XCTAssertEqual(response.container.sourceDimensions, CGSize(width: 1000, height: 2999))
        let aspect = try XCTUnwrap(MediaFrameLayout.aspect(for: response.container.sourceDimensions))
        let layout = MediaFrameLayout(availableWidth: 400, aspect: aspect, placeholderAspect: 4 / 3, maxHeight: 1200, contentMode: .fit)
        XCTAssertEqual(layout.height, 1199.6, accuracy: 0.001)
        XCTAssertEqual(layout.contentMode, .fit)
    }

    @MainActor
    func testStillImageLayoutKeepsOrientedSourceDimensionsAfterResize() async throws {
        let gif = try makeGIF(width: 1000, height: 2999)
        let source = try XCTUnwrap(CGImageSourceCreateWithData(gif as CFData, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let jpeg = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(jpeg, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, [kCGImagePropertyOrientation: 6] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).jpg")
        try (jpeg as Data).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let request = ImageRequest(url: url, processors: [
            ImageProcessors.Resize(size: CGSize(width: 800, height: 1300), unit: .pixels, contentMode: .aspectFit)
        ])
        let response = try await ImageProcessing.shared.content.imageTask(with: request).response
        XCTAssertEqual(response.container.sourceDimensions, CGSize(width: 2999, height: 1000))
        XCTAssertLessThan(response.image.size.width * response.image.scale, 2999)
    }

    @MainActor
    func testTallRowKeepsDisplayWidthAndCappedLayout() async throws {
        let size = CGSize(width: 882, height: 8195)
        let feed = CGSize(width: 400, height: 700)
        let target = MediaFrameLayout.rowTargetSize(for: size, feedTarget: feed, availableWidth: 313)
        XCTAssertEqual(target, MediaFrameLayout.rowTargetSize(for: size, feedTarget: feed))
        XCTAssertEqual(MediaFrameLayout.rowTargetSize(for: nil, feedTarget: feed), feed)
        XCTAssertEqual(MediaFrameLayout.rowTargetSize(for: CGSize(width: 900, height: 1200), feedTarget: feed), feed)
        XCTAssertEqual(MediaFrameLayout.rowTargetSize(for: size, feedTarget: nil, availableWidth: 600)?.height, 4000)

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: size, format: format).image { context in
            context.fill(CGRect(origin: .zero, size: size))
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).jpg")
        try XCTUnwrap(image.jpegData(compressionQuality: 0.9)).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let request = makeImageRequest(url, overrideLowDataMode: true, targetSize: target)
        let response = try await ImageProcessing.shared.content.imageTask(with: request).response
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(response.image.cgImage).width, min(882, Int(313 * UIScreen.main.scale)))
        let layout = MediaFrameLayout(availableWidth: 313, aspect: size.width / size.height, placeholderAspect: 4 / 3, maxHeight: DIMENSIONS.MAX_MEDIA_ROW_HEIGHT, contentMode: .fit)
        XCTAssertEqual(layout.height, DIMENSIONS.MAX_MEDIA_ROW_HEIGHT)
        XCTAssertEqual(layout.contentMode, .fill)
    }

    @MainActor
    func testTallPostDetailRetainsWidthAfterFeedPreview() async throws {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let size = CGSize(width: 515, height: 3840)
        let image = UIGraphicsImageRenderer(size: size, format: format).image { context in
            context.fill(CGRect(origin: .zero, size: size))
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).jpg")
        try XCTUnwrap(image.jpegData(compressionQuality: 0.9)).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let pipeline = ImageProcessing.shared.content
        let preview = makeImageRequest(url, overrideLowDataMode: true, targetSize: CGSize(width: 400, height: 700))
        let thumbnail = try await pipeline.imageTask(with: preview).response
        XCTAssertLessThan(try XCTUnwrap(thumbnail.image.cgImage).width, 515)

        let width: CGFloat = 600
        let limit = MediaFrameLayout.detailMaxHeight(for: width)
        let target = MediaFrameLayout.requestTargetSize(availableWidth: width, maxHeight: limit, resizeToDecodedAspect: true, feedTarget: CGSize(width: 400, height: 700))
        let detail = makeImageRequest(url, overrideLowDataMode: true, targetSize: target)
        let response = try await pipeline.imageTask(with: detail).response
        XCTAssertEqual(response.image.cgImage?.width, 515)
        XCTAssertEqual(response.image.cgImage?.height, 3840)
        let layout = MediaFrameLayout(availableWidth: width, aspect: size.width / size.height, placeholderAspect: 4 / 3, maxHeight: limit, contentMode: .fit)
        XCTAssertEqual(layout.contentMode, .fit)
        XCTAssertEqual(layout.height, width * 3840 / 515, accuracy: 0.01)
    }

    @MainActor
    func testGalleryUpgradesCachedFeedImageToOriginalPixels() async throws {
        // Same canvas as the reported screenshot; use local data to avoid network dependence.
        let source = try XCTUnwrap(CGImageSourceCreateWithData(try makeGIF(width: 2028, height: 1100) as CFData, nil))
        let bitmap = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let data = try XCTUnwrap(UIImage(cgImage: bitmap).pngData())
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).png")
        try data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let vm = MediaViewVM()
        let previewLoaded = await vm.load(url, forceLoad: true, targetSize: CGSize(width: 200, height: 400))
        XCTAssertTrue(previewLoaded)
        await Task.yield()
        guard case .image(let preview) = vm.state else {
            return XCTFail("Expected feed preview")
        }
        XCTAssertLessThan(try XCTUnwrap(preview.uiImage.cgImage).width, 2028)
        XCTAssertTrue(preview.needsFullResolution)

        let loaded = await vm.load(url, forceLoad: true, fullResolution: true, preserveCurrentImage: true)
        XCTAssertTrue(loaded)
        await Task.yield()
        guard case .image(let original) = vm.state else {
            return XCTFail("Expected full-resolution image")
        }
        XCTAssertEqual(original.uiImage.cgImage?.width, 2028)
        XCTAssertEqual(original.uiImage.cgImage?.height, 1100)
        XCTAssertFalse(original.needsFullResolution)
    }

    func testFullscreenUpgradeUsesOrientedPixelsInsteadOfPoints() {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 3
        let image = UIGraphicsImageRenderer(size: CGSize(width: 100, height: 50), format: format).image { _ in }
        XCTAssertFalse(ImageInfo(uiImage: image, realDimensions: CGSize(width: 300, height: 150)).needsFullResolution)
        let rotated = UIImage(cgImage: image.cgImage!, scale: 3, orientation: .right)
        XCTAssertFalse(ImageInfo(uiImage: rotated, realDimensions: CGSize(width: 150, height: 300)).needsFullResolution)
        XCTAssertTrue(ImageInfo(uiImage: image, realDimensions: CGSize(width: 2028, height: 1100)).needsFullResolution)
    }

    func testLargerAnimationOffersWorkingOverride() async throws {
        let data = try makeGIF(width: 2, height: 2, frameCount: 401)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).gif")
        try data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        do {
            _ = try await ImageProcessing.shared.content.imageTask(with: ImageRequest(url: url)).response
            XCTFail("Automatic loading must explain the animation limit")
        }
        catch {
            let state = await MediaViewVM.sizeFailureState(for: error, loadAnyway: false)
            XCTAssertEqual(state, .animationTooLarge)
        }

        let response = try await ImageProcessing.shared.contentLoadAnyway.imageTask(with: ImageRequest(url: url)).response
        XCTAssertEqual(response.container.type, .gif)
        XCTAssertEqual(response.container.data, data)
    }

    func testPostStillRejectsExcessiveFrameCount() throws {
        let data = try makeGIF(width: 2, height: 2, frameCount: 1_201)
        XCTAssertFalse(ProfileImageSafety.isSafeAnimatedImage(data, policy: .post))
        XCTAssertFalse(ProfileImageSafety.isSafeAnimatedImage(data, policy: .postLoadAnyway))
    }

    @MainActor
    func testBirthdayGIFOverrideReusesDownloadedBytes() async throws {
        // Same canvas and frame count as bab-lit-done-rainbow-small.gif.
        let data = try makeGIF(width: 500, height: 500, frameCount: 901)
        let url = URL(string: "https://example.com/\(UUID()).gif")!
        let source = StubDataLoader(
            response: URLResponse(url: url, mimeType: "image/gif", expectedContentLength: data.count, textEncodingName: nil),
            chunks: [data]
        )
        let automaticConfiguration = ImageProcessing.shared.content.configuration
        let overrideConfiguration = ImageProcessing.shared.contentLoadAnyway.configuration
        let automaticCache = try XCTUnwrap(automaticConfiguration.dataCache as? DataCache)
        let overrideCache = try XCTUnwrap(overrideConfiguration.dataCache as? DataCache)
        XCTAssertTrue(automaticCache === overrideCache)
        var automatic = automaticConfiguration
        automatic.dataLoader = source
        var override = overrideConfiguration
        override.dataLoader = source
        let automaticPipeline = ImagePipeline(configuration: automatic)
        let overridePipeline = ImagePipeline(configuration: override)
        let request = ImageRequest(url: url, processors: [
            ImageProcessors.Resize(size: CGSize(width: 200, height: 200), unit: .pixels)
        ])
        do {
            _ = try await automaticPipeline.imageTask(with: request).response
            XCTFail("Automatic playback should require confirmation")
        }
        catch {
            XCTAssertEqual(MediaViewVM.sizeFailureState(for: error, loadAnyway: false), .animationTooLarge)
        }
        let response = try await overridePipeline.imageTask(with: request).response
        XCTAssertEqual(response.container.type, .gif)
        XCTAssertEqual(response.container.data, data)
        XCTAssertEqual(response.container.sourceDimensions, CGSize(width: 500, height: 500))
        XCTAssertEqual(source.loadCount, 1, "Load anyway must not download the GIF again")
    }

    @MainActor
    func testSizeFailuresOfferOverrideOnlyBelowHardLimits() {
        XCTAssertEqual(MediaViewVM.sizeFailureState(for: LimitedImageDecoder.Error.animationTooLarge, loadAnyway: false), .animationTooLarge)
        XCTAssertEqual(MediaViewVM.sizeFailureState(for: LimitedImageDecoder.Error.animationTooLarge, loadAnyway: true), .animationExceedsSafetyLimit)
        XCTAssertEqual(MediaViewVM.sizeFailureState(for: LimitedImageDecoder.Error.unsafeImageDimensions, loadAnyway: false), .mediaExceedsSafetyLimit)
        let downloadError = LimitedDataLoader.Error.responseTooLarge(limit: 50 * 1_048_576)
        XCTAssertEqual(MediaViewVM.sizeFailureState(for: downloadError, loadAnyway: false), .imageTooLarge)
        XCTAssertEqual(MediaViewVM.sizeFailureState(for: downloadError, loadAnyway: true), .mediaExceedsSafetyLimit)
    }

    func testRejectsExcessiveTotalAnimationPixels() throws {
        let data = try makeGIF(width: 10, height: 10, frameCount: 3)
        let policy = ProfileImageSafety.Policy(
            maximumDimension: 100,
            maximumPixelCount: 10_000,
            maximumAnimatedFrameCount: 10,
            maximumAnimatedPixelCount: 250
        )
        XCTAssertFalse(ProfileImageSafety.isSafeAnimatedImage(data, policy: policy))
    }

    func testLimitedDataLoaderRejectsDeclaredSize() {
        let response = URLResponse(
            url: URL(string: "https://example.com/image.gif")!,
            mimeType: "image/gif",
            expectedContentLength: 101,
            textEncodingName: nil
        )
        let source = StubDataLoader(response: response, chunks: [Data(count: 1)])
        let loader = LimitedDataLoader(underlying: source, byteLimit: 100)
        var receivedBytes = 0
        var receivedError: Swift.Error?

        _ = loader.loadData(with: URLRequest(url: response.url!)) { data, _ in
            receivedBytes += data.count
        } completion: { error in
            receivedError = error
        }

        XCTAssertEqual(receivedBytes, 0)
        XCTAssertTrue(receivedError is LimitedDataLoader.Error)
        XCTAssertTrue(source.cancellable.isCancelled)
    }

    func testLimitedDataLoaderRejectsActualStreamedSize() {
        let response = URLResponse(
            url: URL(string: "https://example.com/image.gif")!,
            mimeType: "image/gif",
            expectedContentLength: -1,
            textEncodingName: nil
        )
        let source = StubDataLoader(response: response, chunks: [Data(count: 60), Data(count: 41)])
        let loader = LimitedDataLoader(underlying: source, byteLimit: 100)
        var receivedBytes = 0
        var receivedError: Swift.Error?

        _ = loader.loadData(with: URLRequest(url: response.url!)) { data, _ in
            receivedBytes += data.count
        } completion: { error in
            receivedError = error
        }

        XCTAssertEqual(receivedBytes, 60)
        XCTAssertTrue(receivedError is LimitedDataLoader.Error)
        XCTAssertTrue(source.cancellable.isCancelled)
    }

    func testLongPostImagesRespectStillAndAnimationLimits() throws {
        let strip = try makeGIF(width: 1, height: 24_866)
        let panorama = try makeGIF(width: 32_768, height: 1)
        let oversized = try makeGIF(width: 1, height: 32_769)
        let animation = try makeGIF(width: 1, height: 12_001, frameCount: 2)
        for policy in [ProfileImageSafety.Policy.post, .postLoadAnyway] {
            for data in [strip, panorama] {
                XCTAssertTrue(ProfileImageSafety.isSafeImageDimensions(data, policy: policy))
                XCTAssertTrue(ProfileImageSafety.isSafeAnimatedImage(data, policy: policy))
            }
            for data in [oversized, animation] {
                XCTAssertFalse(ProfileImageSafety.isSafeImageDimensions(data, policy: policy))
                XCTAssertFalse(ProfileImageSafety.isSafeAnimatedImage(data, policy: policy))
            }
        }
        XCTAssertFalse(ProfileImageSafety.isSafeImageDimensions(strip, policy: .banner))
    }

    func testEmojiPlaybackThrough300Frames() async throws {
        let data = try makeGIF(width: 2, height: 2, frameCount: 300)
        let emoji = await NIP30EmojiPayload.prepare(data, response: nil)
        XCTAssertEqual(emoji?.data, data)
    }

    func testEmojiFallsBackToFirstFrameWhenAnimationExceedsBudget() async throws {
        for (size, frames) in [(2, 301), (300, 280)] {
            let data = try makeGIF(width: size, height: size, frameCount: frames)
            for previewSize in [nil, 48] as [Int?] {
                let emoji = await NIP30EmojiPayload.prepare(data, response: nil, previewSize: previewSize)
                XCTAssertNil(emoji?.data)
                let preview = try XCTUnwrap(emoji?.preview)
                XCTAssertNil(preview.images)
                XCTAssertLessThanOrEqual(preview.size.width, CGFloat(previewSize ?? 128))
            }
        }
    }

    func testEmojiFallbackRejectsOversizedFrames() async throws {
        let data = try makeGIF(width: 1025, height: 1, frameCount: 2)
        let emoji = await NIP30EmojiPayload.prepare(data, response: nil)
        XCTAssertNil(emoji)
    }

    private func makeGIF(width: Int, height: Int, frameCount: Int = 1) throws -> Data {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let context = try XCTUnwrap(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(
            data,
            UTType.gif.identifier as CFString,
            frameCount,
            nil
        ))
        let frameProperties: [CFString: Any] = [
            kCGImagePropertyGIFDictionary: [
                kCGImagePropertyGIFDelayTime: 0.1,
                kCGImagePropertyGIFUnclampedDelayTime: 0.1
            ]
        ]
        for frameIndex in 0..<frameCount {
            context.setFillColor(CGColor(
                red: CGFloat(frameIndex % 3) / 2,
                green: CGFloat((frameIndex + 1) % 3) / 2,
                blue: CGFloat((frameIndex + 2) % 3) / 2,
                alpha: 1
            ))
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            let image = try XCTUnwrap(context.makeImage())
            CGImageDestinationAddImage(destination, image, frameProperties as CFDictionary)
        }
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }
}

private final class StubCancellable: Cancellable, @unchecked Sendable {
    var isCancelled = false
    func cancel() {
        isCancelled = true
    }
}

private final class StubDataLoader: DataLoading, @unchecked Sendable {
    let response: URLResponse
    let chunks: [Data]
    let cancellable = StubCancellable()
    var loadCount = 0

    init(response: URLResponse, chunks: [Data]) {
        self.response = response
        self.chunks = chunks
    }

    func loadData(
        with request: URLRequest,
        didReceiveData: @escaping (Data, URLResponse) -> Void,
        completion: @escaping (Swift.Error?) -> Void
    ) -> any Cancellable {
        loadCount += 1
        for chunk in chunks {
            didReceiveData(chunk, response)
        }
        completion(nil)
        return cancellable
    }
}
