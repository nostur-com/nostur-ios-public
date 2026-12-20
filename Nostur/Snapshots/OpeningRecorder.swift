#if NOSTUR_RECORD
import Foundation
import Nuke
import UIKit
import UniformTypeIdentifiers
import ImageIO

/// Only the opt-in device recorder build contains this code. The worker
/// owns all mutable trace state. No relay callback waits for parsing or I/O.
final class OpeningRecorder: @unchecked Sendable {
    private static let lock = NSLock()
    // Access is serialized by lock. Never hold it while processing a frame.
    nonisolated(unsafe) private static var current: OpeningRecorder?
    static var active: OpeningRecorder? {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    private let worker = DispatchQueue(label: "nostur.opening.trace", qos: .utility)
    private let seed: PostSnapshot?
    private let rootID: String
    private let mode: OpeningMode
    private let animated: Bool
    private var start = 0.0
    private var appeared: Int?
    private var relays = [String: Int]()
    private var subscriptions = [String: Int]()
    private var requests = [OpeningTrace.Request]()
    private var arrivals = [OpeningTrace.Arrival]()
    private var events = [String: SnapshotEvent]()
    private var targets: Set<String>
    private var authors: Set<String>
    private var urls: Set<String>
    private var images = [OpeningTrace.ImageLoad]()
    private var payloads = [String: Data]()
    private var bytes = 0
    private var eventBytes = 0
    private var truncated = false
    private var starts = [ObjectIdentifier: Int]()

    init(cold id: String, animated: Bool) {
        seed = nil
        rootID = id
        mode = .cold
        self.animated = animated
        targets = [id]
        authors = []
        urls = []
    }

    init(_ seed: PostSnapshot, animated: Bool, mode: OpeningMode = .existing) {
        rootID = seed.root.id
        self.mode = mode
        self.seed = seed
        self.animated = animated
        let posts = [seed.root] + seed.interactions + seed.embedded
        targets = Set(posts.map(\.id)).union(posts.flatMap(\.quotedIDs))
        authors = Set(posts.map(\.pubkey)).union(seed.profiles.keys)
        urls = Set(posts.flatMap(\.snapshotMedia) + seed.profiles.values.compactMap(\.picture))
        for event in posts + seed.profiles.values.compactMap(\.metadata) { events[event.id] = event }
    }

    func begin() {
        Self.lock.lock()
        start = ProcessInfo.processInfo.systemUptime
        Self.current = self
        Self.lock.unlock()
    }

    private var now: Int { Int((ProcessInfo.processInfo.systemUptime - start) * 1000) }

    func detail(_ id: String) {
        guard id == rootID else { return }
        let time = now
        worker.async { if self.appeared == nil { self.appeared = time } }
    }

    func frame(_ text: String, relay: String, sent: Bool, failed: Bool = false) {
        let time = now
        worker.async { [self] in
            guard time <= 60000, text.utf8.count <= 768000,
                  let envelope = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [Any],
                  envelope.count >= 2, let command = envelope[0] as? String,
                  let subscription = envelope[1] as? String, subscription.utf8.count <= 256 else { return }
            let source = relays[relay] ?? relays.count
            let key = "\(source):\(subscription)"
            if sent && command == "REQ" && !failed {
                guard source < 256, requests.count < 2000 else { truncated = true; return }
                // A batched filter may also ask for unrelated profiles. Keep
                // only IDs already connected to this public thread.
                for case let filter as [String: Any] in envelope.dropFirst() {
                    let kinds = filter["kinds"] as? [Int] ?? []
                    for field in ["#e", "#E", "#q", "ids", "authors"] {
                        guard let values = filter[field] as? [String] else { continue }
                        if field == "authors" && !kinds.contains(0) { continue }
                        let relevant = values.filter { field == "authors" ? authors.contains($0) : targets.contains($0) }
                        guard !relevant.isEmpty else { continue }
                        relays[relay] = source
                        subscriptions[key] = requests.count
                        requests.append(.init(source: source, sent: time, filter: field,
                                              targets: Array(relevant.prefix(100)), kinds: Array(kinds.prefix(64))))
                        return
                    }
                }
                return
            }
            guard relays[relay] != nil, let index = subscriptions[key] else { return }
            if failed || ["EOSE", "CLOSED", "CLOSE"].contains(command) {
                if requests[index].ended == nil {
                    requests[index].terminal = failed ? "failed" : command
                    requests[index].ended = time
                }
                if command != "EOSE" { subscriptions[key] = nil }
                return
            }
            guard !sent, command == "EVENT", envelope.count == 3,
                  let object = envelope[2] as? [String: Any],
                  let data = try? JSONSerialization.data(withJSONObject: object),
                  let event = try? JSONDecoder().decode(SnapshotEvent.self, from: data) else { return }
            guard arrivals.count < 25000 else { truncated = true; return }
            if let stored = events[event.id] {
                guard stored == event else { return }
            } else {
                guard events.count < PostSnapshot.maxEvents, eventBytes + data.count <= 12000000 else { truncated = true; return }
                guard event.kind == 0 ? authors.contains(event.pubkey) :
                        (targets.contains(event.id) || PostSnapshot.related(event, to: targets)),
                      PostSnapshot.isAllowed(event) else { return }
                if event.kind == 0 {
                    guard let profile = SnapshotProfile(event) else { return }
                    if let picture = profile.picture { urls.insert(picture) }
                } else {
                    targets.insert(event.id)
                    targets.formUnion(event.quotedIDs)
                    authors.insert(event.pubkey)
                    if let payer = event.snapshotZapRequest?.pubkey { authors.insert(payer) }
                    urls.formUnion(event.snapshotMedia)
                }
                events[event.id] = event
                eventBytes += data.count
            }
            arrivals.append(.init(request: index, event: event.id, time: time))
        }
    }

    func imageStart(_ task: ImageTask) {
        let time = now
        let id = ObjectIdentifier(task)
        worker.async { if self.starts.count < 10000 { self.starts[id] = time } }
    }

    func image(_ request: ImageRequest, task: ImageTask?, outcome: String, response: ImageResponse?, pipeline: ImagePipeline) {
        guard let url = request.url?.absoluteString else { return }
        let time = now
        let id = task.map(ObjectIdentifier.init)
        worker.async { [self] in
            let began = id.flatMap { starts.removeValue(forKey: $0) } ?? time
            guard urls.contains(url), images.count < 10000, time <= 60000 else { return }
            images.append(.init(url: url, start: began, end: time, outcome: outcome))
            guard let response, payloads[url] == nil, bytes < 128 * 1024 * 1024 else { return }
            let data = response.container.data ?? pipeline.cache.cachedData(for: request)
                ?? request.url.flatMap { pipeline.cache.cachedData(for: ImageRequest(url: $0)) }
                ?? response.image.pngData()
            if let data, bytes + data.count <= 128 * 1024 * 1024 {
                bytes += data.count
                payloads[url] = data
            }
        }
    }

    func detach() {
        Self.lock.lock()
        if Self.current === self { Self.current = nil }
        Self.lock.unlock()
    }

    func finish(files: SnapshotFiles = .shared) async throws -> SnapshotRecord {
        detach()
        let duration = max(1, now)
        let result: (PostSnapshot, [String: Data]) = try await withCheckedThrowingContinuation { continuation in
            worker.async { [self] in
                do { continuation.resume(returning: (try build(duration: duration), payloads)) }
                catch { continuation.resume(throwing: error) }
            }
        }
        let folder = try await files.stage()
        defer { try? FileManager.default.removeItem(at: folder) }
        var snapshot = result.0
        for (url, data) in result.1 {
            guard let image = CGImageSourceCreateWithData(data as CFData, nil),
                  let type = CGImageSourceGetType(image), let ext = UTType(type as String)?.preferredFilenameExtension,
                  PostSnapshot.imageTypes.contains(ext) else { continue }
            let file = folder.appendingPathComponent("payload")
            try data.write(to: file)
            let name = try SnapshotFiles.digest(file) + "." + ext
            let target = folder.appendingPathComponent(name)
            if !FileManager.default.fileExists(atPath: target.path) { try FileManager.default.moveItem(at: file, to: target) }
            snapshot.media[url] = name
        }
        snapshot.missing = Array(Set(snapshot.opening?.images.map(\.url) ?? []).subtracting(snapshot.media.keys))
        return try await files.save(snapshot, folder: folder)
    }

    private func build(duration: Int) throws -> PostSnapshot {
        guard let appeared else { throw "The selected post did not open." }
        let seed: PostSnapshot
        if let existing = self.seed {
            seed = existing
        } else {
            guard let root = events[rootID], root.kind == 1 else { throw SnapshotError.missingPost }
            seed = PostSnapshot(version: 1, date: Date(), mode: .interactions, root: root,
                                interactions: [], embedded: [], profiles: [:], media: [:], missing: [], warnings: [])
        }
        let prior = [seed.root] + seed.interactions + seed.embedded + seed.profiles.values.compactMap(\.metadata)
        let initial = Set(prior.map(\.id))
        var interactions = seed.interactions
        var embedded = seed.embedded
        var profiles = seed.profiles
        var versions = [SnapshotEvent]()
        for event in events.values where !initial.contains(event.id) {
            if event.kind == 0 {
                if profiles[event.pubkey]?.metadata == nil { profiles[event.pubkey] = SnapshotProfile(event) }
                else { versions.append(event) }
            } else if PostSnapshot.related(event, to: [seed.root.id]) || event.kind == 7 || event.kind == 9735 {
                interactions.append(event)
            } else { embedded.append(event) }
        }
        var warnings = seed.warnings
        if truncated { warnings.append("Recording limits reached.") }
        if arrivals.isEmpty { warnings.append("No matching live relay events arrived during this opening.") }
        var result = PostSnapshot(version: 1, date: Date(), mode: .interactions, root: seed.root,
                                  interactions: interactions, embedded: embedded, profiles: profiles, media: [:],
                                  missing: [], warnings: warnings)
        let trace = OpeningTrace(duration: duration, appeared: appeared, animatedProfiles: animated, seed: mode == .cold ? [] : initial.sorted(),
                                 requests: requests, arrivals: arrivals.sorted { $0.time < $1.time },
                                 images: images.sorted { $0.start < $1.start }, extraProfiles: versions, mode: mode)
        try trace.validate(events: Set(events.keys), root: seed.root.id)
        result.opening = trace
        return result
    }
}

extension SnapshotFiles {
    func publishOpening(_ record: SnapshotRecord) throws -> String {
        let zip = try export(record)
        let fm = FileManager.default
        defer { try? fm.removeItem(at: zip) }
        let destination = fm.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("LastOpening.zip")
        if fm.fileExists(atPath: destination.path) {
            _ = try fm.replaceItemAt(destination, withItemAt: zip)
        } else {
            try fm.moveItem(at: zip, to: destination)
        }
        let count = try load(record).opening?.arrivals.count ?? 0
        return "Saved recording · \(count) deliveries"
    }
}

import SwiftUI
struct OpeningStatus: View {
    @ObservedObject var library = SnapshotLibrary.shared
    var body: some View {
        if !library.openingStatus.isEmpty {
            Text(library.openingStatus).font(.caption).padding(8).background(.regularMaterial, in: Capsule())
                .onTapGesture { library.openingStatus = "" }
        }
    }
}

final class OpeningImageObserver: ImagePipelineDelegate {
    static let shared = OpeningImageObserver()
    func imageTaskCreated(_ task: ImageTask, pipeline: ImagePipeline) {
        OpeningRecorder.active?.imageStart(task)
    }
    func imageTask(_ task: ImageTask, didReceiveEvent event: ImageTask.Event, pipeline: ImagePipeline) {
        guard let recorder = OpeningRecorder.active else { return }
        switch event {
        case .finished(.success(let response)):
            let outcome = response.cacheType.map { $0 == .memory ? "memory" : "disk" } ?? "network"
            recorder.image(task.request, task: task, outcome: outcome, response: response, pipeline: pipeline)
        case .finished(.failure), .cancelled:
            recorder.image(task.request, task: task, outcome: "failed", response: nil, pipeline: pipeline)
        default: break
        }
    }
}
#endif
