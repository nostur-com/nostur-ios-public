//
//  NXPostsFeed.swift
//  Nosturix
//
//  Created by Fabian Lachman on 01/08/2024.
//

import SwiftUI
import QuartzCore
@_spi(Advanced) import SwiftUIIntrospect
import Combine

enum NXUnreadAtTop {
    /// A prepend can set the hold and still be sitting on offset 0 until its pin
    /// lands. Ignore that brief window. A hold left over from reading further
    /// down must not keep the counter once the feed is actually at the top.
    static let freshHoldWindow: TimeInterval = 0.45

    static func shouldClearAllUnread(
        isAtTop: Bool,
        isPreparingRestore: Bool,
        holdUnreadAboveReadingPost: Bool,
        holdStartedAt: Date?,
        now: Date,
        freshHoldWindow: TimeInterval = NXUnreadAtTop.freshHoldWindow
    ) -> Bool {
        guard isAtTop, !isPreparingRestore else { return false }
        guard holdUnreadAboveReadingPost else { return true }
        guard let holdStartedAt else { return true }
        return now.timeIntervalSince(holdStartedAt) > freshHoldWindow
    }
}

enum NXUnreadNavigation {
    enum HomeDestination { case nextUnread, top }

    static func homeDestination(for state: NXColumnUnreadState) -> HomeDestination {
        // Restored rows can still be present after read sync hides the badge.
        state.unreadCount > 0 ? .nextUnread : .top
    }

    struct Start: Equatable {
        let index: Int
        let source: String
    }

    static let pinTolerance: CGFloat = 1.5
    /// List estimated rows sit near `defaultMinListRowHeight` (~50–100pt).
    /// Real posts are much taller; those still-estimated landings need a cover.
    static let estimatedRowHeightThreshold: CGFloat = 140

    static func start(
        liveVisibleIndex: Int?,
        readingIndex: Int?,
        fallbackVisibleIndex: Int?,
        isViewportTransitioning: Bool,
        postCount: Int
    ) -> Start {
        if !isViewportTransitioning, let liveVisibleIndex {
            return Start(index: liveVisibleIndex, source: "live-visible")
        }
        if let readingIndex {
            return Start(index: readingIndex, source: "reading")
        }
        if let fallbackVisibleIndex {
            return Start(index: fallbackVisibleIndex, source: "visible fallback")
        }
        return Start(index: postCount, source: "feed-end fallback")
    }

    static func previousUnreadIndex(from startIndex: Int, postCount: Int, includeStart: Bool = false, isUnread: (Int) -> Bool) -> Int? {
        // The current top-edge row may still be unread while clipped by the
        // toolbar. Include it only when the caller confirms an upward target.
        if includeStart, (0..<postCount).contains(startIndex), isUnread(startIndex) { return startIndex }
        let upperBound = min(max(0, startIndex), postCount)
        guard upperBound > 0 else { return nil }
        return (0..<upperBound).reversed().first(where: isUnread)
    }

    /// After the unread animation lands, cover a pin that would snap, or a still-
    /// estimated row whose real height would pop when self-sizing is re-enabled.
    static func shouldCoverPostAnimationCorrection(
        misalignment: CGFloat,
        rowHeight: CGFloat? = nil,
        frozeSelfSizing: Bool = false
    ) -> Bool {
        if !misalignment.isFinite || abs(misalignment) > pinTolerance { return true }
        if frozeSelfSizing, let rowHeight, rowHeight < estimatedRowHeightThreshold {
            return true
        }
        return false
    }
}

private struct NXFeedLayoutStabilizerKey: EnvironmentKey {
    static let defaultValue: NXFeedLayoutStabilizer? = nil
}

extension EnvironmentValues {
    var feedLayoutStabilizer: NXFeedLayoutStabilizer? {
        get { self[NXFeedLayoutStabilizerKey.self] }
        set { self[NXFeedLayoutStabilizerKey.self] = newValue }
    }
}

/// A stable feed overlay below the live unread control and native navigation bars.
struct NXFeedSnapshotHost: UIViewRepresentable {
    let stabilizer: NXFeedLayoutStabilizer

    func makeUIView(context: Context) -> NXFeedSnapshotHostView {
        let view = NXFeedSnapshotHostView()
        view.stabilizer = stabilizer
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ view: NXFeedSnapshotHostView, context: Context) {
        view.stabilizer = stabilizer
        stabilizer.attachSnapshotHost(view)
    }
}

final class NXFeedSnapshotHostView: UIView {
    weak var stabilizer: NXFeedLayoutStabilizer?

    override func didMoveToWindow() {
        super.didMoveToWindow()
        stabilizer?.attachSnapshotHost(self)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        stabilizer?.attachSnapshotHost(self)
    }
}

/// Applies asynchronous row-height changes without moving the post the user is reading.
/// Updates are deferred during drag/deceleration, then the first visible row is restored to
/// the same viewport position after self-sizing layout completes.
@MainActor
final class NXFeedLayoutStabilizer: ObservableObject {
    private struct PendingUpdate {
        let reason: String
        let apply: () -> Void
    }

    private weak var snapshotHostView: UIView?
    private weak var snapshotWindow: UIWindow?
    private var snapshotFrameInWindow: CGRect?
    private weak var scrollView: UIScrollView?
    private var itemIDs: [String] = []
    private var leadingNonPostRowCount = 0
    private var trailingNonPostRowCount = 0
    private var isParkedAtContentTop = false
    private var pendingUpdates: [PendingUpdate] = []
    private var pendingPinByIdentity = false
    /// Native animated deletion owns positioning until its animation finishes.
    var shouldDeferAnchoredUpdates: (() -> Bool)?
    private var flushTask: Task<Void, Never>?
    private var settleTask: Task<Void, Never>?
    private var isProgrammaticScrollInProgress = false
    private var unreadLandingProtection: (id: String, expiresAt: CFTimeInterval)?
    private var unreadLayoutRepairTask: Task<Void, Never>?
    private var collapsedLayoutAnchor: NXFeedPark.Post?
    private var layoutCollapseRecoveryTask: Task<Void, Never>?
    private var isSuspended = false
    private weak var suspendedScrollView: UIScrollView?
    private var viewportRestoreGeneration: Int?

    var isRestoringSuspendedViewport: Bool {
        viewportRestoreGeneration == anchorGeneration && settleTask != nil
    }
    private var parked: NXFeedPark.Post?
    /// Last live top-edge sample, retained for an unexpected idle layout collapse.
    private var lastLive: NXFeedPark.Post?
    private var suspendedAnchor: NXFeedPark.Post?
    private var anchorGeneration = 0
    private var lastContentOffsetY: CGFloat = 0
    private var lastInsetTop: CGFloat = 0
    private var lastUserScrollAt: CFTimeInterval = 0
    private var scrollObservations: [NSKeyValueObservation] = []
    private var lastApproachingBottomSignalAt: CFTimeInterval = 0
    private var prependSnapshot: UIView?
    private var bannerRevealAnimator: UIViewPropertyAnimator?

    var isBannerRevealAnimating: Bool { bannerRevealAnimator != nil }
    private var prependSnapshotGeneration = 0
    private var didLogPrependHold = false
    /// Fired on content-offset changes (status-bar tap-to-top, fling, etc.).
    var onViewportChange: (() -> Void)?
    /// Fired at a low frequency when less than a few screens of content remain.
    var onApproachingBottom: (() -> Void)?
    /// Finger is moving the feed toward older posts (contentOffset.y increasing).
    var onUserScrolledTowardOlder: (() -> Void)?
    /// When true, a restore overlay already covers the list; skip a window snapshot.
    var shouldSkipPrependSnapshot: (() -> Bool)?
    /// Restore cover is waiting for this settle to finish before revealing.
    var onPrependCoverEnded: (() -> Void)?

    var hasActivePrependCover: Bool {
        prependSnapshot != nil || settleTask != nil
    }
#if DEBUG
    var onDebugAction: ((String) -> Void)?
#endif

    var isProgrammaticScrollPending: Bool {
        isProgrammaticScrollInProgress
    }

    var isViewportMovingOrRecently: Bool {
        guard let scrollView else { return false }
        return isUserScrollingOrRecently(in: scrollView)
    }

    var isLayoutUpdating: Bool {
        !pendingUpdates.isEmpty || flushTask != nil || settleTask != nil
            || prependSnapshot != nil || isProgrammaticScrollInProgress
    }

    func attachSnapshotHost(_ host: UIView) {
        guard let window = host.window else { return }
        snapshotHostView = host
        guard let snapshot = prependSnapshot,
              window === snapshotWindow,
              let frame = snapshotFrameInWindow else { return }
        // A recreated feed overlay adopts the existing cover before revealing
        // the new List. Keep its pre-mutation viewport coordinates across remounts.
        let localFrame = host.convert(frame, from: window)
        if snapshot.superview !== host {
            snapshot.removeFromSuperview()
            snapshot.frame = localFrame
            host.addSubview(snapshot)
        } else if snapshot.frame != localFrame {
            snapshot.frame = localFrame
        }
    }

    func attach(to scrollView: UIScrollView) {
        let replaced = self.scrollView !== scrollView
        self.scrollView = scrollView
        if replaced {
            observeScrollGeometry(of: scrollView)
        }
        guard replaced, !isSuspended, let parked else { return }
        let wasRestoring = isRestoringSuspendedViewport
#if DEBUG
        onDebugAction?(
            "VIEW attach restore · \(shortID(parked.id)) @ \(String(format: "%.1f", parked.visibleTopOffset)) · \(viewportDebugSummary())"
        )
#endif
        startSettling(anchor: (parked.id, parked.visibleTopOffset), extended: true, bringOnScreen: true)
        if wasRestoring { viewportRestoreGeneration = anchorGeneration }
    }

    func updateItemIDs(_ itemIDs: [String], leadingNonPostRowCount: Int? = nil, trailingNonPostRowCount: Int? = nil,
                       replacements: [String: String] = [:]) {
        if !replacements.isEmpty {
            func remap(_ anchor: NXFeedPark.Post?) -> NXFeedPark.Post? {
                guard let anchor, let id = replacements[anchor.id] else { return anchor }
                return NXFeedPark.Post(id: id, visibleTopOffset: anchor.visibleTopOffset)
            }
            parked = remap(parked)
            lastLive = remap(lastLive)
            suspendedAnchor = remap(suspendedAnchor)
        }
        self.itemIDs = itemIDs
        if let leadingNonPostRowCount {
            self.leadingNonPostRowCount = leadingNonPostRowCount
        }
        if let trailingNonPostRowCount {
            self.trailingNonPostRowCount = trailingNonPostRowCount
        }
    }

    func rememberAnchor(id: String, visibleTopOffset: CGFloat = 0) {
        cancelAutomaticLayoutProtection()
        isParkedAtContentTop = false
        parked = NXFeedPark.Post(id: id, visibleTopOffset: visibleTopOffset)
        if let scrollView {
            lastContentOffsetY = scrollView.contentOffset.y
            lastInsetTop = scrollView.adjustedContentInset.top
        }
    }

    func isParkedLive() -> Bool {
        NXFeedPark.shouldCompleteRestore(
            parkedID: parked?.id,
            liveVisibleID: liveVisiblePostID()
        )
    }

    func visiblePostID() -> String? {
        guard let scrollView, scrollView.window != nil else { return lastLive?.id ?? parked?.id }
        return visibleAnchor(in: scrollView)?.id ?? lastLive?.id ?? parked?.id
    }

    /// The actual top-edge row currently reported by UIKit. Unlike `visiblePostID()`,
    /// this never falls back to a remembered anchor.
    func liveVisiblePostID() -> String? {
        guard let scrollView, scrollView.window != nil else { return nil }
        return visibleAnchor(in: scrollView)?.id
    }

    /// Preserve reading position across tab/detail navigation. Row content can finish resolving
    /// while its List is hidden, when UIKit's visible-cell anchoring is not reliable.
    func suspendPositionTracking() {
        guard !isSuspended else { return }
        if !isRestoringSuspendedViewport, let scrollView, scrollView.window != nil,
           let live = visibleAnchor(in: scrollView) {
            parked = NXFeedPark.Post(id: live.id, visibleTopOffset: live.visibleTopOffset)
        }
        suspendedScrollView = scrollView
        suspendedAnchor = parked ?? suspendedAnchor
        isSuspended = true
#if DEBUG
        onDebugAction?("VIEW suspend pin · \(anchorSummary(in: scrollView))")
#endif
        removePrependSnapshot()
        cancelPendingWork()

        let updates = pendingUpdates
        pendingUpdates.removeAll()
        pendingPinByIdentity = false
        updates.forEach { $0.apply() }
    }

    func resumePositionTracking() {
        isSuspended = false
        let returningFromNavigation = suspendedAnchor != nil
        let remounted = returningFromNavigation && suspendedScrollView !== scrollView
        let anchor = suspendedAnchor ?? parked
        suspendedAnchor = nil
        suspendedScrollView = nil
#if DEBUG
        onDebugAction?(
            "VIEW resume pin · \(anchor.map { "\(shortID($0.id)) @ \(String(format: "%.1f", $0.visibleTopOffset))" } ?? "none") · \(viewportDebugSummary())"
        )
#endif
        guard let anchor else { return }
        parked = anchor
        // A retained List needs only offset correction. A new List may still
        // be at its initial position and needs to materialize the saved row.
        startSettling(anchor: (anchor.id, anchor.visibleTopOffset), extended: true, bringOnScreen: remounted)
        if returningFromNavigation { viewportRestoreGeneration = anchorGeneration }
    }

    func beginProgrammaticScroll() {
        cancelAutomaticLayoutProtection()
        if bannerRevealAnimator != nil { removePrependSnapshot() }
        isParkedAtContentTop = false
        isProgrammaticScrollInProgress = true
        settleTask?.cancel()
        settleTask = nil
        anchorGeneration += 1
        // A cover taken before held posts were inserted stays up through this scroll.
    }

    func coverCurrentViewport() {
        guard let scrollView, scrollView.window != nil else { return }
        coverViewport(in: scrollView)
    }

    func liftNavigationCover() {
        removePrependSnapshot()
    }

    func cancelProgrammaticScroll() {
        isProgrammaticScrollInProgress = false
        scheduleFlush()
    }

    /// Bottom inserts must not run a leftover prepend settle / restore pin.
    func cancelPendingSettle() {
#if DEBUG
        if settleTask != nil || parked != nil {
            onDebugAction?(
                "SETTLE cancelled · pin \(parked.map { shortID($0.id) } ?? "none") · \(anchorSummary(in: scrollView))"
            )
        }
#endif
        anchorGeneration += 1
        settleTask?.cancel()
        settleTask = nil
        removePrependSnapshot()
        onPrependCoverEnded?()
    }

