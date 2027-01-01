import Foundation

enum FollowingRemovalPolicy {
    struct NeedsReview: Error {
        let earlier: Set<String>
    }

    static func suspicious(before: Int, missing: Int, after: Int) -> Bool {
        guard missing > 1 else { return false }
        return after == 0 || (missing > 30 && after < 10) ||
            (missing >= 10 && missing >= before - missing)
    }

    static func check(before: Set<String>, incoming: Set<String>, earlier: Set<String>, baseline: Int?) throws {
        let missing = before.subtracting(incoming)
        let prior = earlier.subtracting(before).subtracting(incoming)
        // Replacement follows must not inflate the denominator as losses accumulate.
        let count = before.count + prior.count
        let rolling = prior.isEmpty ? count : min(count, baseline ?? count)
        if suspicious(before: before.count, missing: missing.count, after: incoming.count) ||
            suspicious(before: rolling, missing: missing.count + prior.count, after: incoming.count) {
            throw NeedsReview(earlier: prior)
        }
    }

    static func newer(_ event: NEvent, than previous: NEvent) -> Bool {
        event.createdAt.timestamp > previous.createdAt.timestamp ||
            (event.createdAt.timestamp == previous.createdAt.timestamp && event.id < previous.id)
    }
}
