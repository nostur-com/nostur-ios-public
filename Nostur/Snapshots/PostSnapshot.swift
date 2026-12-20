import Foundation
import NostrEssentials

// The same immutable wire representation as the history reader. Never serialize
// NRPost, Contacts, account settings, or locally decrypted message bodies.
typealias SnapshotEvent = YearReviewEvent

enum SnapshotMode: String, Codable, Sendable {
    case off, post, interactions
}

struct SnapshotProfile: Codable, Sendable {
    let name: String?
    let picture: String?
    let metadata: SnapshotEvent?

    init(name: String?, picture: String?, metadata: SnapshotEvent? = nil) {
        self.name = name
        self.picture = picture
        self.metadata = metadata
    }

    init?(_ event: SnapshotEvent) {
        guard event.kind == 0,
              let fields = try? JSONSerialization.jsonObject(with: Data(event.content.utf8)) as? [String: Any] else { return nil }
        name = (fields["display_name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? fields["name"] as? String
        picture = fields["picture"] as? String
        metadata = event
    }
}

struct PostSnapshot: Codable, Sendable {
    let version: Int
    let date: Date
    let mode: SnapshotMode
    let root: SnapshotEvent
    let interactions: [SnapshotEvent]
    let embedded: [SnapshotEvent]
    let profiles: [String: SnapshotProfile]
    // Map original URLs to generated, flat file names. Missing files never
    // fall through to a network load in the viewer.
    var media: [String: String]
    var missing: [String]
    let warnings: [String]

    // Relative offsets allow a later replay to preserve duplicate deliveries
    // and slow sources without exporting account or relay configuration.
    struct Delivery: Codable, Sendable {
        let source: Int
        let eventID: String
        let milliseconds: Int
    }
    var deliveries: [Delivery]? = nil
    var opening: OpeningTrace? = nil

    static let kinds = YearReviewKinds.content.union([6, 16, 1063])
    static let interactionKinds = kinds.union([7, 9735])
    static let imageTypes: Set<String> = ["jpg","jpeg","png","gif","webp","avif","heic","heif","bmp","tiff"]
    static let movieTypes: Set<String> = ["mp4","mov","m4v","webm","mp3","m4a","wav","aac","ogg","opus","flac"]
    static let mediaTypes = imageTypes.union(movieTypes)
    static let maxEvents = 5000
    static let maxFiles = 3000

    enum Section: String, CaseIterable {
        case replies, reposts, quotes, reactions, zaps
    }

    static func section(_ event: SnapshotEvent, root: SnapshotEvent) -> Section {
        switch event.kind {
        case 6, 16: return .reposts
        case 7: return .reactions
        case 9735: return .zaps
        default:
            let quotes = event.quotedIDs
            return quotes.contains(root.id) || root.coordinate.map(quotes.contains) == true ? .quotes : .replies
        }
    }

    static func related(_ event: SnapshotEvent, to ids: Set<String>) -> Bool {
        guard interactionKinds.contains(event.kind), !event.isRestricted else { return false }
        if event.kind == 7 || event.kind == 9735 || event.kind == 6 || event.kind == 16 {
            return [event.tagValues("e").last, event.tagValues("a").last].compactMap { $0 }.contains(where: ids.contains)
        }
        return [event.parentId, event.rootId].compactMap { $0 }.contains(where: ids.contains)
            || !event.quotedIDs.isDisjoint(with: ids)
    }

    static func isAllowed(_ event: SnapshotEvent) -> Bool {
        guard !event.isRestricted, !(event.kind == 7 && !event.isHistoryEvent), event.kind == 0 || interactionKinds.contains(event.kind),
              event.createdAt >= 0, event.createdAt < 253402300800,
              SnapshotEvent.isHex(event.id, length: 64), SnapshotEvent.isHex(event.pubkey, length: 64),
              SnapshotEvent.isHex(event.sig, length: 128), event.tags.count <= 512,
              event.content.utf8.count <= 256000, let data = try? JSONEncoder().encode(event),
              data.count <= 512000, let signed = try? JSONDecoder().decode(NEvent.self, from: data)
        else { return false }
        return (try? signed.verified(logInvalidID: false)) == true
    }
}

extension YearReviewEvent {
    var quotedIDs: Set<String> {
        var ids = tagValues("q") + tags.compactMap { tag in
            tag.count > 3 && tag[0] == "e" && tag[3] == "mention" ? tag[1] : nil
        }
        if kind == 6 || kind == 16 {
            if let id = tagValues("e").last { ids.append(id) }
        } else if kind != 7 && kind != 9735 && content.contains("nostr:") {
            ids += getQuoteTags(content)
            if content.contains("nostr:naddr1") {
                for match in Self.addressPattern.matches(in: content, range: NSRange(content.startIndex..., in: content)) {
                    let token = (content as NSString).substring(with: match.range(at: 1))
                    if let address = try? ShareableIdentifier(token), let kind = address.kind,
                       let author = address.pubkey, let identifier = address.eventId {
                        ids.append("\(kind):\(author):\(identifier)")
                    }
                }
            }
        }
        return Set(ids.filter { Self.isHex($0, length: 64) || Self.isCoordinate($0) })
    }

    var snapshotZapRequest: SnapshotEvent? {
        guard kind == 9735, let raw = tagValues("description").first,
              let request = try? JSONDecoder().decode(SnapshotEvent.self, from: Data(raw.utf8)),
              request.kind == 9734, Self.isHex(request.pubkey, length: 64), Self.isHex(request.sig, length: 128),
              !request.tags.contains(where: { $0.first == "anon" }),
              request.tagValues("e") == tagValues("e"), request.tagValues("p") == tagValues("p"),
              let signed = try? JSONDecoder().decode(NEvent.self, from: Data(raw.utf8)),
              (try? signed.verified(logInvalidID: false)) == true else { return nil }
        return request
    }

    private static let addressPattern = try! NSRegularExpression(pattern: #"nostr:(naddr1[a-z0-9]+)"#)
    private static let blossomPattern = try! NSRegularExpression(pattern: BlossomURI.pattern)
    private static let mediaPattern = try! NSRegularExpression(pattern: #"https?://[^\s<>"\[\]]+"#, options: .caseInsensitive)

    // Hide only complete links rendered as local media. A tag value may
    // also be a prefix of a longer URL or even ordinary prose.
    func snapshotText(renderedMedia: Set<String>) -> String {
        guard !renderedMedia.isEmpty else { return content }
        let text = content as NSString
        let result = NSMutableString(string: content)
        let range = NSRange(location: 0, length: text.length)
        for match in Self.mediaPattern.matches(in: content, range: range).reversed() {
            let item = text.substring(with: match.range)
            guard renderedMedia.contains(item) else { continue }
            result.deleteCharacters(in: match.range)
        }
        return (result as String).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var snapshotMedia: [String] {
        guard kind != 6, kind != 16, kind != 9735, kind != 7 else { return [] }
        var urls = tagValues("url") + tagValues("image") + tagValues("thumb")
        for tag in tags where tag.first == "imeta" {
            for field in tag.dropFirst() where field.hasPrefix("url ") || field.hasPrefix("image ") || field.hasPrefix("thumb ") {
                urls.append(String(field.drop(while: { $0 != " " }).dropFirst()))
            }
        }
        urls += tags.compactMap { $0.count >= 3 && $0.first == "emoji" ? $0[2] : nil }
        let text = content as NSString
        for match in Self.mediaPattern.matches(in: content, range: NSRange(location: 0, length: text.length)) {
            let item = text.substring(with: match.range).trimmingCharacters(in: CharacterSet(charactersIn: ".,);!"))
            if let url = URL(string: item), PostSnapshot.mediaTypes.contains(url.pathExtension.lowercased()) { urls.append(item) }
        }
        for match in Self.blossomPattern.matches(in: content, range: NSRange(location: 0, length: text.length)) {
            let item = text.substring(with: match.range)
            if BlossomURI(item) != nil { urls.append(item) }
        }
        var seen = Set<String>()
        return urls.filter { !$0.isEmpty && seen.insert($0).inserted }
    }
}
