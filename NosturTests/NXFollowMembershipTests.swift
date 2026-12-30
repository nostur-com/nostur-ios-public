import CoreData
import XCTest
@testable import Nostur

@MainActor
final class NXFollowMembershipTests: XCTestCase {
    private let context = NSManagedObjectContext(concurrencyType: .mainQueueConcurrencyType)
    private let jim = String(repeating: "a", count: 64)
    private let john = String(repeating: "b", count: 64)

    private func makeAccount() -> CloudAccount {
        let entity = DataProvider.shared().container.managedObjectModel.entitiesByName["CloudAccount"]!
        let account = CloudAccount(entity: entity, insertInto: context)
        account.publicKey = (UUID().uuidString + UUID().uuidString).replacingOccurrences(of: "-", with: "").lowercased()
        return account
    }

    func testDefaultReaderScopesDMsOwnPostsAndTrustToPublicMembership() {
        let main = makeAccount()
        let active = makeAccount()
        let silent = String(repeating: "c", count: 64)
        main.followingPubkeys = [jim]
        active.followingPubkeys = [john]
        active.privateFollowingPubkeys = [silent]
        let revision = UUID()
        XCTAssertTrue(FollowingReadCache.enabled)
        FollowingReadCache.shared.replace([active.publicKey: .init(owner: active.publicKey, revisionID: revision,
                                                                   people: [john], hashtags: [])])
        defer { FollowingReadCache.shared.replace([:]) }
        XCTAssertEqual(active.followingMembership.revisionID, revision)
        XCTAssertEqual(active.followingMembership.publicAuthors, [active.publicKey, john])
        func allows(_ sender: String, _ account: CloudAccount, limited: Bool = true) -> Bool {
            DMsVM.allowsDMNotification(sender: sender, owner: account.publicKey, accounts: [main, active], followsOnly: limited)
        }
        XCTAssertTrue(allows(john, active))
        XCTAssertFalse(allows(john, main))
        XCTAssertFalse(allows(silent, active))
        XCTAssertTrue(allows(jim, active, limited: false))
        let inputs = WebOfTrust.TrustInputs(main: main, active: active)
        XCTAssertEqual(inputs.expansion, [main.publicKey, jim])
        XCTAssertEqual(inputs.direct, [main.publicKey, jim, john])
        XCTAssertEqual(WebOfTrust.TrustInputs(main: main, active: main).direct, inputs.expansion)

        active.followingPubkeys = [jim]
        XCTAssertNil(active.followingMembership.revisionID)
        XCTAssertFalse(allows(john, active))
        XCTAssertTrue(allows(jim, active))
        XCTAssertEqual(active.followingMembership.publicAuthors, [active.publicKey, jim])
        XCTAssertEqual(WebOfTrust.TrustInputs(main: main, active: active).direct, inputs.expansion)
    }

    func testOwnPostRoutingUsesTheColumnsAccountForPreviewsAndSavedPosts() {
        let account = makeAccount()
        let other = makeAccount()
        account.followingPubkeys = [jim]
        account.privateFollowingPubkeys = [john]
        other.followingPubkeys = [john]
        let previous = AccountsState.shared.accounts
        AccountsState.shared.accounts = [other, account]
        defer { AccountsState.shared.accounts = previous }
        let entity = DataProvider.shared().container.managedObjectModel.entitiesByName["CloudFeed"]!
        let feed = CloudFeed(entity: entity, insertInto: context)
        feed.accountPubkey = account.publicKey
        feed.id = UUID()
        func filter(_ type: NXColumnType) -> NXColumnViewModel.OwnPostFilter {
            .init(NXColumnConfig(id: "test-own", columnType: type, accountPubkey: account.publicKey, name: "Own"))
        }
        let following = filter(.following(feed))
        XCTAssertTrue(following.accepts(author: account.publicKey, kind: 1, pictureTag: false))
        XCTAssertTrue(following.accepts(author: jim, kind: 1, pictureTag: false))
        XCTAssertFalse(following.accepts(author: john, kind: 1, pictureTag: false))
        XCTAssertFalse(following.accepts(author: jim, kind: 1, pictureTag: true))
        XCTAssertTrue(filter(.picture(feed)).accepts(author: jim, kind: 1, pictureTag: true))
        XCTAssertTrue(filter(.picture(feed)).accepts(author: jim, kind: 20, pictureTag: false))
        XCTAssertTrue(filter(.vine(feed)).accepts(author: jim, kind: 34236, pictureTag: false))
        XCTAssertTrue(filter(.yak(feed)).accepts(author: jim, kind: 1222, pictureTag: false))
        XCTAssertFalse(filter(.yak(feed)).accepts(author: jim, kind: 1, pictureTag: false))
        account.followingPubkeys = []
        XCTAssertFalse(filter(.following(feed)).accepts(author: jim, kind: 1, pictureTag: false))
    }