    /// Home means the beginning of the list, including any rows before the first
    /// post. Pinning the first post instead skips the already-seen banner and
    /// makes the next viewport sample contradict the optimistic at-top flag.
    func scrollToContentTop(animated: Bool = false) async -> Bool {
        guard let scrollView, !isProgrammaticScrollInProgress else { return false }
        beginProgrammaticScroll()
        let generation = anchorGeneration
        let lastScrollAtStart = lastUserScrollAt
        func stillOwnsScroll() -> Bool {
            !Task.isCancelled && generation == anchorGeneration && !isSuspended
                && self.scrollView === scrollView && lastUserScrollAt == lastScrollAtStart
                && !scrollView.isDragging && !scrollView.isTracking
        }
        parked = nil
        var restoreSelfSizing: (() -> Void)?
        defer {
            restoreSelfSizing?()
            if generation == anchorGeneration { liftNavigationCover() }
            isProgrammaticScrollInProgress = false
            if !pendingUpdates.isEmpty { scheduleFlush() }
        }
        guard stillOwnsScroll() else { return false }
        if animated, prependSnapshot == nil, scrollView.window != nil {
            let initialOffset = scrollView.contentOffset.y
            let initialHeight = scrollView.contentSize.height
            let initialInset = scrollView.adjustedContentInset.top
            if #available(iOS 16.0, *), let collectionView = scrollView as? UICollectionView {
                let previous = collectionView.selfSizingInvalidation
                collectionView.selfSizingInvalidation = .disabled
                restoreSelfSizing = { collectionView.selfSizingInvalidation = previous }
            }
            scrollView.setContentOffset(
                CGPoint(x: scrollView.contentOffset.x, y: -scrollView.adjustedContentInset.top),
                animated: true
            )
            // Run one native animation. If self-sizing stops it short after
            // real progress, finish at the edge under the same cover as inserts.
            var previousOffset = initialOffset
            var stationarySamples = 0
            var landed = false
            for _ in 0..<40 {
                guard stillOwnsScroll() else { break }
                let y = scrollView.contentOffset.y
                let inset = scrollView.adjustedContentInset.top
                if abs(y + inset) <= 0.5 {
                    landed = true
                    break
                }
                stationarySamples = abs(y - previousOffset) <= 0.5 ? stationarySamples + 1 : 0
                let resized = abs(scrollView.contentSize.height - initialHeight) > 0.5
                    || abs(inset - initialInset) > 0.5
                if resized, y < initialOffset - 0.5, stationarySamples >= 4 {
                    coverCurrentViewport()
                    landed = true
                    break
                }
                previousOffset = y
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            guard stillOwnsScroll(), landed || abs(scrollView.contentOffset.y + scrollView.adjustedContentInset.top) <= 5 else {
                if generation == anchorGeneration, !scrollView.isDragging, !scrollView.isTracking,
                   lastUserScrollAt == lastScrollAtStart {
                    scrollView.setContentOffset(scrollView.contentOffset, animated: false)
                    if let live = visibleAnchor(in: scrollView) {
                        rememberAnchor(id: live.id, visibleTopOffset: live.visibleTopOffset)
                    }
                }
                return false
            }
        }
        restoreSelfSizing?()
        restoreSelfSizing = nil

        // Applying a queued prepend can itself enqueue another batch during
        // SwiftUI reconciliation. Drain those together before revealing the top.
        // Bound the wait so a busy relay cannot keep navigation open indefinitely.
        for _ in 0..<4 {
            guard stillOwnsScroll() else { return false }
            scrollView.layoutIfNeeded()
            guard !pendingUpdates.isEmpty else { break }
            coverCurrentViewport()
            let updates = pendingUpdates
            pendingUpdates.removeAll()
            pendingPinByIdentity = false
            updates.forEach { $0.apply() }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        guard stillOwnsScroll() else { return false }
        scrollView.layoutIfNeeded()
        scrollView.setContentOffset(
            CGPoint(x: scrollView.contentOffset.x, y: -scrollView.adjustedContentInset.top),
            animated: false
        )
        scrollView.layoutIfNeeded()
        guard stillOwnsScroll(), pendingUpdates.isEmpty else { return false }
        rememberContentTop()
        return isParkedAtContentTop
    }

    func rememberContentTop() {
        guard let scrollView, NXFeedViewport.isOffsetAtTop(
            contentOffsetY: scrollView.contentOffset.y,
            insetTop: scrollView.adjustedContentInset.top
        ) else { return }
        // The first post can sit below a leading banner. Keep that actual
        // position, so a subsequent row update doesn't pin it over the banner.
        if let live = visibleAnchor(in: scrollView) {
            rememberAnchor(id: live.id, visibleTopOffset: live.visibleTopOffset)
        }
        isParkedAtContentTop = true
    }

    /// Animated unread jump. Self-sizing is frozen so estimated row heights cannot
    /// pop mid-flight. The follow-up pin is covered only when it would snap.
    func animateItemToVisibleTop(id: String, indexPath: IndexPath, in scrollView: UIScrollView) async {
        beginProgrammaticScroll()
        rememberAnchor(id: id, visibleTopOffset: 0)

        let collectionView = scrollView as? UICollectionView
        var restoredSelfSizing: (() -> Void)?
        if #available(iOS 16.0, *), let collectionView {
            let previous = collectionView.selfSizingInvalidation
            collectionView.selfSizingInvalidation = .disabled
            restoredSelfSizing = { collectionView.selfSizingInvalidation = previous }
        }

        let coveredBeforeScroll = prependSnapshot != nil
        if coveredBeforeScroll {
            // Held posts were just inserted under this cover. One jump, no hidden animation.
            UIView.performWithoutAnimation {
                scrollToItem(at: indexPath, in: scrollView)
                scrollView.layoutIfNeeded()
            }
        } else if let collectionView {
            collectionView.scrollToItem(at: indexPath, at: .top, animated: true)
        } else if let tableView = scrollView as? UITableView {
            tableView.scrollToRow(at: indexPath, at: .top, animated: true)
        }

        if !coveredBeforeScroll {
            var previousOffset: CGFloat?
            var stableSamples = 0
            for _ in 0..<40 {
                if scrollView.isDragging || scrollView.isTracking {
                    restoredSelfSizing?()
                    liftNavigationCover()
                    isProgrammaticScrollInProgress = false
                    scheduleFlush()
                    return
                }
                let currentOffset = scrollView.contentOffset.y
                if let previousOffset, abs(previousOffset - currentOffset) < 0.5 {
                    stableSamples += 1
                } else {
                    stableSamples = 0
                }
                previousOffset = currentOffset
                // A stationary, aligned target needs only one quiet interval.
                // Keep the longer settling window for estimated or shifting rows.
                if stableSamples >= 3 || (stableSamples == 1 && isItemAtVisibleTop(id: id)) { break }
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
        }

        let frozeSelfSizing = restoredSelfSizing != nil
        let misalignment = visibleTopMisalignment(for: id, in: scrollView) ?? .greatestFiniteMagnitude
        let rowHeight = visibleRowHeight(for: id, in: scrollView)
        let alreadyCovered = prependSnapshot != nil
        let shouldCover = alreadyCovered || NXUnreadNavigation.shouldCoverPostAnimationCorrection(
            misalignment: misalignment,
            rowHeight: rowHeight,
            frozeSelfSizing: frozeSelfSizing
        )
#if DEBUG
        onDebugAction?(
            String(
                format: "UNREAD land · %@ · misalignment %.1f · %@",
                shortID(id),
                misalignment == .greatestFiniteMagnitude ? -1 : misalignment,
                shouldCover ? "one correction" : "clean"
            )
        )
#endif

        if shouldCover && !alreadyCovered {
            coverViewport(in: scrollView)
        }
        restoredSelfSizing?()
        scrollView.layoutIfNeeded()
        // One layout pass after self-sizing turns back on, then one offset correction.
        await Task.yield()
        try? await Task.sleep(nanoseconds: 16_000_000)
        if scrollView.window != nil, !scrollView.isDragging, !scrollView.isTracking {
            scrollView.layoutIfNeeded()
            UIView.performWithoutAnimation {
                _ = restore(anchor: (id, 0), in: scrollView, bringOnScreen: false)
                scrollView.layoutIfNeeded()
            }
        }
        liftNavigationCover()

        isProgrammaticScrollInProgress = false
        if !Task.isCancelled, isItemAtVisibleTop(id: id) {
            // List can publish a delayed estimate replacement after a clean
            // landing. Protect only this recent navigation, never an old park.
            unreadLandingProtection = (id, CACurrentMediaTime() + 2)
        }
        scheduleFlush()
    }

    private func cancelAutomaticLayoutProtection() {
        unreadLandingProtection = nil
        unreadLayoutRepairTask?.cancel()
        unreadLayoutRepairTask = nil
        collapsedLayoutAnchor = nil
        layoutCollapseRecoveryTask?.cancel()
        layoutCollapseRecoveryTask = nil
    }

    private func scheduleLayoutCollapseRecovery(in scrollView: UIScrollView, previousHeight: CGFloat?) {
        let height = scrollView.contentSize.height
        guard let previousHeight, previousHeight > 0, height > 0,
              height < previousHeight / 2,
              !itemIDs.isEmpty, height / CGFloat(itemIDs.count) < NXUnreadNavigation.estimatedRowHeightThreshold,
              scrollView.window != nil, !isSuspended, !isLayoutUpdating,
              !isParkedAtContentTop, !isUserScrollingOrRecently(in: scrollView),
              layoutCollapseRecoveryTask == nil,
              let anchor = lastLive ?? parked, itemIDs.contains(anchor.id) else { return }
        collapsedLayoutAnchor = anchor
        layoutCollapseRecoveryTask = Task { @MainActor [weak self] in
            await Task.yield()
            guard !Task.isCancelled, let self else { return }
            self.layoutCollapseRecoveryTask = nil
            self.collapsedLayoutAnchor = nil
            guard !self.isSuspended, !self.isLayoutUpdating,
                  self.itemIDs.contains(anchor.id),
                  let scrollView = self.scrollView, scrollView.window != nil,
                  !self.isUserScrollingOrRecently(in: scrollView) else { return }
#if DEBUG
            self.onDebugAction?("LAYOUT collapse recovery · pin \(self.shortID(anchor.id)) @ \(String(format: "%.1f", anchor.visibleTopOffset)) · \(self.viewportDebugSummary())")
#endif
            self.coverViewport(in: scrollView)
            self.startSettling(anchor: (anchor.id, anchor.visibleTopOffset), extended: true, bringOnScreen: false)
        }
    }

    private func scheduleUnreadLayoutRepair(in scrollView: UIScrollView) {
        guard let protection = unreadLandingProtection,
              CACurrentMediaTime() <= protection.expiresAt,
              !isSuspended, !isLayoutUpdating,
              !isUserScrollingOrRecently(in: scrollView),
              unreadLayoutRepairTask == nil else { return }
        unreadLayoutRepairTask = Task { @MainActor [weak self] in
            // Let UIKit finish its own offset compensation before measuring.
            await Task.yield()
            guard !Task.isCancelled, let self else { return }
            self.unreadLayoutRepairTask = nil
            guard let current = self.unreadLandingProtection, current.id == protection.id,
                  CACurrentMediaTime() <= current.expiresAt,
                  !self.isSuspended, !self.isLayoutUpdating,
                  let scrollView = self.scrollView, scrollView.window != nil,
                  !self.isUserScrollingOrRecently(in: scrollView),
                  let displacement = self.visibleTopMisalignment(for: current.id, in: scrollView),
                  displacement.isFinite,
                  abs(displacement) > NXUnreadNavigation.pinTolerance else { return }
#if DEBUG
            self.onDebugAction?(
                "UNREAD late layout · pin \(self.shortID(current.id)) · displacement \(String(format: "%.1f", displacement)) · \(self.viewportDebugSummary())"
            )
#endif
            self.coverViewport(in: scrollView)
            self.startSettling(anchor: (current.id, 0), extended: true, bringOnScreen: false)
        }
    }

    func isItemAtVisibleTop(id: String) -> Bool {
        guard let scrollView, scrollView.window != nil,
              liveVisiblePostID() == id,
              let misalignment = visibleTopMisalignment(for: id, in: scrollView) else { return false }
        return misalignment.isFinite && abs(misalignment) <= NXUnreadNavigation.pinTolerance
    }

    func isItemAtOrAboveVisibleTop(id: String) -> Bool {
        guard let scrollView, scrollView.window != nil,
              let displacement = visibleTopMisalignment(for: id, in: scrollView) else { return false }
        return displacement.isFinite && displacement <= NXUnreadNavigation.pinTolerance
    }

    private func visibleTopMisalignment(for id: String, in scrollView: UIScrollView) -> CGFloat? {
        guard let frame = visibleRowFrame(for: id, in: scrollView) else { return nil }
        return NXFeedViewport.offsetFromVisibleTop(
            itemMinY: frame.minY,
            contentOffsetY: scrollView.contentOffset.y,
            insetTop: scrollView.adjustedContentInset.top
        )
    }

    private func visibleRowHeight(for id: String, in scrollView: UIScrollView) -> CGFloat? {
        visibleRowFrame(for: id, in: scrollView)?.height
    }

    private func visibleRowFrame(for id: String, in scrollView: UIScrollView) -> CGRect? {
        guard let itemIndex = itemIDs.firstIndex(of: id),
              let indexPath = NXFeedIndexMapping.indexPath(
                forItemIndex: itemIndex,
                sectionCounts: sectionCounts(in: scrollView),
                itemCount: itemIDs.count,
                leadingNonPostRows: leadingNonPostRowCount,
                trailingNonPostRows: trailingNonPostRowCount
              ) else { return nil }
        return itemFrame(at: indexPath, in: scrollView)
    }

    /// Pins `id` to the visible top. No-ops when it is already there so an unread
    /// animation that landed correctly is not followed by a second scrollToItem jump.
    func pinItemToVisibleTop(id: String) {
        guard let scrollView, scrollView.window != nil else {
            rememberAnchor(id: id, visibleTopOffset: 0)
            return
        }
        rememberAnchor(id: id, visibleTopOffset: 0)

        guard let itemIndex = itemIDs.firstIndex(of: id),
              let indexPath = NXFeedIndexMapping.indexPath(
                forItemIndex: itemIndex,
                sectionCounts: sectionCounts(in: scrollView),
                itemCount: itemIDs.count,
                leadingNonPostRows: leadingNonPostRowCount,
                trailingNonPostRows: trailingNonPostRowCount
              ) else {
            restore(anchor: (id, 0), in: scrollView, bringOnScreen: true)
            return
        }

        guard let minY = itemMinY(at: indexPath, in: scrollView) else {
            restore(anchor: (id, 0), in: scrollView, bringOnScreen: true)
            return
        }

        let visibleTopOffset = NXFeedViewport.offsetFromVisibleTop(
            itemMinY: minY,
            contentOffsetY: scrollView.contentOffset.y,
            insetTop: scrollView.adjustedContentInset.top
        )
        guard abs(visibleTopOffset) > 1.5 else { return }

        let visibleMinY = scrollView.contentOffset.y
        let visibleMaxY = visibleMinY + scrollView.bounds.height
        let isOnScreen = minY < visibleMaxY && minY + 1 > visibleMinY
        restore(anchor: (id, 0), in: scrollView, bringOnScreen: !isOnScreen)
    }

    var translationIsActive: Bool {
        !isSuspended && !isProgrammaticScrollInProgress && scrollView?.window != nil
    }

    var canAnimateTranslation: Bool {
        guard translationIsActive, let scrollView else { return false }
        return !isUserScrollingOrRecently(in: scrollView) && prependSnapshot == nil
    }

    func performAnchored(
        reason: String = "row layout change",
        pinByIdentity: Bool = false,
        _ update: @escaping () -> Void
    ) {
        let pendingUpdate = PendingUpdate(reason: reason, apply: update)
        if isSuspended {
            update()
            return
        }

        guard let scrollView, scrollView.window != nil else {
#if DEBUG
            onDebugAction?(
                "PIN skipped · no window · \(reason) · parked \(parked.map { shortID($0.id) } ?? "none")"
            )
#endif
            update()
            return
        }

        if shouldDeferAnchoredUpdates?() == true
            || isProgrammaticScrollInProgress
            || isUserScrollingOrRecently(in: scrollView)
            || settleTask != nil
            || prependSnapshot != nil {
            pendingUpdates.append(pendingUpdate)
            pendingPinByIdentity = pendingPinByIdentity || pinByIdentity
#if DEBUG
            onDebugAction?(
                "queued \(reason) while \(scrollMotion(in: scrollView)) · \(itemIDs.count) posts · pending \(pendingUpdates.count) · \(anchorSummary(in: scrollView))"
            )
#endif
            scheduleFlush()
        } else {
            applyAnchored([pendingUpdate], pinByIdentity: pinByIdentity)
        }
    }

    private func scheduleFlush() {
        guard flushTask == nil else { return }
        flushTask = Task { @MainActor [weak self] in
            guard let self else { return }
            while self.shouldDeferAnchoredUpdates?() == true
                    || self.isProgrammaticScrollInProgress
                    || self.scrollView.map({ self.isUserScrollingOrRecently(in: $0) }) == true
                    || self.settleTask != nil
                    || self.prependSnapshot != nil {
                try? await Task.sleep(nanoseconds: 50_000_000)
                guard !Task.isCancelled else { return }
            }
            let updates = self.pendingUpdates
            let pinByIdentity = self.pendingPinByIdentity
            self.pendingUpdates.removeAll()
            self.pendingPinByIdentity = false
            self.flushTask = nil
#if DEBUG
            if !updates.isEmpty {
                let reasons = updates.map(\.reason).uniqued()
                self.onDebugAction?(
                    "scroll idle · applying \(updates.count) queued update\(updates.count == 1 ? "" : "s") [\(reasons.joined(separator: ", "))] · \(self.anchorSummary(in: self.scrollView))"
                )
            }
#endif
            self.applyAnchored(updates, pinByIdentity: pinByIdentity)
        }
    }

    private func isUserScrollingOrRecently(in scrollView: UIScrollView) -> Bool {
        scrollView.isDragging
            || scrollView.isDecelerating
            || scrollView.isTracking
            || (lastUserScrollAt > 0 && CACurrentMediaTime() - lastUserScrollAt < 0.5)
    }

    private func applyAnchored(_ updates: [PendingUpdate], pinByIdentity: Bool) {
        guard !updates.isEmpty else { return }

        let oldIDs = itemIDs
        let leadingRowsBefore = leadingNonPostRowCount
        let wasParkedAtContentTop = isParkedAtContentTop
        let cellsBefore = scrollView.map { renderedCellCount(in: $0) }
        // A queued update can flush after deceleration or a native layout pass
        // has moved beyond the last parked sample.
        // Capture the real top edge immediately before mutating the List so a deferred
        // removal never restores or reasons about that stale drag-time post.
        let liveBefore = scrollView.flatMap { visibleAnchor(in: $0) }.map {
            NXFeedPark.Post(id: $0.id, visibleTopOffset: $0.visibleTopOffset)
        }
        let originalRowY = liveBefore.map { lastContentOffsetY + lastInsetTop + $0.visibleTopOffset }
        let recentUnread: NXFeedPark.Post?
        if let protection = unreadLandingProtection,
           CACurrentMediaTime() <= protection.expiresAt,
           oldIDs.contains(protection.id),
           let scrollView, !isUserScrollingOrRecently(in: scrollView) {
            // A page can arrive in the same layout turn as a late resize,
            // before its repair task runs. Preserve the successful landing.
            recentUnread = NXFeedPark.Post(id: protection.id, visibleTopOffset: 0)
        } else {
            recentUnread = nil
        }
        let updateReasons = updates.map(\.reason)
        // Show again removes the banner's gap above the reading post. Carrying
        // that positive offset forward can leave a short restored unread at the
        // live top edge, outside the button's strictly-upward search range.
        let unreadRevealAnchor = updateReasons.contains(NXFeedViewport.unreadRevealCoverReason)
            ? liveBefore.map { NXFeedPark.Post(id: $0.id, visibleTopOffset: min(0, $0.visibleTopOffset)) }
            : nil
        let collapseAnchor = collapsedLayoutAnchor.flatMap { oldIDs.contains($0.id) ? $0 : nil }
        let parkedBefore = unreadRevealAnchor ?? recentUnread ?? collapseAnchor ?? liveBefore ?? parked
        if collapseAnchor != nil {
            layoutCollapseRecoveryTask?.cancel()
            layoutCollapseRecoveryTask = nil
            collapsedLayoutAnchor = nil
        }
        if let parkedBefore {
            parked = parkedBefore
        }

        // Photograph the current (correct) viewport before an unanimated
        // mid-feed prepend paints the wrong post at the top. Skip when a
        // restore overlay is already hiding the list — a second cover on the
        // window would show the unrestored top, then lift before the overlay.
        if NXFeedViewport.shouldCoverViewport(updateReasons: updateReasons),
           shouldSkipPrependSnapshot?() != true,
           let scrollView {
            coverViewport(in: scrollView)
        }

        updates.forEach { $0.apply() }

        let addedCount: Int
        let removedCount: Int
        if oldIDs == itemIDs {
            addedCount = 0
            removedCount = 0
        } else {
            let previous = Set(oldIDs)
            let current = Set(itemIDs)
            addedCount = itemIDs.count { !previous.contains($0) }
            removedCount = oldIDs.count { !current.contains($0) }
        }
        // The pre-insert list is already aligned. Wait until UIKit has a cell
        // for every added post before that alignment is allowed to lift the cover.
        // Count removals as well: at-top truncation deletes more rows than this
        // prepend adds, and the old total is then impossible.
        let prependMinimumCellCount = (NXFeedViewport.shouldCoverPrepend(updateReasons: updateReasons)
            || updateReasons.contains(NXFeedViewport.bannerUpdateCoverReason)
            || updateReasons.contains("older posts append"))
            ? cellsBefore.flatMap {
                NXFeedViewport.prependMinimumCellCount(
                    cellsBefore: $0,
                    insertedCount: addedCount + max(0, leadingNonPostRowCount - leadingRowsBefore),
                    removedCount: removedCount + max(0, leadingRowsBefore - leadingNonPostRowCount),
                    itemCount: itemIDs.count + leadingNonPostRowCount
                )
            }
            : nil

#if DEBUG
        if addedCount > 0 || removedCount > 0 {
            onDebugAction?(
                "feed IDs changed · \(oldIDs.count)→\(itemIDs.count) · +\(addedCount)/−\(removedCount) · \(anchorSummary(in: scrollView))"
            )
        }
#endif

        let live = scrollView.flatMap { visibleAnchor(in: $0) }.map {
            NXFeedPark.Post(id: $0.id, visibleTopOffset: $0.visibleTopOffset)
        }
        let target = NXFeedPark.settleTarget(
            parked: parkedBefore,
            newIDs: itemIDs,
            live: live
        )

        switch target {
        case .pin(let post):
            parked = post
            let shifted = parkedBefore.map {
                NXFeedIndexMapping.anchorIndexShifted(oldIDs: oldIDs, newIDs: itemIDs, anchorID: $0.id)
            } ?? false
            let pinTailAppend = NXFeedViewport.shouldPinTailAppend(
                updateReasons: updateReasons,
                oldIDs: oldIDs,
                newIDs: itemIDs,
                anchorID: parkedBefore?.id
            )
            let needsSettling = pinTailAppend || NXFeedViewport.shouldSettleAnchoredUpdate(
                updateReasons: updateReasons,
                pinByIdentity: pinByIdentity,
                anchorIndexShifted: shifted
            )
            // Self-sizing rows can move the live reading row without changing
            // any IDs. Use only its pre-update geometry, never a fallback pin.
            let isRowResize = !needsSettling && !wasParkedAtContentTop
                && liveBefore?.id == post.id && post.visibleTopOffset <= 0
                && oldIDs == itemIDs && leadingRowsBefore == leadingNonPostRowCount
                && updateReasons.allSatisfy { $0 == "media row resized" || $0 == "repost row resolved" || $0 == "translation row resized" }
            guard needsSettling || isRowResize else {
                removePrependSnapshot()
#if DEBUG
                let reasons = updates.map(\.reason).uniqued().joined(separator: ", ")
                onDebugAction?(
                    "applied \(reasons) · pin parked \(shortID(post.id)) · UIKit owns viewport · \(anchorSummary(in: scrollView))"
                )
#endif
                return
            }
            guard let scrollView, scrollView.window != nil else {
                removePrependSnapshot()
                return
            }
            // Tail appends also invalidate estimated heights. Keep the captured
            // viewport covered until UIKit has committed the new rows; correcting
            // against the old layout can settle before the actual append arrives.
            startSettling(
                anchor: (post.id, post.visibleTopOffset),
                extended: needsSettling,
                bringOnScreen: pinByIdentity,
                resizeOrigin: isRowResize ? originalRowY : nil,
                prependMinimumCellCount: prependMinimumCellCount,
                // An explicit unread reveal can replace a taller banner with a
                // shorter post. Net content growth cannot bound that requested pin.
                limitsPrependTravel: !pinTailAppend && !updateReasons.contains(NXFeedViewport.unreadRevealCoverReason),
                tracksTrimmedPrepend: NXFeedViewport.shouldCoverPrepend(updateReasons: updateReasons)
                    && NXFeedViewport.isPrependTrimmingTail(
                        oldIDs: oldIDs,
                        newIDs: itemIDs,
                        insertedCount: addedCount,
                        removedCount: removedCount,
                        anchorID: post.id
                    ),
                tracksRetainedPrepend: NXFeedViewport.shouldCoverPrepend(updateReasons: updateReasons)
                    && leadingRowsBefore == leadingNonPostRowCount
                    && NXFeedViewport.isPrependKeepingRows(oldIDs: oldIDs, newIDs: itemIDs, anchorID: post.id),
                expectedRetainedPrependCellCount: cellsBefore.map { $0 + addedCount },
                bannerRevealOffsetBefore: unreadRevealAnchor != nil ? liveBefore?.visibleTopOffset : nil,
                keepsContentTop: wasParkedAtContentTop && oldIDs == itemIDs
                    && updateReasons.allSatisfy { $0 == NXFeedViewport.bannerUpdateCoverReason },
                expectedBannerCellCount: leadingRowsBefore != leadingNonPostRowCount
                    ? cellsBefore.map { $0 + addedCount - removedCount + leadingNonPostRowCount - leadingRowsBefore }
                    : nil
            )
        case .retarget(let livePost):
            parked = livePost
            removePrependSnapshot()
#if DEBUG
            onDebugAction?(
                "parked retarget · \(shortID(livePost.id)) (previous id gone or unset) · \(anchorSummary(in: scrollView))"
            )
#endif
        case .skip:
            removePrependSnapshot()
#if DEBUG
            onDebugAction?("parked skip settle · no live visible")
#endif
        }
    }

    private func startSettling(
        anchor: (id: String, visibleTopOffset: CGFloat),
        extended: Bool,
        bringOnScreen: Bool,
        resizeOrigin: CGFloat? = nil,
        prependMinimumCellCount: Int? = nil,
        limitsPrependTravel: Bool = true,
        tracksTrimmedPrepend: Bool = false,
        tracksRetainedPrepend: Bool = false,
        expectedRetainedPrependCellCount: Int? = nil,
        bannerRevealOffsetBefore: CGFloat? = nil,
        keepsContentTop: Bool = false,
        expectedBannerCellCount: Int? = nil
    ) {
        isParkedAtContentTop = keepsContentTop
        anchorGeneration += 1
        let generation = anchorGeneration
        settleTask?.cancel()
        parked = NXFeedPark.Post(id: anchor.id, visibleTopOffset: anchor.visibleTopOffset)

        // Prepends need a few frames for estimated rows to self-size. Ordinary
        // image/repost height changes only need one or two offset corrections.
        // Never run this loop during a user drag: it would fight the scroller.
        let lastScrollAtStart = lastUserScrollAt
        let maxSteps = extended ? 30 : 8
        didLogPrependHold = false
        let startingOffset = scrollView?.contentOffset.y
        let prependContentHeightAtStart = !limitsPrependTravel || prependMinimumCellCount == nil
            ? nil
            : scrollView?.contentSize.height
#if DEBUG
        onDebugAction?(
            "SETTLE start · extended \(extended) · bringOnScreen \(bringOnScreen) · \(viewportDebugSummary()) · anchor \(shortID(anchor.id)) @ \(String(format: "%.1f", anchor.visibleTopOffset))"
        )
#endif

        settleTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var didBringOnScreen = false
            var previousRowY = resizeOrigin
            var progress = NXFeedSettleProgress()
            var committedPrependProgress = NXFeedSettleProgress()
#if DEBUG
            var offsetAfterYield: CGFloat?
            var correctionCount = 0
            var didLogPrependWait = false
            var didLogMissingWindow = false
#endif

            for step in 0..<maxSteps {
                guard !Task.isCancelled,
                      !self.isSuspended,
                      self.anchorGeneration == generation else { return }

                if self.scrollView?.isDragging == true
                    || self.scrollView?.isDecelerating == true
                    || self.scrollView?.isTracking == true {
                    self.lastUserScrollAt = CACurrentMediaTime()
                    self.endPrependSettle(generation: generation)
                    return
                }

                if step == 0 {
                    await Task.yield()
#if DEBUG
                    offsetAfterYield = self.scrollView?.contentOffset.y
#endif
                } else {
                    try? await Task.sleep(nanoseconds: 16_000_000)
                }
                guard !Task.isCancelled,
                      !self.isSuspended,
                      self.anchorGeneration == generation else {
                    return
                }
                guard let scrollView = self.scrollView, scrollView.window != nil else {
                    // Applying the new rows can detach the collection view for
                    // a frame. Ending here lifts the cover on the jumped offset.
#if DEBUG
                    if !didLogMissingWindow {
                        didLogMissingWindow = true
                        self.onDebugAction?("SETTLE window missing · cover stays")
                    }
#endif
                    continue
                }
                guard self.lastUserScrollAt == lastScrollAtStart,
                      !scrollView.isDragging,
                      !scrollView.isDecelerating,
                      !scrollView.isTracking else {
                    self.lastUserScrollAt = CACurrentMediaTime()
                    self.endPrependSettle(generation: generation)
                    return
                }

                let renderedCount = self.renderedCellCount(in: scrollView)
                let cellsLanded = (prependMinimumCellCount.map { renderedCount >= $0 } ?? true)
                    && (expectedBannerCellCount.map { renderedCount == $0 } ?? true)
                if !cellsLanded {
                    // The List update is often committed but not laid out yet, especially
                    // while the unread jump is still resolving row heights.
                    scrollView.layoutIfNeeded()
                }

                if tracksTrimmedPrepend || tracksRetainedPrepend {
                    // Count footer cells too; the minimum post count intentionally
                    // excludes them and cannot establish an exact pure snapshot.
                    let exactSnapshotLanded = !tracksRetainedPrepend
                        || expectedRetainedPrependCellCount.map { renderedCount == $0 } == true
                    committedPrependProgress.observe(
                        geometry: cellsLanded && exactSnapshotLanded ? self.settleGeometry(anchorID: anchor.id, in: scrollView) : nil,
                        corrected: false
                    )
                }

                let shouldBringOnScreen = bringOnScreen && !didBringOnScreen
                let result: RestoreResult
                if cellsLanded, keepsContentTop {
                    // A banner appearing after Home must leave its content visible.
                    // Pinning the old first post would scroll past the new banner.
                    result = self.applyOffset(-scrollView.adjustedContentInset.top,
                        in: scrollView, anchorID: anchor.id, debugLabel: "content top")
                } else if cellsLanded {
                    result = self.restore(
                        anchor: anchor,
                        in: scrollView,
                        bringOnScreen: shouldBringOnScreen,
                        resizeOrigin: previousRowY,
                        prependTravel: prependContentHeightAtStart.map {
                            (offsetAtStart: startingOffset ?? scrollView.contentOffset.y, contentHeightAtStart: $0)
                        },
                        hasStableTrimmedPrependGeometry: tracksTrimmedPrepend && committedPrependProgress.stableSamples >= 3,
                        hasStableRetainedPrependGeometry: tracksRetainedPrepend && committedPrependProgress.stableSamples >= 3
                    )
                } else {
                    result = .unavailable
                }
                if shouldBringOnScreen && result != .unavailable {
                    didBringOnScreen = true
                }

                let geometry = result == .unavailable ? nil : self.settleGeometry(anchorID: anchor.id, in: scrollView)
                if resizeOrigin != nil, let geometry { previousRowY = geometry.anchorFrame.minY }
                progress.observe(geometry: geometry, corrected: result == .corrected)
                let renderedCellCount = self.renderedCellCount(in: scrollView)
#if DEBUG
                if result == .corrected { correctionCount += 1 }
                if let prependMinimumCellCount,
                   renderedCellCount < prependMinimumCellCount,
                   !didLogPrependWait {
                    didLogPrependWait = true
                    self.onDebugAction?(
                        "SETTLE waiting · rendered cells \(renderedCellCount)/\(prependMinimumCellCount) · \(self.viewportDebugSummary())"
                    )
                }
#endif
                // A covered List mutation needs time to replace its estimated heights;
                // two no-op restores immediately after yield do not prove it has settled.
                // A prepend also has to be in UIKit first. The pre-insert list is already
                // aligned, and finishing on it lets the new row push the feed down.
                if NXFeedViewport.shouldFinishAnchoredSettle(
                    stableSamples: progress.stableSamples,
                    step: step,
                    extended: extended,
                    renderedCellCount: renderedCellCount,
                    prependMinimumCellCount: prependMinimumCellCount
                ) {
#if DEBUG
                    self.recordSettlingResult(
                        anchor: anchor,
                        correctionCount: correctionCount,
                        startingOffset: startingOffset,
                        offsetAfterYield: offsetAfterYield
                    )
#endif
                    let revealOrigin = bannerRevealOffsetBefore ?? (keepsContentTop ? anchor.visibleTopOffset : nil)
                    let bannerShift = revealOrigin.flatMap { before in
                        self.visibleTopMisalignment(for: anchor.id, in: scrollView).map { $0 - before }
                    }
                    if keepsContentTop { self.rememberContentTop() }
                    self.endPrependSettle(generation: generation, bannerShift: bannerShift)
                    return
                }
            }

            if self.anchorGeneration == generation {
#if DEBUG
                self.recordSettlingResult(
                    anchor: anchor,
                    correctionCount: correctionCount,
                    startingOffset: startingOffset,
                    offsetAfterYield: offsetAfterYield,
                    timedOut: true
                )
#endif
                if keepsContentTop { self.rememberContentTop() }
                self.endPrependSettle(generation: generation)
            }
        }
    }

#if DEBUG
    private func recordSettlingResult(
        anchor: (id: String, visibleTopOffset: CGFloat),
        correctionCount: Int,
        startingOffset: CGFloat?,
        offsetAfterYield: CGFloat?,
        timedOut: Bool = false
    ) {
        let start = startingOffset.map { String(format: "%.1f", $0) } ?? "?"
        let afterYield = offsetAfterYield.map { String(format: "%.1f", $0) } ?? "?"
        let end = scrollView.map { String(format: "%.1f", $0.contentOffset.y) } ?? "?"
        let outcome = timedOut ? "timeout" : "done"
        let live = " · \(anchorSummary(in: scrollView))"
        onDebugAction?(
            "SETTLE \(outcome) · \(correctionCount)× · y \(start)→\(end) · afterYield \(afterYield) · anchor \(shortID(anchor.id)) @ \(String(format: "%.1f", anchor.visibleTopOffset)) · \(viewportDebugSummary())\(live)"
        )
    }

