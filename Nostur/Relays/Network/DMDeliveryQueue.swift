import Foundation

/// Owned by one RelayConnection's socket queue. All times are monotonic.
struct DMDeliveryQueue {
    struct Entry {
        let id: String
        let text: String
        let expires: TimeInterval
        var attempts = 0
        var due: TimeInterval
        var awaitingOK = false
    }

    static let lifetime: TimeInterval = 60
    private static let limit = 5
    private var entries: [Entry] = []
    var isEmpty: Bool { entries.isEmpty }

    mutating func enqueue(id: String, text: String, now: TimeInterval) -> Bool {
        guard !entries.contains(where: { $0.id == id }) else { return true }
        guard entries.count < 40 else { return false }
        entries.append(Entry(id: id, text: text, expires: now + Self.lifetime, due: now))
        return true
    }

    mutating func takeDue(now: TimeInterval) -> [Entry] {
        var sends: [Entry] = []
        for i in entries.indices where entries[i].due <= now && now < entries[i].expires {
            guard entries[i].attempts < Self.limit else { continue }
            entries[i].attempts += 1
            entries[i].awaitingOK = true
            entries[i].due = now + 10
            sends.append(entries[i])
        }
        return sends
    }

    mutating func socketFailed(now: TimeInterval) {
        for i in entries.indices where entries[i].awaitingOK {
            entries[i].awaitingOK = false
            entries[i].due = now
        }
    }

    mutating func discardExpired(now: TimeInterval) -> Int {
        let before = entries.count
        entries.removeAll { $0.expires <= now || ($0.attempts >= Self.limit && $0.due <= now) }
        return before - entries.count
    }

    // Only intermediate rejections are withheld from the final DM result.
    mutating func shouldRetry(id: String, accepted: Bool, reason: String,
                              authEnabled: Bool, now: TimeInterval) -> Bool {
        guard let i = entries.firstIndex(where: { $0.id == id && $0.attempts > 0 }) else { return false }
        let auth = authEnabled && reason.hasPrefix("auth-required:")
        let delay: TimeInterval = auth ? 1 : min(16, pow(2.0, Double(entries[i].attempts)))
        guard !accepted, auth || reason.hasPrefix("rate-limited:"),
              entries[i].attempts < Self.limit, now + delay < entries[i].expires else {
            entries.remove(at: i)
            return false
        }
        entries[i].awaitingOK = false
        entries[i].due = now + delay
        return true
    }
}
