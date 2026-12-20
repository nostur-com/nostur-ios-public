import UIKit

@MainActor
final class AutonomousRun: NSObject {
    nonisolated static let enabled = ProcessInfo.processInfo.arguments.contains("-benchmarkAuto")
    nonisolated static let stress = enabled && ProcessInfo.processInfo.arguments.contains("-benchmarkStress")

    private var link: CADisplayLink?
    private weak var list: UICollectionView?
    private var previous = 0.0
    private var direction = 1.0
    private var distance = 0.0
    private var interrupted = false
    private var samples = [[Int]]()
    private var phases = [String]()
    private var cpuStart = 0.0
    private(set) var origin = 0.0
    var phase = "unread" {
        didSet { phases.append(phase) }
    }
    var pushes = [String: Double]()

    private func usage() -> (cpu: Double, peak: Int) {
        var stats = rusage()
        getrusage(RUSAGE_SELF, &stats)
        func seconds(_ t: timeval) -> Double { Double(t.tv_sec) + Double(t.tv_usec) / 1e6 }
        return (seconds(stats.ru_utime) + seconds(stats.ru_stime), Int(stats.ru_maxrss))
    }

    func start() {
        phases = [phase]
        samples.reserveCapacity(Self.stress ? 16000 : 2000)
        let display = CADisplayLink(target: self, selector: #selector(tick))
        display.preferredFrameRateRange = .init(minimum: 60, maximum: 120, preferred: 120)
        link = display
        cpuStart = usage().cpu
        origin = CACurrentMediaTime()
        previous = origin
        display.add(to: .main, forMode: .common)
    }

    func stop() { link?.invalidate() }

    @objc private func tick() {
        let now = CACurrentMediaTime()
        let delta = now - previous
        previous = now
        let info = ProcessInfo.processInfo
        if UIApplication.shared.applicationState != .active || info.isLowPowerModeEnabled || info.thermalState != .nominal {
            interrupted = true
        }
        if let list {
            GIFPlayback.shared.check()
            let y = list.contentOffset.y
            let lower = list.bounds.height - list.adjustedContentInset.top
            let upper = list.contentSize.height - list.bounds.height + list.adjustedContentInset.bottom
            if y >= upper - 1 { direction = -1 }
            if y <= lower { direction = 1 }
            let speed = Self.stress ? 2600.0 : 1400.0
            let target = min(upper, max(lower, y + direction * speed * min(delta, 0.05)))
            list.setContentOffset(CGPoint(x: list.contentOffset.x, y: target), animated: false)
            distance += abs(list.contentOffset.y - y)
        }
        samples.append([Int((now - origin) * 1e6), Int(delta * 1e6), phases.count - 1, Int(list?.contentOffset.y ?? 0)])
    }

    func wait(_ action: String, until done: () -> Bool) async throws {
        let deadline = CACurrentMediaTime() + 4
        while !done() {
            guard CACurrentMediaTime() < deadline else { throw "Timeout during \(action)" }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
    }

    func scroll(_ view: UICollectionView) async throws {
        phase = "scroll"
        list = view
        let seconds = Self.stress ? 120 : 8
        try await Task.sleep(nanoseconds: UInt64(seconds) * 1_000_000_000)
        list = nil
        phase = "verify"
        guard view.window != nil, distance > Double(seconds) * 900 else { throw "Insufficient scroll distance \(distance)" }
    }

    func finish(jump: Double, imports: Int, images: Int) throws {
        stop()
        guard !interrupted else { throw "App inactive, low power or elevated thermal state" }
        let end = usage()
        let report: [String: Any] = [
            "os": ProcessInfo.processInfo.operatingSystemVersionString, "stress": Self.stress,
            "jump": jump, "imports": imports, "images": images, "distance": distance,
            "gifPlayback": GIFPlayback.shared.verified, "gifHeavy": ReplayImageProtocol.gifStress,
            "socialViews": FeedBenchmark.shared.socialViews.sorted(),
            "avatars": FeedBenchmark.shared.avatarURLs.count,
            "cpu": end.cpu - cpuStart, "peak": end.peak, "pushes": pushes,
            "phases": phases, "samples": samples
        ]
        try emit(report)
    }

    func finishOpening(trace: OpeningTrace, latency: Double, imported: Int, expected: Int, late: Double, media: Int) throws {
        guard !interrupted, !samples.isEmpty else { throw "Inactive, low power or elevated thermal state" }
        let end = usage()
        try emit([
            "os": ProcessInfo.processInfo.operatingSystemVersionString, "cpu": end.cpu - cpuStart,
            "peak": end.peak, "samples": samples, "phases": phases, "appeared": latency,
            "recordedAppearanceMS": trace.appeared, "durationMS": trace.duration,
            "requests": trace.requests.count, "sources": Set(trace.requests.map(\.source)).count,
            "deliveries": trace.arrivals.count, "unique": Set(trace.arrivals.map(\.event)).count,
            "images": trace.images.count, "media": media, "imports": imported, "expected": expected,
            "avatars": FeedBenchmark.shared.avatarURLs.count, "late": late
        ])
    }

    private func emit(_ report: [String: Any]) throws {
        let data = try JSONSerialization.data(withJSONObject: report)
        // Keep individual console lines short. Emit only after the measured work.
        for start in stride(from: 0, to: data.count, by: 720) {
            print("NOSTUR_DATA \(start) \(data[start..<min(start + 720, data.count)].base64EncodedString())")
        }
        print("NOSTUR_END \(data.count)")
        fflush(stdout)
        exit(0)
    }

    static func fail(_ error: Error) -> Never {
        print("NOSTUR_ERROR \(error)")
        fflush(stdout)
        exit(1)
    }
}