    func debugCaptureSummary() -> String {
        let live = scrollView.flatMap { visibleAnchor(in: $0) }
        let liveText = live.map { "\(shortID($0.id)) @ \(String(format: "%.1f", $0.visibleTopOffset))" } ?? "none"
        let parkedText = parked.map { "\(shortID($0.id)) @ \(String(format: "%.1f", $0.visibleTopOffset))" } ?? "none"
        return "live \(liveText) · parked \(parkedText) · lookup \(itemIDs.count) posts · leading rows \(leadingNonPostRowCount) · pending \(pendingUpdates.count) · settling \(settleTask != nil) · cover \(prependSnapshot != nil) · suspended \(isSuspended)"
    }

    func debugLiveAnchor() -> (id: String, visibleTopOffset: CGFloat)? {
        guard let scrollView else { return nil }
        return visibleAnchor(in: scrollView)
    }

    private func viewportDebugSummary() -> String {
        guard let scrollView else { return "size ? · remain ? · estRow ?" }
        let y = scrollView.contentOffset.y
        let height = scrollView.bounds.height
        let size = scrollView.contentSize.height
        let remaining = max(0, size - (y + height - scrollView.adjustedContentInset.bottom))
        let prefetch = max(1_200, height * 2.5)
        let estimatedRow = itemIDs.isEmpty ? 0 : size / CGFloat(itemIDs.count)
        return String(
            format: "y %.1f · size %.0f · remain %.0f/%.0f · estRow %.0f · posts %d",
            y, size, remaining, prefetch, estimatedRow, itemIDs.count
        )
    }

