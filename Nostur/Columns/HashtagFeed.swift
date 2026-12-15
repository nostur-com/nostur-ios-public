import Foundation
import NostrEssentials

enum HashtagFeed {
    static func adding(_ input: String, to tags: [String]) -> [String] {
        var seen = Set(tags)
        let words = input.lowercased().split { $0.isWhitespace || $0 == "," || $0 == "#" }
        return tags + words.map(String.init).filter { seen.insert($0).inserted }
    }

    static func filter(_ tags: Set<String>, since: Int? = nil, until: Int? = nil, limit: Int) -> Filters? {
        guard !tags.isEmpty else { return nil }
        return Filters(kinds: FETCH_GLOBAL_KINDS, tagFilter: TagFilter(tag: "t", values: tags.sorted()),
                       since: since, until: until, limit: limit)
    }

    static func predicate(_ tags: Set<String>) -> NSPredicate {
        // Include the closing quote so #art never matches #artist.
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        return NSCompoundPredicate(orPredicateWithSubpredicates: tags.compactMap { tag in
            guard let data = try? encoder.encode(tag) else { return nil }
            let encoded = String(decoding: data, as: UTF8.self)
            return NSPredicate(format: "tagsSerialized CONTAINS[c] %@", "[\"t\"," + encoded)
        })
    }
}
