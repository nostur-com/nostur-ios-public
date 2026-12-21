import Foundation
import CoreData
import UIKit
import NostrEssentials

/// A snapshot of the foreground request, independent of the saved viewport,
/// read history and CloudFeed. No managed objects survive the transition.
struct BackgroundFeedRefresh: Codable, Equatable {
    struct ListIdentity: Codable, Equatable {
        let id: UUID
        let subscriptionID: String
    }

    let account: String
    var list: ListIdentity? = nil
    let since: Int
    let kinds: Set<Int>
    var remember: Bool?
    var includeReplies: Bool?

    private static let key = "backgroundFollowingPlan"
    var scope: String { Self.scope(account, listID: list?.id) }

    static func scope(_ account: String, listID: UUID?) -> String {
        guard let listID else { return account }
        return account + "." + listID.uuidString
    }

    func isSelected(defaults: UserDefaults) -> Bool {
        let tab = defaults.string(forKey: "selected_subtab") ?? "Following"
        guard let list else { return tab == "Following" }
        return tab == "List" && defaults.string(forKey: "selected_listId") == list.subscriptionID
    }

    static func prepare(_ plan: Self?, defaults: UserDefaults = .standard) {
        // Several offscreen columns may observe the same pause.
        if let plan, !plan.isSelected(defaults: defaults) { return }
        defaults.set(plan.flatMap { try? JSONEncoder().encode($0) }, forKey: key)
    }

    static func pending(account: String, defaults: UserDefaults = .standard) -> Self? {
        guard let data = defaults.data(forKey: key),
              let plan = try? JSONDecoder().decode(Self.self, from: data),
              plan.isSelected(defaults: defaults), plan.account == account, account != EXPLORER_PUBKEY, !plan.kinds.isEmpty else { return nil }
        return plan
    }

    // One relay may return newer events than another. Keep the original lower
    // bound across cold starts until a normal foreground catch-up completes.
    static func floor(_ scope: String, defaults: UserDefaults = .standard) -> Int? {
        defaults.object(forKey: "backgroundFollowingFloor." + scope) as? Int
    }

    func begin(defaults: UserDefaults = .standard) {
        defaults.set(min(since, Self.floor(scope, defaults: defaults) ?? since), forKey: "backgroundFollowingFloor." + scope)
    }

    static func completed(_ scope: String, since: Int, now: Int, defaults: UserDefaults = .standard) {
        guard let floor = floor(scope, defaults: defaults), since <= max(floor, now - 86400) else { return }
        defaults.removeObject(forKey: "backgroundFollowingFloor." + scope)
    }

    static func targets(_ relays: [RelayData], account: String) -> Set<RelayData> {
        Set(relays.filter { $0.read && !$0.excludedPubkeys.contains(account) }
            .sorted { $0.id < $1.id }.prefix(2))
    }

    func request(authors: Set<String>, relayCount: Int, now: Int, id: String) -> String? {
        guard !authors.isEmpty, (1...2).contains(relayCount) else { return nil }
        let cap = list == nil ? 1999 : 2000
        var keys = authors.count > cap ? Set(authors.shuffled().prefix(cap)) : authors
        if list == nil { keys.insert(account) }
        let filters = followingReqFilters(keys, since: max(now - 86400, min(since, now)),
            until: now, limit: 100 / relayCount, kinds: kinds)
        return NostrEssentials.ClientMessage(type: .REQ, subscriptionId: id, filters: filters).json()
    }

    static func postKinds(_ kinds: Set<Int>, replies: Bool) -> Set<Int> {
        kinds.subtracting(replies ? [] : REPLY_KINDS).subtracting([5, 30311])
    }

    // Only the identity is stored in defaults. Resolve current membership on the
    // supplied context, including legacy lists whose type is nil.
    func listAuthors(in context: NSManagedObjectContext) async -> Set<String>? {
        guard let list else { return nil }
        return await context.perform(schedule: .enqueued) {
            let request = CloudFeed.fetchRequest()
            request.predicate = NSPredicate(format: "id == %@", list.id as NSUUID)
            request.fetchLimit = 1
            guard let feed = try? context.fetch(request).first, feed.showAsTab,
                  feed.subscriptionId == list.subscriptionID, case .pubkeys = feed.feedType else { return nil }
            let current = feed.kinds.isEmpty ? FETCH_FOLLOWING_FEED_KINDS_WITH_REPLIES : feed.kinds
            guard Self.postKinds(current, replies: feed.repliesEnabled) == self.kinds else { return nil }
            let authors = feed.contactPubkeys
            return authors.isEmpty ? nil : authors
        }
    }

    @MainActor
    func run(authors: Set<String>, follows: Set<String>, relays: Set<RelayData>) async {
        let start = Date()
        let id = "BG-FEED-" + UUID().uuidString
        let message = await Task.detached(priority: .utility) {
            request(authors: authors, relayCount: relays.count, now: Int(start.timeIntervalSince1970), id: id)
        }.value
        guard let message, !Task.isCancelled, UIApplication.shared.applicationState == .background,
              AccountsState.shared.activeAccountPublicKey == account, Self.pending(account: account) == self else { return }

        begin()
        let wait = BackgroundNotificationWait()
        let ids = Set(relays.map(\.id))
        var importBatches = 0
        let tracker = BoundedRelayRequestCompletionTracker(subscriptionId: id,
            targets: .init(relayIds: ids, allConnected: false, coreIds: ids),
            settleDelay: 0.5, connectingDeadline: 4, extendQuietPeriodOnImport: false,
            onImport: { importBatches += 1 }, onCompletion: { wait.finish($0 == .finished) })
        tracker.start()
        req(message, activeSubscriptionId: id, relays: relays, accountPubkey: account)
        let foreground = NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification, object: nil, queue: nil
        ) { _ in wait.finish(false) }
        defer { NotificationCenter.default.removeObserver(foreground) }
        let finished = await withTaskCancellationHandler {
            await withCheckedContinuation { wait.install($0) }
        } onCancel: { wait.finish(false) }
        tracker.cancel()
        ConnectionPool.shared.closeSubscription(id)
        guard !Task.isCancelled, UIApplication.shared.applicationState == .background else { return }
        await withCheckedContinuation { continuation in
            DataProvider.shared().saveToDiskNow(.bgContext) { continuation.resume() }
        }
        if importBatches > 0 {
            await BackgroundAvatarPrefetch.run(plan: self, authors: authors, follows: follows,
                                               until: Int(start.timeIntervalSince1970))
        }
        #if DEBUG
        RefreshDiagnostics.recordRefresh(isList: list != nil, start: start, finished: finished, batches: importBatches)
        #endif
    }
}