    private func scrollMotion(in scrollView: UIScrollView) -> String {
        if scrollView.isDragging || scrollView.isTracking { return "dragging" }
        if scrollView.isDecelerating { return "decelerating" }
        if isProgrammaticScrollInProgress { return "programmatic scroll" }
        if settleTask != nil || prependSnapshot != nil { return "viewport settling" }
        return "recent scrolling"
    }

    private func anchorSummary(in scrollView: UIScrollView?) -> String {
        let anchor = scrollView.flatMap { visibleAnchor(in: $0) } ?? parked.map { ($0.id, $0.visibleTopOffset) }
        let anchorText = anchor.map {
            "anchor \(shortID($0.id)) @ \(String(format: "%.1f", $0.visibleTopOffset))"
        } ?? "anchor none"
        let offset = scrollView.map { String(format: "%.1f", $0.contentOffset.y) } ?? "?"
        return "\(anchorText) · y \(offset)"
    }

    private func shortID(_ id: String) -> String {
        String(id.prefix(8))
    }
#endif

    private enum RestoreResult: Equatable {
        case unavailable
        case aligned
        case corrected
    }

    private func settleGeometry(anchorID: String, in scrollView: UIScrollView) -> NXFeedSettleProgress.Geometry? {
        guard let index = itemIDs.firstIndex(of: anchorID),
              let path = NXFeedIndexMapping.indexPath(
                forItemIndex: index,
                sectionCounts: sectionCounts(in: scrollView),
                itemCount: itemIDs.count,
                leadingNonPostRows: leadingNonPostRowCount,
                trailingNonPostRows: trailingNonPostRowCount
              ),
              let frame = itemFrame(at: path, in: scrollView)
        else { return nil }
        return .init(
            contentHeight: scrollView.contentSize.height,
            offsetY: scrollView.contentOffset.y,
            insetTop: scrollView.adjustedContentInset.top,
            anchorFrame: frame
        )
    }

    @discardableResult
    private func restore(
        anchor: (id: String, visibleTopOffset: CGFloat),
        in scrollView: UIScrollView,
        bringOnScreen: Bool = false,
        resizeOrigin: CGFloat? = nil,
        prependTravel: (offsetAtStart: CGFloat, contentHeightAtStart: CGFloat)? = nil,
        hasStableTrimmedPrependGeometry: Bool = false,
        hasStableRetainedPrependGeometry: Bool = false
    ) -> RestoreResult {
        guard let itemIndex = itemIDs.firstIndex(of: anchor.id) else { return .unavailable }
        let sectionCounts = sectionCounts(in: scrollView)
        guard let indexPath = NXFeedIndexMapping.indexPath(
            forItemIndex: itemIndex,
            sectionCounts: sectionCounts,
            itemCount: itemIDs.count,
            leadingNonPostRows: leadingNonPostRowCount,
            trailingNonPostRows: trailingNonPostRowCount
        ) else { return .unavailable }

        // Never ask UIKit to position a row whose estimated frame is non-finite.
        if bringOnScreen {
            guard itemMinY(at: indexPath, in: scrollView) != nil else { return .unavailable }
            scrollToItem(at: indexPath, in: scrollView)
        }

        guard let frame = itemFrame(at: indexPath, in: scrollView) else { return .unavailable }
        // A resize within or below the reading row needs no compensation.
        if let resizeOrigin, abs(frame.minY - resizeOrigin) <= 0.5 { return .aligned }
        let savedOffset = NXFeedViewport.visibleTopOffsetInsideRow(
            saved: anchor.visibleTopOffset,
            rowHeight: frame.height
        )
        let currentVisibleTopOffset = NXFeedViewport.offsetFromVisibleTop(
            itemMinY: frame.minY,
            contentOffsetY: scrollView.contentOffset.y,
            insetTop: scrollView.adjustedContentInset.top
        )
        let correction = currentVisibleTopOffset - savedOffset
        guard correction.isFinite,
              scrollView.contentOffset.y.isFinite,
              scrollView.contentSize.height.isFinite else { return .unavailable }
        // A tall pin lands past the slack limit. The next sample is on the
        // anchor. Clamping first would pull that pin back and the sample
        // after would apply it again.
        guard abs(correction) > 0.5 else { return bringOnScreen ? .corrected : .aligned }
        if let prependTravel,
           !NXFeedViewport.shouldApplyPrependOffset(
            offsetAtStart: prependTravel.offsetAtStart,
            currentOffset: scrollView.contentOffset.y,
            correction: correction,
            contentHeight: scrollView.contentSize.height,
            contentHeightAtStart: prependTravel.contentHeightAtStart,
            viewportHeight: scrollView.bounds.height,
            hasStableTrimmedPrependGeometry: hasStableTrimmedPrependGeometry,
            hasStableRetainedPrependGeometry: hasStableRetainedPrependGeometry
           ) {
            guard let clamped = NXFeedViewport.prependOffsetClamp(
                offsetAtStart: prependTravel.offsetAtStart,
                currentOffset: scrollView.contentOffset.y,
                correction: correction,
                contentHeight: scrollView.contentSize.height,
                contentHeightAtStart: prependTravel.contentHeightAtStart,
                viewportHeight: scrollView.bounds.height
            ) else {
#if DEBUG
                if !didLogPrependHold {
                    didLogPrependHold = true
                    onDebugAction?(
                        String(
                            format: "SETTLE hold · %+.1f would pass the inserted height · y %.1f",
                            correction,
                            scrollView.contentOffset.y
                        )
                    )
                }
#endif
                return .unavailable
            }
            return applyOffset(clamped, in: scrollView, anchorID: anchor.id, debugLabel: "clamp")
        }

        return applyOffset(
            scrollView.contentOffset.y + correction,
            in: scrollView,
            anchorID: anchor.id,
            debugLabel: String(format: "%+.1f", correction)
        )
    }

    private func applyOffset(
        _ proposedY: CGFloat,
        in scrollView: UIScrollView,
        anchorID: String,
        debugLabel: String
    ) -> RestoreResult {
        let minOffsetY = -scrollView.adjustedContentInset.top
        let maxOffsetY = max(
            minOffsetY,
            scrollView.contentSize.height - scrollView.bounds.height + scrollView.adjustedContentInset.bottom
        )
        let clampedY = min(max(proposedY, minOffsetY), maxOffsetY)
        guard abs(clampedY - scrollView.contentOffset.y) > 0.5 else {
            // A short estimated list may make the requested anchor unreachable.
            // No movement at the clamp is not evidence that the pin succeeded.
            return abs(proposedY - clampedY) <= NXUnreadNavigation.pinTolerance ? .aligned : .unavailable
        }
        var offset = scrollView.contentOffset
        offset.y = clampedY
#if DEBUG
        let beforeY = scrollView.contentOffset.y
#endif
        scrollView.setContentOffset(offset, animated: false)
#if DEBUG
        onDebugAction?(
            String(
                format: "SETTLE %@ · y %.1f→%.1f · %@",
                debugLabel,
                beforeY,
                scrollView.contentOffset.y,
                shortID(anchorID)
            )
        )
#endif
        lastContentOffsetY = scrollView.contentOffset.y
        lastInsetTop = scrollView.adjustedContentInset.top
        return .corrected
    }

    private func visibleAnchor(in scrollView: UIScrollView) -> (id: String, visibleTopOffset: CGFloat)? {
        let indexPaths: [IndexPath]
        if let collectionView = scrollView as? UICollectionView {
            indexPaths = collectionView.indexPathsForVisibleItems
        } else if let tableView = scrollView as? UITableView {
            indexPaths = tableView.indexPathsForVisibleRows ?? []
        } else {
            return nil
        }

        let top = scrollView.contentOffset.y + scrollView.adjustedContentInset.top
        let counts = sectionCounts(in: scrollView)
        // A banner or footer can cross the top edge without representing a post.
        // Filter it before selecting the anchor, rather than falling back to a
        // remembered post after selecting a non-post row.
        let mapping = NXFeedIndexMapping(
            sectionCounts: counts, itemCount: itemIDs.count,
            leadingNonPostRows: leadingNonPostRowCount, trailingNonPostRows: trailingNonPostRowCount
        )
        guard let anchor = mapping.topEdgePost(in: indexPaths, visibleTopY: top, frame: {
            itemFrame(at: $0, in: scrollView)
        }), let id = itemIDs[safe: anchor.index] else { return nil }
        let visibleTopOffset = NXFeedViewport.offsetFromVisibleTop(
            itemMinY: anchor.frame.minY,
            contentOffsetY: scrollView.contentOffset.y,
            insetTop: scrollView.adjustedContentInset.top
        )
        let resolved = (id, visibleTopOffset)
        lastLive = NXFeedPark.Post(id: id, visibleTopOffset: visibleTopOffset)
        lastContentOffsetY = scrollView.contentOffset.y
        lastInsetTop = scrollView.adjustedContentInset.top
        return resolved
    }

    private func itemMinY(at indexPath: IndexPath, in scrollView: UIScrollView) -> CGFloat? {
        itemFrame(at: indexPath, in: scrollView)?.minY
    }

    private func itemFrame(at indexPath: IndexPath, in scrollView: UIScrollView) -> CGRect? {
        let frame: CGRect?
        if let collectionView = scrollView as? UICollectionView {
            frame = collectionView.layoutAttributesForItem(at: indexPath)?.frame
        } else if let tableView = scrollView as? UITableView,
                  tableView.numberOfSections > indexPath.section,
                  tableView.numberOfRows(inSection: indexPath.section) > indexPath.row {
            frame = tableView.rectForRow(at: indexPath)
        } else {
            frame = nil
        }
        guard let frame, NXFeedViewport.isUsableRowFrame(frame) else { return nil }
        return frame
    }

    private func renderedCellCount(in scrollView: UIScrollView) -> Int {
        sectionCounts(in: scrollView).reduce(0, +)
    }