    func testBurstPrioritizesNewAuthorsAndRejectsHistory() async {
        let account = makeAccount()
        account.followingPubkeys = Set((0..<2100).map { String(format: "%064x", $0) })
        var filter = NXFollowMembership(.init(account))
        let sampled = account.followingMembership.requestAuthors()
        XCTAssertEqual(sampled.count, 2000)
        XCTAssertTrue(sampled.contains(account.publicKey))
        account.followingPubkeys.insert(jim)
        XCTAssertTrue(filter.update(.init(account), at: 100, hasRows: true))
        account.privateFollowingPubkeys.insert(john)
        XCTAssertTrue(filter.update(.init(account), at: 102, hasRows: true))
        XCTAssertFalse(filter.update(.init(makeAccount()), at: 103, hasRows: true))
        XCTAssertFalse(filter.update(.init(account), at: 104, hasRows: true))
        XCTAssertFalse(filter.accepts(jim, createdAt: 99))
        XCTAssertTrue(filter.accepts(jim, createdAt: 100))
        let live = filter.realtimeAuthors()
        XCTAssertEqual(live.count, 2000)
        XCTAssertTrue(live.isSuperset(of: [jim, john, account.publicKey]))
    }

    func testSharedMembershipKeepsPendingPrivateAuthorsOutOfPublicCounts() {
        let account = makeAccount()
        let owner = account.publicKey
        account.followingPubkeys = [jim]
        account.privateFollowingPubkeys = [john]
        account.followingHashtags = ["swift"]
        defer { PrivateFollowsState.shared.replace([], owner: owner) }

        let initial = account.followingMembership
        XCTAssertEqual(initial.people, [jim])
        XCTAssertEqual(initial.requestAuthors(), [jim, john, owner])
        XCTAssertEqual(initial.feedAuthors, NXFollowMembership(.init(account)).authors)
        XCTAssertEqual(account.toStruct().privateFollowingPubkeys, [john])
        PrivateFollowsState.shared.replace([john], owner: owner)
        let migrated = account.followingMembership
        XCTAssertEqual(migrated.feedAuthors, [jim, owner])
        XCTAssertEqual(initial.feedAuthors, [jim, john, owner])
        XCTAssertEqual(migrated.people, account.toStruct().followingPubkeys)
        XCTAssertEqual(migrated.hashtags, account.toStruct().followingHashtags)
        XCTAssertTrue(account.toStruct().privateFollowingPubkeys.isEmpty)
        XCTAssertEqual(account.privateFollowingPubkeys, [john])
    }

#if DEBUG
    func testProtectedMembershipCannotOverrideMissingListTagsOrPrivateOverlap() {
        let account = makeAccount()
        let cache = FollowingReadCache()
        let id = UUID()
        cache.replace([account.publicKey: .init(owner: account.publicKey, revisionID: id, people: [], hashtags: [])])
        XCTAssertNil(cache.resolve(account).revisionID)
        account.followingPubkeys = []
        XCTAssertEqual(cache.resolve(account).revisionID, id)
        account.followingHashtags = ["nostr"]
        XCTAssertNil(cache.resolve(account).revisionID)
        account.followingPubkeys = [jim]
        account.privateFollowingPubkeys = [jim]
        cache.replace([account.publicKey: .init(owner: account.publicKey, revisionID: id, people: [jim], hashtags: ["nostr"])])
        XCTAssertNil(cache.resolve(account).revisionID)
    }
#endif

    func testFirstAndLastFollow() async {
        let account = makeAccount()
        var filter = NXFollowMembership(.init(account))
        account.followingPubkeys = [jim]
        XCTAssertTrue(filter.update(.init(account), at: 100, hasRows: false))
        XCTAssertTrue(filter.accepts(jim, createdAt: 1))
        account.followingPubkeys = []
        XCTAssertTrue(filter.update(.init(account), at: 101, hasRows: true))
        XCTAssertEqual(filter.authors, [account.publicKey])
    }

