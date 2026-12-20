import Foundation
import NostrEssentials

enum OpeningMode: String, Codable, CaseIterable {
    case cold, root, existing
    var title: String {
        switch self {
        case .cold: return "Completely cold"
        case .root: return "Root only"
        case .existing: return "Existing cache"
        }
    }

    static func postID(_ input: String) -> String? {
        var value = input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if value.hasPrefix("nostr:") { value.removeFirst(6) }
        if value.hasPrefix("nevent1") { return NeventSearchTarget(value)?.eventID }
        if value.hasPrefix("note1") { value = (try? NIP19(displayString: value))?.hexString ?? "" }
        return SnapshotEvent.isHex(value, length: 64) ? value : nil
    }
}

/// A live detail opening is distinct from a snapshot's own collection traffic.
/// All times use the same monotonic clock, starting immediately before navigation.
struct OpeningTrace: Codable, Sendable {
    struct Request: Codable, Sendable {
        let source: Int
        let sent: Int
        let filter: String
        let targets: [String]
        let kinds: [Int]
        var terminal: String?
        var ended: Int?
    }
    struct Arrival: Codable, Sendable {
        let request: Int
        let event: String
        let time: Int
    }
    struct ImageLoad: Codable, Sendable {
        let url: String
        let start: Int
        let end: Int
        let outcome: String
    }
    let duration: Int
    let appeared: Int
    let animatedProfiles: Bool
    let seed: [String]
    let requests: [Request]
    let arrivals: [Arrival]
    let images: [ImageLoad]
    var extraProfiles: [SnapshotEvent] = []

    var mode: OpeningMode?

    func validate(events: Set<String>, root: String) throws {
        guard (1...60000).contains(duration), (0...duration).contains(appeared),
              Set(seed).isSubset(of: events),
              requests.count <= 2000, arrivals.count <= 25000, images.count <= 10000,
              requests.allSatisfy({ (0..<256).contains($0.source) && (0...duration).contains($0.sent)
                  && ($0.ended.map { (0...duration).contains($0) } ?? true) }),
              arrivals.allSatisfy({ requests.indices.contains($0.request) && events.contains($0.event)
                  && (0...duration).contains($0.time) }),
              images.allSatisfy({ $0.start >= 0 && $0.start <= $0.end && $0.end <= duration })
        else { throw SnapshotError.invalid }
        switch mode ?? .existing {
        case .cold:
            guard seed.isEmpty, arrivals.contains(where: {
                $0.event == root && requests[$0.request].filter == "ids" && requests[$0.request].targets.contains(root)
            }) else { throw SnapshotError.invalid }
        case .root:
            guard seed == [root] else { throw SnapshotError.invalid }
        case .existing:
            guard seed.contains(root) else { throw SnapshotError.invalid }
        }
    }
}