    private func sectionCounts(in scrollView: UIScrollView) -> [Int] {
        if let collectionView = scrollView as? UICollectionView {
            return (0..<collectionView.numberOfSections).map { collectionView.numberOfItems(inSection: $0) }
        }
        if let tableView = scrollView as? UITableView {
            return (0..<tableView.numberOfSections).map { tableView.numberOfRows(inSection: $0) }
        }
        return []
    }

    private func scrollToItem(at indexPath: IndexPath, in scrollView: UIScrollView) {
        if let collectionView = scrollView as? UICollectionView,
           collectionView.numberOfSections > indexPath.section,
           collectionView.numberOfItems(inSection: indexPath.section) > indexPath.item {
            collectionView.scrollToItem(at: indexPath, at: .top, animated: false)
        } else if let tableView = scrollView as? UITableView,
                  tableView.numberOfSections > indexPath.section,
                  tableView.numberOfRows(inSection: indexPath.section) > indexPath.row {
            tableView.scrollToRow(at: indexPath, at: .top, animated: false)
        }
    }

    private func cancelPendingWork() {
        cancelAutomaticLayoutProtection()
        anchorGeneration += 1
        flushTask?.cancel()
        flushTask = nil
        settleTask?.cancel()
        settleTask = nil
        removePrependSnapshot()
    }

    private func coverViewport(in scrollView: UIScrollView) {
        guard prependSnapshot == nil,
              let host = snapshotHostView,
              let window = scrollView.window,
              host.window === window,
              let snapshot = scrollView.snapshotView(afterScreenUpdates: false) else { return }

        // Photograph only the feed. Its overlay host sits below the unread
        // button and navigation chrome, including content behind translucent
        // glass. No holes: the live controls see the same stable backdrop.
        snapshotFrameInWindow = scrollView.convert(scrollView.bounds, to: window)
        snapshotWindow = window
        snapshot.frame = scrollView.convert(scrollView.bounds, to: host)
        snapshot.isUserInteractionEnabled = false
        host.addSubview(snapshot)
        prependSnapshot = snapshot
        prependSnapshotGeneration += 1
        let generation = prependSnapshotGeneration
#if DEBUG
        onDebugAction?("SNAPSHOT cover · feed overlay below controls")
#endif

        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard let self, self.prependSnapshotGeneration == generation else { return }
            // The prepend settle removes its own cover. A slow List update can
            // still be pinning the previous first row when this timer fires.
            guard self.settleTask == nil, self.bannerRevealAnimator == nil else { return }
#if DEBUG
            self.onDebugAction?("SNAPSHOT timeout · removed leftover cover")
#endif
            self.removePrependSnapshot()
        }
    }

    private func endPrependSettle(generation: Int, bannerShift: CGFloat? = nil) {
        guard anchorGeneration == generation else { return }
        settleTask = nil
        scrollView?.layoutIfNeeded()
        // Let the settled offset present under the cover before lifting it.
        Task { @MainActor [weak self] in
            await Task.yield()
            guard let self, self.anchorGeneration == generation else { return }
#if DEBUG
            self.onDebugAction?("SETTLE reveal · \(self.viewportDebugSummary()) · \(self.anchorSummary(in: self.scrollView))")
#endif
            if let bannerShift, self.animateBannerReveal(by: bannerShift, generation: generation) { return }
            self.removePrependSnapshot()
            self.onViewportChange?()
            self.onPrependCoverEnded?()
        }
    }

    /// Reveal the settled banner by sliding the old rendered content to its new
    /// position. UIKit's post heights stay settled throughout; only this temporary
    /// image moves, and the toolbar/unread control remain live above it.
    private func animateBannerReveal(by shift: CGFloat, generation: Int) -> Bool {
        guard !UIAccessibility.isReduceMotionEnabled, shift.isFinite, abs(shift) > 0.5,
              let scrollView, !isUserScrollingOrRecently(in: scrollView),
              abs(shift) < scrollView.bounds.height / 2,
              let snapshot = prependSnapshot, let host = snapshot.superview else { return false }
        let top = max(0, scrollView.adjustedContentInset.top)
        guard snapshot.bounds.height > top else { return false }
        // Clip at the visible content edge: the old safe-area background must
        // not hide the banner as it is exposed above the moving first post.
        var frame = snapshot.frame
        frame.origin.y += top
        frame.size.height -= top
        let clip = UIView(frame: frame)
        clip.clipsToBounds = true
        snapshot.removeFromSuperview()
        snapshot.frame = CGRect(x: 0, y: -top, width: frame.width, height: frame.height + top)
        clip.addSubview(snapshot)
        host.addSubview(clip)
        prependSnapshot = clip
        if let window = snapshotWindow { snapshotFrameInWindow = host.convert(frame, to: window) }
        let animator = UIViewPropertyAnimator(duration: 0.25, curve: .easeInOut) {
            snapshot.transform = CGAffineTransform(translationX: 0, y: shift)
        }
        bannerRevealAnimator = animator
#if DEBUG
        onDebugAction?("BANNER reveal · \(String(format: "%+.1f", shift)) · \(viewportDebugSummary())")
#endif
        animator.addCompletion { [weak self, weak clip] _ in
            guard let self, self.anchorGeneration == generation, self.prependSnapshot === clip else { return }
            self.bannerRevealAnimator = nil
            self.removePrependSnapshot()
            self.onViewportChange?()
            self.onPrependCoverEnded?()
            self.scheduleFlush()
        }
        animator.startAnimation()
        return true
    }

    private func removePrependSnapshot() {
        bannerRevealAnimator?.stopAnimation(true)
        bannerRevealAnimator = nil
        guard prependSnapshot != nil else { return }
        prependSnapshot?.removeFromSuperview()
        prependSnapshot = nil
        snapshotFrameInWindow = nil
        snapshotWindow = nil
        prependSnapshotGeneration += 1
#if DEBUG
        onDebugAction?("SNAPSHOT remove")
#endif
    }

    private func observeScrollGeometry(of scrollView: UIScrollView) {
        scrollObservations.removeAll()
        lastContentOffsetY = scrollView.contentOffset.y
        lastInsetTop = scrollView.adjustedContentInset.top

        scrollObservations.append(scrollView.observe(\.contentInset, options: [.old, .new]) { [weak self] scrollView, _ in
            MainActor.assumeIsolated {
                self?.handleAdjustedContentInsetChange(in: scrollView)
            }
        })
        scrollObservations.append(scrollView.observe(\.adjustedContentInset, options: [.old, .new]) { [weak self] scrollView, _ in
            MainActor.assumeIsolated {
                self?.handleAdjustedContentInsetChange(in: scrollView)
            }
        })
        scrollObservations.append(scrollView.observe(\.contentOffset, options: [.old, .new]) { [weak self] scrollView, change in
            MainActor.assumeIsolated {
                self?.handleContentOffsetChange(in: scrollView, previousOffsetY: change.oldValue?.y)
            }
        })
        scrollObservations.append(scrollView.observe(\.contentSize, options: [.old, .new]) { [weak self] scrollView, change in
            MainActor.assumeIsolated {
                self?.scheduleLayoutCollapseRecovery(in: scrollView, previousHeight: change.oldValue?.height)
#if DEBUG
                if let self, let before = change.oldValue?.height,
                   scrollView.window != nil,
                   abs(scrollView.contentSize.height - before) >= max(200, scrollView.bounds.height / 2) {
                    self.onDebugAction?(String(
                        format: "LAYOUT size · %.1f→%.1f · drag %@ · decelerating %@ · settling %@ · %@",
                        before, scrollView.contentSize.height,
                        scrollView.isDragging.description, scrollView.isDecelerating.description,
                        (self.settleTask != nil).description, self.viewportDebugSummary()
                    ))
                }
#endif
                if change.oldValue?.height != scrollView.contentSize.height {
                    self?.scheduleUnreadLayoutRepair(in: scrollView)
                }
                self?.evaluateApproachingBottom(in: scrollView)
            }
        })
    }

    private func handleContentOffsetChange(in scrollView: UIScrollView, previousOffsetY: CGFloat?) {
        let newOffsetY = scrollView.contentOffset.y
#if DEBUG
        if let previousOffsetY, scrollView.window != nil,
           !isProgrammaticScrollInProgress,
           abs(newOffsetY - previousOffsetY) >= max(200, scrollView.bounds.height / 2) {
            onDebugAction?(String(
                format: "SCROLL displacement · y %.1f→%.1f · drag %@ · decelerating %@ · settling %@ · cover %@ · cached live %@",
                previousOffsetY, newOffsetY, scrollView.isDragging.description,
                scrollView.isDecelerating.description, (settleTask != nil).description,
                (prependSnapshot != nil).description, lastLive.map { shortID($0.id) } ?? "none"
            ))
        }
#endif
        let isFinger = scrollView.isDragging || scrollView.isTracking
        if isFinger || scrollView.isDecelerating {
            if bannerRevealAnimator != nil { removePrependSnapshot() }
            cancelAutomaticLayoutProtection()
            isParkedAtContentTop = false
            lastUserScrollAt = CACurrentMediaTime()
        }
        if isFinger, newOffsetY > lastContentOffsetY + 8 {
            onUserScrolledTowardOlder?()
        }
        if isFinger || scrollView.isDecelerating,
           !isProgrammaticScrollInProgress, let live = visibleAnchor(in: scrollView) {
            parked = NXFeedPark.Post(id: live.id, visibleTopOffset: live.visibleTopOffset)
        }
        lastContentOffsetY = newOffsetY
        lastInsetTop = scrollView.adjustedContentInset.top
        onViewportChange?()
        evaluateApproachingBottom(in: scrollView)
    }

    private func evaluateApproachingBottom(in scrollView: UIScrollView) {
        guard scrollView.window != nil, scrollView.bounds.height > 0 else { return }
        // A prepend settle can park the offset past a collapsed content size.
        // That is not the end of the feed, and it must not request another page.
        guard settleTask == nil, prependSnapshot == nil else { return }
        guard scrollView.contentOffset.y + scrollView.adjustedContentInset.top
                < scrollView.contentSize.height else { return }
        let visibleBottom = scrollView.contentOffset.y
            + scrollView.bounds.height
            - scrollView.adjustedContentInset.bottom
        let remaining = max(0, scrollView.contentSize.height - visibleBottom)
        let prefetchDistance = max(1_200, scrollView.bounds.height * 2.5)
        guard remaining <= prefetchDistance else { return }

        let now = CACurrentMediaTime()
        guard now - lastApproachingBottomSignalAt >= 0.35 else { return }
        lastApproachingBottomSignalAt = now
#if DEBUG
        onDebugAction?(
            String(
                format: "NEAR TAIL · remain %.0f / prefetch %.0f · size %.0f · y %.1f · posts %d · estRow %.0f",
                remaining,
                prefetchDistance,
                scrollView.contentSize.height,
                scrollView.contentOffset.y,
                itemIDs.count,
                itemIDs.isEmpty ? 0 : scrollView.contentSize.height / CGFloat(itemIDs.count)
            )
        )
#endif
        onApproachingBottom?()
    }

    private func handleAdjustedContentInsetChange(in scrollView: UIScrollView) {
        let newInsetTop = scrollView.adjustedContentInset.top
        let oldInsetTop = lastInsetTop
        // UIKit may publish the offset change before the inset notification,
        // updating lastInsetTop first. An explicit Home target must still follow
        // the new top edge even when that makes the recorded inset delta zero.
        let userIsMoving = scrollView.isDragging || scrollView.isDecelerating || scrollView.isTracking
        if userIsMoving { isParkedAtContentTop = false }
        if isParkedAtContentTop, !isSuspended, !userIsMoving {
            lastInsetTop = newInsetTop
            let top = -newInsetTop
            if abs(scrollView.contentOffset.y - top) > 0.5 {
                scrollView.setContentOffset(CGPoint(x: scrollView.contentOffset.x, y: top), animated: false)
            }
            lastContentOffsetY = scrollView.contentOffset.y
            return
        }
        guard abs(newInsetTop - oldInsetTop) > 0.5 else {
            lastInsetTop = newInsetTop
            return
        }

        let isUserScrolling = scrollView.isDragging
            || scrollView.isDecelerating
            || scrollView.isTracking
        if isUserScrolling {
            lastUserScrollAt = CACurrentMediaTime()
        }

        // Live banner / safe-area inset changes should not move the post under the visible top.
        // Skip during a finger drag and for a short time after, so tab-bar minimize
        // inset animation cannot fight the scroller.
        if isSuspended || isUserScrolling || CACurrentMediaTime() - lastUserScrollAt < 0.4 {
            lastInsetTop = newInsetTop
            lastContentOffsetY = scrollView.contentOffset.y
            return
        }

        let currentOffset = scrollView.contentOffset.y
        let desired = NXFeedViewport.contentOffset(
            preservingVisibleContent: lastContentOffsetY,
            oldInsetTop: oldInsetTop,
            newInsetTop: newInsetTop
        )
        let uikitAlreadyPreserved = abs(currentOffset - desired) <= 0.5
        let offsetStillAtLastKnown = abs(currentOffset - lastContentOffsetY) <= 0.5

        lastInsetTop = newInsetTop

        // If the user has scrolled since we last recorded an offset, do not jump back.
        // Compensate only when the offset is still the one we know, or UIKit already
        // applied the exact preservation we want.
        guard offsetStillAtLastKnown || uikitAlreadyPreserved else {
            lastContentOffsetY = currentOffset
            return
        }
        guard !uikitAlreadyPreserved else {
            lastContentOffsetY = currentOffset
            return
        }

        var offset = scrollView.contentOffset
        offset.y = desired
        let minOffsetY = -newInsetTop
        let maxOffsetY = max(
            minOffsetY,
            scrollView.contentSize.height - scrollView.bounds.height + scrollView.adjustedContentInset.bottom
        )
        offset.y = min(max(offset.y, minOffsetY), maxOffsetY)

        scrollView.setContentOffset(offset, animated: false)
        lastContentOffsetY = scrollView.contentOffset.y
    }
}

#if DEBUG
private struct NXReadSyncTestButton: View {
    @ObservedObject var unreadState: NXColumnUnreadState
    let prepared: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label(prepared || unreadState.unreadCount >= 25 ? "Simulate read sync" : "Prepare unread test",
                  systemImage: "testtube.2")
        }
    }
}
#endif

struct NXPostsFeed: View {
    
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.theme) private var theme
    @Environment(\.availableWidth) private var availableWidth
    @Environment(\.availableHeight) private var availableHeight
    
    @ObservedObject private var vm: NXColumnViewModel
    private let posts: [NRPost]
    private let vmInner: NXColumnViewModelInner

    @Environment(\.locale) private var summaryLocale
    @Environment(\.scenePhase) private var summaryPhase
    @State private var summaryLanguage: String?
    @State private var updateIsAtTopSubscription: AnyCancellable?
    @StateObject private var layoutStabilizer = NXFeedLayoutStabilizer()
#if DEBUG
    @ObservedObject private var debugControls = FeedDebugControls.shared
    @State private var readSyncTestPrepared = false
    @State private var readSyncTestStatus = "Local read-sync simulation"
    @State private var readSyncTestTask: Task<Void, Never>?
