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

/// Use the same tokens for capture and display. The live text parser
/// resolves names from current contacts, which would change a saved post.
struct SnapshotMentions {
    let source: String
    private var mentions: [(range: Range<String.Index>, key: String)] = []
    var keys: [String] { mentions.map(\.key) }

    init(_ text: String) {
        source = text
        guard text.contains("nostr:") || text.contains("@npub1") else { return }
        let code = NRTextParser.markdownCodeRanges(in: text)
        let matches = NRTextParser.npubNprofRegex.matches(in: text, range: NSRange(text.startIndex..., in: text))
        for match in matches.prefix(600) {
            guard let range = Range(match.range, in: text),
                  !code.contains(where: { $0.overlaps(range) }) else { continue }
            let token = text[range]
            guard let profile = ScannedProfile.parse(String(token.dropFirst(token.first == "@" ? 1 : 6))) else { continue }
            mentions.append((range, profile.pubkey))
        }
    }

    func rendered(profiles: [String: SnapshotProfile]) -> AttributedString {
        var result = AttributedString()
        var cursor = source.startIndex
        for (range, key) in mentions {
            result += AttributedString(String(source[cursor..<range.lowerBound]))
            let name = profiles[key]?.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let label: String
            if name.isEmpty {
                let id = npub(key)
                label = "@\(id.prefix(11))…\(id.suffix(4))"
            } else {
                label = name.hasPrefix("@") ? name : "@" + name
            }
            var mention = AttributedString(label)
            mention.link = URL(string: "snapshot-profile://\(key)")
            result += mention
            cursor = range.upperBound
        }
        result += AttributedString(String(source[cursor...]))
        return result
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
    // Optional presentation metadata. Never fetch a page when reading a ZIP.
    var linkPreviews: [String: [String: String]]? = nil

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

    static func related(_ event: SnapshotEvent, to ids: Set<String>, allowRestricted: Bool = false) -> Bool {
        guard interactionKinds.contains(event.kind), allowRestricted || !event.isRestricted else { return false }
        if event.kind == 7 || event.kind == 9735 || event.kind == 6 || event.kind == 16 {
            return [event.tagValues("e").last, event.tagValues("a").last].compactMap { $0 }.contains(where: ids.contains)
        }
        return [event.parentId, event.rootId].compactMap { $0 }.contains(where: ids.contains)
            || !event.quotedIDs.isDisjoint(with: ids)
    }

    static func isAllowed(_ event: SnapshotEvent, allowRestricted: Bool = false) -> Bool {
        guard allowRestricted || !event.isRestricted, !(event.kind == 7 && !event.isHistoryEvent), event.kind == 0 || interactionKinds.contains(event.kind),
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

/// Resolve live post tokens in source order without initializing the live
/// builder, which uses Core Data, contacts and the current account.
enum SnapshotBlock: Equatable {
    case text(AttributedString)
    case link(URL)
    case media(String)
    case quote(String)

    static func build(_ event: SnapshotEvent, body: String, profiles: [String: SnapshotProfile]) -> [Self] {
        let sources = event.snapshotMedia
        let media = Set(sources)
        let code = NRTextParser.markdownCodeRanges(in: body)
        var used = Set<String>()
        var result = [Self]()
        var cursor = body.startIndex
        func appendText(_ end: String.Index) {
            let text = body[cursor..<end].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return }
            var attributed = SnapshotMentions(text).rendered(profiles: profiles)
            let plain = String(attributed.characters)
            let literals = NRTextParser.markdownCodeRanges(in: plain)
            for match in NRTextParser.hashtagRegex.matches(in: plain, range: NSRange(plain.startIndex..., in: plain)) {
                guard let range = Range(match.range, in: plain),
                      !literals.contains(where: { $0.overlaps(range) }),
                      let span = Range(range, in: attributed), attributed[span].link == nil else { continue }
                var components = URLComponents()
                components.scheme = "snapshot-tag"
                components.path = String(plain[range].dropFirst())
                attributed[span].link = components.url
            }
            result.append(.text(attributed))
        }
        let matches = NRContentElementBuilder.regex.matches(in: body, range: NSRange(body.startIndex..., in: body))
        for match in matches.prefix(600) {
            guard let range = Range(match.range, in: body),
                  !code.contains(where: { $0.overlaps(range) }) else { continue }
            let raw = String(body[range])
            let block: Self
            if media.contains(raw) {
                block = .media(raw)
            } else if let url = URL(string: raw), let scheme = url.scheme?.lowercased(),
                      ["https", "http"].contains(scheme), url.host != nil {
                block = .link(url)
            } else {
                let token = String(raw.dropFirst(raw.hasPrefix("nostr:") ? 6 : raw.hasPrefix("@") ? 1 : 0))
                let id: String?
                if token.hasPrefix("note1") { id = try? NIP19(displayString: token).hexString }
                else if token.hasPrefix("nevent1") { id = try? ShareableIdentifier(token).eventId }
                else if token.hasPrefix("naddr1") { id = try? ShareableIdentifier(token).aTag }
                else { continue }
                guard let id else { continue }
                block = .quote(id)
                used.insert(id)
            }
            appendText(range.lowerBound)
            if case .media(let source) = block { used.insert(source) }
            result.append(block)
            cursor = range.upperBound
        }
        appendText(body.endIndex)
        // Tag-only attachments have no inline position.
        result += sources.filter { !used.contains($0) }.map(Self.media)
        result += event.quotedIDs.subtracting(used).sorted().map(Self.quote)
        return result
    }
}
