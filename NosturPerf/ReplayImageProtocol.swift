import UIKit

/// Only the benchmark image session uses this transport. Each process gets
/// fresh cache keys, while all posts still use the real decoder and resize path.
final class ReplayImageProtocol: URLProtocol, @unchecked Sendable {
    static let mixed = ProcessInfo.processInfo.arguments.contains("-benchmarkMixed")
    static let gifStress = ProcessInfo.processInfo.arguments.contains("-benchmarkGIFStress")
    static let enabled = mixed || ProcessInfo.processInfo.arguments.contains("-benchmarkMedia")
    static let host = "media.nostur.invalid"
    private static let session = UUID().uuidString
    private static let images: [Data] = [CGSize(width: 1600, height: 900),
                                         CGSize(width: 1080, height: 1350),
                                         CGSize(width: 1200, height: 1200)].map { size in
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).jpegData(withCompressionQuality: 0.85) { renderer in
            var seed: UInt32 = 12345
            for y in stride(from: 0, to: Int(size.height), by: 8) {
                for x in stride(from: 0, to: Int(size.width), by: 8) {
                    seed = seed &* 1664525 &+ 1013904223
                    renderer.cgContext.setFillColor(red: CGFloat(x) / size.width, green: CGFloat(y) / size.height,
                                                    blue: CGFloat(seed >> 24) / 255, alpha: 1)
                    renderer.fill(CGRect(x: x, y: y, width: 8, height: 8))
                }
            }
        }
    }

    // Generate once during fixture setup. Only fetching, decoding, resizing
    // and displaying the JPEGs should contribute to the measured workload.
    private static let avatars: [Data] = (0..<12).map { index in
        let side: CGFloat = [256, 512, 768][index % 3]
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let size = CGSize(width: side, height: side)
        return UIGraphicsImageRenderer(size: size, format: format).jpegData(withCompressionQuality: 0.88) { renderer in
            let context = renderer.cgContext
            var seed = UInt32(index + 1)
            for y in 0..<64 {
                for x in 0..<64 {
                    seed = seed &* 1664525 &+ 1013904223
                    let hue = CGFloat(index) / 12 + CGFloat(x + y) / 300
                    let brightness = 0.55 + CGFloat(seed >> 24) / 640
                    context.setFillColor(UIColor(hue: hue.truncatingRemainder(dividingBy: 1),
                                                 saturation: 0.75, brightness: brightness, alpha: 1).cgColor)
                    renderer.fill(CGRect(x: CGFloat(x) * side / 64, y: CGFloat(y) * side / 64,
                                         width: side / 64, height: side / 64))
                }
            }
            context.setFillColor(UIColor.white.cgColor)
            context.fillEllipse(in: CGRect(x: side * 0.31, y: side * 0.17, width: side * 0.38, height: side * 0.38))
            context.fillEllipse(in: CGRect(x: side * 0.13, y: side * 0.6, width: side * 0.74, height: side * 0.8))
        }
    }

    static func avatar(_ index: Int) -> String {
        precondition(avatars.indices.contains(index))
        if mixed && (gifStress || index % 3 == 0) {
            return mixedURL("avatar/\(index).gif")
        }
        return mixedURL("avatar/\(index).jpg")
    }

    static func mixedURL(_ path: String) -> String {
        "https://\(host)/\(session)/\(path)"
    }

    static func photo(_ group: String, _ index: Int, _ offset: Int = 0) -> String {
        mixedURL("\(group)/\(index)/\((index / 6 + offset) % images.count)/\(offset).jpg")
    }

    static func suffix(_ index: Int) -> String {
        guard enabled, index % 4 != 3 else { return "" }
        return "\nhttps://\(host)/\(session)/\(index % images.count)/\(index).jpg"
    }

    override class func canInit(with request: URLRequest) -> Bool { OpeningReplay.enabled || request.url?.host == host }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    private var pending: Task<Void, Never>?

    override func startLoading() {
        if OpeningReplay.enabled, let url = request.url {
            let (file, delay) = OpeningImages.shared.lookup(url)
            pending = Task {
                do {
                    try await Task.sleep(nanoseconds: UInt64(delay) * 1_000_000)
                    guard let file else { throw URLError(.resourceUnavailable) }
                    let data = try Data(contentsOf: file)
                    try Task.checkCancellation()
                    let response = URLResponse(url: url, mimeType: nil, expectedContentLength: data.count, textEncodingName: nil)
                    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                    client?.urlProtocol(self, didLoad: data)
                    client?.urlProtocolDidFinishLoading(self)
                } catch {
                    if !Task.isCancelled { client?.urlProtocol(self, didFailWithError: error) }
                }
            }
            return
        }
        if let url = request.url, url.path.contains("/article/"),
           let index = Int(url.lastPathComponent),
           let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                          headerFields: ["Content-Type": "text/html; charset=utf-8"]) {
            let html = """
            <html><head>
            <meta property="og:title" content="Cycling the coast, stage \(index)">
            <meta property="og:description" content="A route through the dunes with ferry times and cafe stops.">
            <meta property="og:image" content="\(Self.photo("preview", index))">
            </head><body></body></html>
            """
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(html.utf8))
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        guard let url = request.url else { return }
        let bytes: Data
        if url.pathExtension == "gif" {
            bytes = url.path.contains("/avatar/") ? ReplayGIF.avatar : ReplayGIF.post
        } else if url.path.contains("/avatar/"), let index = Int(url.deletingPathExtension().lastPathComponent),
           Self.avatars.indices.contains(index) {
            bytes = Self.avatars[index]
        } else if let index = Int(url.deletingLastPathComponent().lastPathComponent),
                  Self.images.indices.contains(index) {
            bytes = Self.images[index]
        } else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let response = URLResponse(url: url, mimeType: url.pathExtension == "gif" ? "image/gif" : "image/jpeg", expectedContentLength: bytes.count,
                                   textEncodingName: nil)
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: bytes)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() { pending?.cancel() }
}
