import XCTest
import UIKit
@testable import Nostur

final class NXAlreadySeenNewerPostsTests: XCTestCase {
    @MainActor
    func testExplicitRevealInsertsUnreadPostWhileLatestPrependIsSuppressed() async {
        _ = AppState.shared
        _ = AccountsState.shared
        let posts = await bg().perform {
            ["a", "b"].map { character in
                var event = NEvent(content: "Show again regression \(character)")
                event.id = String(repeating: character, count: 64)
                let preview = createPreviewEvent(event)
                defer { bg().delete(preview) }
                return NRPost(event: preview, withFooter: false)
            }
        }
        let config = NXColumnConfig(id: "show-again-test", name: "Show again test")

        // Exercise each independent gate, as well as both together.
        for (hasUnreadEntry, suppressPrepend) in [(true, false), (false, true), (true, true)] {
            let vm = NXColumnViewModel()
            vm.viewState = .posts([posts[0]])
            vm.latestSuppressPrepend = suppressPrepend
            if hasUnreadEntry {
                vm.vmInner.unreadIds = [posts[1].id: 1]
            }
            var completed = false
            vm.putOnScreen([posts[1]], config: config, revealAtTop: true) {
                completed = true
            }

            guard case .posts(let revealed) = vm.viewState else {
                XCTFail("Reveal must keep the feed visible")
                continue
            }
            XCTAssertEqual(revealed.map(\.id), [posts[1].id, posts[0].id])
            XCTAssertEqual(vm.vmInner.scrollToIndexSubject.value, 0)
            XCTAssertTrue(vm.vmInner.unreadIds.isEmpty)
            XCTAssertTrue(completed)
        }
    }

