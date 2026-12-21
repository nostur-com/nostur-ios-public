//
//  BookRating.swift
//  Nostur
//
//  Kind 34259 is an addressable rating. The subject is an `a` tag.
//  A reader link comes from a kind-31990 web handler, not a fixed host.
//

import Foundation

struct BookRating: Equatable {
    var comment: String?
    /// Stars on a 0...5 scale. `s` wins when present. Otherwise `rating` is scaled from 0...1.
    var starScore: Double?
    var subject: Subject?

    struct Subject: Equatable {
        var kind: Int64
        var pubkey: String
        var definition: String
        var relay: String?
    }

    struct Tag {
        var name: String
        var value: String
        var extra: String?
    }

    static func parse(content: String?, tags: [Tag]) -> BookRating {
        let trimmed = content?.trimmingCharacters(in: .whitespacesAndNewlines)
        let comment = (trimmed?.isEmpty == false) ? trimmed : nil
        let stars = tags.first(where: { $0.name == "s" })?.value
        let normalized = tags.first(where: { $0.name == "rating" })?.value
        return BookRating(
            comment: comment,
            starScore: starScore(stars: stars, normalized: normalized),
            subject: subject(from: tags)
        )
    }

    static func parse(content: String?, fastTags: [FastTag]) -> BookRating {
        parse(content: content, tags: fastTags.map { Tag(name: $0.0, value: $0.1, extra: $0.2) })
    }

    static func starScore(stars: String?, normalized: String?) -> Double? {
        if let stars, let value = Double(stars) {
            return min(5, max(0, value))
        }
        guard let normalized, let value = Double(normalized) else { return nil }
        let scaled = value <= 1 ? value * 5 : value
        return min(5, max(0, scaled))
    }

    private static func subject(from tags: [Tag]) -> Subject? {
        let candidates = tags.filter { $0.name == "a" } + tags.filter { $0.name == "A" }
        for tag in candidates {
            guard let parsed = try? ATag(tag.value) else { continue }
            let relay = tag.extra.flatMap { extra -> String? in
                extra.hasPrefix("ws://") || extra.hasPrefix("wss://") ? extra : nil
            }
            return Subject(kind: parsed.kind, pubkey: parsed.pubkey, definition: parsed.definition, relay: relay)
        }
        return nil
    }
}

struct PublicationSummary: Equatable {
    var title: String
    var author: String?

    init(event: Event) {
        let tags = event.fastTags
        let title = tags.first(where: { $0.0 == "title" })?.1
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let authors = tags.compactMap { tag -> String? in
            guard tag.0 == "author" else { return nil }
            let name = tag.1.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { return nil }
            if let role = tag.2?.trimmingCharacters(in: .whitespacesAndNewlines), !role.isEmpty {
                return "\(name) (\(role))"
            }
            return name
        }
        self.title = (title?.isEmpty == false) ? title! : "Publication"
        self.author = authors.isEmpty ? nil : authors.joined(separator: ", ")
    }
}