#endif
    
    init(vm: NXColumnViewModel, posts: [NRPost]) {
        self.vm = vm
        self.posts = posts
        self.vmInner = vm.vmInner
    }

    private var relayFeedRelays: Set<RelayData> {
        guard let config = vm.config else { return [] }

        switch config.columnType {
        case .relays(let feed):
            return feed.relaysData
        case .relayPreview(let relayData):
            return [relayData]
        default:
            return []
        }
    }

    private var feedImageTargetSize: CGSize {
        feedImageRequestTargetSize(
            for: availableWidth,
            availableHeight: availableHeight
        )
    }

    /// Row-based fallback for cases where UIKit has not reported useful content geometry yet.
    private var paginationLeadPostId: String? {
        let leadCount = min(8, max(4, posts.count / 3))
        guard posts.count > leadCount else { return posts.last?.id }
        return posts[posts.count - leadCount].id
    }
    
    var body: some View {
        // Keep List as the top-level scroll container (no GeometryReader parent) so iOS 26
        // tabBarMinimizeBehavior(.onScrollDown) can observe it as the primary scroller.
        List {
            if vm.alreadySeenNewerCount > 0 {
                VStack(spacing: 6) {
                    if vm.alreadySeenNewerCount == 1 {
                        Text("1 newer post already seen")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    else {
                        Text("\(vm.alreadySeenNewerCount) newer posts already seen")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }

                    Button {
                        vm.showAlreadySeenNewerPosts()
                    } label: {
                        HStack(spacing: 5) {
                            if vm.isShowingAlreadySeenNewerPosts {
                                ProgressView()
                                    .controlSize(.mini)
                            }
                            else {
                                Image(systemName: "arrow.counterclockwise")
                                    .imageScale(.small)
                            }
                            Text("Show again")
                        }
                        .contentShape(Rectangle())
                    }
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
                    .buttonStyle(.plain)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .disabled(vm.isShowingAlreadySeenNewerPosts)
                }
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .overlay(alignment: .bottom) {
                    Rectangle()
                        .fill(Color.secondary.opacity(0.25))
                        .frame(height: 1)
                }
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
                .listRowInsets(.init())
            }

            ForEach(posts, id: \.feedRowID) { nrPost in
                NXListRow(nrPost: nrPost, vm: vm) {
                    PostOrThread(nrPost: nrPost, theme: theme, summaryLanguage: summaryLanguage)
                        .environment(\.availableHeight, availableHeight)
                        .environment(\.availableWidth, availableWidth)
                        .environment(
                            \.feedImageRequestTargetSize,
                            feedImageTargetSize
                        )
                        .environment(\.relayFeedRelays, relayFeedRelays)
                        .environment(\.feedLayoutStabilizer, layoutStabilizer)
                }
                .onAppear {
                    if nrPost.id == paginationLeadPostId, let oldest = posts.last {
                        vm.requestNextPageIfNeeded(until: oldest.created_at, trigger: "lead row")
                    }
                }
                .onDisappear {
                    onPostDisappear(nrPost)
                }
                .listRowSeparator(.hidden)
                .listRowInsets(.init(top: 0, leading: 0, bottom: 0, trailing: 0))
            }

            if let oldestPost = posts.last {
                Color.clear
                    .frame(height: 1)
                    .id("pagination-\(oldestPost.id)")
                    .onAppear {
                        vm.requestNextPageIfNeeded(until: oldestPost.created_at, trigger: "tail sentinel")
                    }
                    .listRowSeparator(.hidden)
                    .listRowInsets(.init())

                // Keep this row and its height stable during a drag. Inserting a
                // spinner at page-request time invalidates List's height estimates
                // before the deferred posts append has even started.
                HStack {
                    Spacer()
                    ProgressView()
                        .opacity(vm.isLoadingOlderPage ? 1 : 0)
                    Spacer()
                }
                .frame(height: 44)
                .id("pagination-progress")
                .listRowSeparator(.hidden)
                .listRowInsets(.init())
                .accessibilityLabel("Loading older posts")
                .accessibilityHidden(!vm.isLoadingOlderPage)
            }
        }
        .modifier(MacColumnScrollEdgeEffectModifier())
        .task(id: summaryPhase == .active ? summaryLocale.identifier : nil) {
            guard #available(iOS 26, macCatalyst 26, *), summaryPhase == .active else { return }
            let language = await OnDevicePostModel.shared.available(language: summaryLocale.identifier) ? summaryLocale.identifier : nil
            if !Task.isCancelled, summaryLanguage != language { summaryLanguage = language }
        }
        .withContainerTopOffsetEnvironmentKey()
        .scrollOffsetID(vm.columnVMid)
        .environment(\.defaultMinListRowHeight, 50)
        .listStyle(.plain)
        .introspect(.list, on: .iOS(.v15)) { [weak vm] view in
            guard let vm else { return }
            vm.tableView = view
            syncLayoutPostIDs()
            layoutStabilizer.attach(to: view)
            restorePreparedScrollPositionIfNeeded(in: view)
            DispatchQueue.main.async {
                if vm.tablePrefetcher == nil {
                    vm.tablePrefetcher = NXPostsFeedTablePrefetcher()
                    vm.tablePrefetcher?.columnViewModel = vm
                    view.isPrefetchingEnabled = true
                    view.prefetchDataSource = vm.tablePrefetcher
                }
                vm.tablePrefetcher?.imageRequestTargetSize =
                    feedImageTargetSize
            }
        }
        .introspect(.list, on: .iOS(.v16...)) { [weak vm] view in
            guard let vm else { return }
            vm.collectionView = view
#if NOSTUR_PERF
            FeedBenchmark.shared.attach(view, layout: layoutStabilizer, model: vm)
#endif
            syncLayoutPostIDs()
            layoutStabilizer.attach(to: view)
            restorePreparedScrollPositionIfNeeded(in: view)
            DispatchQueue.main.async {
                if vm.collectionPrefetcher == nil {
                    vm.collectionPrefetcher = NXPostsFeedPrefetcher()
                    vm.collectionPrefetcher?.columnViewModel = vm
                    view.isPrefetchingEnabled = true
                    view.prefetchDataSource = vm.collectionPrefetcher
                }
                vm.collectionPrefetcher?.imageRequestTargetSize =
                    feedImageTargetSize
            }
        }
        .scrollContentBackgroundHidden()
        .background(theme.listBackground)
        .onAppear {
            vmInner.performAnchoredFeedUpdate = { [weak layoutStabilizer, weak vm] reason, update in
                guard let layoutStabilizer else {
                    _ = update()
                    return
                }
                // Pin by offset when the reading post's index shifts (insert or
                // remove above it). Do not scrollToItem — that yanks other Mac columns.
                layoutStabilizer.performAnchored(reason: reason) {
                    let itemIDs = update()
                    // Make the post-ID lookup deterministic for the correction pass rather than
                    // depending on SwiftUI's onChange delivery order after the List mutation.
                    layoutStabilizer.updateItemIDs(
                        itemIDs,
                        leadingNonPostRowCount: vm?.feedLeadingNonPostRowCount ?? 0,
                        trailingNonPostRowCount: itemIDs.isEmpty ? 0 : NXFeedIndexMapping.paginationRowCount
                    )
                }
            }
            vmInner.rememberFeedAnchor = { [weak layoutStabilizer] postID in
                guard let layoutStabilizer, !layoutStabilizer.isRestoringSuspendedViewport else { return }
                layoutStabilizer.rememberAnchor(id: postID)
            }
            vmInner.isFeedViewportMovingOrRecently = { [weak layoutStabilizer] in
                layoutStabilizer?.isViewportMovingOrRecently ?? false
            }
            vmInner.isFeedLayoutUpdating = { [weak layoutStabilizer] in
                layoutStabilizer?.isLayoutUpdating ?? false
            }
            vmInner.isRestoringFeedViewport = { [weak layoutStabilizer] in
                layoutStabilizer?.isRestoringSuspendedViewport ?? false
            }
            layoutStabilizer.shouldDeferAnchoredUpdates = { [weak vm] in
                vm?.isApplyingReadRemoval ?? false
            }
            syncLayoutPostIDs()
            layoutStabilizer.onViewportChange = { [weak vmInner] in
                vmInner?.updateIsAtTopSubject.send()
            }
            layoutStabilizer.onApproachingBottom = { [weak vm] in
                guard let vm, let oldest = vm.currentNRPostsOnScreen.last else { return }
                vm.requestNextPageIfNeeded(
                    until: oldest.created_at,
                    trigger: "2.5-screen threshold"
                )
            }
            layoutStabilizer.onUserScrolledTowardOlder = { [weak vm] in
                vm?.noteUserScrolledTowardOlder()
            }
            layoutStabilizer.shouldSkipPrependSnapshot = { [weak vm] in
                guard let vm, vm.isHidingFeedForRestore else { return false }
                vm.delayRestoreRevealUntilPrependSettles = true
                return true
            }
            layoutStabilizer.onPrependCoverEnded = { [weak vm] in
                guard let vm, vm.delayRestoreRevealUntilPrependSettles else { return }
                vm.delayRestoreRevealUntilPrependSettles = false
                guard vm.isHidingFeedForRestore else { return }
                vm.isHidingFeedForRestore = false
#if DEBUG
                vm.recordFeedAction("RESTORE reveal list")
#endif
            }
#if DEBUG
            layoutStabilizer.onDebugAction = { [weak vm] message in
                vm?.feedActionDebugRecord?(message)
            }
            vm.feedLayoutDebugState = { [weak layoutStabilizer] in
                layoutStabilizer?.debugCaptureSummary() ?? "stabilizer unavailable"
            }
#endif
            vmInner.cancelPendingFeedSettle = { [weak layoutStabilizer] in
                layoutStabilizer?.cancelPendingSettle()
            }
            if vmInner.isPreparingForScrollRestore {
                vm.isHidingFeedForRestore = true
            }
            if let readingID = vmInner.readingPostID ?? vmInner.pendingScrollToPostID {
                layoutStabilizer.rememberAnchor(id: readingID)
            }
            layoutStabilizer.resumePositionTracking()
        }
        .onChange(of: posts.map(\.id)) { _ in
            // The stabilizer must resolve anchors by post identity after insertions/removals.
            // Index paths are not stable when unread posts are inserted above the viewport.
            syncLayoutPostIDs()
            attemptPendingRequestedScroll()
        }
        .onChange(of: vm.alreadySeenNewerCount) { _ in
            syncLayoutPostIDs()
        }
        .onChange(of: feedImageTargetSize) { newTargetSize in
            updatePrefetchImageTargetSize(newTargetSize)
        }
        .onReceive(vmInner.scrollToIndexSubject.compactMap { $0 }) { scrollToIndex in
            guard !vmInner.isPerformingScroll,
                  !vmInner.isPerformingScrollToFirstUnread else {
                return
            }
            
#if DEBUG
            L.og.debug("☘️☘️ \(vm.config?.name ?? "?") NXPostsFeed .isAtTop \(vmInner.isAtTop) scroll request \(scrollToIndex.description) -[LOG]-")
#endif
            
            attemptRequestedScroll(to: scrollToIndex)
        }
        .overlay {
            NXFeedSnapshotHost(stabilizer: layoutStabilizer)
                .ignoresSafeArea(.container, edges: [.top, .bottom])
                .allowsHitTesting(false)
        }
        .overlay {
            if vm.isHidingFeedForRestore {
                theme.listBackground
                    .allowsHitTesting(false)
            }
        }
        .overlay(alignment: .topTrailing) {
            unreadCounterView
        }
#if DEBUG
        .overlay(alignment: .bottomTrailing) {
            if debugControls.isVisible, case .following = vm.config?.columnType {
                VStack(alignment: .trailing, spacing: 4) {
                    Text(readSyncTestStatus)
                        .font(.caption2)
                    NXReadSyncTestButton(unreadState: vmInner.unreadState, prepared: readSyncTestPrepared) {
                        runReadSyncTest()
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(readSyncTestTask != nil || posts.count < 5)
                    .contextMenu {
                        Button("Prepare again") {
                            readSyncTestPrepared = false
                            runReadSyncTest(forcePreparation: true)
                        }
                    }
                }
                .padding(10)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                .padding(10)
            }
        }
#endif
        .onReceive(receiveNotification(.shouldScrollToFirstUnread)) { _ in
            guard vm.isVisible else { return }
            switch NXUnreadNavigation.homeDestination(for: vmInner.unreadState) {
            case .nextUnread: scrollToFirstUnread()
            case .top: scrollToTop()
            }
        }
        .onReceive(receiveNotification(.shouldScrollToTop)) { _ in
            guard vm.isVisible else { return }
            
            scrollToTop()
        }
        
        // Handle going to detail and back
        .onAppear {
            vm.resumeViewUpdates()
            updatePrefetchImageTargetSize(feedImageTargetSize)
            
            // Add updateIsAtTop() debounces - increase debounce time for better performance
            guard updateIsAtTopSubscription == nil else { return }
            updateIsAtTopSubscription = vmInner.updateIsAtTopSubject
                .debounce(for: 0.15, scheduler: RunLoop.main) // Increased from 0.075 for smoother scrolling
                .sink {
                    self._updateIsAtTop()
                }
        }
        .onDisappear {
            // Mark the feed paused before suspending the stabilizer: suspension
            // drains queued updates, which must not remove rows behind detail UI.
            vm.pauseViewUpdates()
#if DEBUG
            readSyncTestTask?.cancel()
            readSyncTestTask = nil
#endif
            // When opening detail, the feed would still update in background using withAnimation { },
            // but because its not visible the hack to keep scroll position doesn't work
            // so we pause() updates (and resume() in onAppear {})
            layoutStabilizer.suspendPositionTracking()
            layoutStabilizer.onViewportChange = nil
            layoutStabilizer.onApproachingBottom = nil
            layoutStabilizer.onUserScrolledTowardOlder = nil
            layoutStabilizer.shouldSkipPrependSnapshot = nil
            layoutStabilizer.onPrependCoverEnded = nil
#if DEBUG
            layoutStabilizer.onDebugAction = nil
            vm.feedLayoutDebugState = nil
#endif
            vmInner.performAnchoredFeedUpdate = nil
            vmInner.rememberFeedAnchor = nil
            vmInner.isFeedViewportMovingOrRecently = nil
            vmInner.isFeedLayoutUpdating = nil
            vmInner.isRestoringFeedViewport = nil
            layoutStabilizer.shouldDeferAnchoredUpdates = nil
            vmInner.cancelPendingFeedSettle = nil
        }
    }

    private func syncLayoutPostIDs() {
        let currentPosts = vm.currentNRPostsOnScreen
        layoutStabilizer.updateItemIDs(
            currentPosts.map(\.id),
            leadingNonPostRowCount: vm.feedLeadingNonPostRowCount,
            trailingNonPostRowCount: posts.isEmpty ? 0 : NXFeedIndexMapping.paginationRowCount,
            replacements: currentPosts.reduce(into: [:]) { replacements, post in
                if post.feedRowID != post.id { replacements[post.feedRowID] = post.id }
            }
        )
    }

    private func updatePrefetchImageTargetSize(_ targetSize: CGSize) {
        vm.tablePrefetcher?.imageRequestTargetSize = targetSize
        vm.collectionPrefetcher?.imageRequestTargetSize = targetSize
    }
    
    @ViewBuilder
    public var unreadCounterView: some View {
        NXUnreadCounterView(
            unreadState: vm.vmInner.unreadState,
            onTap: scrollToFirstUnread,
            onLongPress: scrollToTop
        )
            .padding(.trailing, 10)
            .padding(.top, 5)
    }
    
#if DEBUG
    @MainActor
    private func runReadSyncTest(forcePreparation: Bool = false) {
        guard readSyncTestTask == nil else { return }
        guard !vmInner.isPerformingScroll,
              !vmInner.isPerformingScrollToFirstUnread,
              !vmInner.isPreparingForScrollRestore,
              !layoutStabilizer.isProgrammaticScrollPending,
              !layoutStabilizer.isViewportMovingOrRecently,
              !layoutStabilizer.hasActivePrependCover else {
            readSyncTestStatus = "Wait for scrolling to finish"
            return
        }
        let currentPosts = vm.currentNRPostsOnScreen
        guard currentPosts.count >= 5 else { return }

        if forcePreparation || (!readSyncTestPrepared && vmInner.unreadState.unreadCount < 25) {
            let targetIndex = min(25, currentPosts.count - 3)
            readSyncTestStatus = "Preparing…"
            scrollToIndex(targetIndex)
            readSyncTestTask = Task { @MainActor in
                defer { readSyncTestTask = nil }
                // Let the normal scroll path finish, including delayed row appearances.
                try? await Task.sleep(nanoseconds: 500_000_000)
                for _ in 0..<100 {
                    guard !Task.isCancelled else { return }
                    if !vmInner.isPerformingScroll,
                       !vmInner.isPerformingScrollToFirstUnread,
                       !layoutStabilizer.isProgrammaticScrollPending,
                       !layoutStabilizer.hasActivePrependCover { break }
                    try? await Task.sleep(nanoseconds: 100_000_000)
                }
                guard !Task.isCancelled else { return }
                guard !vmInner.isPerformingScroll,
                      !vmInner.isPerformingScrollToFirstUnread,
                      !layoutStabilizer.isProgrammaticScrollPending,
                      !layoutStabilizer.hasActivePrependCover,
                      let anchor = layoutStabilizer.debugLiveAnchor(),
                      let index = vm.currentNRPostsOnScreen.firstIndex(where: { $0.id == anchor.id }),
                      index > 0 else {
                    readSyncTestStatus = "Could not prepare; try again"
                    return
                }
                vm.prepareDebugUnreadRows(above: anchor.id)
                vmInner.updateIsAtTopSubject.send()
                readSyncTestPrepared = true
                readSyncTestStatus = "Ready: \(index) unread rows above"
                vm.recordFeedAction("READ SYNC TEST prepared · \(index) rows above · \(layoutStabilizer.debugCaptureSummary())")
            }
            return
        }

        readSyncTestPrepared = true
        guard let before = layoutStabilizer.debugLiveAnchor(),
              let visibleIndex = currentPosts.firstIndex(where: { $0.id == before.id }) else {
            readSyncTestStatus = "No visible post; try again"
            return
        }
        let candidates = currentPosts.prefix(visibleIndex).filter {
            vmInner.unreadState.isUnreadTarget($0.id)
        }
        let readIDs = Set(candidates.shuffled().prefix(Int.random(in: 2...5)).map(\.id))
        guard !readIDs.isEmpty else {
            readSyncTestPrepared = false
            readSyncTestStatus = "No unread rows above; hold to prepare again"
            return
        }
        vmInner.unreadState.addDebugSyncedReadIDs(readIDs)
        readSyncTestTask = Task { @MainActor in
            defer { readSyncTestTask = nil }
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard !Task.isCancelled else { return }
            if let after = layoutStabilizer.debugLiveAnchor(), after.id == before.id {
                let delta = after.visibleTopOffset - before.visibleTopOffset
                readSyncTestStatus = String(format: "Read %d · visible post moved %+.1f pt", readIDs.count, Double(delta))
            } else {
                readSyncTestStatus = "Read \(readIDs.count) · top visible post changed"
            }
            vm.recordFeedAction("READ SYNC TEST result · \(readSyncTestStatus) · \(layoutStabilizer.debugCaptureSummary())")
        }
    }
#endif

    private func scrollToFirstUnread() {
#if NOSTUR_PERF
        FeedBenchmark.shared.beginUnreadTap()
#endif
        syncLayoutPostIDs()
        guard !vmInner.isPerformingScrollToFirstUnread else {
#if DEBUG
            vm.recordFeedAction("UNREAD tap · ignored while previous unread scroll is active")
#endif
            return
        }
        guard vmInner.unreadState.unreadCount > 0 else { return }

        if vm.hasHeldNewerPosts {
            layoutStabilizer.coverCurrentViewport()
            vm.releaseHeldNewerPostsForNavigation()
            syncLayoutPostIDs()
        }
        let posts = vm.currentNRPostsOnScreen

        // Walk upward from the post on screen, not from the bottom of the list.
        // After restore, a false appear on a newer row can mark a block as read;
        // the nearest unread above the reading position is still the next tap.
        // Once the feed is idle, the UIKit viewport is authoritative. A row removal
        // can leave readingPostID pointing at the pre-update row even though UIKit
        // preserved a different top-edge row. Using that stale ID makes an adjacent
        // logical jump animate across a much larger physical distance.
        let liveVisibleIndex = layoutStabilizer.liveVisiblePostID().flatMap { visibleID in
            posts.firstIndex(where: { $0.id == visibleID })
        }
        let readingIndex = (vmInner.readingPostID ?? vmInner.pendingScrollToPostID).flatMap { readingID in
            posts.firstIndex(where: { $0.id == readingID })
        }
        let fallbackVisibleIndex = layoutStabilizer.visiblePostID().flatMap { visibleID in
            posts.firstIndex(where: { $0.id == visibleID })
        }
        let start = NXUnreadNavigation.start(
            liveVisibleIndex: liveVisibleIndex,
            readingIndex: readingIndex,
            fallbackVisibleIndex: fallbackVisibleIndex,
            isViewportTransitioning: vmInner.isPreparingForScrollRestore
                || layoutStabilizer.isProgrammaticScrollPending
                || layoutStabilizer.hasActivePrependCover,
            postCount: posts.count
        )
        let startIndex = start.index
        let currentRowAtOrAboveTop = posts[safe: startIndex].map {
            layoutStabilizer.isItemAtOrAboveVisibleTop(id: $0.id)
        } ?? false

        if let index = NXUnreadNavigation.previousUnreadIndex(
            from: startIndex, postCount: posts.count,
            includeStart: liveVisibleIndex == startIndex && currentRowAtOrAboveTop,
            isUnread: { vmInner.unreadState.isUnreadTarget(posts[$0].id) }
        ) {
#if DEBUG
            recordUnreadJump(startIndex: startIndex, startSource: start.source, targetIndex: index)
#endif
            scrollToIndex(index, requiresUnreadTarget: true)
            return
        }

#if DEBUG
        vm.recordFeedAction(
            "UNREAD tap · no target above · anchor \(start.source) \(startIndex)/\(posts.count) · counter \(vmInner.unreadState.unreadCount)"
        )
#endif
        vm.reconcileUnreadPostIDs()
        layoutStabilizer.liftNavigationCover()
    }

#if DEBUG
    private func recordUnreadJump(startIndex: Int, startSource: String, targetIndex: Int) {
        let posts = vm.currentNRPostsOnScreen
        guard posts.indices.contains(targetIndex) else { return }
        let lowerBound = min(targetIndex + 1, posts.count)
        let upperBound = min(max(startIndex, lowerBound), posts.count)
        let crossedPosts = lowerBound < upperBound ? Array(posts[lowerBound..<upperBound]) : []
        let retainedReadPosts = crossedPosts.filter {
            vmInner.unreadIds[$0.id, default: 0] <= 0
        }
        let target = posts[targetIndex]
        let anchorID = posts[safe: min(startIndex, posts.count - 1)]?.shortId ?? "end"

        vm.recordFeedAction(
            "UNREAD tap · \(startSource) \(anchorID)@\(startIndex) → \(target.shortId)@\(targetIndex) · crossed \(crossedPosts.count), retained-read \(retainedReadPosts.count)"
        )

        guard !retainedReadPosts.isEmpty else { return }
        let details = retainedReadPosts.prefix(8).map { post in
            let state = vmInner.unreadIds[post.id].map(String.init) ?? "nil"
            return "\(post.shortId):\(state):\(vmInner.unreadReadReason(for: post.id))"
        }.joined(separator: " · ")
        let remaining = retainedReadPosts.count - min(retainedReadPosts.count, 8)
        vm.recordFeedAction(
            "UNREAD crossed · \(details)\(remaining > 0 ? " · +\(remaining) more" : "")"
        )
    }
#endif
    
    private func scrollToTop() {
        guard !vmInner.isPerformingScroll, !vmInner.isPerformingScrollToFirstUnread else { return }
#if DEBUG
        vm.recordFeedAction("UNREAD top requested · counter \(vmInner.unreadState.unreadCount)")
#endif
        if vm.hasHeldNewerPosts {
            layoutStabilizer.coverCurrentViewport()
            vm.releaseHeldNewerPostsForNavigation()
            syncLayoutPostIDs()
        }
        scrollToIndex(0)
    }

    private func performScrollToIndex(_ scrollToIndex: Int) {
        // While we scroll to previous index here, we are triggering onPostAppearOnce(), which updates markAsRead
        // But it wasn't a real onPostAppearOnce, so we need to avoid that markAsRead. Using isPerformingScroll flag to track that, and prevent re-entrancy.
        vmInner.isPerformingScroll = true
        
        Task { @MainActor in
            let restorePostID = vmInner.requestedScrollPostID
                ?? vmInner.pendingScrollToPostID
            let resolvedScrollToIndex: Int = if let restorePostID,
                                                case .posts(let currentPosts) = vm.viewState,
                                                let currentIndex = currentPosts.firstIndex(where: { $0.id == restorePostID }) {
                currentIndex
            } else {
                scrollToIndex
            }

            // A reveal command can arrive in the same render pass that inserts
            // its target row and removes the banner row. Give List a few layout
            // passes to publish the new UIKit index path before giving up.
            if vmInner.requestedScrollPostID != nil {
                await Task.yield()
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
            var resolvedScrollView: UIScrollView?
            var resolvedIndexPath: IndexPath?
            for _ in 0..<20 {
                if let scrollView = vm.collectionView ?? vm.tableView,
                   let indexPath = feedIndexPath(for: resolvedScrollToIndex, in: scrollView) {
                    resolvedScrollView = scrollView
                    resolvedIndexPath = indexPath
                    break
                }
                try? await Task.sleep(nanoseconds: 16_000_000)
            }
            guard let resolvedScrollView, let indexPath = resolvedIndexPath else {
                vmInner.isPerformingScroll = false
                vmInner.abortPreparedScrollRestore()
                layoutStabilizer.liftNavigationCover()
                return
            }

            if resolvedScrollToIndex == 0, restorePostID == nil {
                vmInner.isAtTop = await layoutStabilizer.scrollToContentTop()
                vmInner.readingPostID = nil
                vmInner.clearScrollRequest()
                vmInner.finishPreparedScrollRestore(reveal: true)
                vmInner.isPerformingScroll = false
                vmInner.updateIsAtTopSubject.send()
                return
            }

            // Disable animations for smoother performance
            UIView.performWithoutAnimation {
                if let collectionView = vm.collectionView {
                    collectionView.scrollToItem(at: indexPath, at: .top, animated: false)
                } else if let tableView = vm.tableView {
                    tableView.scrollToRow(at: indexPath, at: .top, animated: false)
                }
                vmInner.isAtTop = NXFeedViewport.isOffsetAtTop(
                    contentOffsetY: resolvedScrollView.contentOffset.y,
                    insetTop: resolvedScrollView.adjustedContentInset.top
                )
            }

            let rememberedID = restorePostID
                ?? posts[safe: resolvedScrollToIndex]?.id
            if let rememberedID {
                vmInner.readingPostID = rememberedID
                layoutStabilizer.rememberAnchor(id: rememberedID)
                layoutStabilizer.pinItemToVisibleTop(id: rememberedID)
                restoreUnreadIdsAbove(postID: rememberedID)
            }
            
            vmInner.clearScrollRequest()

            for _ in 0..<20 {
                if layoutStabilizer.isParkedLive() { break }
                if let rememberedID {
                    layoutStabilizer.pinItemToVisibleTop(id: rememberedID)
                }
                try? await Task.sleep(nanoseconds: 16_000_000)
            }
            if layoutStabilizer.hasActivePrependCover {
                vm.delayRestoreRevealUntilPrependSettles = true
                vmInner.finishPreparedScrollRestore(reveal: false)
            } else {
                vmInner.finishPreparedScrollRestore(reveal: true)
            }
            vmInner.isPerformingScroll = false
            vmInner.updateIsAtTopSubject.send()
        }
    }

    private func attemptPendingRequestedScroll() {
        guard let requestedIndex = vmInner.scrollToIndexSubject.value else { return }
        attemptRequestedScroll(to: requestedIndex)
    }

    private func attemptRequestedScroll(to requestedIndex: Int) {
        guard !vmInner.isPerformingScroll,
              !vmInner.isPerformingScrollToFirstUnread else { return }
        if let requestedPostID = vmInner.requestedScrollPostID {
            guard let resolvedIndex = posts.firstIndex(where: { $0.id == requestedPostID }) else {
                // The row and scroll command can be published in the same update.
                // Keep the command pending until List has received that row.
                return
            }
            performScrollToIndex(resolvedIndex)
        }
        else {
            performScrollToIndex(requestedIndex)
        }
    }

    private func scrollToIndex(_ scrollToIndex: Int, requiresUnreadTarget: Bool = false) {
        syncLayoutPostIDs()
        let posts = vm.currentNRPostsOnScreen
        vmInner.isPerformingScrollToFirstUnread = true
        let targetPost = posts[safe: scrollToIndex]
        let scrollView: UIScrollView? = vm.collectionView ?? vm.tableView
        guard let scrollView, let targetPost else {
            vmInner.isPerformingScrollToFirstUnread = false
            layoutStabilizer.cancelProgrammaticScroll()
            layoutStabilizer.liftNavigationCover()
            return
        }

        Task { @MainActor in
            // An insertion/banner update and a tap can arrive in one render pass.
            // Resolve the command by identity after List has received that snapshot.
            await Task.yield()
            syncLayoutPostIDs()
            scrollView.layoutIfNeeded()
            // An explicit top request follows the edge even if the old first
            // post has been replaced. A single tap still follows its unread ID.
            let wantsTop = !requiresUnreadTarget && scrollToIndex == 0
            guard let currentIndex = wantsTop ? 0 : vm.currentNRPostsOnScreen.firstIndex(where: { $0.id == targetPost.id }),
                  !requiresUnreadTarget || vmInner.unreadState.isUnreadTarget(targetPost.id) else {
                vmInner.isPerformingScrollToFirstUnread = false
                layoutStabilizer.cancelProgrammaticScroll()
                layoutStabilizer.liftNavigationCover()
                return
            }
            if requiresUnreadTarget ? currentIndex == 0 : scrollToIndex == 0 {
                vmInner.isAtTop = await layoutStabilizer.scrollToContentTop(animated: !reduceMotion)
                vmInner.readingPostID = vmInner.isAtTop ? nil
                    : (layoutStabilizer.liveVisiblePostID() ?? vmInner.readingPostID)
                if vmInner.isAtTop, let newest = vm.currentNRPostsOnScreen.first {
                    // A long press requests the top; it does not prove arrival.
                    // Keep unread and the reading anchor if UIKit stops short.
                    vmInner.holdUnreadAboveReadingPost = false
                    markAllAsRead(reason: "reached content top")
                    Task { @MainActor in vm.prefetch(newest) }
                    performIDCollectionUpdates(for: newest, vm: vm)
                    performUnreadMarkingUpdates(for: newest, vm: vm)
                }
                vmInner.isPerformingScrollToFirstUnread = false
                vmInner.updateIsAtTopSubject.send()
                return
            }
            guard let indexPath = feedIndexPath(for: currentIndex, in: scrollView) else {
                vmInner.isPerformingScrollToFirstUnread = false
                layoutStabilizer.cancelProgrammaticScroll()
                layoutStabilizer.liftNavigationCover()
#if DEBUG
                vm.recordFeedAction("UNREAD aborted · target \(targetPost.shortId) not in rendered snapshot · kept unread")
#endif
                return
            }
            guard !requiresUnreadTarget || layoutStabilizer.isItemAtOrAboveVisibleTop(id: targetPost.id) else {
#if DEBUG
                vm.recordFeedAction("UNREAD aborted · target \(targetPost.shortId) below visible top or unmeasured · kept unread")
#endif
                vmInner.isPerformingScrollToFirstUnread = false
                layoutStabilizer.cancelProgrammaticScroll()
                layoutStabilizer.liftNavigationCover()
                return
            }
            layoutStabilizer.rememberAnchor(id: targetPost.id, visibleTopOffset: 0)
            vmInner.readingPostID = targetPost.id
            vmInner.isAtTop = false
            await layoutStabilizer.animateItemToVisibleTop(
                id: targetPost.id,
                indexPath: indexPath,
                in: scrollView
            )
            finishUnreadScroll(targetPost: targetPost)
        }
    }

    private func restoreUnreadIdsAbove(postID: String) {
        guard case .posts(let currentPosts) = vm.viewState,
              let restoreIndex = currentPosts.firstIndex(where: { $0.id == postID }) else { return }
        vmInner.updateUnreadIds { unreadIds in
            for index in currentPosts.indices where index < restoreIndex {
                let post = currentPosts[index]
                if unreadIds[post.id] == nil || unreadIds[post.id] == 0 {
                    unreadIds[post.id] = 1 + post.parentPosts.count
                }
            }
        }
    }

    private func feedIndexPath(for itemIndex: Int, in scrollView: UIScrollView) -> IndexPath? {
        let counts: [Int]
        if let collectionView = scrollView as? UICollectionView {
            counts = (0..<collectionView.numberOfSections).map { collectionView.numberOfItems(inSection: $0) }
        } else if let tableView = scrollView as? UITableView {
            counts = (0..<tableView.numberOfSections).map { tableView.numberOfRows(inSection: $0) }
        } else {
            return nil
        }
        let postCount = vm.currentNRPostsOnScreen.count
        // A still-rendered older snapshot must not redirect a command to a different row.
        guard NXFeedIndexMapping.indexPath(
            forItemIndex: postCount - 1,
            sectionCounts: counts,
            itemCount: postCount,
            leadingNonPostRows: vm.feedLeadingNonPostRowCount,
            trailingNonPostRows: NXFeedIndexMapping.paginationRowCount
        ) != nil else { return nil }
        return NXFeedIndexMapping.indexPath(
            forItemIndex: itemIndex,
            sectionCounts: counts,
            itemCount: postCount,
            leadingNonPostRows: vm.feedLeadingNonPostRowCount,
            trailingNonPostRows: NXFeedIndexMapping.paginationRowCount
        )
    }

    private func finishUnreadScroll(targetPost: NRPost?) {
        syncLayoutPostIDs()
        if let targetPost, !layoutStabilizer.isItemAtVisibleTop(id: targetPost.id) {
#if DEBUG
            vm.recordFeedAction("UNREAD aborted · target \(targetPost.shortId) not at visible top · kept unread")
#endif
            vmInner.readingPostID = layoutStabilizer.liveVisiblePostID()
            vmInner.isPerformingScrollToFirstUnread = false
            vmInner.updateIsAtTopSubject.send()
            return
        }
        if let targetPost {
#if DEBUG
            let landedID = layoutStabilizer.visiblePostID()
            vm.recordFeedAction(
                "UNREAD settle · target \(targetPost.shortId) · landed \(landedID.map { String($0.prefix(8)) } ?? "none") · \(landedID == targetPost.id ? "match" : "MISMATCH")"
            )
#endif
            // Do not depend on onAppear here: List may reuse an already-visible row and never
            // fire it again. Consume exactly the post selected by the unread index at tap time.
            // Appearance-driven count prefetching is suppressed during the animated scroll, so
            // explicitly schedule the same bounded prefetch for the row where we settle.
            Task { @MainActor in
                vm.prefetch(targetPost)
            }
            performIDCollectionUpdates(for: targetPost, vm: vm)
            performUnreadMarkingUpdates(for: targetPost, vm: vm)
#if NOSTUR_PERF
            FeedBenchmark.shared.landedOnUnread(targetPost.id)
#endif
        }
        vmInner.isPerformingScrollToFirstUnread = false
        vmInner.updateIsAtTopSubject.send()
    }

    private func restorePreparedScrollPositionIfNeeded(in scrollView: UIScrollView) {
        guard vmInner.isPreparingForScrollRestore else { return }
        let restorePostID = vmInner.pendingScrollToPostID ?? vmInner.readingPostID
        let restoreIndex = restorePostID.flatMap { postID in posts.firstIndex(where: { $0.id == postID }) }
            ?? vmInner.pendingScrollToIndex
        guard let restoreIndex, restoreIndex > 0 else { return }

        let sectionCounts: [Int]
        if let collectionView = scrollView as? UICollectionView {
            sectionCounts = (0..<collectionView.numberOfSections).map { collectionView.numberOfItems(inSection: $0) }
        } else if let tableView = scrollView as? UITableView {
            sectionCounts = (0..<tableView.numberOfSections).map { tableView.numberOfRows(inSection: $0) }
        } else {
            return
        }
        guard let indexPath = NXFeedIndexMapping.indexPath(
            forItemIndex: restoreIndex,
            sectionCounts: sectionCounts,
            itemCount: posts.count,
            leadingNonPostRows: vm.feedLeadingNonPostRowCount,
            trailingNonPostRows: NXFeedIndexMapping.paginationRowCount
        ) else { return }

        UIView.setAnimationsEnabled(false)
        if let collectionView = scrollView as? UICollectionView {
            collectionView.scrollToItem(at: indexPath, at: .top, animated: false)
        } else if let tableView = scrollView as? UITableView {
            tableView.scrollToRow(at: indexPath, at: .top, animated: false)
        }
        UIView.setAnimationsEnabled(true)

        if let restorePostID {
            vmInner.readingPostID = restorePostID
            layoutStabilizer.rememberAnchor(id: restorePostID)
        }
        vmInner.isAtTop = false
        vmInner.updateIsAtTopSubject.send()
    }

    private func _updateIsAtTop() {
        guard vm.isVisible, !vm.isViewPaused, !layoutStabilizer.isRestoringSuspendedViewport,
              !vmInner.isPerformingScroll, !vmInner.isPerformingScrollToFirstUnread,
              !layoutStabilizer.hasActivePrependCover else { return }

        // The ScrollOffset proxy reports 0 when it has no subscription, which looks like
        // "at top" and used to send a restored feed into the prepend-at-top path.
        let scrollView: UIScrollView? = vm.collectionView ?? vm.tableView
        guard let scrollView else { return }

        let isAtTopNow = NXFeedViewport.shouldTreatOffsetAsUserAtTop(
            hasWindow: scrollView.window != nil,
            contentOffsetY: scrollView.contentOffset.y,
            insetTop: scrollView.adjustedContentInset.top,
            isPreparingRestore: vmInner.isPreparingForScrollRestore
        )

        // Status-bar tap and a fling never go through scrollToTop(). The long-press
        // path already zeroes the counter; arriving at the top must do the same.
        // A hold only protects posts inserted above the reading row during the
        // brief moment before that row is pinned back down.
        if isAtTopNow && !vmInner.isPreparingForScrollRestore {
            if NXUnreadAtTop.shouldClearAllUnread(
                isAtTop: true,
                isPreparingRestore: false,
                holdUnreadAboveReadingPost: vmInner.holdUnreadAboveReadingPost,
                holdStartedAt: vmInner.holdUnreadAboveReadingPostSince,
                now: Date()
            ) {
                if vm.hasHeldNewerPosts {
                    vm.releaseHeldNewerPostsForNavigation()
                }
                layoutStabilizer.rememberContentTop()
                vmInner.readingPostID = nil
                vmInner.holdUnreadAboveReadingPost = false
                markAllAsRead(reason: "scrolled to top")
            } else {
                let preservedUnreadIDs = vm.flushHeldNewerPostsIfAtTop()
                if !preservedUnreadIDs.isEmpty {
                    // The user reached the previous top. Posts inserted above that
                    // row are not read yet, so the counter keeps them.
                    markAllAsRead(reason: "live at-top, kept held newer", preserving: preservedUnreadIDs)
                }
            }
        }

        guard !vmInner.isPreparingForScrollRestore else { return }
        
        // Only update if the state actually changed
        guard vmInner.isAtTop != isAtTopNow else { return }
        
        vmInner.isAtTop = isAtTopNow
        
#if DEBUG
        L.og.debug("☘️☘️ \(vm.config?.name ?? "?") contentOffset.y: \(scrollView.contentOffset.y) isAtTop: \(isAtTopNow) -[LOG]-")
#endif
    }

    private func onPostDisappear(_ nrPost: NRPost) {
        // Only trigger updateIsAtTop if we're not performing programmatic scrolls
        guard !vmInner.isPerformingScroll && !vmInner.isPerformingScrollToFirstUnread else { return }
        
#if DEBUG
        L.og.debug("☘️☘️ \(vm.config?.name ?? "?") NXPostsFeed.onPostDisappear() -> updateIsAtTop() BEFORE: \(vmInner.isAtTop) -[LOG]-")
#endif
        vmInner.updateIsAtTopSubject.send()
    }
    
    private func markAllAsRead(reason: String, preserving preservedIDs: Set<String> = []) {
        let remaining = NXIncomingFeedPosts.unreadIDsAfterReachingTop(
            unreadIDs: vmInner.unreadIds,
            preservedIDs: preservedIDs
        )
        guard remaining != vmInner.unreadIds else { return }
#if DEBUG
        let unreadRowIDs = vmInner.unreadIds.compactMap { id, unreadCount in
            unreadCount > 0 ? id : nil
        }
        vm.recordFeedAction(
            "UNREAD clear all · \(reason) · \(unreadRowIDs.count) rows · kept \(remaining.count) · restore \(vmInner.isPreparingForScrollRestore) · scroll \(vmInner.isPerformingScroll) · unread-scroll \(vmInner.isPerformingScrollToFirstUnread) · pending-layout \(layoutStabilizer.isProgrammaticScrollPending) · \(vm.feedActionDebugViewport())"
        )
        L.og.debug("☘️☘️ \(vm.config?.name ?? "?") NXPostsFeed.markAllAsRead() · \(reason) · \(unreadRowIDs.count) rows -[LOG]-")
        vmInner.recordUnreadReadReasons(ids: unreadRowIDs.filter { remaining[$0] == nil }, reason: reason)
#endif
        vmInner.unreadIds = remaining
    }
}

private struct MacColumnScrollEdgeEffectModifier: ViewModifier {
    @Environment(\.macColumnScrollEdgeEffectEnabled) private var isEnabled

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *), isEnabled {
            content.scrollEdgeEffectStyle(.soft, for: .top)
        }
        else {
            content
        }
    }
}



