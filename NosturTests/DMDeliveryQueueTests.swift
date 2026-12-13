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
}
