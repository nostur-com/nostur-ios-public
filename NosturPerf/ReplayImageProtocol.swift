import UIKit

/// Only the benchmark image session uses this transport. Each process gets
/// fresh cache keys, while all posts still use the real decoder and resize path.
final class ReplayImageProtocol: URLProtocol, @unchecked Sendable {
    static let mixed = ProcessInfo.processInfo.arguments.contains("-benchmarkMixed")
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

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == host }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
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
        guard let url = request.url, let index = Int(url.deletingLastPathComponent().lastPathComponent),
              Self.images.indices.contains(index) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let bytes = Self.images[index]
        let response = URLResponse(url: url, mimeType: "image/jpeg", expectedContentLength: bytes.count,
                                   textEncodingName: nil)
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: bytes)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
