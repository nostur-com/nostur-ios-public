import Foundation
import CoreData
import CryptoKit

/// One local timestamp per account. No visit log or CloudKit records.
enum ForYouUsage {
    static func record(account: String, now: Date = Date(), defaults: UserDefaults = .standard) {
        guard !account.isEmpty else { return }
        defaults.set(now, forKey: "forYou.visit." + account)
    }

    static func recent(account: String, now: Date = Date(), defaults: UserDefaults = .standard) -> Bool {
        guard !account.isEmpty, let visit = defaults.object(forKey: "forYou.visit." + account) as? Date else { return false }
        return (0..<(7 * 86400)).contains(now.timeIntervalSince(visit))
    }
}

struct ForYouSnapshot: Codable, Equatable {
    let hours: Int
    let audience: Data
    var ids: [String]
    var displayed: [String]?
    let rankedAt: Date
    var limited = false
    // A speculative request may cover only two relays. It must not move
    // the cursor past interactions still missing from the other relays.
    let lastFullFetch: Date?

    static func fingerprint(_ follows: Set<String>) -> Data {
        Data(SHA256.hash(data: Data(follows.sorted().joined(separator: ",").utf8)))
    }

    func isFresh(at now: Date, preloading: Bool) -> Bool {
        (preloading || !limited) && (0...600).contains(now.timeIntervalSince(rankedAt))
    }

    static func since(hours: Int, lastFullFetch: Date?, now: Date) -> Int {
        let start = Int(now.timeIntervalSince1970) - hours * 3600
        guard let lastFullFetch, lastFullFetch <= now else { return start }
        return max(start, Int(lastFullFetch.timeIntervalSince1970) - 300)
    }

    // A background sample cannot advance the full relay cursor. Repeated runs
    // must keep the original displayed page until the reader accepts a refresh.
    static func backgroundPage(hours: Int, audience: Data, ids: [String], now: Date, previous: Self?) -> Self {
        let saved = previous.flatMap { $0.hours == hours && $0.audience == audience ? $0 : nil }
        return Self(hours: hours, audience: audience, ids: ids, displayed: saved?.displayed ?? saved?.ids,
                    rankedAt: now, limited: true, lastFullFetch: saved?.lastFullFetch)
    }

    func save(account: String, defaults: UserDefaults = .standard) {
        guard !ids.isEmpty, let data = try? JSONEncoder().encode(self) else { return }
        defaults.set(data, forKey: "forYou.ranking." + account)
    }

    static func read(account: String, hours: Int, audience: Data, defaults: UserDefaults = .standard) -> Self? {
        guard let data = defaults.data(forKey: "forYou.ranking." + account),
              let saved = try? JSONDecoder().decode(Self.self, from: data),
              saved.hours == hours, saved.audience == audience else { return nil }
        return saved
    }
}

struct ForYouRanking {
    enum Presentation { case show, prepare, unchanged }

    static func presentation(displayed: [String], ranked: [String], speculative: Bool, explicit: Bool) -> Presentation {
        guard !ranked.isEmpty else { return .unchanged }
        if !speculative && (displayed.isEmpty || explicit) { return .show }
        return displayed == ranked ? .unchanged : .prepare
    }

    static func refreshCandidates(_ ranked: [String], viewed: Set<String>) -> [String] {
        Array(ranked.lazy.filter { !viewed.contains($0) }.prefix(75))
    }

    // A prepared page alone cannot establish that the full ranking is exhausted.
    // Leave that decision to a pull that checks the remaining candidates.
    static func readyIDs(_ ids: [String], displayed: [String], viewed: Set<String>) -> [String] {
        let next = refreshCandidates(ids, viewed: viewed)
        // Even the second row can be below the fold on an iPhone.
        guard let first = next.first, first != displayed.first else { return [] }
        return next
    }

    private var votes = [String: Set<String>]()

    mutating func add(post: String?, by author: String) {
        guard let post, !post.isEmpty, !post.contains(":") else { return }
        votes[post, default: []].insert(author)
    }

    var ordered: [String] {
        // Stable ties keep unchanged results from looking like a new ranking.
        votes.sorted { a, b in
            a.value.count == b.value.count ? a.key < b.key : a.value.count > b.value.count
        }.map(\.key)
    }

    static func rankedIDs(follows: Set<String>, since: Int, day: Range<Int>?, background: Bool = false) async -> [String] {
        let context = background ? DataProvider.shared().newTaskContext() : bg()
        return await context.perform {
            let request = Event.fetchRequest()
            request.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
                day.map(HotViewModel.dayPredicate) ?? NSPredicate(format: "created_at > %lld", Int64(since)),
                NSPredicate(format: "kind IN {6,16,7} AND pubkey IN %@ AND groupId == nil", follows)
            ])
            if background {
                request.sortDescriptors = [NSSortDescriptor(key: "created_at", ascending: false)]
                request.fetchLimit = 3000
            }
            request.fetchBatchSize = 250
            guard let events = try? context.fetch(request) else { return [] }
            var ranking = Self()
            for event in events {
                ranking.add(post: event.kind == 7 ? event.reactionToId : event.firstQuoteId, by: event.pubkey)
            }
            return ranking.ordered
        }
    }

    static func eligibleIDs(_ ids: [String], since: Int, day: Range<Int>?) async -> [String] {
        let context = bg()
        return await context.perform {
            let blocked = blocks()
            let eligible = Set(Event.fetchEvents(ids, context: context).compactMap { event -> String? in
                guard [1,1222,20,9802,30032,34235].contains(event.kind),
                      !blocked.contains(event.pubkey), event.replyToId == nil, event.replyToRootId == nil,
                      day?.contains(Int(event.created_at)) ?? (event.created_at > since),
                      !event.isMutedByWords else { return nil }
                return event.id
            })
            return Array(ids.filter(eligible.contains).prefix(75))
        }
    }

    static func rows(_ ids: [String]) async -> [NRPost] {
        let context = bg()
        return await context.perform {
            let events = Dictionary(Event.fetchEvents(ids, context: context).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let blocked = blocks()
            return ids.compactMap { id in
                guard let event = events[id], !blocked.contains(event.pubkey), !event.isMutedByWords else { return nil }
                return NRPost(event: event, withParents: true, withReplies: true)
            }
        }
    }
}
