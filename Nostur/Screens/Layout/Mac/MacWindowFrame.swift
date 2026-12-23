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

/// Closing the live-stream window makes AppKit apply that window's frame to the
/// scenes that remain. Remember each scene's own frame and put it back.
@available(macCatalyst 16.0, *)
@MainActor
enum MacSceneFrameHold {
    private static var stable: [ObjectIdentifier: CGRect] = [:]
    private static var closedFrame: CGRect?
    private static var holdUntil = Date.distantPast
    private static var token = UUID()

    static func noteStableFrame(of scene: UIWindowScene) {
        guard !scene.isFullScreen else { return }
        let frame = scene.effectiveGeometry.systemFrame
        guard MacWindowFrame.isUsable(frame) else { return }
        // The size copied from the window that just closed is not this scene's size.
        if Date() < holdUntil, let closedFrame, sameSize(frame, closedFrame) { return }
        stable[ObjectIdentifier(scene)] = frame
    }

    static func beginClose(of scene: UIWindowScene) {
        let frame = scene.effectiveGeometry.systemFrame
        guard MacWindowFrame.isUsable(frame) else { return }
        if let closedFrame, sameSize(frame, closedFrame), Date() < holdUntil { return }
        stable.removeValue(forKey: ObjectIdentifier(scene))
        closedFrame = frame
        holdUntil = Date().addingTimeInterval(1.2)
        let token = UUID()
        self.token = token
        for delay in [0.0, 0.05, 0.15, 0.35, 0.7] {
            Task { @MainActor in
                if delay > 0 {
                    try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                }
                restore(token: token)
            }
        }
    }

    static func isForeignCloseFrame(_ frame: CGRect) -> Bool {
        guard Date() < holdUntil, let closedFrame else { return false }
        return sameSize(frame, closedFrame)
    }

    static func restore() {
        restore(token: token)
    }

    private static func restore(token: UUID) {
        guard token == self.token, Date() < holdUntil, let closedFrame else { return }
        for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) {
            guard let remembered = stable[ObjectIdentifier(scene)], !scene.isFullScreen else { continue }
            let current = scene.effectiveGeometry.systemFrame
            guard MacWindowFrame.isUsable(current), sameSize(current, closedFrame), current != remembered else { continue }
            let preferences = UIWindowScene.GeometryPreferences.Mac()
            preferences.systemFrame = remembered
            scene.requestGeometryUpdate(preferences) { _ in }
        }
    }

    private static func sameSize(_ lhs: CGRect, _ rhs: CGRect) -> Bool {
        abs(lhs.width - rhs.width) < 2 && abs(lhs.height - rhs.height) < 2
    }
}

@MainActor
final class MacWindowFrameObserver: NSObject {
    private weak var scene: UIWindowScene?
    private let storage: MacWindowFrame
    private let openingWidth: CGFloat?
    private var windowNumber: Int?
    private var lastFrame: CGRect?
    private var pendingSave: Task<Void, Never>?

    init(scene: UIWindowScene, columnID: UUID?, windowNumber: Int?) {
        self.scene = scene
        self.windowNumber = windowNumber
        storage = MacWindowFrame(columnSession: columnID == nil ? nil : scene.session.persistentIdentifier)
        openingWidth = columnID.flatMap { ColumnWindow.takeOpeningWidth(for: $0) }
        super.init()
        let center = NotificationCenter.default
        // Moving a window without resizing it doesn't necessarily trigger UIKit layout.
        for name in ["NSWindowDidMoveNotification", "NSWindowDidResizeNotification"] {
            center.addObserver(self, selector: #selector(scheduleSaveFromNotification(_:)), name: Notification.Name(name), object: nil)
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
            let settled = scene.effectiveGeometry.systemFrame
            if settled != lastFrame {
                scheduleSave()
            } else {
                MacSceneFrameHold.noteStableFrame(of: scene)
            }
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
            MacSceneFrameHold.noteStableFrame(of: scene)
            return
        }
        guard target != current else {
            MacSceneFrameHold.noteStableFrame(of: scene)
            return
        }
        let preferences = UIWindowScene.GeometryPreferences.Mac()
        preferences.systemFrame = target
        scene.requestGeometryUpdate(preferences) { error in
            L.og.error("Could not set Mac window frame: \(error.localizedDescription)")
        }
    }

    func noteWindowNumber(_ number: Int) {
        windowNumber = number
    }

    /// These notifications are posted for every window. Ignore the other ones so closing a
    /// stream window does not rewrite this window's saved frame.
    @objc private func scheduleSaveFromNotification(_ note: Notification) {
        if let windowNumber, let object = note.object as? NSObject,
           let noteNumber = Self.windowNumber(of: object), noteNumber != windowNumber {
            return
        }
        scheduleSave()
    }

    private static func windowNumber(of object: NSObject) -> Int? {
        guard object.responds(to: NSSelectorFromString("windowNumber")) else { return nil }
        return object.value(forKey: "windowNumber") as? Int
    }

    private func scheduleSave() {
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
        guard MacWindowFrame.isUsable(frame) else { return }
        // A stream window closing under the shared autosave name changes this scene's
        // frame. Keep the size this window already had.
        if MacSceneFrameHold.isForeignCloseFrame(frame) {
            MacSceneFrameHold.restore()
            return
        }
        guard frame != lastFrame else { return }
        storage.save(frame, isFullScreen: scene.isFullScreen)
        self.lastFrame = frame
        MacSceneFrameHold.noteStableFrame(of: scene)
    }
}
#endif
