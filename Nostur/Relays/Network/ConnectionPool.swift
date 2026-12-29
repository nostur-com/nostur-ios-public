//
//  ConnectionPool.swift
//  Nostur
//
//  Created by Fabian Lachman on 14/11/2023.
//

import Foundation
import Combine
import CoreData
import NostrEssentials
import UIKit

// // When resolving outbox relays, don't use relays that are widely known to be special purpose relays, not meant for finding events to (eg blastr)
let SPECIAL_PURPOSE_RELAYS: Set<String> = [
    "wss://nostr.mutinywallet.com",
    "wss://filter.nostr.wine",
    "wss://purplepag.es"
]

// Popular relays that are widely known, we can keep a list and choose to avoid these relays when finding content using Relay Autopilot
// The skipTopRelays param of createRequestPlan() probably gives the same result so we might not need this
let POPULAR_RELAYS: Set<String> = [
    "wss://nos.lol",
    "wss://nostr.wine",
    "wss://relay.damus.io",
    "wss://relay.primal.net",
    "wss://relay.nostr.band"
]

public typealias CanonicalRelayUrl = String // lowercased, without trailing slash on root domain

func usesBoundedPreferredRelayFanOut(_ subscriptionId: String) -> Bool {
    subscriptionId.hasPrefix("RESUME-")
        || subscriptionId.hasPrefix("PAGE-")
        || subscriptionId.hasPrefix("MEDIA-PAGE-")
        || subscriptionId.hasPrefix("G-PAGE-")
        || subscriptionId.hasPrefix("prio-MEDIA-RESUME-")
        || subscriptionId.hasPrefix("prio-PROFILEPOSTS-")
}

private extension RelayConnection {
    func mergeRelayData(_ relayData: RelayData) {
        if relayData.read && !self.relayData.read {
            self.relayData.setRead(true)
        }
        if relayData.write && !self.relayData.write {
            self.relayData.setWrite(true)
        }
        if relayData.search && !self.relayData.search {
            self.relayData.setSearch(true)
        }
        if relayData.auth && !self.relayData.auth {
            self.relayData.setAuth(true)
        }
        if !relayData.excludedPubkeys.isEmpty {
            self.relayData.setExcludedPubkeys(self.relayData.excludedPubkeys.union(relayData.excludedPubkeys))
        }
    }
}

public class ConnectionPool: ObservableObject {
    public struct RequestTargetSnapshot: Sendable {
        public enum OutboxPlanState: Equatable, Sendable {
            case notRequested
            case limitedToSelectedRelays
            case lowDataMode
            case disabled
            case vpnBlocked
            case preferredRelaysUnavailable
            case noFindEventRelays
            case missingFilters
            case missingAuthors
            case planned
        }

        public let relayIds: Set<CanonicalRelayUrl>
        public let allConnected: Bool
        public let connectedIds: Set<CanonicalRelayUrl>
        public let coreIds: Set<CanonicalRelayUrl>
        public let extraIds: Set<CanonicalRelayUrl>
        public let outboxPlanState: OutboxPlanState
        public let outboxCandidateCount: Int
        public let quarantinedCandidateCount: Int
        public let activeQuarantineCount: Int
        public let outboxRelayLimit: Int
        public let outboxRequestedAuthorCount: Int
        public let outboxKnownAuthorCount: Int
        public let outboxRawRelayCount: Int
        public let outboxSelectedAuthorCount: Int

        public init(
            relayIds: Set<CanonicalRelayUrl>,
            allConnected: Bool,
            connectedIds: Set<CanonicalRelayUrl>? = nil,
            coreIds: Set<CanonicalRelayUrl>? = nil,
            extraIds: Set<CanonicalRelayUrl> = [],
            outboxPlanState: OutboxPlanState = .notRequested,
            outboxCandidateCount: Int = 0,
            quarantinedCandidateCount: Int = 0,
            activeQuarantineCount: Int = 0,
            outboxRelayLimit: Int = 0,
            outboxRequestedAuthorCount: Int = 0,
            outboxKnownAuthorCount: Int = 0,
            outboxRawRelayCount: Int = 0,
            outboxSelectedAuthorCount: Int = 0
        ) {
            self.relayIds = relayIds
            self.allConnected = allConnected
            self.connectedIds = connectedIds ?? (allConnected ? relayIds : [])
            self.coreIds = coreIds ?? relayIds.subtracting(extraIds)
            self.extraIds = extraIds
            self.outboxPlanState = outboxPlanState
            self.outboxCandidateCount = outboxCandidateCount
            self.quarantinedCandidateCount = quarantinedCandidateCount
            self.activeQuarantineCount = activeQuarantineCount
            self.outboxRelayLimit = outboxRelayLimit
            self.outboxRequestedAuthorCount = outboxRequestedAuthorCount
            self.outboxKnownAuthorCount = outboxKnownAuthorCount
            self.outboxRawRelayCount = outboxRawRelayCount
            self.outboxSelectedAuthorCount = outboxSelectedAuthorCount
        }
    }

    // not in wot stats
    public var notInWoTsince = Date()
    public var notInWoTcount = 0 // only touch in bgQueue / bg
    
    static public let shared = ConnectionPool()
    public var queue = DispatchQueue(label: "connection-pool", qos: .utility, attributes: .concurrent)
    private let statsPersistQueue = DispatchQueue(label: "com.nostur.relay-connection-stats", qos: .utility)
    private let statsLock = NSLock()
    private var didLoadPersistedStats = false
    private var terminateSaveObservers: [NSObjectProtocol] = []
    
    // Needed by resolveAuthAccount() to figure out which account to do auth with
    public var relayFeedAuthPubkeyMap: [CanonicalRelayUrl: String] = [:]
    
    // .connections should be read/mutated from connection context
    public var connections: [CanonicalRelayUrl: RelayConnection] = [:]
    
    // Connection tracking for debugging
    public func logConnectionCounts() {
        return
        
        let _ = ""
        queue.async { [weak self] in
            guard let self = self else { return }
            let regularCount = self.connections.count
            let outboxCount = self.outboxConnections.count
            let totalConnected = self.connections.values.count { $0.isConnected }
            let outboxConnected = self.outboxConnections.values.count { $0.isConnected }
            
            Task { @MainActor in
                let ephemeralCount = self.ephemeralConnections.count
                let ephemeralConnected = self.ephemeralConnections.values.count { $0.isConnected }
                
#if DEBUG
                L.sockets.debug("🔢 CONNECTION COUNTS:")
                L.sockets.debug("  Regular: \(regularCount) total, \(totalConnected) connected")
                L.sockets.debug("  Outbox: \(outboxCount) total, \(outboxConnected) connected")
                L.sockets.debug("  Ephemeral: \(ephemeralCount) total, \(ephemeralConnected) connected")
                L.sockets.debug("  TOTAL: \(regularCount + outboxCount + ephemeralCount) connections")
                
                // Also log URLSession/thread info per connection
                self.queue.async {
                    for (url, conn) in self.connections {
                        let sessionExists = conn.session != nil ? "✅" : "❌"
                        L.sockets.debug("  Regular [\(url.prefix(25))]: connected=\(conn.isConnected), session=\(sessionExists)")
                    }
                    for (url, conn) in self.outboxConnections {
                        let sessionExists = conn.session != nil ? "✅" : "❌"
                        L.sockets.debug("  Outbox [\(url.prefix(25))]: connected=\(conn.isConnected), session=\(sessionExists)")
                    }
                }
#endif
            }
        }
    }
    
    // .ephemeralConnections should be read/mutated from main context
    private var ephemeralConnections: [CanonicalRelayUrl: RelayConnection] = [:]
    @MainActor private var ephemeralConnectionUsers: [CanonicalRelayUrl: Int] = [:]
    
    // .outboxConnections should be read/mutated from connection context
    private var outboxConnections: [CanonicalRelayUrl: RelayConnection] = [:]
    
    /// Autopilot extras that never connected during a catch-up. Skip them for a
    /// while so the next fetch does not wait on the same dead sockets.
    private var unreachableExtrasUntil: [CanonicalRelayUrl: Date] = [:]
    private let unreachableExtraDuration: TimeInterval = 30 * 60