    @MainActor
    func testShowAgainRestoresUnreadAboveReadingRowAndSurvivesSeenHistory() async throws {
        _ = AppState.shared
        _ = AccountsState.shared
        let previousAutoScroll = SettingsStore.shared.autoScroll
        let previousTracker = SettingsStore.shared.appWideSeenTracker
        defer {
            SettingsStore.shared.autoScroll = previousAutoScroll
            SettingsStore.shared.appWideSeenTracker = previousTracker
        }
        SettingsStore.shared.appWideSeenTracker = true
        let posts = await bg().perform {
            (0..<3).map { index in
                var event = NEvent(content: "Read again \(index)")
                event.id = String(format: "%08x", 14000 + index) + String(repeating: "0", count: 56)
                let preview = createPreviewEvent(event)
                defer { bg().delete(preview) }
                return NRPost(event: preview, withFooter: false, withParents: false)
            }
        }
        let config = NXColumnConfig(id: "show-again-unread", name: "Show again unread")
        for autoScroll in [false, true] {
            SettingsStore.shared.autoScroll = autoScroll
            let vm = NXColumnViewModel()
            vm.isVisible = true
            vm.viewState = .posts([posts[2]])
            vm.latestSuppressPrepend = true
            vm.vmInner.isAtTop = true
            vm.vmInner.readingPostID = posts[2].id
            vm.vmInner.unreadIds = Dictionary(uniqueKeysWithValues: posts.map { ($0.id, 0) })
            let badge = vm.vmInner.unreadState
            badge.replaceSyncedReadHistory(ids: [posts[0].id], prefixes: [posts[1].shortId])
            var anchored = false
            vm.vmInner.performAnchoredFeedUpdate = { reason, update in
                XCTAssertEqual(reason, NXFeedViewport.unreadRevealCoverReason)
                anchored = true
                _ = update()
            }
            vm.putOnScreen(Array(posts.prefix(2)), config: config, revealAtTop: true, revealAsUnread: true)
            XCTAssertEqual(vm.currentNRPostsOnScreen.map(\.id), posts.map(\.id))
            XCTAssertEqual(vm.vmInner.unreadCount, 2)
            XCTAssertEqual(vm.vmInner.readingPostID, posts[2].id)
            XCTAssertTrue(vm.vmInner.holdUnreadAboveReadingPost)
            XCTAssertFalse(vm.vmInner.isAtTop)
            XCTAssertNil(vm.vmInner.scrollToIndexSubject.value)
            XCTAssertTrue(anchored)
            XCTAssertEqual(badge.unreadCount, 2)
            XCTAssertEqual(NXUnreadNavigation.previousUnreadIndex(from: 2, postCount: 3,
                isUnread: { badge.isUnreadTarget(posts[$0].id) }), 1)

            let layout = UICollectionViewFlowLayout()
            layout.itemSize = CGSize(width: 300, height: 100)
            layout.minimumLineSpacing = 0
            let collection = UICollectionView(frame: CGRect(x: 0, y: 0, width: 300, height: 100), collectionViewLayout: layout)
            collection.contentInsetAdjustmentBehavior = .never
            let source = NXShowAgainTestSource()
            collection.register(UICollectionViewCell.self, forCellWithReuseIdentifier: "post")
            collection.dataSource = source
            let window = UIWindow(frame: collection.bounds)
            window.addSubview(collection)
            collection.reloadData()
            collection.layoutIfNeeded()
            collection.contentOffset.y = 200
            collection.layoutIfNeeded()
            vm.collectionView = collection
            vm.beginLatestIncrementalFetch() // Catch-up must preserve the explicit unread override.
            let seen = Set(posts.map(\.shortId))
            vm.removeUnreadPostsAlreadyMarkedRead(seen)
            vm.removeUnreadPostsAlreadyMarkedRead(seen, otherColumnSeenShortIds: seen, syncedOrFeedSeenShortIds: seen)
            try await Task.sleep(nanoseconds: 700_000_000)
            vm.removeUnreadPostsAlreadyMarkedRead(seen, otherColumnSeenShortIds: seen, syncedOrFeedSeenShortIds: seen)
            XCTAssertEqual(vm.vmInner.unreadCount, 2, "Old seen history must not immediately undo Show again")
            XCTAssertEqual(vm.currentNRPostsOnScreen.map(\.id), posts.map(\.id))
            badge.replaceSyncedReadIDs(Set(posts.map(\.id)))
            XCTAssertEqual(badge.unreadCount, 2)
            performUnreadMarkingUpdates(for: posts[1], vm: vm)
            XCTAssertEqual(badge.unreadCount, 1)
            XCTAssertEqual(vm.vmInner.unreadIds[posts[1].id], 0)
            XCTAssertEqual(vm.vmInner.unreadIds[posts[0].id], 1)
            XCTAssertEqual(NXUnreadNavigation.previousUnreadIndex(from: 1, postCount: 3,
                isUnread: { badge.isUnreadTarget(posts[$0].id) }), 0)
            performUnreadMarkingUpdates(for: posts[0], vm: vm)
            XCTAssertEqual(badge.unreadCount, 0)
            vm.vmInner.unreadIds[posts[0].id] = 1
            XCTAssertFalse(badge.isUnreadTarget(posts[0].id))
        }
    }

    @MainActor
    func testUnreadRevealCompletesOnlyAfterQueuedInsertionIsApplied() async throws {
        _ = AppState.shared
        _ = AccountsState.shared
        let posts = await bg().perform {
            ["e", "f"].map { character in
                var event = NEvent(content: "Queued Show again \(character)")
                event.id = String(repeating: character, count: 64)
                let preview = createPreviewEvent(event)
                defer { bg().delete(preview) }
                return NRPost(event: preview, withFooter: false, withParents: false)
            }
        }
        let vm = NXColumnViewModel()
        vm.viewState = .posts([posts[1]])
        vm.vmInner.readingPostID = posts[1].id
        var pending: (() -> [String])?
        vm.vmInner.performAnchoredFeedUpdate = { _, update in pending = update }
        var completed = false
        vm.putOnScreen([posts[0]], config: NXColumnConfig(id: "queued-show-again", name: "Queued Show again"),
            revealAtTop: true, revealAsUnread: true) { completed = true }
        XCTAssertFalse(completed)
        XCTAssertEqual(vm.currentNRPostsOnScreen.map(\.id), [posts[1].id])
        vm.reconcileUnreadPostIDs()
        XCTAssertNil(vm.vmInner.unreadIds[posts[0].id], "Do not advertise an unread target before its row is inserted")
        let apply = try XCTUnwrap(pending)
        XCTAssertEqual(apply(), posts.map(\.id))
        XCTAssertTrue(completed)
        XCTAssertEqual(vm.vmInner.unreadIds[posts[0].id], 1)
        XCTAssertEqual(vm.vmInner.readingPostID, posts[1].id)
    }

