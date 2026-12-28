import XCTest
@testable import Nostur

final class FollowingRecoveryHistoryTests: XCTestCase {
    typealias History = FollowingRecoveryHistory
    private let start = Date(timeIntervalSince1970: 86400)

    private func revision(_ n: Int) -> History.Revision {
        History.Revision(id: UUID(), owner: String(repeating: "a", count: 64),
                         packedKeys: Data(repeating: UInt8(n), count: 32), hashtags: [])
    }

    func testBurstCancelsAndPackIsOneGroup() throws {
        let base = revision(0)
        var history = History(verified: base, at: start)
        try history.record(revision(1), at: start)
        try history.record(revision(0), at: start.addingTimeInterval(10))
        XCTAssertNil(history.deadline)
        let pack = History.Revision(id: UUID(), owner: base.owner,
            packedKeys: (1...100).reduce(into: Data()) { $0.append(revision($1).packedKeys) }, hashtags: ["Swift"])
        try history.record(pack, at: start.addingTimeInterval(20))
        try history.record(pack, at: start.addingTimeInterval(30))
        XCTAssertEqual(history.deadline, start.addingTimeInterval(80))
        history.flush(at: start.addingTimeInterval(79))
        XCTAssertEqual(history.current.revision, base)
        history.flush(at: start.addingTimeInterval(80))
        XCTAssertEqual(history.current.revision, pack)
        XCTAssertEqual(history.earlier.count, 1)
        XCTAssertEqual(try history.current.revision.unpack().count, 100)
    }

    func testContinuousChangesStopAtFiveMinutesAndBackgroundFlushes() throws {
        var history = History(verified: revision(0), at: start)
        for i in 0..<6 { try history.record(revision(i + 1), at: start.addingTimeInterval(Double(i * 50))) }
        XCTAssertEqual(history.deadline, start.addingTimeInterval(300))
        try history.record(revision(7), at: start.addingTimeInterval(301))
        XCTAssertEqual(history.current.revision.packedKeys, revision(6).packedKeys)
        history.flush(at: start.addingTimeInterval(302), background: true)
        XCTAssertEqual(history.current.revision.packedKeys, revision(7).packedKeys)
        XCTAssertEqual(history.earlier.count, 2)
    }

    func testDailySlotSurvivesRapidEditsReviewAndDelayedAcknowledgement() throws {
        let base = revision(0)
        var history = History(verified: base, at: start)
        for n in 1...4 {
            let time = start.addingTimeInterval(86400 + Double(100 * n))
            try history.record(revision(n), at: time)
            history.flush(at: time.addingTimeInterval(60))
        }
        let current = history.current
        XCTAssertEqual(current.stableID, base.id)
        XCTAssertEqual(history.retainedIDs.count, 3)
        let all = Set(history.earlier.map { $0.revision.id }).union([current.revision.id])
        history.prune(confirmed: all.subtracting([current.revision.id]), required: [])
        XCTAssertEqual(history.earlier.count, 4)
        let last = revision(5)
        let time = start.addingTimeInterval(90000)
        try history.record(last, at: time)
        let review = UUID()
        history.protect(reviewID: review)
        history.protect(reviewID: UUID())
        XCTAssertEqual(history.review?.protected, last)
        XCTAssertEqual(history.retainedIDs.count, 4)
        XCTAssertNil(history.deadline)
        XCTAssertThrowsError(try history.record(revision(6), at: time))
        XCTAssertThrowsError(try history.resolve(reviewID: UUID(), at: time))
        history.flush(at: time.addingTimeInterval(600), background: true)
        history.prune(confirmed: all.union([last.id]), required: [])
        XCTAssertEqual(history.current, current)
        XCTAssertEqual(history.earlier.count, 4)
        try history.resolve(reviewID: review, at: time.addingTimeInterval(600))
        let required = history.earlier[1].revision.id
        history.prune(confirmed: all.union([last.id]), required: [required])
        XCTAssertEqual(history.earlier.count, 3)
        history.prune(confirmed: all.union([last.id]), required: [])
        XCTAssertEqual(history.earlier.map { $0.revision.id }, [base.id, current.revision.id])
        XCTAssertEqual(history.current.revision, last)
    }

    func testDamagedBufferCannotBeReopenedOrSilentlyReplaced() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let base = revision(1)
        let buffer = try await FollowingRecoveryBuffer.open(directory: directory, verified: base)
        try await buffer.protect(reviewID: UUID())
        let file = directory.appendingPathComponent("FollowingEdits-v1").appendingPathComponent(base.owner)
        var bytes = try Data(contentsOf: file)
        let range = try XCTUnwrap(bytes.range(of: base.packedKeys))
        bytes[range.lowerBound] ^= 1
        try bytes.write(to: file)
        do {
            _ = try await FollowingRecoveryBuffer.open(directory: directory, verified: base)
            XCTFail("Damaged keys must not be trusted on restart")
        } catch FollowingMigration.Failure.invalidRevision {}
        do {
            try await buffer.background()
            XCTFail("A pending flush must not overwrite damaged evidence")
        } catch FollowingMigration.Failure.invalidRevision {}
        XCTAssertEqual(try Data(contentsOf: file), bytes)
    }
}