    public func noteUnreachableExtras(_ ids: Set<CanonicalRelayUrl>) {
        guard !ids.isEmpty else { return }
        queue.async(flags: .barrier) { [weak self] in
            guard let self else { return }
            let now = Date()
            self.unreachableExtrasUntil = self.unreachableExtrasUntil.filter { $0.value > now }
            let until = now.addingTimeInterval(self.unreachableExtraDuration)
            for id in ids {
                self.unreachableExtrasUntil[id] = until
            }
#if DEBUG
            L.sockets.debug("📤📤 Skipping \(ids.count) unreachable extras for 30m -[LOG]-")
#endif
        }
    }

    private func isUnreachableExtra(_ relay: String) -> Bool {
        let relayId = normalizeRelayUrl(relay)
        guard let until = unreachableExtrasUntil[relayId] else { return false }
        return Date() < until
    }

    private func activeUnreachableExtraCount() -> Int {
        let now = Date()
        return unreachableExtrasUntil.values.count { $0 > now }
    }

    // for relays that always have zero (re)connected + 3 or more errors (TODO: need to finetune and better guess/retry)
    public var penaltybox: Set<CanonicalRelayUrl> = [] {
        didSet {
            self.reloadPreferredRelays()
        }
    }
    
    // .connectionStats should only be accessed from connection ConnectionPool.queue
    public var connectionStats: [CanonicalRelayUrl: RelayConnectionStats] = [:]

    init() {
        statsPersistQueue.async { [weak self] in
            self?.loadPersistedConnectionStats()
        }
        let center = NotificationCenter.default
        terminateSaveObservers = [
            center.addObserver(forName: UIApplication.willTerminateNotification, object: nil, queue: nil) { [weak self] _ in
                self?.saveConnectionStats(waitUntilFinished: true)
            }
        ]
#if targetEnvironment(macCatalyst)
        terminateSaveObservers.append(
            center.addObserver(forName: Notification.Name("NSApplicationWillTerminateNotification"), object: nil, queue: nil) { [weak self] _ in
                self?.saveConnectionStats(waitUntilFinished: true)
            }
        )
#endif
    }

    func stats(for url: String) -> RelayConnectionStats {
        statsLock.lock()
        defer { statsLock.unlock() }
        if let existingStats = connectionStats[url] {
            return existingStats
        }
        let newStats = RelayConnectionStats(id: url)
        connectionStats[url] = newStats
        return newStats
    }

    func relayHintFallbackStats() -> [String: RelayHintFallbackStats] {
        statsLock.lock()
        let snapshot = connectionStats.mapValues { RelayHintFallbackStats(messages: $0.messages, errors: $0.errors) }
        statsLock.unlock()
        return snapshot
    }