    func testHiddenMediaColumnsOnlyTrackTheirOwnFollowSource() async {
        let account = makeAccount()
        let other = makeAccount()
        let previous = AccountsState.shared.accounts
        let store = FollowingGuardian.shared.followingStore
        AccountsState.shared.accounts = [account, other]
        defer {
            AccountsState.shared.accounts = previous
            store.forget(account.publicKey)
            store.forget(other.publicKey)
        }
        let entity = DataProvider.shared().container.managedObjectModel.entitiesByName["CloudFeed"]!
        let feed = CloudFeed(entity: entity, insertInto: context)
        feed.accountPubkey = account.publicKey
        feed.id = UUID()
        func column(_ type: NXColumnType, _ source: MediaFeedSource) -> NXColumnViewModel {
            var config = NXColumnConfig(id: UUID().uuidString, columnType: type, accountPubkey: account.publicKey, name: "Media")
            config.mediaFeedSourceSnapshot = source
            config.mediaAllowedPubkeysSnapshot = [account.publicKey]
            let vm = NXColumnViewModel()
            vm.config = config
            vm.listenForFollowsChanged(config)
            return vm
        }
        let media = [column(.picture(feed), .follows), column(.vine(feed), .follows), column(.yak(feed), .follows)]
        let discovery = [column(.picture(feed), .selectedRelays), column(.vine(feed), .webOfTrust)]
        other.followingPubkeys = [john]
        store.record(other, origin: .cloud)
        for vm in media { XCTAssertEqual(vm.config?.mediaAllowedPubkeysSnapshot, [account.publicKey]) }
        account.followingPubkeys = [jim, john]
        store.record(account, origin: .local)
        for vm in media { XCTAssertEqual(vm.config?.mediaAllowedPubkeysSnapshot, [account.publicKey, jim, john]) }
        let silent = String(repeating: "c", count: 64)
        account.privateFollowingPubkeys = [silent]
        store.record(account, origin: .cloud)
        for vm in media { XCTAssertEqual(vm.config?.mediaAllowedPubkeysSnapshot, [account.publicKey, jim, john, silent]) }
        PrivateFollowsCoordinator.activate([silent], for: account, loggedIn: nil)
        for vm in media { XCTAssertEqual(vm.config?.mediaAllowedPubkeysSnapshot, [account.publicKey, jim, john]) }
        for vm in discovery { XCTAssertEqual(vm.config?.mediaAllowedPubkeysSnapshot, [account.publicKey]) }
    }

    func testCloudRemovalKeepsAnchorNeighbourAndRejectsLateRows() async {
        let account = makeAccount()
        account.followingPubkeys = [jim, john]
        let authors = [john, jim, account.publicKey]
        let posts = await bg().perform {
            authors.enumerated().map { index, author in
                var event = NEvent(content: "Follow row")
                event.publicKey = author
                event.id = String(format: "%08x", 38200 + index) + String(repeating: "0", count: 56)
                let preview = createPreviewEvent(event)
                defer { bg().delete(preview) }
                return NRPost(event: preview, withFooter: false, withParents: false)
            }
        }
        let previous = AccountsState.shared.accounts
        let store = FollowingGuardian.shared.followingStore
        AccountsState.shared.accounts = [account]
        defer {
            AccountsState.shared.accounts = previous
            store.forget(account.publicKey)
        }
        let entity = DataProvider.shared().container.managedObjectModel.entitiesByName["CloudFeed"]!
        let feed = CloudFeed(entity: entity, insertInto: context)
        feed.accountPubkey = account.publicKey
        feed.id = UUID()
        func following() -> NXColumnConfig {
            NXColumnConfig(id: "test-follow", columnType: .following(feed), accountPubkey: account.publicKey, name: "Following")
        }
        let config = following()
        let vm = NXColumnViewModel()
        vm.config = config
        vm.listenForFollowsChanged(config)
        vm.viewState = .posts(posts)
        vm.vmInner.readingPostID = posts[1].id
        vm.vmInner.unreadIds = [posts[0].id: 1, posts[1].id: 1]
        vm.isVisible = true
        var queued: (() -> [String])?
        vm.vmInner.performAnchoredFeedUpdate = { _, work in queued = work }
        account.followingPubkeys.remove(jim)
        store.record(account, origin: .cloud)
        XCTAssertEqual(config, following())
        XCTAssertEqual(queued?(), [posts[0].id, posts[2].id])
        XCTAssertEqual(vm.vmInner.readingPostID, posts[2].id)
        XCTAssertEqual(vm.vmInner.unreadIds, [posts[0].id: 1])
        vm.putOnScreen([posts[1]], config: config)
        XCTAssertEqual(vm.currentNRPostsOnScreen.map(\.id), [posts[0].id, posts[2].id])
        XCTAssertTrue(vm.currentNRPostsOnScreen.first === posts[0])
    }
}
