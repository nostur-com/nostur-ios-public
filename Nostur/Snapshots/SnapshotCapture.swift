import Algorithms
import Foundation
import CoreData

/// A one-shot capture. Neither the relay reader nor the ZIP reader writes to
/// the live importer, so collecting a thread doesn't alter read state or feeds.
actor SnapshotCapture {
    typealias Status = @MainActor @Sendable (String) -> Void
    let status: Status
    private var relays: [RelayData] = []
    private var warnings = Set<String>()
    private var verified = [String: SnapshotEvent]()
    private var remainingBytes = 24 * 1024 * 1024
    private var limited = false
    private var deliveries = [PostSnapshot.Delivery]()
    private let start = ProcessInfo.processInfo.systemUptime
    private var failedSources = Set<Int>()

    private let provider: DataProvider
    private let files: SnapshotFiles

    init(provider: DataProvider = .shared(), files: SnapshotFiles = .shared, status: @escaping Status) {
        self.provider = provider
        self.files = files
        self.status = status
    }

    private func accept(_ event: SnapshotEvent, allowRestricted: Bool = false) -> Bool {
        guard allowRestricted || !event.isRestricted else { return false }
        if let prior = verified[event.id] { return prior == event }
        guard PostSnapshot.isAllowed(event, allowRestricted: allowRestricted), let data = try? JSONEncoder().encode(event) else { return false }
        guard data.count <= remainingBytes else { limited = true; return false }
        remainingBytes -= data.count
        verified[event.id] = event
        return true
    }

    private enum Query: Sendable {
        case ids([String]), profiles([String]), references(String, [String]), address(Int, String, String)
        var filter: [String: Any] {
            switch self {
            case let .address(kind, author, definition):
                return ["kinds": [kind], "authors": [author], "#d": [definition], "limit": 1]
            case .ids(let ids): return ["ids": ids, "limit": ids.count]
            case .profiles(let keys): return ["authors": keys, "kinds": [0], "limit": 500]
            case .references(let key, let ids):
                return [key: ids, "kinds": Array(PostSnapshot.interactionKinds), "limit": 950]
            }
        }
        var predicate: NSPredicate {
            switch self {
            case let .address(kind, author, definition):
                return NSPredicate(format: "kind == %d AND pubkey == %@ AND dTag == %@ AND mostRecentId == nil", kind, author, definition)
            case .ids(let ids): return NSPredicate(format: "id IN %@", ids)
            case .profiles(let keys): return NSPredicate(format: "kind == 0 AND pubkey IN %@", keys)
            case .references(_, let ids):
                return NSPredicate(format: "kind IN %@ AND (replyToId IN %@ OR replyToRootId IN %@ OR firstQuoteId IN %@ OR reactionToId IN %@ OR zappedEventId IN %@ OR otherAtag IN %@)",
                                   Array(PostSnapshot.interactionKinds), ids, ids, ids, ids, ids, ids)
            }
        }
    }

    private func local(_ query: Query) async throws -> [SnapshotEvent] {
        let context = provider.newTaskContext()
        let rows = try await context.perform {
            let request = Event.fetchRequest()
            request.predicate = query.predicate
            request.fetchLimit = PostSnapshot.maxEvents
            request.fetchBatchSize = 100
            request.sortDescriptors = [NSSortDescriptor(key: "created_at", ascending: false)]
            return try context.fetch(request).compactMap { event -> SnapshotEvent? in
                guard let sig = event.sig, !sig.isEmpty, event.deletedById == nil else { return nil }
                return SnapshotEvent(id: event.id, pubkey: event.pubkey, createdAt: event.created_at,
                                     kind: Int(event.kind), tags: event.tags().map(\.tag), content: event.content ?? "", sig: sig)
            }
        }
        if rows.count == PostSnapshot.maxEvents { limited = true }
        return rows.map(YearReviewLocalSeed.restoreReceipt)
    }

    // Never pass decrypted content through relay, profile, preview or media discovery.
    private func localPrivateReplies(_ seed: PostSnapshot, account: String) async throws -> SnapshotPrivateReplies? {
        guard SnapshotEvent.isHex(account, length: 64) else { return nil }
        let context = provider.newTaskContext()
        let root = seed.root.id
        let replies = try await context.perform {
            var parents = Set(seed.interactions.filter { PostSnapshot.section($0, root: seed.root) == .replies }.map(\.id))
            parents.insert(root)
            var found = [SnapshotEvent]()
            var bytes = 4 * 1024 * 1024
            for _ in 0..<4 {
                try Task.checkCancellation()
                let request = Event.fetchRequest()
                request.predicate = NSPredicate(format: "kind IN {1, 1111, 1244} AND otherId != nil AND (sig == nil OR sig == '') AND deletedById == nil AND replyToId IN %@", Array(parents))
                request.fetchLimit = 500
                request.sortDescriptors = [NSSortDescriptor(key: "created_at", ascending: true)]
                var next = Set<String>()
                for row in try context.fetch(request) {
                    let recipients = row.tags().map(\.tag).filter { $0.first == "p" }
                    guard recipients.count == 1, let recipient = recipients.first?.dropFirst().first,
                          recipient == account || row.pubkey == account,
                          SnapshotEvent.isHex(recipient, length: 64), SnapshotEvent.isHex(row.pubkey, length: 64),
                          SnapshotEvent.isHex(row.id, length: 64), !(row.otherId ?? "").isEmpty,
                          let parent = row.replyToId, let text = row.content,
                          text.utf8.count <= min(bytes, 256000), next.insert(row.id).inserted else { continue }
                    bytes -= text.utf8.count
                    found.append(SnapshotEvent(id: row.id, pubkey: row.pubkey, createdAt: row.created_at,
                                               kind: Int(row.kind), tags: [["e", parent, "", "reply"]], content: text, sig: ""))
                    if found.count == 500 { return found }
                }
                if next.isEmpty { break }
                parents = next
            }
            return found
        }
        if replies.count == 500 { limited = true }
        return replies.isEmpty ? nil : SnapshotPrivateReplies(account: account, replies: replies)
    }

    private func remote(_ query: Query) async throws -> [SnapshotEvent] {
        try Task.checkCancellation()
        var results = [SnapshotEvent]()
        await withTaskGroup(of: (Int, YearReviewRelayPage?).self) { group in
            for (index, relay) in relays.enumerated() where !failedSources.contains(index) {
                group.addTask {
                    let page = try? await YearReviewRelayInbox.request(relay: relay, filter: query.filter, recordArrivals: true)
                    return (index, page)
                }
            }
            for await (index, response) in group {
                if let page = response {
                    if page.hasMore || page.events.count >= 950 { limited = true }
                    for (event, time) in zip(page.events, page.arrivals) where deliveries.count < 25000 {
                        guard SnapshotEvent.isHex(event.id, length: 64) else { continue }
                        deliveries.append(.init(source: index, eventID: event.id, milliseconds: Int((time - start) * 1000)))
                    }
                    results += page.events
                } else {
                    failedSources.insert(index)
                    warnings.insert(String(localized: "Some relay requests failed or timed out."))
                }
            }
        }
        try Task.checkCancellation()
        return results
    }

    private func posts(_ ids: Set<String>) async throws -> [SnapshotEvent] {
        var found = [String: SnapshotEvent]()
        let addresses = ids.filter(SnapshotEvent.isCoordinate)
        if addresses.count > 12 { limited = true }
        for address in addresses.sorted().prefix(12) {
            let parts = address.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
            guard let kind = Int(parts[0]), PostSnapshot.kinds.contains(kind) else { continue }
            let query = Query.address(kind, String(parts[1]), String(parts[2]))
            var rows = try await local(query)
            if rows.isEmpty { rows = try await remote(query) }
            for event in rows.sorted(by: { $0.createdAt > $1.createdAt }) where event.coordinate == address && accept(event) {
                found[event.id] = event
                break
            }
        }
        for batch in ids.subtracting(addresses).sorted().chunks(ofCount: 100) {
            let keys = Array(batch)
            for event in try await local(.ids(keys)) where PostSnapshot.kinds.contains(event.kind) && accept(event) {
                found[event.id] = event
            }
            let missing = keys.filter { found[$0] == nil }
            if !missing.isEmpty {
                for event in try await remote(.ids(missing)) where ids.contains(event.id) && PostSnapshot.kinds.contains(event.kind) && accept(event) {
                    found[event.id] = event
                }
            }
        }
        return Array(found.values)
    }

#if NOSTUR_RECORD
    // Resolve only the signed event, without importing or fetching any dependencies.
    func rootOnly(_ id: String, sources: [RelayData]) async throws -> PostSnapshot {
        relays = sources
        guard let root = try await posts([id]).first, root.kind == 1 else { throw SnapshotError.missingPost }
        return PostSnapshot(version: 1, date: Date(), mode: .interactions, root: root,
                            interactions: [], embedded: [], profiles: [:], media: [:], missing: [], warnings: [])
    }
#endif

    private func interactions(_ root: SnapshotEvent) async throws -> [SnapshotEvent] {
        var found = [String: SnapshotEvent]()
        var targets: Set<String> = [root.id]
        var queries: [Query] = [.references("#e", [root.id]), .references("#q", [root.id]), .references("#E", [root.id])]
        if let address = root.coordinate {
            targets.insert(address)
            queries.append(.references("#a", [address]))
            queries.append(.references("#A", [address]))
        }
        func add(_ events: [SnapshotEvent]) {
            for event in events where event.id != root.id && found[event.id] == nil {
                guard found.count < PostSnapshot.maxEvents else { limited = true; break }
                if PostSnapshot.related(event, to: targets, allowRestricted: root.isRestricted),
                   accept(event, allowRestricted: root.isRestricted) {
                    found[event.id] = event
                }
            }
        }
        add(try await local(.references("#e", Array(targets))))
        for query in queries { add(try await remote(query)) }
        // Root-tagged replies already include most of a conversation. Also
        // follow direct references for legacy children without a root tag.
        for _ in 0..<4 {
            let next = Set(found.values.filter { PostSnapshot.section($0, root: root) == .replies }.map(\.id)).subtracting(targets)
            if next.isEmpty { break }
            guard found.count < PostSnapshot.maxEvents else { limited = true; break }
            let batch = Array(next.sorted().prefix(400))
            if batch.count < next.count { limited = true }
            await status(String(localized: "Checking replies (\(found.count) interactions)"))
            targets.formUnion(batch)
            add(try await local(.references("#e", batch)))
            for ids in batch.chunks(ofCount: 100) {
                add(try await remote(.references("#e", Array(ids))))
            }
        }
        if found.values.contains(where: { !targets.contains($0.id) && PostSnapshot.section($0, root: root) == .replies }) {
            limited = true
        }
        return found.values.sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
    }

    private func metadata(_ authors: Set<String>) async throws -> [String: SnapshotProfile] {
        var result = [String: SnapshotProfile]()
        for batch in authors.sorted().chunks(ofCount: 100) {
            let keys = Array(batch)
            let context = provider.newTaskContext()
            let fallback = try await context.perform {
                let request = Contact.fetchRequest()
                request.predicate = NSPredicate(format: "pubkey IN %@ AND metadata_created_at > 0", keys)
                var values = [String: SnapshotProfile]()
                for contact in try context.fetch(request) {
                    values[contact.pubkey] = SnapshotProfile(name: contact.display_name ?? contact.name, picture: contact.picture)
                }
                return values
            }
            let localRows = try await local(.profiles(keys))
            let remoteRows = try await remote(.profiles(keys))
            for event in (localRows + remoteRows).sorted(by: { $0.createdAt > $1.createdAt })
                where event.kind == 0 && keys.contains(event.pubkey) && result[event.pubkey] == nil {
                if accept(event), let profile = SnapshotProfile(event) { result[event.pubkey] = profile }
            }
            result.merge(fallback) { signed, _ in signed }
            await status(String(localized: "Saving profiles (\(result.count) of \(authors.count))"))
        }
        let missing = authors.count - result.values.filter { $0.metadata != nil }.count
        if missing > 0 {
            warnings.insert(String(localized: "No signed profile for \(missing) authors. Saved available local names and pictures."))
        }
        return result
    }

    func run(id: String, mode: SnapshotMode, account: String, includePrivateReplies: Bool = false) async throws -> SnapshotRecord {
        guard mode != .off, SnapshotEvent.isHex(id, length: 64) else { throw SnapshotError.missingPost }
        let sources = ConnectionPool.shared.connectedReadRelaysForMaintenance(limit: 8)
            .filter { !$0.excludedPubkeys.contains(account) && !DisabledRelaysStore.isDisabled($0.url) }
            .sorted { $0.url < $1.url }
        return try await collect(id: id, mode: mode, sources: sources,
                                 privateAccount: includePrivateReplies ? account : nil)
    }

    func collect(id: String, mode: SnapshotMode, sources: [RelayData], privateAccount: String? = nil) async throws -> SnapshotRecord {
        guard mode != .off else { throw SnapshotError.missingPost }
        relays = sources
        let seed = try await eventsForOpening(id: id, mode: mode, allowRestrictedRoot: true)
        if relays.isEmpty && !seed.root.isRestricted {
            warnings.insert(String(localized: "No connected read relays. Only local events were available."))
        }
        var privateReplies: SnapshotPrivateReplies?
        if mode == .interactions, let privateAccount {
            privateReplies = try await localPrivateReplies(seed, account: privateAccount)
        }
        let (root, replies, embedded, profiles) = (seed.root, seed.interactions, seed.embedded, seed.profiles)
        let events = [root] + embedded + replies
        // Preserve only public preview fields already loaded for these links.
        // Never visit arbitrary pages in the background to populate a snapshot.
        var previews = [String: [String: String]]()
        for event in events where event.content.contains("http") && previews.count < 250 {
            for match in NRContentElementBuilder.regex.matches(in: event.content, range: NSRange(event.content.startIndex..., in: event.content)).prefix(600) {
                guard previews.count < 250, match.range.length <= 2048,
                      let url = URL(string: (event.content as NSString).substring(with: match.range)),
                      url.scheme == "https", let tags = LinkPreviewCache.shared.cache.retrieveObject(at: url) else { continue }
                var saved = [String: String]()
                for key in ["title", "fallback_title", "description", "image"] {
                    if let value = tags[key], value.utf8.count <= 2048 { saved[key] = value }
                }
                if !saved.isEmpty { previews[url.absoluteString] = saved }
            }
        }
        var urls = root.snapshotMedia + [profiles[root.pubkey]?.picture].compactMap { $0 }
            + embedded.flatMap(\.snapshotMedia) + profiles.values.compactMap(\.picture) + replies.flatMap(\.snapshotMedia)
        urls += previews.values.compactMap { $0["image"] }.filter { $0.hasPrefix("https://") }
        let folder = try await files.stage()
        do {
            let media = try await SnapshotMedia.collect(urls, in: folder, status: status)
            if limited { warnings.insert(String(localized: "A collection limit was reached. Some events may be missing.")) }
            var snapshot = PostSnapshot(version: 1, date: Date(), mode: mode, root: root, interactions: replies,
                                        embedded: embedded, profiles: profiles, media: media,
                                        missing: Array(Set(urls).subtracting(media.keys)).sorted(), warnings: warnings.sorted())
            if !previews.isEmpty { snapshot.linkPreviews = previews }
            let included = Set(events.map(\.id) + profiles.values.compactMap { $0.metadata?.id })
            snapshot.deliveries = deliveries.filter { included.contains($0.eventID) }.sorted { $0.milliseconds < $1.milliseconds }
            return try await files.save(snapshot, folder: folder, privateReplies: privateReplies)
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    // A fresh collector has no relay sources. The recorder reads this seed
    // before navigation and never runs snapshot media downloads or relay REQs.
    func eventsForOpening(id: String, mode: SnapshotMode, allowRestrictedRoot: Bool = false) async throws -> PostSnapshot {
        let root: SnapshotEvent
        if allowRestrictedRoot, let localRoot = try await local(.ids([id])).first {
            guard PostSnapshot.kinds.contains(localRoot.kind), accept(localRoot, allowRestricted: true) else {
                throw SnapshotError.missingPost
            }
            root = localRoot
            if root.isRestricted { relays = [] }
        } else {
            guard let post = try await posts([id]).first else { throw SnapshotError.missingPost }
            root = post
        }
        var replies = [SnapshotEvent]()
        if mode == .interactions {
            await status(String(localized: "Collecting interactions"))
            replies = try await interactions(root)
        }
        await status(String(localized: "Saving embedded posts"))
        var seen = Set(replies.map(\.id) + [id])
        var embedded = [SnapshotEvent]()
        var frontier = [root] + replies
        for _ in 0..<6 {
            let wanted = Set(frontier.flatMap(\.quotedIDs)).subtracting(seen)
            if wanted.isEmpty { break }
            let keys = Set(wanted.sorted().prefix(min(300, PostSnapshot.maxEvents - replies.count - embedded.count)))
            if keys.count < wanted.count { limited = true }
            let previous = seen
            seen.formUnion(keys)
            var found = [String: SnapshotEvent]()
            for repost in frontier where repost.kind == 6 || repost.kind == 16 {
                if let original = try? JSONDecoder().decode(SnapshotEvent.self, from: Data(repost.content.utf8)),
                   keys.contains(original.id), PostSnapshot.kinds.contains(original.kind), accept(original) {
                    found[original.id] = original
                }
            }
            for event in try await posts(keys.subtracting(found.keys)) { found[event.id] = event }
            if found.count < keys.count { warnings.insert(String(localized: "Some embedded posts were unavailable.")) }
            frontier = found.values.filter { !previous.contains($0.id) }
            embedded += frontier
            seen.formUnion(frontier.map(\.id))
        }
        if !Set(frontier.flatMap(\.quotedIDs)).isSubset(of: seen) { limited = true }
        let events = [root] + embedded + replies
        var authors = Set(events.map(\.pubkey))
        var mentions = [String]()
        var seenMentions = Set<String>()
        for event in events where event.kind != 6 && event.kind != 16 {
            try Task.checkCancellation()
            let request = event.snapshotZapRequest
            if let request { authors.insert(request.pubkey) }
            for key in SnapshotMentions(request?.content ?? event.content).keys where seenMentions.insert(key).inserted {
                mentions.append(key)
            }
        }
        // Keep author coverage first and bound extra kind-0 requests even
        // when a post contains a large list of unrelated identifiers.
        let limit = min(PostSnapshot.maxEvents * 2 + 2, authors.count + 500)
        for key in mentions where !authors.contains(key) {
            guard authors.count < limit else {
                warnings.insert(String(localized: "Some mentioned profiles exceeded the snapshot limit."))
                break
            }
            authors.insert(key)
        }
        await status(String(localized: "Finding profiles"))
        let profiles = try await metadata(authors)
        if limited { warnings.insert(String(localized: "The local event limit was reached.")) }
        return PostSnapshot(version: 1, date: Date(), mode: mode, root: root, interactions: replies,
                            embedded: embedded, profiles: profiles, media: [:], missing: [], warnings: warnings.sorted())
    }
}