func performIDCollectionUpdates(for nrPost: NRPost, vm: NXColumnViewModel) {
    guard nrPost.pendingProofPostID == nil else { return }
    if nrPost.postOrThreadAttributes.parentPosts.isEmpty {
        if (nrPost.kind == 6 || nrPost.kind == 16), let firstQuoteId = nrPost.firstQuoteId {
            vm.markShortIdsSeen([nrPost.shortId, String(firstQuoteId.prefix(8))])
        }
        else {
            vm.markShortIdSeen(nrPost.shortId)
        }
    }
    else {
        let leafIds: Set<String> = Set(nrPost.postOrThreadAttributes.parentPosts.map { $0.shortId } + [nrPost.shortId])
        vm.markShortIdsSeen(leafIds)
    }
}

@MainActor
func performUnreadMarkingUpdates(for nrPost: NRPost, vm: NXColumnViewModel) {
    guard nrPost.pendingProofPostID == nil else { return }
    let vmInner = vm.vmInner
    vm.newestMarkedAsRead = max(nrPost.createdAt, vm.newestMarkedAsRead ?? .distantPast)
    // Early exit if no unread items to process
    guard vmInner.unreadIds[nrPost.id] != 0 else { return }
    
    // Batch unread ID updates
    var idsToMarkAsRead: [String] = []
    var notificationPairs: [(String, UUID)] = []

#if DEBUG
    let readReason = vmInner.isPerformingScrollToFirstUnread
        ? "unread button selected \(nrPost.shortId)"
        : "visible row \(nrPost.shortId)"
    var rowIdsMarkedRead = Set<String>()
#endif
    
    vmInner.updateUnreadIds { unreadIds in
        // Current post
        unreadIds[nrPost.id] = 0
#if DEBUG
        rowIdsMarkedRead.insert(nrPost.id)
#endif
        idsToMarkAsRead.append(nrPost.id)
        notificationPairs.append((nrPost.id, vm.columnVMid))

        // Quote posts
        if (nrPost.kind == 6 || nrPost.kind == 16), let firstQuoteId = nrPost.firstQuoteId {
            idsToMarkAsRead.append(firstQuoteId)
            notificationPairs.append((firstQuoteId, vm.columnVMid))
        }

        // Parent posts
        if !nrPost.parentPosts.isEmpty {
            idsToMarkAsRead.append(contentsOf: nrPost.parentPosts.map(\.id))
            notificationPairs.append(contentsOf: nrPost.parentPosts.map { ($0.id, vm.columnVMid) })
        }

        // Mark remaining posts in feed as read (optimize this heavy operation)
        if let appearedIndex = vm.currentNRPostsOnScreen.firstIndex(where: { $0.id == nrPost.id }) {
            for i in appearedIndex..<vm.currentNRPostsOnScreen.count {
                if vm.currentNRPostsOnScreen[i].pendingProofPostID == nil, unreadIds[vm.currentNRPostsOnScreen[i].id] != 0 {
                    unreadIds[vm.currentNRPostsOnScreen[i].id] = 0
#if DEBUG
                    rowIdsMarkedRead.insert(vm.currentNRPostsOnScreen[i].id)
#endif
                    idsToMarkAsRead.append(vm.currentNRPostsOnScreen[i].id)

                    if vm.currentNRPostsOnScreen[i].isRepost, let firstQuoteId = vm.currentNRPostsOnScreen[i].firstQuoteId {
                        idsToMarkAsRead.append(firstQuoteId)
                    }

                    if !vm.currentNRPostsOnScreen[i].parentPosts.isEmpty {
                        idsToMarkAsRead.append(contentsOf: vm.currentNRPostsOnScreen[i].parentPosts.map(\.id))
                    }
                }
            }
        }
    }

#if DEBUG
    vmInner.recordUnreadReadReasons(ids: rowIdsMarkedRead, reason: readReason)
#endif
    
    vm.markAsRead(idsToMarkAsRead)
    
    for (id, columnId) in notificationPairs {
        FeedsCoordinator.shared.markedAsReadSubject.send((id, columnId))
    }
    
    // Update UI immediately for responsiveness. Read rows stay in the list until
    // the feed leaves the screen, so this marking does not move the viewport.
    vmInner.updateIsAtTopSubject.send()
}
