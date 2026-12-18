import CloudKit
import Combine
import CryptoKit
import Foundation
import UIKit

/// Local read history and the upload queue share an atomic commit. The journal
/// contains exact Nostr IDs and is independent of feed and scroll state.
struct FeedReadJournal: Codable {
    static let retention: TimeInterval = 30 * 24 * 60 * 60
    static let batchLimit = 200

    struct Batch: Codable, Equatable, Sendable {
        let date: Date
        let ids: [String]
    }

    var history: [String: Date] = [:]
    var pending: [String: Batch] = [:]
    var cloudBatches: [String: Date] = [:]
    var legacyFirstSeen: [String: Date] = [:]
    var cloudUser: String?
    var checkpoint: Data?

    init() {}

    private enum CodingKeys: String, CodingKey {
        case history, pending, cloudBatches, legacyFirstSeen, cloudUser, checkpoint
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        func dates(for key: CodingKeys) throws -> [String: Date] {
            do {
                return try values.decodeIfPresent([String: Date].self, forKey: key) ?? [:]
            } catch DecodingError.typeMismatch {
                // Earlier builds partitioned local history by Nostr profile.
                let byProfile = try values.decode([String: [String: Date]].self, forKey: key)
                return byProfile.values.reduce(into: [:]) { $0.merge($1, uniquingKeysWith: max) }
            }
        }
        history = try dates(for: .history)
        legacyFirstSeen = try dates(for: .legacyFirstSeen)
        pending = try values.decode([String: Batch].self, forKey: .pending)
        cloudBatches = try values.decode([String: Date].self, forKey: .cloudBatches)
        cloudUser = try values.decodeIfPresent(String.self, forKey: .cloudUser)
        checkpoint = try values.decodeIfPresent(Data.self, forKey: .checkpoint)
    }

    mutating func record(_ ids: Set<String>, at date: Date) {
        let fresh = ids.filter { id in
            Self.isEventID(id) && (history[id] ?? .distantPast) < date.addingTimeInterval(-Self.retention)
        }.sorted()
        for start in stride(from: 0, to: fresh.count, by: Self.batchLimit) {
            let ids = Array(fresh[start..<min(start + Self.batchLimit, fresh.count)])
            let batch = Batch(date: date, ids: ids)
            incorporate(batch)
            pending[UUID().uuidString] = batch
        }
    }

    mutating func receive(_ batch: Batch, name: String, now: Date) {
        guard batch.ids.count <= Self.batchLimit,
              batch.ids.allSatisfy(Self.isEventID) else { return }
        let date = min(batch.date, now)
        cloudBatches[name] = date
        guard date > now.addingTimeInterval(-Self.retention) else { return }
        incorporate(Batch(date: date, ids: batch.ids))
    }

    mutating func acknowledge(_ name: String) {
        guard let batch = pending.removeValue(forKey: name) else { return }
        cloudBatches[name] = batch.date
    }

    mutating func prune(now: Date) {
        let cutoff = now.addingTimeInterval(-Self.retention)
        history = history.filter { $0.value > cutoff }
        pending = pending.filter { $0.value.date > cutoff }
    }

    func readIDs(now: Date) -> Set<String> {
        let cutoff = now.addingTimeInterval(-Self.retention)
        return Set(history.lazy.filter { $0.value > cutoff }.map(\.key))
    }

    mutating func observeLegacy(_ prefixes: Set<String>, now: Date) -> Bool {
        var existing = legacyFirstSeen
        let previousCount = existing.count
        for prefix in prefixes where prefix.utf8.count == 8 && existing[prefix] == nil {
            existing[prefix] = now
        }
        guard existing.count != previousCount else { return false }
        // Keep old observations so an unchanged legacy snapshot cannot renew its
        // age on every foreground. Limit the compatibility metadata.
        if existing.count > 20_000 {
            existing = Dictionary(uniqueKeysWithValues: existing.sorted { $0.value > $1.value }
                .prefix(20_000).map { ($0.key, $0.value) })
        }
        legacyFirstSeen = existing
        return true
    }