    func saveConnectionStats(waitUntilFinished: Bool = false) {
        let write = { [weak self] in
            guard let self else { return }
            self.statsLock.lock()
            let relays = self.connectionStats.map { url, stats in
                PersistedRelayConnectionStats(
                    url: url,
                    messages: stats.messages,
                    errors: stats.errors,
                    receivedPubkeys: Array(stats.receivedPubkeys).sorted()
                )
            }
            self.statsLock.unlock()

            let file = PersistedRelayConnectionStatsFile(schemaVersion: 1, relays: relays.sorted { $0.url < $1.url })
            do {
                let fileURL = try Self.connectionStatsFileURL()
                let data = try JSONEncoder().encode(file)
                try data.write(to: fileURL, options: [.atomic])
#if os(iOS)
                try FileManager.default.setAttributes(
                    [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                    ofItemAtPath: fileURL.path
                )
#endif
            }
            catch {
                L.og.error("Failed to save relay connection stats: \(error.localizedDescription)")
            }
        }

        if waitUntilFinished {
            statsPersistQueue.sync(execute: write)
        }
        else {
            statsPersistQueue.async(execute: write)
        }
    }

    private func loadPersistedConnectionStats() {
        do {
            let fileURL = try Self.connectionStatsFileURL()
            guard FileManager.default.fileExists(atPath: fileURL.path) else {
                statsLock.lock()
                didLoadPersistedStats = true
                statsLock.unlock()
                return
            }
            let data = try Data(contentsOf: fileURL)
            let file = try JSONDecoder().decode(PersistedRelayConnectionStatsFile.self, from: data)
            guard file.schemaVersion <= 1 else { return }

            statsLock.lock()
            for persisted in file.relays {
                let url = normalizeRelayUrl(persisted.url)
                if let existing = connectionStats[url] ?? connectionStats[persisted.url] {
                    existing.messages += persisted.messages
                    existing.errors += persisted.errors
                    existing.receivedPubkeys.formUnion(persisted.receivedPubkeys)
                }
                else {
                    let stats = RelayConnectionStats(id: url)
                    stats.messages = persisted.messages
                    stats.errors = persisted.errors
                    stats.receivedPubkeys = Set(persisted.receivedPubkeys)
                    connectionStats[url] = stats
                }
            }
            didLoadPersistedStats = true
            statsLock.unlock()
        }
        catch {
            L.og.error("Failed to load relay connection stats: \(error.localizedDescription)")
        }
    }

    private static func connectionStatsFileURL() throws -> URL {
        let applicationSupport = try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        let directory = applicationSupport.appendingPathComponent("Nostur", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("relay-connection-stats.json")
    }
        
    @MainActor
    public var anyConnected: Bool = false
    
    public func updateAnyConnected() {
        queue.async { [unowned self] in
            let relayConnections = self.connections.values
            Task { @MainActor in
                if relayConnections.contains(where: { $0.isConnected }) {
                    if !self.anyConnected {
                        self.objectWillChange.send()
                        self.anyConnected = true
                    }
                }
                else if self.anyConnected {
                    self.objectWillChange.send()
                    self.anyConnected = false
                    
                    for connection in relayConnections {
                        self.queue.async { 
                            connection.resetExponentialBackOff()
                        }
                    }
                }
            }
        }
    }
    
    public var connectedCount: Int {
        connections.count(where: { $0.value.isConnected })
    }

    public func configuredReadRelayCount() -> Int {
        queue.sync {
            connections.values.count(where: { $0.relayData.read })
        }
    }

    /// A small, already-connected relay set for background maintenance requests.
    /// This avoids waking every configured relay or multiplying duplicate imports.
    public func connectedReadRelaysForMaintenance(limit: Int = 2) -> Set<RelayData> {
        queue.sync {
            Set(connections.values
                .filter { $0.relayData.read && $0.isSocketConnected && !$0.isNWC && !$0.isNC }
                .sorted { $0.url < $1.url }
                .prefix(max(1, limit))
                .map(\.relayData))
        }
    }

    /// Wait until at least one explicitly selected relay has completed its WebSocket
    /// handshake. A REQ sent before this point is only queued locally, so starting
    /// an EOSE/deadline tracker earlier measures connection setup rather than the
    /// relay request itself.
    public func waitForAnyConnectedRelay(
        in relays: Set<RelayData>,
        timeout: TimeInterval = 12.0
    ) async -> Bool {
        await waitForAnyConnectedRelay(in: Set(relays.map(\.id)), timeout: timeout)
    }

    /// Wait for any target from a request plan, including an already-created
    /// outbox connection. This keeps a bounded request's response deadline
    /// from being consumed by WebSocket setup.
    public func waitForAnyConnectedRelay(
        in relayIds: Set<CanonicalRelayUrl>,
        timeout: TimeInterval = 12.0
    ) async -> Bool {
        guard !relayIds.isEmpty else { return false }

        let deadline = Date().addingTimeInterval(timeout)
        while !Task.isCancelled, Date() < deadline {
            let isConnected = queue.sync {
                relayIds.contains { relayId in
                    connections[relayId]?.isSocketConnected == true
                        || outboxConnections[relayId]?.isSocketConnected == true
                }
            }
            if isConnected { return true }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return queue.sync {
            relayIds.contains { relayId in
                connections[relayId]?.isSocketConnected == true
                    || outboxConnections[relayId]?.isSocketConnected == true
            }
        }
    }

#if DEBUG
    func feedFetchDebugSeeds(
        for relayIds: Set<CanonicalRelayUrl>,
        outboxIds: Set<CanonicalRelayUrl> = []
    ) -> [FeedFetchDebugRelaySeed] {
        queue.sync {
            relayIds.map { relayId in
                let connection = connections[relayId] ?? outboxConnections[relayId]
                return FeedFetchDebugRelaySeed(
                    relayId: relayId,
                    isConnected: connection?.isSocketConnected ?? false,
                    isConnecting: connection?.isSocketConnecting ?? false,
                    isFirstConnection: connection?.firstConnection ?? true,
                    isOutbox: outboxIds.contains(relayId)
                        || (outboxIds.isEmpty && (connection?.isOutbox ?? (connections[relayId] == nil)))
                )
            }
        }
    }
#endif

    public func requestTargetSnapshot(relays: Set<RelayData> = []) -> RequestTargetSnapshot {
        queue.sync {
            let limitedIds = Set(relays.map(\.id))
            let targets = connections.values.filter { connection in
                guard !isDisabledRelay(connection.url) else { return false }
                guard !connection.isNWC, !connection.isNC else { return false }
                return limitedIds.isEmpty ? connection.relayData.read : limitedIds.contains(connection.url)
            }
            let targetIds = limitedIds.isEmpty ? Set(targets.map(\.url)) : limitedIds
            let connectedIds = Set(targetIds.filter { connections[$0]?.isSocketConnected == true })
            return RequestTargetSnapshot(
                // Explicitly selected relays remain expected core targets while
                // their RelayConnection is still being installed/connected.
                relayIds: targetIds,
                allConnected: !targetIds.isEmpty && targetIds.count == connectedIds.count,
                connectedIds: connectedIds,
                coreIds: targetIds
            )
        }
    }

    public func requestTargetSnapshot(
        for message: NostrEssentials.ClientMessage,
        relays: Set<RelayData> = [],
        includeOutbox: Bool
    ) -> RequestTargetSnapshot {
        queue.sync {
            let limitedIds = Set(relays.map(\.id))
            let regularTargets = connections.values.filter { connection in
                guard !isDisabledRelay(connection.url) else { return false }
                guard !connection.isNWC, !connection.isNC else { return false }
                return limitedIds.isEmpty ? connection.relayData.read : limitedIds.contains(connection.url)
            }

            var relayIds = Set(regularTargets.map(\.url))
            let coreIds = relayIds
            let plannedOutboxRelayLimit = preferredRelayLimit(for: message.subscriptionId)
            let connectedRegular = Set(regularTargets.filter(\.isSocketConnected).map(\.url))
            let allRegularTargetsConnected = !regularTargets.isEmpty && connectedRegular.count == regularTargets.count

            let unavailableState: RequestTargetSnapshot.OutboxPlanState? = if !includeOutbox {
                .notRequested
            }
            else if !limitedIds.isEmpty {
                .limitedToSelectedRelays
            }
            else if SettingsStore.shared.lowDataMode {
                .lowDataMode
            }
            else if !SettingsStore.shared.enableOutboxRelays {
                .disabled
            }
            else if !vpnGuardOK() {
                .vpnBlocked
            }
            else if preferredRelays == nil {
                .preferredRelaysUnavailable
            }
            else if preferredRelays?.findEventsRelays.isEmpty != false {
                .noFindEventRelays
            }
            else if message.filters == nil {
                .missingFilters
            }
            else if message.filters?.first?.authors == nil {
                .missingAuthors
            }
            else {
                nil
            }

            if let unavailableState {
                return RequestTargetSnapshot(
                    relayIds: relayIds,
                    allConnected: allRegularTargetsConnected,
                    connectedIds: connectedRegular,
                    coreIds: coreIds,
                    outboxPlanState: unavailableState,
                    activeQuarantineCount: activeUnreachableExtraCount(),
                    outboxRelayLimit: plannedOutboxRelayLimit,
                    outboxRequestedAuthorCount: message.filters?.first?.authors?.count ?? 0
                )
            }

            guard let preferredRelays, let filters = message.filters, let pubkeys = filters.first?.authors else {
                preconditionFailure("Outbox availability checks and required values disagreed")
            }

            let filtersWithoutHashtags = if let subscriptionId = message.subscriptionId,
                                            subscriptionId.starts(with: "Following-") {
                [filters.map { $0.withoutHashtags() }.first!]
            }
            else {
                filters.filter { !$0.hasHashtags }
            }

            let ourReadRelays = Set(connections.filter { $0.value.relayData.read }.map(\.key))
            let knownAuthors = preferredRelays.findEventsRelays.values.reduce(into: Set<String>()) { result, relayAuthors in
                result.formUnion(relayAuthors.intersection(pubkeys))
            }
            let rawOutboxRelayCount = preferredRelays.findEventsRelays.count { item in
                !ourReadRelays.contains(item.key)
                    && !isDisabledRelay(item.key)
                    && !item.value.isDisjoint(with: pubkeys)
            }
            let plan = createRequestPlan(
                pubkeys: pubkeys,
                reqFilters: filtersWithoutHashtags,
                ourReadRelays: ourReadRelays,
                preferredRelays: preferredRelays,
                skipTopRelays: 3
            )
            let candidates = plan.findEventsRequests
                .filter { !$0.value.pubkeys.isEmpty && !isDisabledRelay($0.key) }
                .sorted { $0.value.pubkeys.count > $1.value.pubkeys.count }
            let quarantinedCandidateIds = Set(candidates
                .filter { isUnreachableExtra($0.key) }
                .map { normalizeRelayUrl($0.key) })
            let outboxTargetIds = Set(candidates
                .filter { !isUnreachableExtra($0.key) }
                .prefix(plannedOutboxRelayLimit)
                .map { normalizeRelayUrl($0.key) })
            let selectedOutboxAuthors = candidates
                .filter { outboxTargetIds.contains(normalizeRelayUrl($0.key)) }
                .reduce(into: Set<String>()) { result, candidate in
                    result.formUnion(candidate.value.pubkeys)
                }

            relayIds.formUnion(outboxTargetIds)
            let connectedIds = Set(relayIds.filter { relayId in
                outboxConnections[relayId]?.isConnected == true
                    || connections[relayId]?.isSocketConnected == true
            })
            let allConnected = !relayIds.isEmpty && relayIds.count == connectedIds.count

            return RequestTargetSnapshot(
                relayIds: relayIds,
                allConnected: allConnected,
                connectedIds: connectedIds,
                coreIds: coreIds,
                extraIds: outboxTargetIds.subtracting(coreIds),
                outboxPlanState: .planned,
                outboxCandidateCount: candidates.count,
                quarantinedCandidateCount: quarantinedCandidateIds.count,
                activeQuarantineCount: activeUnreachableExtraCount(),
                outboxRelayLimit: plannedOutboxRelayLimit,
                outboxRequestedAuthorCount: pubkeys.count,
                outboxKnownAuthorCount: knownAuthors.count,
                outboxRawRelayCount: rawOutboxRelayCount,
                outboxSelectedAuthorCount: selectedOutboxAuthors.count
            )
        }
    }
    
    public var ephemeralConnectedCount: Int {
        ephemeralConnections.count(where: { $0.value.isConnected })
    }
    
    private var stayConnectedTimer: Timer?
    
    public func getConnection(_ id: String) async -> RelayConnection? {
        return await withCheckedContinuation { [unowned self] continuation in
            self.queue.async {
                if let existingConnection = self.connections[normalizeRelayUrl(id)] {
                    continuation.resume(returning: existingConnection)
                } else {
                    continuation.resume(returning: nil)
                }
            }
        }
    }
    
    public func addConnection(_ relayData: RelayData, completion: ((RelayConnection) -> Void )? = nil) {
        guard !isDisabledRelay(relayData.url) else {
#if DEBUG
            L.sockets.debug("🔴 addConnection: CANCELLED connecting to disabled relay \(relayData.url)")
#endif
            return
        }
        self.queue.async(flags: .barrier) { [unowned self] in
            if let conn = self.connections[relayData.id] {
                conn.mergeRelayData(relayData)
                completion?(conn)
            }
            else {
                let newConnection = RelayConnection(relayData, queue: queue)
                self.connections[relayData.id] = newConnection
                completion?(newConnection)
            }
        }
    }
    
    @MainActor
    public func addEphemeralConnection(_ relayData: RelayData) -> RelayConnection {
        if let existingConnection = ephemeralConnections[relayData.id] {
#if DEBUG
            L.sockets.debug("addEphemeralConnection: reusing existing \(relayData.id)")
#endif
            return existingConnection
        }
        else {
            let newConnection = RelayConnection(relayData, isEphemeral: true, queue: queue)
            ephemeralConnections[relayData.id] = newConnection
            removeAfterDelay(relayData.id)
#if DEBUG
            L.sockets.debug("addEphemeralConnection: adding new connection \(relayData.id)")
#endif
            return newConnection
        }
    }

    @MainActor
    func retainEphemeralConnection(_ relay: RelayData) -> RelayConnection {
        let connection = addEphemeralConnection(relay)
        ephemeralConnectionUsers[relay.id, default: 0] += 1
        return connection
    }

    @MainActor
    func historyConnection(for relay: RelayData, lookupTimeout: TimeInterval = 18) async throws
        -> (connection: RelayConnection, retainedEphemeral: Bool) {
        if let connection = try await existingHistoryConnection(for: relay, lookupTimeout: lookupTimeout) {
            return (connection, false)
        }
        return (retainEphemeralConnection(relay), true)
    }

    @MainActor
    func existingHistoryConnection(for relay: RelayData, connectedOnly: Bool = false,
                                   lookupTimeout: TimeInterval = 18) async throws -> RelayConnection? {
        // Stream cancellation lets account changes and Pause finish even if the
        // connection queue is occupied. Looking up a socket has no side effects.
        let lookup = AsyncStream<Result<RelayConnection?, Error>>(bufferingPolicy: .bufferingOldest(1)) { continuation in
            queue.async { [weak self] in
                let candidates = [self?.connections[relay.id], self?.outboxConnections[relay.id]]
                    .compactMap { $0 }
                    .filter { !$0.isNC && !$0.isNWC }
                let existing = candidates.first { $0.isSocketConnected }
                    ?? (connectedOnly ? nil : candidates.first { $0.isSocketConnecting } ?? candidates.first)
                continuation.yield(.success(existing))
                continuation.finish()
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + lookupTimeout) {
                continuation.yield(.failure(YearReviewError.connectionBusy))
                continuation.finish()
            }
        }
        var iterator = lookup.makeAsyncIterator()
        guard let result = await iterator.next() else { throw CancellationError() }
        try Task.checkCancellation()
        return try result.get()
    }

    @MainActor
    func releaseEphemeralConnection(_ relay: RelayData) {
        let remaining = ephemeralConnectionUsers[relay.id, default: 0] - 1
        if remaining > 0 { ephemeralConnectionUsers[relay.id] = remaining }
        else { ephemeralConnectionUsers.removeValue(forKey: relay.id) }
    }

    @MainActor
    @discardableResult
    func removeIdleEphemeralConnection(_ url: String) -> Bool {
        guard ephemeralConnectionUsers[url, default: 0] == 0 else { return false }
        ephemeralConnections.removeValue(forKey: url)?.disconnect()
        return true
    }
    
    // Same as addConnection() but should use from connection queue, not @MainActor
    public func addOutboxConnection(_ relayData: RelayData, completion: ((RelayConnection) -> Void )? = nil) {
        let newConnection = RelayConnection(relayData, isOutbox: true, queue: queue)
        self.queue.async(flags: .barrier) { [unowned self] in
            if let conn = self.outboxConnections[relayData.id] {
                conn.mergeRelayData(relayData)
                completion?(conn)
            }
            else {
                self.outboxConnections[relayData.id] = newConnection
                completion?(newConnection)
            }
        }
    }
    
    private var ourRelaySet: Set<String> {
        return Set(connections.filter { $0.value.relayData.shouldConnect }.map { $0.key })
    }
    
    // call from bg
    public func canPutInPenaltyBox(_ relayUrl: String) -> Bool {
        return !ourRelaySet.contains(relayUrl)
    }
    
    public func addNWCConnection(connectionId: String, url: String, completion: ((RelayConnection) -> Void )? = nil) {
        guard !isDisabledRelay(url) else {
#if DEBUG
            L.sockets.debug("🔴 addNWCConnection: CANCELLED connecting to disabled relay \(url)")
#endif
            return
        }
        let relayData = RelayData.new(url: url, read: true, write: true, search: false, auth: false, excludedPubkeys: [])
        let newConnection = RelayConnection(relayData, isNWC: true, queue: queue)
        self.queue.async(flags: .barrier) { [unowned self] in
            if let conn = self.connections[connectionId] {
                completion?(conn)
            }
            else {
                self.connections[connectionId] = newConnection
                completion?(newConnection)
            }
        }
    }
    
    public func addNCConnection(connectionId: String, url: String, completion: ((RelayConnection) -> Void )? = nil) {
        guard !isDisabledRelay(url) else {
#if DEBUG
            L.sockets.debug("🔴 addNCConnection: CANCELLED connecting to disabled relay \(url)")
#endif
            return
        }
        let relayData = RelayData.new(url: url, read: true, write: true, search: false, auth: false, excludedPubkeys: [])
        let newConnection = RelayConnection(relayData, isNC: true, queue: queue)
        self.queue.async(flags: .barrier) { [unowned self] in
            if let conn = self.connections[connectionId] {
                completion?(conn)
            }
            else {
                self.connections[connectionId] = newConnection
                completion?(newConnection)
            }
        }
    }
    
    public func connectAll(resetExpBackOff: Bool = false) {
#if DEBUG
        L.sockets.debug("ConnectionPool.shared.connectAll()")
        // Log connection counts before connecting
        self.logConnectionCounts()
#endif
        
        queue.async { [unowned self] in
            for (_, connection) in self.connections {
                guard !self.isDisabledRelay(connection.url) else {
                    connection.disconnect()
                    continue
                }
                if (connection.isConnected) { continue }
                guard connection.relayData.shouldConnect else { continue }
                guard !connection.isSocketConnected else { continue }
                guard !connection.isSocketConnecting else { continue }
                if resetExpBackOff {
                    connection.resetExponentialBackOff()
                }
                connection.connect()
            }
        }
        
        DispatchQueue.main.async { [weak self] in
            guard let self, stayConnectedTimer == nil else { return }
            self.stayConnectedTimer?.invalidate()
            self.stayConnectedTimer = Timer.scheduledTimer(withTimeInterval: 30.0, repeats: true, block: { [weak self] _ in
                if NetworkMonitor.shared.isConnected {
                    if IS_CATALYST || !AppState.shared.appIsInBackground {
                        self?.stayConnectedPing()
                        // Periodically clean up stale connections (every 5 minutes)
                        if Int.random(in: 1...10) == 1 { // 10% chance = ~3 minutes average
                            self?.cleanupStaleConnections()
                        }
                    }
                }
            })
        }
    }
    
    public func connectAllWrite() {
        queue.async { [unowned self] in
            for (_, connection) in self.connections {
                guard !self.isDisabledRelay(connection.url) else {
                    connection.disconnect()
                    continue
                }
                guard connection.relayData.write else { continue }
                guard !connection.isSocketConnected else { continue }
                connection.connect()
            }
        }
        
        DispatchQueue.main.async { [weak self] in
            guard let self, self.stayConnectedTimer == nil else { return }
            self.stayConnectedTimer?.invalidate()
            self.stayConnectedTimer = Timer.scheduledTimer(withTimeInterval: 30.0, repeats: true, block: { [weak self] _ in
                self?.stayConnectedPing()
            })
        }
    }
    
    private func stayConnectedPing() {
        queue.async { [unowned self] in
            for (_, connection) in self.connections {
                guard !self.isDisabledRelay(connection.url) else {
                    connection.disconnect()
                    continue
                }
                guard connection.isConnected else { continue }
                
                if let lastReceivedMessageAt = connection.lastMessageReceivedAt {
                    if Date.now.timeIntervalSince(lastReceivedMessageAt) >= 45 {
                        connection.ping()
                    }
                }
                else {
#if DEBUG
                    L.sockets.debug("\(connection.url) Last message = nil. (re)connecting.. connection.isSocketConnecting: \(connection.isSocketConnecting) ")
#endif
                    connection.connect()
                }
            }
        }
    }
    
    // Connect to relays selected for globalish feed, reuse existing connections
    @MainActor 
    func connectFeedRelays(relays: Set<RelayData>) {
        queue.async { [unowned self] in
            let existingConnections: Set<String> = Set(self.connections.keys)
        
            for relay in relays {
                guard !relay.url.isEmpty else { continue }
                guard !self.isDisabledRelay(relay.id) else { continue }
                
                if !existingConnections.contains(relay.id) {
                    // Add connection socket if we don't already have it from our normal connections
                    self.addConnection(relay) { newConnection in
                        newConnection.connect()
                    }
                }
                else {
                    if let existingConn = self.connections[relay.id], !existingConn.isConnected {
                        existingConn.connect()
                    }
                }
            }
        }
    }
    
    func removeConnection(_ relayId: String) {
        queue.async(flags: .barrier) { [unowned self] in
            if let connection = self.connections[relayId] {
                connection.disconnect()
                self.connections.removeValue(forKey: relayId)
            }
        }
    }
    
    func removeOutboxConnection(_ relayId: String) {
        queue.async(flags: .barrier) {
            if let connection = self.outboxConnections[relayId] {
                connection.disconnect()
                self.outboxConnections.removeValue(forKey: relayId)
            }
        }
    }

    func disconnectRelay(_ relayId: String) {
        let normalizedRelayId = normalizeRelayUrl(relayId)
        queue.async(flags: .barrier) { [unowned self] in
            if let connection = self.connections[normalizedRelayId] {
                connection.disconnect()
                self.connections.removeValue(forKey: normalizedRelayId)
            }
            if let outboxConnection = self.outboxConnections[normalizedRelayId] {
                outboxConnection.disconnect()
                self.outboxConnections.removeValue(forKey: normalizedRelayId)
            }
        }
    }
    
    @MainActor
    func disconnectAll() {
#if DEBUG
        L.sockets.debug("ConnectionPool.disconnectAll")
        // Log connection counts before disconnecting
        self.logConnectionCounts()
#endif
        stayConnectedTimer?.invalidate()
        stayConnectedTimer = nil
     
        queue.async { [unowned self] in
            for (_, connection) in self.connections {
                connection.disconnect()
            }
        }
        
#if DEBUG
        // Log again after a short delay to see cleanup results
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            self?.logConnectionCounts()
        }
#endif
    }
    
    @MainActor
    func disconnectAllAdditional() {
#if DEBUG
        L.og.debug("ConnectionPool.disconnectAllAdditional")
#endif
        
        queue.async {
            for (_, connection) in self.outboxConnections {
                connection.disconnect()
            }
        }
        
        for (_, connection) in ephemeralConnections {
            connection.disconnect()
        }
    }
    
    @MainActor
    func removeActiveAccountSubscriptions() {
        queue.async(flags: .barrier) { [unowned self] in
            for (_, connection) in connections {
                let subscriptionsToRemove: Set<String> = connection.nreqSubscriptions.filter({ sub in
                    return sub.starts(with: "Following-") || sub.starts(with: "List-") || sub.starts(with: "Notifications")
                })
                
                for sub in subscriptionsToRemove {
                    let closeFollowing = ClientMessage(type: .CLOSE, message: ClientMessage.close(subscriptionId: sub), relayType: .READ)
                    connection.sendMessage(closeFollowing.message)
                }
                connection.nreqSubscriptions.subtract(subscriptionsToRemove)
            }
            
            for (_, connection) in outboxConnections {
                let subscriptionsToRemove: Set<String> = connection.nreqSubscriptions.filter({ sub in
                    return sub.starts(with: "Following-") || sub.starts(with: "List-") || sub.starts(with: "Notifications")
                })
                
                for sub in subscriptionsToRemove {
                    let closeFollowing = ClientMessage(type: .CLOSE, message: ClientMessage.close(subscriptionId: sub), relayType: .READ)
                    connection.sendMessage(closeFollowing.message)
                }
                connection.nreqSubscriptions.subtract(subscriptionsToRemove)
            }
        }
    }
    
    @MainActor
    func allowNewFollowingSubscriptions() {
        // removes "Following" from the active subscriptions so when we try a new one when following keys has changed, it would be ignored because didn't pass !contains..
        queue.async(flags: .barrier) { [unowned self] in
            for (_, connection) in self.connections {
                let subscriptionsToRemove: Set<String> = connection.nreqSubscriptions.filter({ sub in
                    return sub.starts(with: "Following-")
                })
                connection.nreqSubscriptions.subtract(subscriptionsToRemove)
            }
            for (_, connection) in self.outboxConnections {
                let subscriptionsToRemove: Set<String> = connection.nreqSubscriptions.filter({ sub in
                    return sub.starts(with: "Following-")
                })
                connection.nreqSubscriptions.subtract(subscriptionsToRemove)
            }
        }
    }
    
    // Preserve subscriptions on retained relays when reconciling the DM relay list.
    @MainActor
    func closeSubscription(_ subscriptionId: String, exceptRelays: Set<String> = [], exceptReadRelays: Bool = false) {
        queue.async(flags: .barrier) { [unowned self] in
            for (_, connection) in self.connections where !exceptRelays.contains(connection.url) {
                if exceptReadRelays && connection.relayData.read { continue }
                connection.closeAndDropSubscription(subscriptionId)
            }
            for (_, connection) in self.outboxConnections where !exceptRelays.contains(connection.url) {
                if exceptReadRelays && connection.relayData.read { continue }
                connection.closeAndDropSubscription(subscriptionId)
            }
        }
    }

    @MainActor
    private func removeAfterDelay(_ url: String) {
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(35)) { [weak self] in
            guard let self else { return }
            if !self.removeIdleEphemeralConnection(url) { self.removeAfterDelay(url) }
        }
    }
    
    // These entry points are asynchronous and safe from UI/background callers.
    // VIEWING is read-relay-only and must never expand into outbox fan-out.
    func viewingRelayTargets(_ completion: @escaping ([String]) -> Void) {
        queue.async(flags: .barrier) {
            completion(self.connections.values.filter {
                $0.relayData.read && !$0.isNWC && !$0.isNC && !self.isDisabledRelay($0.url)
            }.map(\.url))
        }
    }

    func sendViewingRequest(relay: String, subscriptionId: String, ids: [String], deadline: TimeInterval) {
        queue.async(flags: .barrier) {
            guard ProcessInfo.processInfo.systemUptime < deadline,
                  let connection = self.connections[relay], connection.relayData.read,
                  !self.isDisabledRelay(relay) else { return }
            if !connection.isSocketConnected && !connection.isSocketConnecting {
                connection.connect(reason: "VIEWING counts")
            }
            let message = NostrEssentials.ClientMessage(type: .REQ, subscriptionId: subscriptionId, filters: [
                Filters(kinds: [1,1244,1111,6,16,7,9735], tagFilter: TagFilter(tag: "e", values: Set(ids)), limit: 5000),
                Filters(kinds: [1,1111,30023], tagFilter: TagFilter(tag: "q", values: Set(ids)), limit: 5000)
            ])
            guard let text = message.json() else { return }
            connection.sendViewingMessage(text, subscriptionId: subscriptionId, expiresAt: deadline)
        }
    }

    func closeViewingRequest(relay: String, subscriptionId: String) {
        queue.async(flags: .barrier) {
            self.connections[relay]?.closeAndDropSubscription(subscriptionId)
        }
    }

    // Can use from any context (will switch to connection queue)
    // will skip send if subscriptionId lready in connection?.nreqSubscriptions
    func sendMessage(_ message: NosturClientMessage, subscriptionId: String? = nil, relays: Set<RelayData> = [], accountPubkey: String? = nil) {
        #if DEBUG
            if ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PREVIEWS"] == "1" {
                print("Canvas.sendMessage: \(message.clientMessage.type) \(message.message)")
                return
            }
        #endif
        
        queue.async(flags:. barrier) { [weak self] in
            self?.sendMessageAlreadyInQueue(message, subscriptionId: subscriptionId, relays: relays, accountPubkey: accountPubkey)
        }
    }
    
