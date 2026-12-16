import Foundation

/// The primary window can get a new session at every launch. Detached windows
/// have independent lifetimes and follow the sessions restored by Catalyst.
struct MacWindowFrame {
    let columnSession: String?
    var defaults: UserDefaults = .standard

    private var key: String {
        if let columnSession { return "mac.window.column.\(columnSession)" }
        return "mac.window.main"
    }

    static func isUsable(_ frame: CGRect) -> Bool {
        !frame.isNull && !frame.isInfinite && frame.origin.x.isFinite && frame.origin.y.isFinite
            && frame.size.width.isFinite && frame.size.height.isFinite
            && frame.size.width > 0 && frame.size.height > 0
    }

    var saved: CGRect? {
        guard let data = defaults.data(forKey: key),
              let frame = try? JSONDecoder().decode(CGRect.self, from: data),
              Self.isUsable(frame) else { return nil }
        return frame
    }

    func save(_ frame: CGRect, isFullScreen: Bool) {
        guard !isFullScreen, Self.isUsable(frame), let data = try? JSONEncoder().encode(frame) else { return }
        defaults.set(data, forKey: key)
    }

    func discardColumn() {
        guard columnSession != nil else { return }
        defaults.removeObject(forKey: key)
    }
}

#if targetEnvironment(macCatalyst)
import UIKit

@MainActor
final class MacWindowFrameObserver: NSObject {
    private weak var scene: UIWindowScene?
    private let storage: MacWindowFrame
    private let openingWidth: CGFloat?
    private var lastFrame: CGRect?
    private var pendingSave: Task<Void, Never>?

    init(scene: UIWindowScene, columnID: UUID?) {
        self.scene = scene
        storage = MacWindowFrame(columnSession: columnID == nil ? nil : scene.session.persistentIdentifier)
        openingWidth = columnID.flatMap { ColumnWindow.takeOpeningWidth(for: $0) }
        super.init()
        let center = NotificationCenter.default
        // Moving a window without resizing it doesn't necessarily trigger UIKit layout.
        for name in ["NSWindowDidMoveNotification", "NSWindowDidResizeNotification"] {
            center.addObserver(self, selector: #selector(scheduleSave), name: Notification.Name(name), object: nil)
        }
        center.addObserver(self, selector: #selector(saveNow), name: UIScene.willDeactivateNotification, object: scene)
        center.addObserver(self, selector: #selector(saveNow), name: UIApplication.willTerminateNotification, object: nil)
        center.addObserver(self, selector: #selector(saveNow), name: Notification.Name("NSApplicationWillTerminateNotification"), object: nil)
    }

    var needsInitialLayout: Bool { lastFrame == nil }

    @available(macCatalyst 16.0, *)
    func layout(in window: UIWindow) {
        guard let scene, scene.activationState == .foregroundActive else { return }
        if lastFrame != nil {
            if scene.effectiveGeometry.systemFrame != lastFrame { scheduleSave() }
            return
        }
        let current = scene.effectiveGeometry.systemFrame
        guard MacWindowFrame.isUsable(current), window.bounds.width > 0 else { return }
        // Mark the initial layout before requesting geometry, which can re-enter layout.
        lastFrame = current
        guard !scene.isFullScreen else { return }
        let target: CGRect?
        if let openingWidth {
            target = ColumnWindow.openingFrame(systemFrame: current, contentWidth: window.bounds.width,
                                               targetWidth: openingWidth)
        } else {
            target = storage.saved
        }
        guard let target else {
            storage.save(current, isFullScreen: false)
            return
        }
        guard target != current else { return }
        let preferences = UIWindowScene.GeometryPreferences.Mac()
        preferences.systemFrame = target
        scene.requestGeometryUpdate(preferences) { error in
            L.og.error("Could not set Mac window frame: \(error.localizedDescription)")
        }
    }

    @objc private func scheduleSave() {
        guard lastFrame != nil else { return }
        pendingSave?.cancel()
        pendingSave = Task { @MainActor [weak self] in
            do { try await Task.sleep(nanoseconds: 200_000_000) } catch { return }
            self?.saveNow()
        }
    }

    @objc func saveNow() {
        pendingSave?.cancel()
        guard #available(macCatalyst 16.0, *), let scene, let lastFrame, !scene.isFullScreen else { return }
        let frame = scene.effectiveGeometry.systemFrame
        guard frame != lastFrame, MacWindowFrame.isUsable(frame) else { return }
        storage.save(frame, isFullScreen: scene.isFullScreen)
        self.lastFrame = frame
    }
}
#endif
