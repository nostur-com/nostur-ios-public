import Foundation
import Combine
import NostrEssentials

enum ForYouRelay {
    // Pool snapshots take the pool queue synchronously. Keep them and JSON
    // serialization off the actor used for navigation and feed selection.
    static func preloadTargets(account: String) async -> Set<RelayData> {
        Set(ConnectionPool.shared.connectedReadRelaysForMaintenance(limit: 2)
            .filter { !$0.excludedPubkeys.contains(account) })
    }

    private static func prepare(id: String, filters: [Filters], relays: Set<RelayData>) async
        -> (String, ConnectionPool.RequestTargetSnapshot)? {
        let targets = ConnectionPool.shared.requestTargetSnapshot(relays: relays)
        guard !targets.relayIds.isEmpty,
              let message = NostrEssentials.ClientMessage(type: .REQ, subscriptionId: id, filters: filters).json()
        else { return nil }
        return (message, targets)
    }

    @MainActor
    static func fetch(_ filter: Filters, account: String, relays: Set<RelayData>) async -> Bool {
        await fetch([filter], account: account, relays: relays, background: false)
    }

    @MainActor
    static func fetch(_ filters: [Filters], account: String, relays: Set<RelayData>, background: Bool) async -> Bool {
        guard !filters.isEmpty, !background || (1...2).contains(relays.count) else { return false }
        let id = (background ? "BG-PREP-" : "HOT-") + UUID().uuidString
        guard let (message, targets) = await prepare(id: id, filters: filters, relays: relays),
              !background || BackgroundPreparation.allowed(account: account),
              !Task.isCancelled, account == AccountsState.shared.activeAccountPublicKey else { return false }
        let wait = BackgroundNotificationWait()
        var receivedHistory = false
        let observation = MessageParser.shared.requestEOSESub
            .filter { $0 == id }
            .receive(on: RunLoop.main)
            .sink { _ in receivedHistory = true }
        let tracker = BoundedRelayRequestCompletionTracker(subscriptionId: id, targets: targets,
            settleDelay: 0.5, connectedDeadline: background ? 2 : 5, connectingDeadline: background ? 3 : 7,
            extendQuietPeriodOnImport: false,
            onCompletion: { wait.finish($0 == .finished && receivedHistory) })
        tracker.start()
        defer {
            observation.cancel()
            tracker.cancel()
            ConnectionPool.shared.closeSubscription(id)
        }
        req(message, activeSubscriptionId: id, relays: relays, accountPubkey: account)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { wait.install($0) }
        } onCancel: { wait.finish(false) }
    }
}
