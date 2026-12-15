//
//  NXColumnViewModelInner.swift
//  Nostur
//
//  Created by Fabian Lachman on 06/01/2025.
//

import SwiftUI
import Combine

private struct NXColumnUnreadSnapshot {
    var ids: [String: Int] = [:]
    var countsForNavigation: [String: Int] = [:]
    var rawCount: Int = 0
}

/// Isolated from `NXColumnViewModelInner` so unread bookkeeping does not
/// invalidate the entire feed. Only a change to the badge count is published.
final class NXColumnUnreadState: ObservableObject {
    @Published private(set) var unreadCount = 0
    private var snapshot = NXColumnUnreadSnapshot()
    private var syncedReadPrefixes: Set<String> = []
    private var syncedReadIDs: Set<String> = []
    private var repostIDs: [String: String] = [:]
    private var parentIDs: [String: [String]] = [:]
#if DEBUG
    private var debugReadIDs: Set<String> = []

    func addDebugSyncedReadIDs(_ ids: Set<String>) {
        debugReadIDs.formUnion(ids)
        publish(snapshot.ids)
    }

#endif

    // Show again overrides synced history only until the row is read or removed.
    private(set) var explicitlyRevealedUnreadIDs: Set<String> = []

    func revealUnreadIDs(_ ids: Set<String>) {
        explicitlyRevealedUnreadIDs.formUnion(ids)
#if DEBUG
        debugReadIDs.subtract(ids)
#endif
        publish(snapshot.ids)
    }

    var unreadIds: [String: Int] {
        snapshot.ids
    }

    var rawUnreadCount: Int { snapshot.rawCount }

    func isUnreadTarget(_ id: String) -> Bool {
        snapshot.countsForNavigation[id, default: 0] > 0
    }

    func isKnownRead(_ id: String) -> Bool {
        syncedReadIDs.contains(id) || syncedReadPrefixes.contains(String(id.prefix(8)))
    }

    func replaceSyncedReadPrefixes(_ prefixes: Set<String>) {
        replaceSyncedReadHistory(ids: syncedReadIDs, prefixes: prefixes)
    }

    func replaceSyncedReadIDs(_ ids: Set<String>) {
        replaceSyncedReadHistory(ids: ids, prefixes: syncedReadPrefixes)
    }

    func replaceSyncedReadHistory(ids: Set<String>, prefixes: Set<String>) {
        guard ids != syncedReadIDs || prefixes != syncedReadPrefixes else { return }
        syncedReadIDs = ids
        syncedReadPrefixes = prefixes
        publish(snapshot.ids)
    }

    func replacePostReferences(for posts: [NRPost]) {
        var reposts: [String: String] = [:]
        var parents: [String: [String]] = [:]
        for post in posts {
            if post.isRepost { reposts[post.id] = post.firstQuoteId }
            let context = post.postOrThreadAttributes.parentPosts
            if !context.isEmpty { parents[post.id] = context.map(\.id) }
        }
        guard reposts != repostIDs || parents != parentIDs else { return }
        repostIDs = reposts
        parentIDs = parents
        publish(snapshot.ids)
    }

    fileprivate func replaceUnreadIds(_ unreadIds: [String: Int]) {
        guard unreadIds != snapshot.ids else { return }
        publish(unreadIds)
    }

    private func publish(_ unreadIds: [String: Int]) {
        explicitlyRevealedUnreadIDs = explicitlyRevealedUnreadIDs.filter { unreadIds[$0, default: 0] > 0 }
#if DEBUG
        debugReadIDs = debugReadIDs.filter { unreadIds[$0, default: 0] > 0 }
#endif
        func isRead(_ id: String) -> Bool {
#if DEBUG
            if debugReadIDs.contains(id) { return true }
#endif
            return isKnownRead(id)
        }
        var eligible = unreadIds
        if !unreadIds.isEmpty {
            for (id, count) in unreadIds where count > 0 {
#if DEBUG
                if debugReadIDs.contains(id) { eligible[id] = 0; continue }
#endif
                if explicitlyRevealedUnreadIDs.contains(id) { continue }
                if isRead(id) || repostIDs[id].map(isRead) == true {
                    eligible[id] = 0
                } else if count > 1, let parents = parentIDs[id] {
                    eligible[id] = min(count, 1 + parents.filter { !isRead($0) }.count)
                }
            }
        }
        let count = eligible.values.reduce(0, +)
        snapshot = NXColumnUnreadSnapshot(
            ids: unreadIds,
            countsForNavigation: eligible,
            rawCount: unreadIds.values.reduce(0, +)
        )
        if count != unreadCount { unreadCount = count }
    }
}

