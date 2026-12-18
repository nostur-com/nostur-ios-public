import Foundation
import XCTest
@testable import Nostur

final class FeedReadHistoryTests: XCTestCase {
    private let profile = String(repeating: "a", count: 64)
    private let otherProfile = String(repeating: "b", count: 64)
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    @TaskLocal private static var inDelegateCallback = false

    @available(iOS 17.0, macCatalyst 17.0, *)
    func testSyncDoesNotInheritDelegateContext() async {
        await Self.$inDelegateCallback.withValue(true) {
            for delay: UInt64 in [0, 1] {
                let task = FeedReadSync.scheduleSync(after: delay) {
                    XCTAssertFalse(Self.inDelegateCallback)
                }
                await task.value
            }
        }
    }

    @available(iOS 17.0, macCatalyst 17.0, *)
    func testCancelledRetrySkipsSync() async {
        let task = FeedReadSync.scheduleSync(after: 5) {
            XCTFail("Cancelled retry started a sync")
        }
        task.cancel()
        await task.value
    }

    func testThreeDevicesConvergeAfterOfflineRestartAndDuplicateDelivery() throws {
        var devices = Array(repeating: FeedReadJournal(), count: 3)
        devices[0].record([id(1), id(2)], at: now)
        devices[1].record([id(2), id(3)], at: now)
        devices[2].record([id(4)], at: now)
        devices[2].record([id(5)], at: now)

        // The offline phone restarts before any upload. Its exact record names
        // and payloads must be available for the retry.
        let phoneOutbox = devices[2].pending
        let serialized = try JSONEncoder().encode(devices[2])
        devices[2] = try JSONDecoder().decode(FeedReadJournal.self, from: serialized)
        XCTAssertEqual(devices[2].pending, phoneOutbox)

        var cloud: [String: FeedReadJournal.Batch] = [:]
        for index in devices.indices {
            for (name, batch) in devices[index].pending {
                XCTAssertNil(cloud.updateValue(batch, forKey: name))
                devices[index].acknowledge(name)
            }
        }
        for index in devices.indices {
            for (name, batch) in Array(cloud).reversed() {
                devices[index].receive(batch, name: name, now: now)
                devices[index].receive(batch, name: name, now: now)
            }
            XCTAssertEqual(devices[index].readIDs(now: now), Set((1...5).map(id)))
            XCTAssertTrue(devices[index].pending.isEmpty)
        }
    }

    func testLegacyResetAndRepeatedImportsDoNotRemoveOrRenewReads() {
        var journal = FeedReadJournal()
        let prefix = String(id(7).prefix(8))
        journal.record([id(1)], at: now)
        XCTAssertTrue(journal.observeLegacy([prefix], now: now))
        XCTAssertFalse(journal.observeLegacy([], now: now))
        XCTAssertEqual(journal.legacyPrefixes(now: now), [prefix])
        XCTAssertEqual(journal.readIDs(now: now), [id(1)])
        let expired = now.addingTimeInterval(FeedReadJournal.retention + 1)
        XCTAssertFalse(journal.observeLegacy([prefix], now: expired))
        XCTAssertTrue(journal.legacyPrefixes(now: expired).isEmpty)

        let oldBatch = journal.pending.first!
        journal.prune(now: expired)
        journal.receive(oldBatch.value, name: oldBatch.key, now: expired)
        XCTAssertTrue(journal.pending.isEmpty)
        XCTAssertTrue(journal.readIDs(now: expired).isEmpty)
        XCTAssertNotNil(journal.cloudBatches[oldBatch.key])
    }

    func testLargeReadActionIsSplitIntoBoundedBatches() {
        var journal = FeedReadJournal()
        let ids = Set((0..<501).map(id))
        journal.record(ids, at: now)
        XCTAssertEqual(journal.pending.values.map { $0.ids.count }.sorted(), [101, 200, 200])
        XCTAssertEqual(journal.readIDs(now: now), ids)
        journal.record(ids, at: now)
        XCTAssertEqual(journal.pending.count, 3)
    }

    func testProfileScopedJournalMigratesToSharedHistoryAndProfileFreeBatches() throws {
        struct OldBatch: Encodable {
            let account: String
            let date: Date
            let ids: [String]
        }
        struct OldJournal: Encodable {
            let history: [String: [String: Date]]
            let legacyFirstSeen: [String: [String: Date]]
            let pending: [String: OldBatch]
            let cloudBatches: [String: Date] = [:]
        }

        let oldBatch = OldBatch(account: otherProfile, date: now, ids: [id(2)])
        let old = OldJournal(
            history: [profile: [id(1): now], otherProfile: [id(2): now]],
            legacyFirstSeen: [profile: ["00000001": now], otherProfile: ["00000002": now]],
            pending: ["original-record": oldBatch]
        )
        let encoded = try JSONEncoder().encode(old)
        var migrated = try JSONDecoder().decode(FeedReadJournal.self, from: encoded)
        XCTAssertEqual(migrated.readIDs(now: now), [id(1), id(2)])
        XCTAssertEqual(migrated.legacyPrefixes(now: now), ["00000001", "00000002"])

        let pending = try XCTUnwrap(migrated.pending["original-record"])
        let oldPayload = try JSONEncoder().encode(oldBatch)
        XCTAssertEqual(try JSONDecoder().decode(FeedReadJournal.Batch.self, from: oldPayload), pending)
        let modernPayload = try JSONEncoder().encode(pending)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: modernPayload) as? [String: Any])
        XCTAssertEqual(Set(fields.keys), ["date", "ids"])
        migrated.record([id(2)], at: now)
        XCTAssertEqual(Set(migrated.pending.keys), ["original-record"])
    }

    @available(iOS 17.0, macOS 14.0, macCatalyst 17.0, *)
    func testFlushPersistsTheUploadQueueBeforeCloudKitIsAvailable() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("test.json")
        let worker = FeedReadSync(scope: "test", previousWorkerStop: nil, directory: directory) { _, _, _ in
        } accountChanged: {}
        await worker.record([id(1), id(2)])
        await worker.observeLegacy(["00000003"])
        await worker.stop()
        let saved = try JSONDecoder().decode(FeedReadJournal.self, from: Data(contentsOf: file))
        XCTAssertEqual(saved.pending.count, 1)
        XCTAssertEqual(Set(saved.pending.values.flatMap(\.ids)), [id(1), id(2)])
        XCTAssertEqual(saved.readIDs(now: Date()), [id(1), id(2)])
        XCTAssertEqual(saved.legacyPrefixes(now: Date()), ["00000003"])
    }

    private func id(_ value: Int) -> String {
        String(format: "%08x", value) + String(repeating: "0", count: 56)
    }
}