    // Only use when already in connection queue
    private func sendMessageAlreadyInQueue(_ message: NosturClientMessage, subscriptionId: String? = nil, relays: Set<RelayData> = [], accountPubkey: String? = nil) {
#if DEBUG
        if Thread.isMainThread && ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PREVIEWS"] != "1" {
            fatalError("Should only be called from inside queue.async { }")
        }
#endif
        
#if DEBUG
        if !SettingsStore.shared.enableOutboxRelays && self.connections.isEmpty {
            L.og.debug("🔴🔴 There are no connections, and outbox is disabled")
        }
#endif
        
        let limitToRelayIds = relays.map({ $0.id })
        let requestSubscriptionId = subscriptionId ?? message.clientMessage.subscriptionId
        
        for (_, connection) in self.connections {
            if self.isDisabledRelay(connection.url) {
                connection.disconnect()
                continue
            }
            if connection.isNWC || connection.isNC { // Logic for N(W)C relay is a bit different, no read/write difference
                if connection.isNWC && !message.onlyForNWCRelay { continue }
                if connection.isNC && !message.onlyForNCRelay { continue }
                
                if message.type == .REQ {
                    if (!connection.isSocketConnected) {
                        if (!connection.isSocketConnecting) {
#if DEBUG
                            L.og.debug("⚡️ sendMessage \(subscriptionId ?? ""): not connected yet, connecting to N(W)C relay \(connection.url)")
#endif
                            connection.connect()
                        }
                    }
                    // For NWC we just replace active subscriptions, else doesn't work
                    connection.sendMessage(message.message, subscriptionId: requestSubscriptionId)
                }
                else if message.type == .CLOSE {
                    if (!connection.isSocketConnected) && (!connection.isSocketConnecting) {
                        continue
                    }
#if DEBUG
                    L.sockets.debug("🔚🔚 CLOSE: \(message.message)")
#endif
                    connection.sendMessage(message.message)
                }
                else if message.type == .EVENT {
                    
                    if message.relayType == .WRITE && !connection.relayData.write { continue }
//                        if message.relayType == .DM && !connection.relayData.shouldDM(for: message.accountPubkey) { continue } // TODO: THIS ONE NEEDS TO BE AT AUTH
                    
                    if let accountPubkey = accountPubkey, connection.relayData.excludedPubkeys.contains(accountPubkey) {
#if DEBUG
                        L.sockets.debug("sendMessage: \(accountPubkey) excluded from \(connection.url) - not publishing here isNC:\(connection.isNC.description) - isNWC: \(connection.isNWC.description)")
#endif
                        continue
                    }
                    if (!connection.isSocketConnected) && (!connection.isSocketConnecting) {
                        connection.connect()
                    }
#if DEBUG
                    L.sockets.debug("🚀🚀🚀 PUBLISHING TO \(connection.url): \(message.message)")
#endif
                    connection.sendMessage(message.message, dmID: message.dmID)
                }
            }
            
            else {
                if message.onlyForNWCRelay || message.onlyForNCRelay { continue }
                guard limitToRelayIds.isEmpty || limitToRelayIds.contains(connection.url) else { continue }
                
                guard connection.relayData.read || connection.relayData.write || limitToRelayIds.contains(connection.url)
                        || (connection.relayData.search && message.relayType == .SEARCH)
                        || (connection.relayData.search && message.relayType == .SEARCH_ONLY)
                else {
                    // Skip if relay is not selected for reading or writing events. Or message and relay should be .SEARCH(_ONLY)
                    continue
                }
                
                if message.type == .REQ { // REQ FOR ALL READ RELAYS
                    
                    if message.relayType == .READ && !limitToRelayIds.contains(connection.url) && !connection.relayData.read { continue }
                    
                    // .SEARCH goes to either .search or .read relays
                    if message.relayType == .SEARCH && (!connection.relayData.search && !connection.relayData.read) { continue }
                    
                    // .SEARCH_ONLY goes to .search, and not .read (for seperate req to .READ and .SEARCH_ONLY. before was .READ and .SEARCH and .SEARCH would do same .READ again)
                    if message.relayType == .SEARCH_ONLY && (!connection.relayData.search || connection.relayData.read) { continue }
                    
                    if (!connection.isSocketConnected) {
                        if (!connection.isSocketConnecting) {
                            connection.connect()
                        }
                    }
                    // skip if we already have an active realtime subscription
                    if shouldSkipDuplicateReq(subscriptionId), connection.nreqSubscriptions.contains(subscriptionId!) { continue }
                    if (subscriptionId != nil) {
                        connection.nreqSubscriptions.insert(subscriptionId!)
                    }
                    connection.sendMessage(message.message, subscriptionId: requestSubscriptionId)
                }
                else if message.type == .CLOSE { // CLOSE FOR ALL RELAYS
                    if (!connection.relayData.read && !limitToRelayIds.contains(connection.url)) { continue }
                    if (!connection.isSocketConnected) && (!connection.isSocketConnecting) {
                        // Already closed? no need to connect and send CLOSE message
                        continue
                        //                        managedClient.connect()
                    }
#if DEBUG
                    L.sockets.info("🔚🔚 CLOSE: \(message.message)")
#endif
                    if let cmSubId = message.clientMessage.subscriptionId {
                        connection.nreqSubscriptions.remove(cmSubId)
                    }
                    connection.sendMessage(message.message)
                }
                else if message.type == .EVENT {
                    let isRestrictedForThisRelay = (message.nEvent?.isRestricted ?? false) && limitToRelayIds.contains(connection.url)
                    if (message.relayType == .WRITE && !connection.relayData.write) && !isRestrictedForThisRelay { continue }
                    
                    if let accountPubkey = accountPubkey, connection.relayData.excludedPubkeys.contains(accountPubkey) {
#if DEBUG
                        L.sockets.info("sendMessage: \(accountPubkey) excluded from \(connection.url) - not publishing here isNC:\(connection.isNC.description) - isNWC: \(connection.isNWC.description) ")
#endif
                        continue
                    }
                    if (!connection.isSocketConnected) && (!connection.isSocketConnecting) {
                        connection.connect()
                    }
                    
                    if let nEvent = message.nEvent, message.dmID == nil, connection.relayData.auth {
                        if connection.eventsThatMayNeedAuth.count > 10 {
                            connection.eventsThatMayNeedAuth = [:]
                        }
                        connection.eventsThatMayNeedAuth[nEvent.id] = message.message
                    }
                    
#if DEBUG
                    L.sockets.info("🚀🚀🚀 PUBLISHING TO \(connection.url): \(message.message)")
#endif
                    connection.sendMessage(message.message, dmID: message.dmID)
                }
            }
        }
        
