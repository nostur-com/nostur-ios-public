import Foundation

/// A room is persistent. Only a fresh LiveKit occupancy snapshot can make it live.
struct HiveTalkActivity: Identifiable, Equatable, Sendable {
    enum State: Equatable, Sendable {
        case live(Int)
        case scheduled(Date)
    }

    let id: String
    let capsuleID: String
    let room: HiveTalk
    let owner: String
    let title: String
    let summary: String?
    let state: State

    struct Occupancy: Decodable, Sendable {
        let name: String
        let numParticipants: Int
        let status: String?
        let sid: String?
        let room_kind: String?

        var occupied: Bool {
            numParticipants > 0 && (status == nil || status == "open") && (room_kind == nil || room_kind == "permanent")
        }
    }

    static func resolve(events: [NEvent], occupancy: [Occupancy], authors: Set<String>, now: Date) -> [Self] {
        var latest = [String: NEvent]()
        for event in events {
            guard authors.contains(event.publicKey),
                  let d = event.tagNamed("d"), !d.isEmpty else { continue }
            let address = "\(event.kind.id):\(event.publicKey):\(d)"
            if let previous = latest[address] {
                if previous.createdAt.timestamp > event.createdAt.timestamp { continue }
                if previous.createdAt.timestamp == event.createdAt.timestamp && previous.id <= event.id { continue }
            }
            latest[address] = event
        }

        let occupied = Dictionary(occupancy.filter(\.occupied).map { ($0.name, $0) }, uniquingKeysWith: { _, last in last })
        let meetings = Dictionary(grouping: latest.values.filter { $0.kind == .roomMeeting }) {
            $0.tags.first { $0.type == "a" && $0.value.hasPrefix("30312:") }?.value ?? ""
        }
        var result = [Self]()
        var seen = Set<String>()
        for (address, space) in latest.sorted(by: { $0.value.createdAt.timestamp > $1.value.createdAt.timestamp }) {
            guard space.kind == .interactiveRoom, space.tagNamed("status") == "open",
                  let link = space.tagNamed("service"), let room = HiveTalk(link),
                  room.id == space.tagNamed("room"), seen.insert(room.id).inserted else { continue }

            var current: NEvent?
            for meeting in meetings[address] ?? [] {
                guard meeting.publicKey == space.publicKey,
                      let seconds = meeting.tagNamed("starts").flatMap(Int.init),
                      let title = meeting.tagNamed("title"), !title.isEmpty else { continue }
                let start = Date(timeIntervalSince1970: Double(seconds))
                if let end = meeting.tagNamed("ends").flatMap(Int.init), Double(end) <= now.timeIntervalSince1970 { continue }
                switch meeting.tagNamed("status") {
                case "planned" where start > now:
                    let id = "\(address):\(meeting.tagNamed("d") ?? meeting.id)"
                    result.append(Self(id: id, capsuleID: id, room: room,
                                       owner: space.publicKey, title: title, summary: meeting.tagNamed("summary"),
                                       state: .scheduled(start)))
                case "live" where start <= now:
                    if Double(meeting.createdAt.timestamp) > now.timeIntervalSince1970 - 3600,
                       meeting.createdAt.timestamp > (current?.createdAt.timestamp ?? 0) {
                        current = meeting
                    }
                default: break
                }
            }

            if let active = occupied[room.id] {
                let session = "\(address):live:\(active.sid ?? room.id)"
                let meetingID = current.map { "\(address):\($0.tagNamed("d") ?? $0.id)" }
                result.append(Self(id: session, capsuleID: meetingID ?? session, room: room, owner: space.publicKey,
                                   title: current?.tagNamed("title") ?? room.id,
                                   summary: current?.tagNamed("summary") ?? space.tagNamed("summary"),
                                   state: .live(active.numParticipants)))
            }
        }
        return result.sorted {
            switch ($0.state, $1.state) {
            case (.live, .scheduled): return true
            case (.scheduled, .live): return false
            case let (.scheduled(a), .scheduled(b)) where a != b: return a < b
            default: return $0.id < $1.id
            }
        }
    }
}