    func legacyPrefixes(now: Date) -> Set<String> {
        let cutoff = now.addingTimeInterval(-Self.retention)
        return Set(legacyFirstSeen.lazy.filter { $0.value > cutoff }.map(\.key))
    }

    private mutating func incorporate(_ batch: Batch) {
        for id in batch.ids {
            let previous = history[id] ?? .distantPast
            if batch.date > previous {
                history[id] = batch.date
            }
        }
    }

    static func isEventID(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}

@available(iOS 17.0, macOS 14.0, macCatalyst 17.0, *)
@MainActor
final class FeedReadHistory {
    static let shared = FeedReadHistory()
    let changed = PassthroughSubject<Void, Never>()

    private var worker: FeedReadSync?
    private var previousWorkerStop: Task<Void, Never>?
    private var token: NSObject?
    private var generation = UUID()
    private var publishedIDs: Set<String> = []
    private var publishedPrefixes: Set<String> = []
    private var submittedLegacyPrefixes: Set<String> = []
    private var publishedRevision = 0
    private var backgroundFlush: (id: UIBackgroundTaskIdentifier, generation: UUID)?
    private var subscriptions = Set<AnyCancellable>()

    private init() {
        NotificationCenter.default.publisher(for: .NSUbiquityIdentityDidChange)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                Task { @MainActor in
                    self?.refresh()
                }
            }
            .store(in: &subscriptions)
        SettingsStore.shared.objectWillChange
            .receive(on: RunLoop.main)
            .map { _ in Self.enabled }
            .prepend(Self.enabled)
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] _ in
                Task { @MainActor in self?.refresh() }
            }
            .store(in: &subscriptions)

    }

    private static var enabled: Bool {
        SettingsStore.shared.appWideSeenTracker && SettingsStore.shared.appWideSeenTrackeriCloud
    }

    var isAvailable: Bool { worker != nil }

    func readHistory() -> (ids: Set<String>, prefixes: Set<String>) {
        guard Self.enabled else { return ([], []) }
        return (publishedIDs, publishedPrefixes)
    }

    func observeLegacy(_ prefixes: Set<String>) {
        guard !prefixes.isEmpty, let worker else { return }
        let added = prefixes.subtracting(submittedLegacyPrefixes)
        guard !added.isEmpty else { return }
        submittedLegacyPrefixes.formUnion(added)
        Task { await worker.observeLegacy(added) }
    }

    func refresh() {
        guard let worker = resolveWorker() else { return }
        FeedReadSync.scheduleSync { await worker.refresh() }
    }

    func record(_ ids: [String]) {
        guard !ids.isEmpty,
              let worker = resolveWorker() else { return }
        Task { await worker.record(Set(ids)) }
    }

    func flush() {
        guard let worker else { return }
        // Give the local commit time to finish if the phone locks immediately.
        // CloudKit delivery can resume later from the durable queue.
        let generation = UUID()
        if backgroundFlush == nil {
            let id = UIApplication.shared.beginBackgroundTask(withName: "Save feed read history") { [weak self] in
                self?.finishBackgroundFlush(generation)
            }
            if id != .invalid { backgroundFlush = (id, generation) }
        }
        Task { @MainActor in
            await worker.flush()
            finishBackgroundFlush(generation)
        }
    }

    private func finishBackgroundFlush(_ generation: UUID) {
        guard let assertion = backgroundFlush, assertion.generation == generation else { return }
        backgroundFlush = nil
        UIApplication.shared.endBackgroundTask(assertion.id)
    }

    private func resolveWorker() -> FeedReadSync? {
        guard Self.enabled, let current = FileManager.default.ubiquityIdentityToken as? NSObject else {
            reset()
            return nil
        }
        if let worker, token?.isEqual(current) == true { return worker }
        reset()
        guard let archived = try? NSKeyedArchiver.archivedData(withRootObject: current, requiringSecureCoding: false) else {
            return nil
        }

        // Match the system token by equality. Archive bytes are not guaranteed
        // to be identical across launches even when the iCloud user is the same.
        let key = "feedReadHistoryIdentityScopes"
        var scopes = UserDefaults.standard.dictionary(forKey: key) as? [String: Data] ?? [:]
        let scope = scopes.first { _, data in
            // The archive is app-owned defaults data created from the system
            // identity token. Apple only guarantees NSCoding for this token.
            guard let decoder = try? NSKeyedUnarchiver(forReadingFrom: data) else { return false }
            decoder.requiresSecureCoding = false
            decoder.decodingFailurePolicy = .setErrorAndReturn
            let previous = decoder.decodeObject(forKey: NSKeyedArchiveRootObjectKey) as? NSObject
            decoder.finishDecoding()
            return previous?.isEqual(current) == true
        }?.key ?? SHA256.hash(data: archived).map { String(format: "%02x", $0) }.joined()
        scopes[scope] = archived
        UserDefaults.standard.set(scopes, forKey: key)

        token = current
        let generation = self.generation
        let worker = FeedReadSync(scope: scope, previousWorkerStop: previousWorkerStop) { [weak self] ids, prefixes, revision in
            guard let self, self.generation == generation,
                  revision > self.publishedRevision else { return }
            self.publishedRevision = revision
            if self.publishedIDs != ids || self.publishedPrefixes != prefixes {
                self.publishedIDs = ids
                self.publishedPrefixes = prefixes
                self.changed.send()
            }
        } accountChanged: { [weak self] in
            guard let self, self.generation == generation else { return }
            self.reset()
            self.refresh()
        }
        self.worker = worker
        observeLegacy(Deduplicator.shared.cloudSyncedSeen)
        return worker
    }

    private func reset() {
        if let worker { previousWorkerStop = Task { await worker.stop() } }
        worker = nil
        token = nil
        generation = UUID()
        publishedRevision = 0
        submittedLegacyPrefixes.removeAll()
        if !publishedIDs.isEmpty || !publishedPrefixes.isEmpty {
            publishedIDs.removeAll()
            publishedPrefixes.removeAll()
            changed.send()
        }
    }
}