/// Mutable feed coordination state. UI updates are exposed through narrowly
/// scoped publishers instead of making the entire object observable.
class NXColumnViewModelInner {
    
    let unreadState = NXColumnUnreadState()

    // Compatibility accessors for callers that only need a snapshot or perform
    // a single mutation. Use updateUnreadIds(_:) to batch multiple changes.
    public var unreadIds: [String: Int] {
        get { unreadState.unreadIds }
        set {
            let previousUnreadIds = unreadState.unreadIds
            let previousUnreadCount = unreadState.rawUnreadCount
            unreadState.replaceUnreadIds(newValue)
            let newUnreadCount = unreadState.rawUnreadCount

            if #available(iOS 16.0, *),
               previousUnreadCount > 0,
               newUnreadCount == 0 {
                AppReviewManager.shared.didJustReachEndOfFeed = true
            }
            
#if DEBUG
            for (id, unreadCount) in newValue where unreadCount > 0 {
                unreadReadReasons[id] = nil
            }
            for (id, unreadCount) in previousUnreadIds
            where unreadCount > 0 && newValue[id, default: 0] <= 0 && unreadReadReasons[id] == nil {
                recordUnreadReadReason(id: id, reason: "unattributed unread mutation")
            }
            finishFirstUnreadMeasurementIfNeeded(previousUnreadCount: previousUnreadCount, newUnreadCount: newUnreadCount)
#endif
        }
    }
    
    public var unreadCount: Int {
        unreadState.rawUnreadCount
    }

    public func updateUnreadIds(_ update: (inout [String: Int]) -> Void) {
        var unreadIds = unreadState.unreadIds
        update(&unreadIds)
        self.unreadIds = unreadIds
    }
    
#if DEBUG
    private var unreadReadReasons: [String: String] = [:]
    private var unreadReadReasonOrder: [String] = []
    private static let unreadReadReasonLimit = 1_000
    private var firstUnreadMeasurementStart: Date?
    private var firstUnreadMeasurementFeedName: String?

    public func recordUnreadReadReason(id: String, reason: String) {
        if unreadReadReasons[id] == nil {
            unreadReadReasonOrder.append(id)
        }
        unreadReadReasons[id] = reason

        let overflow = unreadReadReasonOrder.count - Self.unreadReadReasonLimit
        if overflow > 0 {
            for expiredID in unreadReadReasonOrder.prefix(overflow) {
                unreadReadReasons[expiredID] = nil
            }
            unreadReadReasonOrder.removeFirst(overflow)
        }
    }

    public func recordUnreadReadReasons(ids: some Sequence<String>, reason: String) {
        for id in ids {
            recordUnreadReadReason(id: id, reason: reason)
        }
    }

    public func unreadReadReason(for id: String) -> String {
        unreadReadReasons[id] ?? "unknown"
    }
    
    public func startFirstUnreadMeasurement(feedName: String, reason: String) {
        firstUnreadMeasurementStart = Date()
        firstUnreadMeasurementFeedName = feedName
        L.og.debug("⏱️⏱️ \(feedName) visible, starting first unread measurement. reason: \(reason)")
    }
    
    private func finishFirstUnreadMeasurementIfNeeded(previousUnreadCount: Int, newUnreadCount: Int) {
        guard previousUnreadCount == 0, newUnreadCount > 0 else { return }
        guard let firstUnreadMeasurementStart else { return }
        
        let elapsed = Date().timeIntervalSince(firstUnreadMeasurementStart)
        let elapsedString = String(format: "%.3f", locale: Locale(identifier: "nl_NL"), elapsed)
        L.og.debug("⏱️⏱️ First new unread item on \(self.firstUnreadMeasurementFeedName ?? "feed") after \(elapsedString) sec")
        self.firstUnreadMeasurementStart = nil
        self.firstUnreadMeasurementFeedName = nil
    }
#endif
    
    /// Retains the current command so a scroll restoration request is not lost
    /// if it is sent just before NXPostsFeed subscribes.
    public let scrollToIndexSubject = CurrentValueSubject<Int?, Never>(nil)
    public private(set) var requestedScrollPostID: String?

    public func requestScroll(to index: Int, postID: String? = nil) {
        requestedScrollPostID = postID
        scrollToIndexSubject.send(index)
    }

    public func clearScrollRequest() {
        requestedScrollPostID = nil
        scrollToIndexSubject.send(nil)
    }

    func replaceScrollPostID(_ oldID: String, with newID: String) {
        if requestedScrollPostID == oldID { requestedScrollPostID = newID }
        if pendingScrollToPostID == oldID { pendingScrollToPostID = newID }
        if readingPostID == oldID { readingPostID = newID }
    }