    @MainActor
    func testShowAgainKeepsRepliesWithMissingParentsWithoutStartingParentFetches() async {
        // Match app startup: these singletons initialize main-context state.
        _ = AppState.shared
        _ = AccountsState.shared
        await bg().perform {
            var event = NEvent(content: "Already seen reply")
            event.id = String(repeating: "d", count: 64)
            let preview = createPreviewEvent(event)
            defer { bg().delete(preview) }
            preview.replyToId = String(repeating: "e", count: 64)
            preview.replyToRootId = String(repeating: "f", count: 64)

            // Exercise both feed settings: neither may strand the reveal waiting
            // for a parent that this relay does not have.
            for repliesEnabled in [false, true] {
                let post = NRPost(event: preview, withFooter: false, withParents: repliesEnabled)
                XCTAssertTrue(post.parentPosts.isEmpty)
                let normal = extractDanglingReplies([post])
                XCTAssertEqual(normal.danglers.map(\.id), [post.id])
                XCTAssertTrue(normal.threads.isEmpty)

                let revealed = extractDanglingReplies([post], revealAtTop: true)
                XCTAssertTrue(revealed.danglers.isEmpty)
                XCTAssertEqual(revealed.threads.map(\.id), [post.id])
            }
        }
    }

    func testReturnsOnlyCandidatesNewerThanStaleVisiblePost() {
        let now = Date(timeIntervalSince1970: 10_000)
        let candidates = [
            NXAlreadySeenNewerPostCandidate(id: "newest", createdAt: 9_900),
            NXAlreadySeenNewerPostCandidate(id: "middle", createdAt: 9_800),
            NXAlreadySeenNewerPostCandidate(id: "older", createdAt: 6_000),
        ]

        XCTAssertEqual(
            NXAlreadySeenNewerPosts.candidateIDs(
                from: candidates,
                visibleCreatedAt: [7_000, 6_500],
                now: now
            ),
            ["newest", "middle"]
        )
    }

    func testReturnsNothingWhenNewestVisiblePostIsLessThanThirtyMinutesOld() {
        let now = Date(timeIntervalSince1970: 10_000)

        XCTAssertTrue(
            NXAlreadySeenNewerPosts.candidateIDs(
                from: [NXAlreadySeenNewerPostCandidate(id: "new", createdAt: 9_950)],
                visibleCreatedAt: [8_201],
                now: now
            ).isEmpty
        )
    }

    func testReturnsNothingWithoutVisiblePosts() {
        XCTAssertTrue(
            NXAlreadySeenNewerPosts.candidateIDs(
                from: [NXAlreadySeenNewerPostCandidate(id: "new", createdAt: 9_950)],
                visibleCreatedAt: [],
                now: Date(timeIntervalSince1970: 10_000)
            ).isEmpty
        )
    }

    func testExcludesCandidateAlreadyRenderedAsThreadContext() {
        let now = Date(timeIntervalSince1970: 10_000)

        XCTAssertEqual(
            NXAlreadySeenNewerPosts.candidateIDs(
                from: [
                    NXAlreadySeenNewerPostCandidate(id: "thread-parent", createdAt: 9_900),
                    NXAlreadySeenNewerPostCandidate(id: "actually-hidden", createdAt: 9_800),
                ],
                visibleCreatedAt: [7_000],
                excludingIDs: ["thread-parent"],
                now: now
            ),
            ["actually-hidden"]
        )
    }

    func testExcludesRepostWhenItsTargetIsAlreadyInTheFeed() {
        XCTAssertEqual(
            NXAlreadySeenNewerPosts.candidateIDs(
                from: [
                    NXAlreadySeenNewerPostCandidate(id: "repost", createdAt: 9_900, repostedID: "visible"),
                    NXAlreadySeenNewerPostCandidate(id: "hidden", createdAt: 9_800, repostedID: "unseen-target"),
                ],
                visibleCreatedAt: [7_000],
                excludingIDs: ["visible"],
                now: Date(timeIntervalSince1970: 10_000)
            ),
            ["hidden"]
        )
    }
}

@MainActor
private final class NXShowAgainTestSource: NSObject, UICollectionViewDataSource {
    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int { 5 }
    func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
        collectionView.dequeueReusableCell(withReuseIdentifier: "post", for: indexPath)
    }
}