@available(iOS 17.0, macOS 14.0, macCatalyst 17.0, *)
actor FeedReadSync: CKSyncEngineDelegate {
    private static let zone = CKRecordZone(zoneName: "FeedReadHistory")
    private static let recordType = "FeedReadBatch"
    private let container = CKContainer(identifier: "iCloud.com.nostur.data")
    private let file: URL
    private let previousWorkerStop: Task<Void, Never>?
    private let publish: @MainActor @Sendable (Set<String>, Set<String>, Int) -> Void
    private let accountChanged: @MainActor @Sendable () -> Void
    private var journal: FeedReadJournal?
    private var engine: CKSyncEngine?
    private var staged: Set<String> = []
    private var stagedLegacyPrefixes: Set<String> = []
    private var flushTask: Task<Void, Never>?
    private var sendTask: Task<Void, Never>?
    private var retryTask: Task<Void, Never>?
    private var stopped = false
    private var refreshing = false
    private var revision = 0
    private var lastRefresh: Date?
    private var retryDelay: UInt64 = 5

    init(
        scope: String,
        previousWorkerStop: Task<Void, Never>?,
        directory: URL = URL.applicationSupportDirectory.appendingPathComponent("FeedReadHistory", isDirectory: true),
        publish: @escaping @MainActor @Sendable (Set<String>, Set<String>, Int) -> Void,
        accountChanged: @escaping @MainActor @Sendable () -> Void
    ) {
        self.file = directory.appendingPathComponent(scope + ".json")
        self.previousWorkerStop = previousWorkerStop
        self.publish = publish
        self.accountChanged = accountChanged
    }

    private func load() throws -> FeedReadJournal {
        if let journal { return journal }
        let loaded: FeedReadJournal
        do {
            loaded = try JSONDecoder().decode(FeedReadJournal.self, from: Data(contentsOf: file))
        } catch CocoaError.fileReadNoSuchFile {
            loaded = FeedReadJournal()
        }
        journal = loaded
        return loaded
    }

    private func commit(_ updated: FeedReadJournal) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(updated).write(to: file, options: .atomic)
        journal = updated
    }

    func record(_ ids: Set<String>) async {
        await previousWorkerStop?.value
        guard !stopped else { return }
        staged.formUnion(ids)
        scheduleFlush()
    }

    private func scheduleFlush() {
        guard flushTask == nil else { return }
        flushTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled else { return }
            await self?.flush()
        }
    }

    func flush() {
        flushTask?.cancel()
        flushTask = nil
        guard !staged.isEmpty || !stagedLegacyPrefixes.isEmpty else { return }
        do {
            var updated = try load()
            let now = Date()
            let previousCount = updated.pending.count
            updated.prune(now: now)
            let pendingAfterPrune = updated.pending.count
            updated.record(staged, at: now)
            let addedReads = updated.pending.count != pendingAfterPrune
            let addedLegacy = updated.observeLegacy(stagedLegacyPrefixes, now: now)
            if addedReads || addedLegacy || updated.pending.count != previousCount {
                try commit(updated)
#if DEBUG
                L.og.debug("Feed read history committed \(updated.pending.count) pending batches")
#endif
            }
            staged.removeAll()
            stagedLegacyPrefixes.removeAll()
            if !stopped {
                if let engine { enqueuePending(into: engine, journal: updated) }
                if addedReads || addedLegacy { publishSnapshot(updated) }
                if addedReads { scheduleSend() }
                if engine == nil { scheduleRetry() }
            }
        } catch {
            failed(error)
        }
    }

    func observeLegacy(_ prefixes: Set<String>) async {
        await previousWorkerStop?.value
        guard !stopped else { return }
        stagedLegacyPrefixes.formUnion(prefixes)
        scheduleFlush()
    }

    func stop() {
        stopped = true
        engine = nil
        sendTask?.cancel()
        sendTask = nil
        retryTask?.cancel()
        retryTask = nil
        flush()
    }

    func refresh() async {
        await previousWorkerStop?.value
        guard !stopped else { return }
        flush()
        do {
            let local = try load()
            publishSnapshot(local)
            guard !refreshing, lastRefresh.map({ Date().timeIntervalSince($0) >= 5 }) ?? true else { return }
            refreshing = true
            defer { refreshing = false }
            lastRefresh = Date()
            let user = try await container.userRecordID().recordName
            guard !stopped else { return }
            // Re-read after the await: more reads may have been committed.
            var updated = try load()
            guard updated.cloudUser == nil || updated.cloudUser == user else {
                // Refuse to send a journal bound to a different iCloud user.
                stop()
                revision += 1
                await publish([], [], revision)
                return
            }
            updated.cloudUser = user
            updated.prune(now: Date())
            try commit(updated)
            let activeEngine: CKSyncEngine
            if let engine {
                activeEngine = engine
            } else {
                let checkpoint = updated.checkpoint.flatMap {
                    try? JSONDecoder().decode(CKSyncEngine.State.Serialization.self, from: $0)
                }
                var configuration = CKSyncEngine.Configuration(
                    database: container.privateCloudDatabase,
                    stateSerialization: checkpoint,
                    delegate: self
                )
                configuration.subscriptionID = "NosturFeedReadHistory"
                activeEngine = CKSyncEngine(configuration)
                engine = activeEngine
                if checkpoint == nil { enqueueZone(into: activeEngine) }
            }
            enqueuePending(into: activeEngine, journal: updated)
            retryTask?.cancel()
            retryTask = nil
            // Fetch foreground catch-up even if sending encounters a CloudKit error.
            var syncFailed = false
            if !activeEngine.state.pendingRecordZoneChanges.isEmpty ||
                !activeEngine.state.pendingDatabaseChanges.isEmpty {
                do {
                    try await activeEngine.sendChanges(.init(scope: .zoneIDs([Self.zone.zoneID])))
                } catch {
                    syncFailed = true
                    L.og.debug("Feed read history send deferred: \(error.localizedDescription)")
                }
            }
            guard engine === activeEngine else { return }
            do {
                try await activeEngine.fetchChanges(.init(scope: .zoneIDs([Self.zone.zoneID])))
            } catch {
                syncFailed = true
                L.og.debug("Feed read history fetch deferred: \(error.localizedDescription)")
            }
            if syncFailed {
                scheduleRetry()
            } else if retryTask == nil {
                retryDelay = 5
            }
        } catch {
            failed(error)
        }
    }

    private func publishSnapshot(_ value: FeedReadJournal) {
        let now = Date()
        let ids = value.readIDs(now: now)
        let prefixes = value.legacyPrefixes(now: now)
        revision += 1
        let revision = self.revision
        Task { @MainActor [publish] in publish(ids, prefixes, revision) }
    }

    // CKSyncEngine traps if send/fetch inherits its delegate task context.
    // Sleeping or hopping actors in a regular Task still carries that context.
    @discardableResult
    static func scheduleSync(
        after seconds: UInt64 = 0,
        operation: @escaping @Sendable () async -> Void
    ) -> Task<Void, Never> {
        Task.detached {
            if seconds > 0 {
                try? await Task.sleep(nanoseconds: seconds * 1_000_000_000)
            }
            guard !Task.isCancelled else { return }
            await operation()
        }
    }

    private func scheduleSend() {
        guard !stopped, engine != nil, sendTask == nil, retryTask == nil else { return }
        sendTask = Self.scheduleSync(after: 2) { [weak self] in
            await self?.sendPending()
        }
    }

    private func sendPending() async {
        sendTask = nil
        guard let engine, !stopped, retryTask == nil else { return }
        guard !refreshing else {
            scheduleSend()
            return
        }
        guard !engine.state.pendingRecordZoneChanges.isEmpty ||
            !engine.state.pendingDatabaseChanges.isEmpty else { return }
        do {
            try await engine.sendChanges(.init(scope: .zoneIDs([Self.zone.zoneID])))
        } catch {
            L.og.debug("Feed read history send deferred: \(error.localizedDescription)")
            scheduleRetry()
        }
    }

    private func scheduleRetry() {
        guard !stopped, retryTask == nil else { return }
        let delay = retryDelay
        retryDelay = min(delay * 2, 300)
        retryTask = Self.scheduleSync(after: delay) { [weak self] in
            await self?.retry()
        }
    }

    private func retry() async {
        retryTask = nil
        lastRefresh = nil
        await refresh()
    }

    private func failed(_ error: Error) {
        // Keep the last durable checkpoint when journal writes fail. A new
        // engine can replay imports without losing a read or a pending batch.
        engine = nil
        L.og.error("Feed read history retry: \(error.localizedDescription)")
        scheduleRetry()
    }

    func nextFetchChangesOptions(
        _ context: CKSyncEngine.FetchChangesContext, syncEngine: CKSyncEngine
    ) async -> CKSyncEngine.FetchChangesOptions {
        CKSyncEngine.FetchChangesOptions(scope: .zoneIDs([Self.zone.zoneID]))
    }

    func nextRecordZoneChangeBatch(
        _ context: CKSyncEngine.SendChangesContext, syncEngine: CKSyncEngine
    ) async -> CKSyncEngine.RecordZoneChangeBatch? {
        guard engine === syncEngine, !stopped, let journal else { return nil }
        var records: [CKRecord] = []
        var deletes: [CKRecord.ID] = []
        let cutoff = Date().addingTimeInterval(-FeedReadJournal.retention)
        for change in syncEngine.state.pendingRecordZoneChanges where context.options.scope.contains(change) {
            switch change {
            case .saveRecord(let id):
                guard id.zoneID == Self.zone.zoneID,
                      let batch = journal.pending[id.recordName], batch.date > cutoff,
                      let payload = try? JSONEncoder().encode(batch) else { continue }
                let record = CKRecord(recordType: Self.recordType, recordID: id)
                record["payload"] = payload as CKRecordValue
                records.append(record)
            case .deleteRecord(let id):
                if id.zoneID == Self.zone.zoneID { deletes.append(id) }
            @unknown default:
                break
            }
            if records.count + deletes.count >= 100 { break }
        }
        guard !records.isEmpty || !deletes.isEmpty else { return nil }
        return .init(recordsToSave: records, recordIDsToDelete: deletes)
    }

    func handleEvent(_ event: CKSyncEngine.Event, syncEngine: CKSyncEngine) async {
        guard engine === syncEngine, !stopped else { return }
        do {
            var updated = try load()
            switch event {
            case .stateUpdate(let state):
                updated.checkpoint = try JSONEncoder().encode(state.stateSerialization)
                try commit(updated)
            case .fetchedRecordZoneChanges(let changes):
                let now = Date()
                var received = false
                for item in changes.modifications {
                    let record = item.record
                    guard record.recordID.zoneID == Self.zone.zoneID,
                          record.recordType == Self.recordType,
                          let payload = record["payload"] as? Data, payload.count <= 20_000,
                          let batch = try? JSONDecoder().decode(FeedReadJournal.Batch.self, from: payload) else { continue }
                    updated.receive(batch, name: record.recordID.recordName, now: now)
                    received = true
                }
                let deleted = changes.deletions.filter { $0.recordID.zoneID == Self.zone.zoneID }
                for item in deleted { updated.cloudBatches[item.recordID.recordName] = nil }
                guard received || !deleted.isEmpty else { return }
                updated.prune(now: now)
                try commit(updated)
                publishSnapshot(updated)
                enqueuePending(into: syncEngine, journal: updated)
#if DEBUG
                L.og.debug("Feed read history imported \(changes.modifications.count) record changes")
#endif
            case .sentRecordZoneChanges(let changes):
                for record in changes.savedRecords { updated.acknowledge(record.recordID.recordName) }
                for id in changes.deletedRecordIDs { updated.cloudBatches[id.recordName] = nil }
                var needsZone = false
                for failure in changes.failedRecordSaves {
                    let id = failure.record.recordID
                    if failure.error.code == .serverRecordChanged,
                       let server = failure.error.serverRecord,
                       let data = server["payload"] as? Data,
                       let batch = try? JSONDecoder().decode(FeedReadJournal.Batch.self, from: data),
                       batch == updated.pending[id.recordName] {
                        updated.acknowledge(id.recordName)
                    } else if failure.error.code == .zoneNotFound {
                        needsZone = true
                    } else {
                        L.og.debug("Feed read batch send deferred: \(failure.error.localizedDescription)")
                    }
                }
                for (id, error) in changes.failedRecordDeletes {
                    if error.code == .unknownItem || error.code == .zoneNotFound {
                        updated.cloudBatches[id.recordName] = nil
                    }
                }
                try commit(updated)
#if DEBUG
                if !changes.savedRecords.isEmpty {
                    L.og.debug("Feed read history uploaded \(changes.savedRecords.count) batches")
                }
#endif
                if needsZone {
                    enqueueZone(into: syncEngine)
                    enqueuePending(into: syncEngine, journal: updated)
                }
                if !changes.failedRecordSaves.isEmpty || !changes.failedRecordDeletes.isEmpty {
                    scheduleRetry()
                }
            case .accountChange(let change):
                switch change.changeType {
                case .signIn(let user) where user.recordName == updated.cloudUser:
                    return
                default:
                    stop()
                    await accountChanged()
                }
            default:
                break
            }
        } catch {
            failed(error)
        }
    }

    private func enqueueZone(into engine: CKSyncEngine) {
        let change = CKSyncEngine.PendingDatabaseChange.saveZone(Self.zone)
        if !engine.state.pendingDatabaseChanges.contains(change) {
            engine.state.add(pendingDatabaseChanges: [change])
        }
    }

    private func enqueuePending(into engine: CKSyncEngine, journal: FeedReadJournal) {
        let cutoff = Date().addingTimeInterval(-FeedReadJournal.retention)
        let saves = journal.pending.compactMap { name, batch -> CKSyncEngine.PendingRecordZoneChange? in
            guard batch.date > cutoff else { return nil }
            return .saveRecord(CKRecord.ID(recordName: name, zoneID: Self.zone.zoneID))
        }
        let deletes = journal.cloudBatches.compactMap { name, date -> CKSyncEngine.PendingRecordZoneChange? in
            guard date <= cutoff else { return nil }
            return .deleteRecord(CKRecord.ID(recordName: name, zoneID: Self.zone.zoneID))
        }
        let wanted = Set(saves + deletes)
        let pending = Set(engine.state.pendingRecordZoneChanges)
        engine.state.remove(pendingRecordZoneChanges: Array(pending.subtracting(wanted)))
        engine.state.add(pendingRecordZoneChanges: Array(wanted.subtracting(pending)))
    }
}