    let isAtTopPublisher = CurrentValueSubject<Bool, Never>(true)
    public var isAtTop: Bool = true {
        didSet {
            if isAtTop != oldValue { isAtTopPublisher.send(isAtTop) }
        }
    }
    
    public var updateIsAtTopSubject = PassthroughSubject<Void, Never>()
    
    // New properties for radical anti-flicker approach
    public var isPerformingScroll: Bool = false // if set, won't update unread ids by onAppear (new posts added on top, not read yet)
    public var isPreparingForScrollRestore = false
    public var pendingScrollToIndex: Int?
    public var pendingScrollToPostID: String?
    /// Fired once when restore lands or is abandoned, so newer-post loads wait for the pin.
    public var onRestoreCompleted: (() -> Void)?
    private var restoreFailsafeTask: Task<Void, Never>?
    public static let restoreFailsafeInterval: TimeInterval = 3

    /// Invoked when the restored List should be covered or revealed.
    public var onRestoreCoverChange: ((Bool) -> Void)?

    public func beginPreparedScrollRestore(postID: String, index: Int) {
        isPreparingForScrollRestore = true
        pendingScrollToIndex = index
        pendingScrollToPostID = postID
        readingPostID = postID
        onRestoreCoverChange?(true)
        restoreFailsafeTask?.cancel()
        restoreFailsafeTask = Task { @MainActor [weak self] in
            let nanoseconds = UInt64(Self.restoreFailsafeInterval * 1_000_000_000)
            try? await Task.sleep(nanoseconds: nanoseconds)
            guard !Task.isCancelled, let self, self.isPreparingForScrollRestore else { return }
            self.abortPreparedScrollRestore()
        }
    }

    public func abortPreparedScrollRestore() {
        endPreparedScrollRestore(reveal: true, clearPendingScroll: true)
    }

    public func finishPreparedScrollRestore(reveal: Bool = true) {
        endPreparedScrollRestore(reveal: reveal, clearPendingScroll: false)
    }

    private func endPreparedScrollRestore(reveal: Bool, clearPendingScroll: Bool) {
        restoreFailsafeTask?.cancel()
        restoreFailsafeTask = nil
        let wasHiding = isPreparingForScrollRestore
        isPreparingForScrollRestore = false
        pendingScrollToIndex = nil
        pendingScrollToPostID = nil
        if clearPendingScroll {
            clearScrollRequest()
            readingPostID = nil
        }
        if reveal && wasHiding {
            onRestoreCoverChange?(false)
        }
        let completed = onRestoreCompleted
        onRestoreCompleted = nil
        completed?()
    }
    /// Last post the user was parked on after restore or while reading mid-feed.
    /// Used so a later top-insert cannot be mistaken for "user is at the top".
    public var readingPostID: String?
    /// After restore, rows just above the parked post can sit a few points into
    /// the viewport and would be marked read. Keep them unread until the user
    /// actually drags the feed.
    public var holdUnreadAboveReadingPost = false {
        didSet {
            guard holdUnreadAboveReadingPost != oldValue else { return }
            holdUnreadAboveReadingPostSince = holdUnreadAboveReadingPost ? Date() : nil
        }
    }
    /// When the current hold began. A status-bar scroll to the top clears unread
    /// once this is older than the prepend pin window.
    public private(set) var holdUnreadAboveReadingPostSince: Date?

    /// Installed by the visible feed so passive list mutations can preserve the exact post and
    /// viewport offset the user is reading, even when rows are inserted above it.
    public var performAnchoredFeedUpdate: ((_ reason: String, _ update: @escaping () -> [String]) -> Void)?
    /// Gives the visible feed an explicit anchor before a mutation. Setting only
    /// `readingPostID` is too late for the layout stabilizer when it has no parked row yet.
    public var rememberFeedAnchor: ((_ postID: String) -> Void)?
    /// The UIKit feed can remain layout-sensitive briefly after drag/deceleration ends.
    /// Reads from another column/device wait for this cooldown before animating.
    public var isFeedViewportMovingOrRecently: (() -> Bool)?
    /// Queued inserts, layout settling, or a viewport cover still own positioning.
    public var isFeedLayoutUpdating: (() -> Bool)?
    var isRestoringFeedViewport: (() -> Bool)?
    /// Cancels a leftover prepend settle so a bottom append cannot be pinned.
    public var cancelPendingFeedSettle: (() -> Void)?
    
    
    // Triggered by user, different from triggered by new posts coming in (.isPerformingScroll)
    // Rows crossed by the animation must not update unread state. The selected indexed target is
    // marked explicitly after scrolling settles because an already-instantiated row may not appear again.
    public var isPerformingScrollToFirstUnread: Bool = false
}
