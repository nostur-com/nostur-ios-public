import CoreData
import NostrEssentials
import XCTest
@testable import Nostur

final class TopZapTests: XCTestCase {
    func testSummaryRanksEligibleReceiptsBeforeSelectingMessages() async throws {
        let keys = try Keys.newKeys()
        var request = NEvent(publicKey: keys.publicKeyHex, content: "From the request", kind: NEventKind(id: 9734), tags: [])
        let signed = try request.sign(keys)
        let description = String(decoding: try JSONEncoder().encode(signed), as: UTF8.self)
        let context = DataProvider.preview.newTaskContext()
        try await context.perform {
            let receipts = try [10, 70, 50, 20, 40, 60].map { amount in
                let event = Event(context: context)
                event.id = String(format: "%064x", amount)
                event.kind = 9735
                event.amount = Int64(amount)
                event.pubkey = signed.publicKey
                event.sig = signed.signature
                event.created_at = 1_790_000_000
                event.content = "Fallback"
                event.tagsSerialized = String(decoding: try JSONEncoder().encode(
                    amount == 50 ? [["description", description]] : [[String]]()
                ), as: UTF8.self)
                if amount != 60 { event.fromPubkey = signed.publicKey }
                if amount == 70 { event.flags = "zpk_mismatch_event" }
                return event
            }
            let summaries = TopZap.summaries(receipts)
            XCTAssertEqual(summaries.map(\.sats), [50, 40, 20, 10])
            XCTAssertEqual(summaries.map(\.content), ["From the request", "Fallback", "Fallback", nil])
            XCTAssertEqual(summaries.first?.id, receipts[2].id)
            XCTAssertEqual(summaries.first?.pubkey, signed.publicKey)
            XCTAssertTrue(TopZap.summaries([]).isEmpty)
        }
    }
}

extension TopZapTests {
    @MainActor
    func testPillLimitCoversAllThreeRowsAndAdaptsToWidth() {
        XCTAssertEqual(TopZaps.pillLimit(width: 0), 0)
        XCTAssertEqual(TopZaps.pillLimit(width: 30), 3)
        XCTAssertEqual(TopZaps.pillLimit(width: 372), 30)
        XCTAssertGreaterThanOrEqual(TopZaps.pillLimit(width: 410), 33)
        XCTAssertGreaterThan(TopZaps.pillLimit(width: 900), TopZaps.pillLimit(width: 390))
    }
}
