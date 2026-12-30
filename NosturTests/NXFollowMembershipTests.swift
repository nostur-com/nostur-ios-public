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

    func testBurstPrioritizesNewAuthorsAndRejectsHistory() async {
        let account = makeAccount()
        account.followingPubkeys = Set((0..<2100).map { String(format: "%064x", $0) })
        var filter = NXFollowMembership(.init(account))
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
