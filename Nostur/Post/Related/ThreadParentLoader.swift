import Foundation

// A feed row can omit ancestors already shown elsewhere. Look up only the chain
// leading to this reply, without changing the row's parent list or its height.
protocol SummaryPost {
    var id: String { get }
    var aTag: String { get }
    var pubkey: String { get }
    var kind: Int64 { get }
    var replyToId: String? { get }
    var replyToRootId: String? { get }
    var plainText: String { get }
    var hashtags: Set<String> { get }
    var blocked: Bool { get }
    var muted: Bool { get }
    var unsuitableForSummary: Bool { get }
}

extension NRPost: SummaryPost {
    var unsuitableForSummary: Bool {
        isPrivate || isNSFW || plainTextOnly || deletedById != nil || pendingProofPostID != nil
    }
}

// Created entirely on the event's context. No managed objects or rendered
// posts, embedded quotes, media requests or reply subscriptions leave it.
struct StoredThreadParent: SummaryPost, Sendable {
    let id: String
    let aTag: String
    let pubkey: String
    let kind: Int64
    let replyToId: String?
    let replyToRootId: String?
    let plainText: String
    let hashtags: Set<String>
    let blocked: Bool
    let muted: Bool
    let unsuitableForSummary: Bool

    init(event: Event) {
        id = event.id
        aTag = event.aTag
        pubkey = event.pubkey
        kind = event.kind
        replyToId = event.replyToId
        replyToRootId = event.replyToRootId
        let tags = event.fastTags
        hashtags = Set(tags.filter { $0.0 == "t" }.map { $0.1.lowercased() })
        blocked = blocks().contains(event.pubkey)
        // No row-local mute state. PostModelSelection checks the current mute list
        // on the main actor before generating and again before showing results.
        muted = false
        unsuitableForSummary = event.deletedById != nil || (event.otherId != nil && (event.sig ?? "").isEmpty)
            || hashtags.contains("nsfw") || tags.contains { $0.0 == "content-warning" }
        plainText = (blocked || muted || unsuitableForSummary || (kind != 1 && kind != 1111)) ? ""
            : NRTextParser.shared.copyPasteText(fastTags: tags, event: event, text: event.content ?? "").text
    }
}

@available(iOS 26, macCatalyst 26, *)
enum ThreadParentLoader {
    static func lookup(_ reference: String, requestIfMissing: Bool) async -> StoredThreadParent? {
        await withBgContext { context in
            let address = reference.contains(":")
            let event = address ? SoftwareApplication.fetchParent(reference: reference, context: context)
                : Event.fetchEvents([reference], context: context).first
            if let event { return StoredThreadParent(event: event) }
            if requestIfMissing && !Task.isCancelled {
                if address {
                    QueuedFetcher.shared.enqueue(aTag: reference)
                } else if reference.utf8.count == 64 && reference.allSatisfy(\.isHexDigit) {
                    QueuedFetcher.shared.enqueue(id: reference)
                }
            }
            return nil
        }
    }

    @MainActor
    static func load(post: NRPost, visible: [NRPost],
                     lookup: (String, Bool) async -> StoredThreadParent? = lookup) async throws -> [StoredThreadParent] {
        var loaded = [StoredThreadParent]()
        var visited = Set([post.id])
        var next = post.replyToId ?? post.replyToRootId
        let root = post.replyToRootId
        let clock = ContinuousClock()
        var deadline: ContinuousClock.Instant?
        var requested = Set<String>()

        func resolve(_ ref: String) async throws -> (any SummaryPost)? {
            if let known = visible.first(where: { NRPost.matchesParentReference(ref, id: $0.id, aTag: $0.aTag) }) {
                return known
            }
            if let known = loaded.first(where: { NRPost.matchesParentReference(ref, id: $0.id, aTag: $0.aTag) }) {
                return known
            }
            try Task.checkCancellation()
            if let item = await lookup(ref, false) {
                loaded.append(item)
                return item
            }
            if deadline == nil {
                deadline = clock.now.advanced(by: .seconds(3))
                // Recover the explicit root even if an intermediate parent never arrives.
                if let root, root != ref, !visited.contains(root),
                   !visible.contains(where: { NRPost.matchesParentReference(root, id: $0.id, aTag: $0.aTag) }) {
                    try Task.checkCancellation()
                    if let item = await lookup(root, false) {
                        loaded.append(item)
                    } else {
                        requested.insert(root)
                        if let item = await lookup(root, true) { loaded.append(item) }
                    }
                }
            }
            guard let deadline, clock.now < deadline, requested.count < 6 else { return nil }
            var send = requested.insert(ref).inserted
            while true {
                try Task.checkCancellation()
                if let item = await lookup(ref, send) {
                    loaded.append(item)
                    return item
                }
                send = false
                guard clock.now < deadline else { return nil }
                try await clock.sleep(until: min(deadline, clock.now.advanced(by: .milliseconds(180))))
            }
        }

        // Match the detail view's traversal bound and stop on cyclic references.
        while let ref = next, visited.count <= 36 {
            guard let item = try await resolve(ref), visited.insert(item.id).inserted else { break }
            next = item.replyToId ?? item.replyToRootId
        }
        if let root, root != next, !visited.contains(root) {
            _ = try await resolve(root)
        }
        return loaded
    }
}
