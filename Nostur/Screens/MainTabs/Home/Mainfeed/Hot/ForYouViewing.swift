import SwiftUI

struct ForYouDwell {
    private var started: [String: TimeInterval] = [:]
    private var lastSample: TimeInterval?

    static func qualifies(row: CGRect, viewport: CGRect) -> Bool {
        let visible = row.intersection(viewport)
        guard !visible.isEmpty else { return false }
        return visible.width >= row.width * 0.5 &&
            visible.height >= min(row.height, viewport.height) * 0.5
    }

    mutating func sample(_ ids: Set<String>, at now: TimeInterval) -> Set<String> {
        if let lastSample, now - lastSample > 0.5 { started.removeAll() }
        lastSample = now
        started = started.filter { ids.contains($0.key) }
        for id in ids where started[id] == nil { started[id] = now }
        return Set(started.compactMap { now - $0.value >= 1 ? $0.key : nil })
    }
}

/// Separate from Following, read synchronization and the global seen tracker.
struct ForYouHistory {
    let account: String
    private let defaults: UserDefaults
    private var key: String { "forYou.viewed." + account }
    private var dates: [String: Date]

    init(account: String, defaults: UserDefaults = .standard) {
        self.account = account
        self.defaults = defaults
        dates = defaults.dictionary(forKey: "forYou.viewed." + account) as? [String: Date] ?? [:]
    }

    func viewed(now: Date = Date()) -> Set<String> {
        Set(dates.compactMap { (0..<(48 * 3600)).contains(now.timeIntervalSince($0.value)) ? $0.key : nil })
    }

    mutating func record(_ ids: Set<String>, now: Date = Date()) {
        guard !account.isEmpty, !ids.isEmpty else { return }
        dates = dates.filter { now.timeIntervalSince($0.value) < 48 * 3600 }
        for id in ids { dates[id] = now }
        defaults.set(dates, forKey: key)
    }

    mutating func reset() {
        dates.removeAll()
        defaults.removeObject(forKey: key)
    }
}

/// A non-interactive background marker follows the actual SwiftUI row through
/// cell reuse. Reading its frame does not publish geometry or resize the list.
struct ForYouRowMarker: UIViewRepresentable {
    let id: String
    let observer: ForYouObserver

    final class Marker: UIView { var postID = "" }

    func makeUIView(context: Context) -> Marker {
        let view = Marker()
        view.isUserInteractionEnabled = false
        observer.markers.add(view)
        return view
    }

    func updateUIView(_ view: Marker, context: Context) { view.postID = id }
}

@MainActor
final class ForYouObserver: NSObject, ObservableObject {
    private weak var list: UIScrollView?
    private weak var model: HotViewModel?

    func attach(_ view: UIScrollView, model: HotViewModel) {
        guard list !== view else { return }
        list?.panGestureRecognizer.removeTarget(self, action: #selector(pan))
        list = view
        self.model = model
        view.panGestureRecognizer.addTarget(self, action: #selector(pan))
    }

    @objc private func pan(_ gesture: UIPanGestureRecognizer) {
        // Pull-to-refresh begins after the original drag. A subsequent drag
        // means the reader has moved on while a relay was still responding.
        if gesture.state == .began { model?.cancelRefresh() }
    }

    let markers = NSHashTable<ForYouRowMarker.Marker>.weakObjects()
    private var dwell = ForYouDwell()
    private var recorded = Set<String>()

    func reset() {
        dwell = ForYouDwell()
        recorded.removeAll()
    }

    func visible(opened: String? = nil) -> Set<String> {
        guard let list, let window = list.window, window.isKeyWindow,
              window.windowScene?.activationState == .foregroundActive,
              list.alpha > 0, !list.isHidden else { return [] }
        let bounds = list.bounds.inset(by: list.adjustedContentInset)
        let viewport = list.convert(bounds, to: window).intersection(window.bounds)
        return Set(markers.allObjects.compactMap { marker -> String? in
            guard marker.isDescendant(of: list), !marker.isHidden, !marker.postID.isEmpty else { return nil }
            let row = marker.convert(marker.bounds, to: window)
            let visible = row.intersection(viewport)
            guard !visible.isEmpty, opened == marker.postID || ForYouDwell.qualifies(row: row, viewport: viewport),
                  window.hitTest(CGPoint(x: visible.midX, y: visible.midY), with: nil)?.isDescendant(of: list) == true
            else { return nil }
            return marker.postID
        })
    }

    func sample() -> Set<String> {
        let ids = visible()
        recorded.formIntersection(ids)
        let qualified = dwell.sample(ids, at: ProcessInfo.processInfo.systemUptime)
        let new = qualified.subtracting(recorded)
        recorded.formUnion(new)
        return new
    }
}
