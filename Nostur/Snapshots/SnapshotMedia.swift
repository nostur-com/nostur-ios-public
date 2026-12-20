import Foundation
import Nuke
import ImageIO
import UniformTypeIdentifiers

private final class SnapshotTransfer: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    static func allowed(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https", let host = url.host, !host.hasSuffix("."),
              url.user == nil, url.password == nil, url.port == nil || url.port == 443,
              BlossomURI.serverURL("https://" + host) != nil else { return false }
        return vpnGuardOK()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(request.url.map(Self.allowed) == true ? request : nil)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        if max(totalBytesWritten, totalBytesExpectedToWrite) > SnapshotFiles.fileLimit { downloadTask.cancel() }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}
}

enum SnapshotMedia {
    private struct Download: Sendable {
        let url: URL
        let name: String
        let bytes: Int
    }

    static func collect(_ urls: [String], in folder: URL, status: @escaping SnapshotCapture.Status) async throws -> [String: String] {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForResource = 90
        configuration.timeoutIntervalForRequest = 15
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        var result = [String: String]()
        var remaining = SnapshotFiles.totalLimit
        var seen = Set<String>()
        let queue = urls.filter { seen.insert($0).inserted }.prefix(PostSnapshot.maxFiles)
        var pending = queue.makeIterator()
        var completed = 0
        try await withThrowingTaskGroup(of: (String, Download?).self) { group in
            func enqueue(_ key: String) {
                group.addTask { (key, try? await download(key, session: session, folder: folder)) }
            }
            for _ in 0..<4 {
                if let key = pending.next() { enqueue(key) }
            }
            while let (key, download) = try await group.next() {
                try Task.checkCancellation()
                if let download {
                    let target = folder.appendingPathComponent(download.name)
                    if FileManager.default.fileExists(atPath: target.path) {
                        try FileManager.default.removeItem(at: download.url)
                        result[key] = download.name
                    } else if download.bytes <= remaining {
                        try FileManager.default.moveItem(at: download.url, to: target)
                        remaining -= download.bytes
                        result[key] = download.name
                    } else {
                        try FileManager.default.removeItem(at: download.url)
                        remaining = 0
                    }
                }
                completed += 1
                await status(String(localized: "Saving media (\(completed) of \(queue.count))"))
                if remaining > 0, let key = pending.next() { enqueue(key) }
            }
        }
        return result
    }

    private static func download(_ key: String, session: URLSession, folder: URL) async throws -> Download {
        try Task.checkCancellation()
        guard let url = URL(string: key) else { throw SnapshotError.invalid }
        let temp = folder.appendingPathComponent(UUID().uuidString)
        do {
            let request = ImageRequest(url: url)
            var ext = url.pathExtension.lowercased()
            if let blossom = BlossomURI(key) {
                guard vpnGuardOK() else { throw SnapshotError.invalid }
                let pipeline = await ImageProcessing.shared.blossom
                let (data, _) = try await pipeline.data(for: request)
                guard blossom.verify(data) else { throw SnapshotError.invalid }
                try data.write(to: temp)
            } else if let data = ImageProcessing.shared.content.cache.cachedData(for: request)
                ?? ImageProcessing.shared.pfp.cache.cachedData(for: request) {
                try data.write(to: temp)
            } else {
                guard SnapshotTransfer.allowed(url) else { throw SnapshotError.invalid }
                let (file, response) = try await session.download(for: URLRequest(url: url), delegate: SnapshotTransfer())
                defer { try? FileManager.default.removeItem(at: file) }
                guard let http = response as? HTTPURLResponse, http.statusCode == 200 else { throw SnapshotError.invalid }
                if let mime = response.mimeType, mime.lowercased().hasPrefix("text/") { throw SnapshotError.invalid }
                if let mime = response.mimeType, let detected = UTType(mimeType: mime)?.preferredFilenameExtension,
                   PostSnapshot.mediaTypes.contains(detected) { ext = detected }
                try FileManager.default.moveItem(at: file, to: temp)
            }
            guard let size = try temp.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                  size > 0, size <= SnapshotFiles.fileLimit else { throw SnapshotError.tooLarge }
            if !PostSnapshot.movieTypes.contains(ext) {
                guard let source = CGImageSourceCreateWithURL(temp as CFURL, nil),
                      let type = CGImageSourceGetType(source),
                      let suffix = UTType(type as String)?.preferredFilenameExtension,
                      PostSnapshot.imageTypes.contains(suffix) else { throw SnapshotError.invalid }
                ext = suffix
            }
            let name = try SnapshotFiles.digest(temp) + "." + ext
            return Download(url: temp, name: name, bytes: size)
        } catch {
            try? FileManager.default.removeItem(at: temp)
            throw error
        }
    }
}