        guard limitToRelayIds.isEmpty else { return } // REQ limited for specific relays are handled above, don't continue this in outbox stuff
        guard !SettingsStore.shared.lowDataMode else { return } // Don't continue with additional outbox relays on low data mode
        guard !message.onlyForNWCRelay && !message.onlyForNCRelay else { return } // also not NW or NWC
        
        // Additions for Outbox taken from nostr-essentials
        guard SettingsStore.shared.enableOutboxRelays, vpnGuardOK() else { return } // Check if Enhanced Relay Routing toggle is turned on
        guard let preferredRelays = self.preferredRelays else { return }
        
        // SEND REQ TO WHERE OTHERS WRITE (TO FIND THEIR POSTS, SO WE CAN READ)
        if message.type == .REQ && !preferredRelays.findEventsRelays.isEmpty {
            self.sendToOthersPreferredWriteRelays(message.clientMessage, subscriptionId: subscriptionId ?? message.clientMessage.subscriptionId)
        }
        
        // SEND EVENT TO WHERE OTHERS READ (TO SEND REPLIES ETC SO THEY CAN READ IT)
        else if message.type == .EVENT && !preferredRelays.reachUserRelays.isEmpty {
            // don't send to p's if it is an event kind where p's have a different purpose than notification (eg kind:3)
            guard (message.clientMessage.event?.kind ?? 1) != 3 else { return }
            
            let pTags: Set<String> = Set( message.clientMessage.event?.tags.filter { $0.type == "p" }.compactMap { $0.pubkey } ?? [] )
            guard !pTags.isEmpty, let pubkey = message.clientMessage.event?.pubkey else { return }
            
            // don't use outbox if its not our message (maybe rebroadcast of existing reply/quote)
            guard AccountsState.shared.bgFullAccountPubkeys.contains(pubkey) else { return }
            
            self.sendToOthersPreferredReadRelays(message.clientMessage, pubkeys: pTags, dmID: message.dmID)
        }
    }
    
    // Resolve the explicit DM destinations on the pool queue. An empty set must
    // never fall through to ordinary publishing on every configured write relay.
    func sendDirectMessage(_ message: NosturClientMessage, to relays: Set<String>) {
        guard let id = message.dmID, !relays.isEmpty else { return }
        queue.async(flags: .barrier) { [weak self] in
            guard let self else { return }
            var configured = Set<RelayData>()
            for relay in Set(relays.map({ normalizeRelayUrl($0) })) {
                guard !self.isDisabledRelay(relay) else { continue }
                if let connection = self.connections[relay] {
                    configured.insert(connection.relayData)
                } else {
                    let text = message.message
                    Task { @MainActor [weak self] in
                        self?.sendEphemeralMessage(text, relay: relay, write: true, dmID: id)
                    }
                }
            }
            if !configured.isEmpty {
                self.sendMessageAlreadyInQueue(message, relays: configured)
            }
        }
    }

    @MainActor
    func sendEphemeralMessage(_ message: String, relay: String, write: Bool = false, dmID: String? = nil) {
        guard !isDisabledRelay(relay) else {
#if DEBUG
            L.sockets.debug("🔴 sendEphemeralMessage: CANCELLED connecting to disabled relay \(relay)")
#endif
            return
        }
        guard vpnGuardOK() else {
#if DEBUG
            L.sockets.debug("📡📡 No VPN: Connection cancelled (\(relay)")
#endif
            return
        }
        let data = RelayData.new(url: relay, read: true, write: write, search: true)
        let connection: RelayConnection
        if dmID != nil {
            // The ordinary 35-second cleanup may be imminent on a reused socket.
            connection = retainEphemeralConnection(data)
            DispatchQueue.main.asyncAfter(deadline: .now() + DMDeliveryQueue.lifetime) { [weak self] in
                self?.releaseEphemeralConnection(data)
            }
        } else {
            connection = addEphemeralConnection(data)
        }
        if !connection.isConnected {
            connection.connect()
        }
        connection.sendMessage(message, dmID: dmID)
    }
    
    // -- MARK: Outbox code taken from nostr-essentials, because to generic there, need more Nostur specific wiring
    
    // Pubkeys grouped by relay url for finding events (.findEventsRelays) (their write relays)
    // and pubkeys grouped by relay url for publishing to reach them (.reachUserRelays) (their read relays)
    public var preferredRelays: PreferredRelays?
    
    private var maxPreferredRelays: Int = 50
    /// A catch-up filter has a per-relay event limit. Fan-out to 50 outbox
    /// relays can therefore enqueue thousands of unique events ahead of an
    /// interactive detail request even when the feed only needs one screen.
    private let maxCatchUpPreferredRelays: Int = 8

    private func preferredRelayLimit(for subscriptionId: String?) -> Int {
        guard let subscriptionId else { return maxPreferredRelays }
        return usesBoundedPreferredRelayFanOut(subscriptionId)
            ? min(maxPreferredRelays, maxCatchUpPreferredRelays)
            : maxPreferredRelays
    }
    
    // Relays to find posts on relays not in our relay set
    public var findEventsConnections: [CanonicalRelayUrl: RelayConnection] = [:]
    
    // Relays to reach users on relays not in our relay set
    public var reachUsersConnections: [CanonicalRelayUrl: RelayConnection] = [:]
    
    private var _pubkeysByRelay: [String: Set<String>] = [:]
    
    public func setPreferredRelays(using kind10002s: [NostrEssentials.Event], maxPreferredRelays: Int = 50) {
        
        let cleanKind10002s = removeMisconfiguredKind10002s(kind10002s)
        
        self.preferredRelays = pubkeysByRelay(cleanKind10002s , ignoringRelays: SPECIAL_PURPOSE_RELAYS.union(self.penaltybox))
        self.kind10002s = cleanKind10002s
        // Set limit because total relays will be derived from external events and can be abused
        self.maxPreferredRelays = maxPreferredRelays
    }
    
    private var kind10002s: [NostrEssentials.Event] = [] // cache here for easy reload after updating .penaltybox
    
    public func reloadPreferredRelays(kind10002s newerKind10002s: [NostrEssentials.Event]? = nil) {
        if let newerKind10002s { // Update with new kind 10002s
            let cleanKind10002s = removeMisconfiguredKind10002s(newerKind10002s) // remove garbage first
            self.preferredRelays = pubkeysByRelay(cleanKind10002s, ignoringRelays: SPECIAL_PURPOSE_RELAYS.union(self.penaltybox))
#if DEBUG
            L.sockets.debug("📤📤 Outbox .preferredRelays reloaded (A)")
#endif
        }
        else { // no new kind 10002s, so probably update because new relays in penalty box
            self.preferredRelays = pubkeysByRelay(self.kind10002s, ignoringRelays: SPECIAL_PURPOSE_RELAYS.union(self.penaltybox))
#if DEBUG
            L.sockets.debug("📤📤 Outbox .preferredRelays reloaded (B) -[LOG]-")
#endif
        }
    }
    
    // SEND REQ TO WHERE OTHERS WRITE (TO FIND THEIR POSTS, SO WE CAN READ)
    private func sendToOthersPreferredWriteRelays(_ message: NostrEssentials.ClientMessage, subscriptionId: String? = nil) {
        guard let preferredRelays = self.preferredRelays else { return }
        let relayLimit = preferredRelayLimit(for: subscriptionId)
        
        let ourReadRelays: Set<String> = Set(connections.filter { $0.value.relayData.read }.map { $0.key })
        
        // Take pubkeys from first filter. Could be more and different but that wouldn't make sense for an outbox request.
        guard let filters = message.filters else { return }
        guard let pubkeys = filters.first?.authors else { return }
        
        // Outbox REQs should always be author based. Following now supplies
        // an author-only filter; retain this guard for other legacy callers.
        let filtersWithoutHashtags = if let subscriptionId, subscriptionId.starts(with: "Following-") {
            [filters
                .map { $0.withoutHashtags() }
                .first!]
        } else {
            filters
                .filter { !$0.hasHashtags } // If other filter has hashtags we just remove it (remove entire filter, not just hashtags
        }
        
        let plan: RequestPlan = createRequestPlan(pubkeys: pubkeys, reqFilters: filtersWithoutHashtags, ourReadRelays: ourReadRelays, preferredRelays: preferredRelays, skipTopRelays: 3)
        
        for req in plan.findEventsRequests
            .filter({ (relay: String, findEventsRequest: FindEventsRequest) in
                // Only requests that have .authors > 0
                // Requests can have multiple filters, we can count the authors on just the first one, all others should be the same (for THIS relay)
                findEventsRequest.pubkeys.count > 0
                
            })
            .sorted(by: {
                $0.value.pubkeys.count > $1.value.pubkeys.count
            })
            .prefix(relayLimit) // Keep catch-up fan-out from monopolizing the importer.
        {
            guard !isDisabledRelay(req.key), !isUnreachableExtra(req.key) else { continue }
            if let conn = self.outboxConnections[req.key] {
                if !conn.relayData.read {
                    conn.relayData.setRead(true)
                }
                if !conn.isConnected {
                    conn.connect(reason: "outbox REQ \(subscriptionId ?? "unknown")")
                }
                if shouldSkipDuplicateReq(subscriptionId), conn.nreqSubscriptions.contains(subscriptionId!) { continue }
                if (subscriptionId != nil) {
                    conn.nreqSubscriptions.insert(subscriptionId!)
                }
                guard let message = NostrEssentials.ClientMessage(
                    type: .REQ,
                    subscriptionId: subscriptionId,
                    filters: req.value.filters
                ).json()
                else { return }
#if DEBUG
            L.sockets.debug("📤📤 Outbox 🟩 REQ (\(subscriptionId ?? "")) -- \(req.value.pubkeys.count): \(req.key) - \(req.value.filters.description) conn=\(conn.diagnosticID) reused=true -[LOG]-")
#endif
                conn.sendMessage(message, subscriptionId: subscriptionId)
            }
            else {
                ConnectionPool.shared.addOutboxConnection(RelayData(read: true, write: false, search: false, auth: false, url: req.key, excludedPubkeys: [])) { connection in
                    if !connection.isConnected {
                        connection.connect(reason: "outbox REQ \(subscriptionId ?? "unknown")")
                    }
                    
                    guard let message = NostrEssentials.ClientMessage(
                        type: .REQ,
                        subscriptionId: subscriptionId,
                        filters: req.value.filters
                    ).json()
                    else { return }
#if DEBUG
            L.sockets.debug("📤📤 Outbox 🟩 REQ (\(subscriptionId ?? "")) -- \(req.value.pubkeys.count): \(req.key) - \(req.value.filters.description) conn=\(connection.diagnosticID) reused=false -[LOG]-")
#endif
                    connection.sendMessage(message, subscriptionId: subscriptionId)
                }
            }
        }
    }
    
    // SEND EVENT TO WHERE OTHERS READ (TO SEND REPLIES ETC SO THEY CAN READ IT)
    private func sendToOthersPreferredReadRelays(_ message: NostrEssentials.ClientMessage, pubkeys: Set<String>, dmID: String?) {
        guard let preferredRelays = self.preferredRelays else { return }
        
        let ourWriteRelays: Set<String> = Set(connections.filter { $0.value.relayData.write }.map { $0.key })
        
        let plan: WritePlan = createWritePlan(pubkeys: pubkeys, ourWriteRelays: ourWriteRelays, preferredRelays: preferredRelays)
        
        for (relay, pubkeys) in plan.relays
            .filter({ (relay: String, pubkeys: Set<String>) in
                // Only relays that have .authors > 0
                pubkeys.count > 0
                
            })
            .sorted(by: {
                $0.value.count > $1.value.count
            }) {
            guard !isDisabledRelay(relay) else { continue }
            
#if DEBUG
            L.sockets.debug("📤📤 Outbox 🟩 SENDING EVENT -- \(relay): \(pubkeys.joined(separator: ","))")
#endif
            if let conn = self.outboxConnections[relay] {
                if !conn.relayData.write {
                    conn.relayData.setWrite(true)
                }
                if !conn.isConnected {
                    conn.connect()
                }
                guard let messageString = message.json() else { return }
                conn.sendMessage(messageString, dmID: dmID)
            }
            else {
                ConnectionPool.shared.addOutboxConnection(RelayData(read: false, write: true, search: false, auth: false, url: relay, excludedPubkeys: [])) { connection in
                    if !connection.isConnected {
                        connection.connect()
                    }
                    guard let messageString = message.json() else { return }
                    connection.sendMessage(messageString, dmID: dmID)
                }
            }
        }
    }
    
    // Copy-paste of sendToOthersPreferredReadRelays() but instead of sending will just return list or relay urls where it would send to
    public func previewOthersPreferredReadRelays(_ message: NostrEssentials.ClientMessage, pubkeys: Set<String>) -> Set<String> {
        guard let preferredRelays = self.preferredRelays else { return [] }
        
        let ourWriteRelays: Set<String> = Set(connections.filter { $0.value.relayData.write }.map { $0.key })
        
        let plan: WritePlan = createWritePlan(pubkeys: pubkeys, ourWriteRelays: ourWriteRelays, preferredRelays: preferredRelays)
        
        var relays = Set<String>()
        
        for (relay, pubkeys) in plan.relays
            .filter({ (relay: String, pubkeys: Set<String>) in
                // Only relays that have .authors > 0
                pubkeys.count > 0
                
            })
            .sorted(by: {
                $0.value.count > $1.value.count
            }) {
            
            relays.insert(relay)
        }
        
        return relays
    }

    private func isDisabledRelay(_ relay: String) -> Bool {
        DisabledRelaysStore.isDisabled(relay)
    }

    /// Realtime Following-/List- subs stay open. Catch-up RESUME-, pagination
    /// PAGE-, and prio- media REQs must be sent again even if the local set
    /// still lists the same id (new since/until).
    private func shouldSkipDuplicateReq(_ subscriptionId: String?) -> Bool {
        guard let subscriptionId else { return false }
        if subscriptionId.hasPrefix("RESUME-") { return false }
        if subscriptionId.hasPrefix("PAGE-") { return false }
        if subscriptionId.hasPrefix("MEDIA-PAGE-") { return false }
        if subscriptionId.hasPrefix("G-PAGE-") { return false }
        if subscriptionId.hasPrefix("prio-") { return false }
        return true
    }
    
    // Clean up stale connections periodically to prevent memory leaks
    public func cleanupStaleConnections() {
        queue.async(flags: .barrier) { [weak self] in
            guard let self = self else { return }
            
            // Remove ephemeral connections that should have been cleaned up
            Task { @MainActor in
                let staleEphemeral = self.ephemeralConnections.filter { !$1.isConnected && $1.lastMessageReceivedAt?.timeIntervalSinceNow ?? 0 < -300 } // 5 minutes
                for (url, connection) in staleEphemeral {
                    guard self.ephemeralConnectionUsers[url, default: 0] == 0 else { continue }
                    connection.disconnect()
                    self.ephemeralConnections.removeValue(forKey: url)
#if DEBUG
                    L.og.debug("🗑️ Cleaned up stale ephemeral connection: \(url)")
#endif
                }
            }
            
            // Clean up disconnected outbox connections that haven't been used recently  
            let staleOutbox = self.outboxConnections.filter { !$1.isConnected && $1.lastMessageReceivedAt?.timeIntervalSinceNow ?? 0 < -600 } // 10 minutes
            for (url, connection) in staleOutbox {
                connection.disconnect()
                self.outboxConnections.removeValue(forKey: url)
#if DEBUG
                L.og.debug("🗑️ Cleaned up stale outbox connection: \(url)")
#endif
            }
            
#if DEBUG
            if staleOutbox.count > 0 {
                L.og.debug("🗑️ Cleaned up \(staleOutbox.count) stale outbox connections")
            }
#endif
        }
    }
}

