import Foundation
import NostrEssentials
import Testing
@testable import Nostur

struct DMDeliveryQueueTests {
    private func queued() -> DMDeliveryQueue {
        var queue = DMDeliveryQueue()
        _ = queue.enqueue(id: "a", text: "original", now: 0)
        return queue
    }

    @Test func reconnectResetsDeadline() {
        var q = queued()
        #expect(q.takeDue(now: 0).count == 1)
        q.socketFailed(now: 3)
        #expect(q.takeDue(now: 6).first?.attempts == 2)
        #expect(q.takeDue(now: 10).isEmpty)
        #expect(q.takeDue(now: 16).first?.attempts == 3)
    }

    @Test func dropsAndSilenceShareBudget() {
        var q = queued()
        for attempt in 1...5 {
            let time = Double(attempt * 5)
            #expect(q.takeDue(now: time).first?.attempts == attempt)
            q.socketFailed(now: time + 1)
        }
        #expect(q.discardExpired(now: 26) == 1)
        #expect(q.takeDue(now: 27).isEmpty)
    }

    @Test func silentRelay() {
        var q = queued()
        for attempt in 0..<5 {
            #expect(q.takeDue(now: Double(attempt * 10)).count == 1)
        }
        #expect(q.discardExpired(now: 49) == 0)
        #expect(q.discardExpired(now: 50) == 1)
    }

    @Test func lateAcceptanceCancelsRetry() {
        var q = queued()
        _ = q.takeDue(now: 0)
        _ = q.enqueue(id: "a", text: "duplicate", now: 1)
        #expect(q.shouldRetry(id: "a", accepted: false, reason: "rate-limited:", authEnabled: false, now: 2) == true)
        q.socketFailed(now: 2)
        #expect(q.takeDue(now: 3).isEmpty)
        #expect(q.shouldRetry(id: "a", accepted: true, reason: "", authEnabled: false, now: 3) == false)
        #expect(q.isEmpty)
    }

    @Test func authAndPermanentRejection() {
        var q = queued()
        _ = q.takeDue(now: 0)
        #expect(q.shouldRetry(id: "a", accepted: false, reason: "auth-required:", authEnabled: true, now: 1) == true)
        #expect(q.takeDue(now: 2).first?.text == "original")
        #expect(q.shouldRetry(id: "a", accepted: false, reason: "blocked:", authEnabled: true, now: 3) == false)
        #expect(q.isEmpty)
    }

    @Test func unsentQueueIsBounded() {
        var q = queued()
        for id in 1..<40 {
            #expect(q.enqueue(id: String(id), text: "dm", now: 0) == true)
        }
        #expect(q.enqueue(id: "extra", text: "dm", now: 0) == false)
        q.socketFailed(now: 3)
        #expect(q.takeDue(now: 60).isEmpty)
        #expect(q.discardExpired(now: 60) == 40)
    }

    @Test func onlyDirectMessagesOptIn() {
        func id(_ kind: NEventKind, marked: Bool = false) -> String? {
            var event = NEvent(content: "")
            event.id = "id"
            event.kind = kind
            return NosturClientMessage(clientMessage: ClientMessage(type: .EVENT),
                                       relayType: .WRITE, nEvent: event, isDM: marked).dmID
        }
        #expect(id(.legacyDirectMessage) == "id")
        #expect(id(.giftWrap, marked: true) == "id")
        #expect(id(.giftWrap) == nil)
        #expect(id(.textNote, marked: true) == nil)
    }

    @Test func rateLimitBackoffSurvivesDisconnect() {
        var q = queued()
        for time in [0.0, 2, 6, 14, 30] {
            #expect(q.takeDue(now: time).first?.text == "original")
            let retry = q.shouldRetry(id: "a", accepted: false, reason: "rate-limited: slow down",
                                      authEnabled: false, now: time)
            #expect(retry == (time < 30))
            q.socketFailed(now: time)
            #expect(q.takeDue(now: time + 1).isEmpty)
        }
        #expect(q.isEmpty)
    }

    @Test func authDisabledAndUnrelatedOK() {
        var q = queued()
        _ = q.takeDue(now: 0)
        #expect(q.shouldRetry(id: "b", accepted: true, reason: "", authEnabled: false, now: 1) == false)
        #expect(!q.isEmpty)
        #expect(q.shouldRetry(id: "a", accepted: false, reason: "auth-required:", authEnabled: false, now: 2) == false)
        #expect(q.isEmpty)
    }
}