@MainActor func fetchEventFromRelayHint(_ eventId: String, fastTags: [FastTag]) {
    // EventRelationsQueue.shared.addAwaitingEvent(event) <-- not needed, should already be awaiting
    //    [
    //      "e",
    //      "437743753045cd4b3335b0b8c921eaf301f65862d74b737b40278d9e4e3b1b88",
    //      "wss://relay.mostr.pub",
    //      "reply"
    //    ],
    if let relay = fastTags.filter({ $0.0 == "e" && $0.1 == eventId }).first?.2 {
        if relay.prefix(6) == "wss://" || relay.prefix(5) == "ws://" {
            if eventId.count > 64 && eventId.contains(":"), let aTag = try? ATag(eventId) {
                ConnectionPool.shared.sendEphemeralMessage(
                    RM.getArticle(pubkey: aTag.pubkey, kind: Int(aTag.kind), definition: aTag.definition),
                    relay: relay
                )
            }
            else {
                ConnectionPool.shared.sendEphemeralMessage(
                    RM.getEvent(id: eventId),
                    relay: relay
                )
            }
        }
    }
}




struct SocketMessage {
    var expiresAt: TimeInterval? = nil
    let id = UUID()
    let text: String
    let subscriptionId: String?
}


// Check if a connection is allowed
func vpnGuardOK() -> Bool {
    // VPN check is disabled in settings, so always allow
    if (!SettingsStore.shared.enableVPNdetection) { return true }
    
    // VPN is detected so allow
    if NetworkMonitor.shared.vpnDetected { return true }
    
    // VPN is not detected, don't allow connection
    return false
}
