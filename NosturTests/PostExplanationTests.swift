import FoundationModels
import XCTest
@testable import Nostur

@MainActor
final class PostExplanationTests: XCTestCase {
    func testStandalonePostAndFilteredContext() async throws {
        let posts = await withBgContext { _ in
            (1...8).map { index -> NRPost in
                var event = NEvent(publicKey: String(repeating: String(index), count: 64),
                                   content: "Message \(index)", kind: .textNote)
                let preview = createPreviewEvent(event.withId(), insertIntoContext: false)
                return NRPost(event: preview, withFooter: false)
            }
        }
        let target = posts[0]
        let selection = PostModelSelection(blocked: [posts[3].pubkey], muted: [posts[4].id],
                                           deleted: [posts[5].id], words: ["message 7"], hashtags: [])
        let membership: (Set<String>) -> WebOfTrust.Membership = { .ready($0.subtracting([posts[7].pubkey])) }
        let single = try XCTUnwrap(selection.explanation(for: target, parents: [], quotes: [], membership: membership))
        XCTAssertEqual(single.post, target.plainText)
        XCTAssertTrue(single.parents.isEmpty && single.quotes.isEmpty)
        let context = try XCTUnwrap(selection.explanation(for: target,
            parents: [posts[3], posts[4], posts[1], posts[1]], quotes: [posts[5], posts[6], posts[7], posts[2], target],
            membership: membership))
        XCTAssertEqual(context.parents.map(\.text), [posts[1].plainText])
        XCTAssertEqual(context.quotes.map(\.text), [posts[2].plainText])
        let encoded = String(decoding: try JSONEncoder().encode(context), as: UTF8.self)
        XCTAssertEqual(context.parents.first?.id, posts[1].id)
        XCTAssertEqual(context.quotes.first?.id, posts[2].id)
        XCTAssertEqual(context.quotes.first?.speaker, "[[quote1]]")
        XCTAssertFalse(encoded.contains(posts[2].id))
        XCTAssertFalse(encoded.contains(target.pubkey))
        XCTAssertFalse(encoded.contains("Message 8"))
        // A sibling and an unrelated blocked post must not enter the chain or raise a badge.
        target.replyToId = posts[1].id
        target.replyToRootId = posts[2].id
        posts[1].replyToId = posts[2].id
        let full = try XCTUnwrap(selection.thread(for: target, parents: [posts[1], posts[3], posts[2]], membership: membership))
        XCTAssertEqual(full.parents.map(\.id), [posts[2].id, posts[1].id])
        XCTAssertTrue(full.quotes.isEmpty)
        XCTAssertEqual(full.omissions, SummaryOmissions())
        posts[1].replyToId = posts[3].id
        posts[3].replyToId = posts[7].id
        posts[7].replyToId = posts[2].id
        let partial = try XCTUnwrap(selection.thread(for: target, parents: Array(posts.dropFirst()), membership: membership))
        XCTAssertEqual(partial.parents.map(\.id), [posts[2].id, posts[1].id])
        XCTAssertTrue(partial.omissions.filtered)
        XCTAssertTrue(partial.omissions.excluded)
        let json = String(decoding: try JSONEncoder().encode(partial), as: UTF8.self)
        XCTAssertFalse(json.contains("omissions"))
        XCTAssertFalse(json.contains("Message 4"))
        XCTAssertFalse(json.contains("Message 8"))
        XCTAssertNil(selection.thread(for: target, parents: [], membership: membership))
        XCTAssertNil(selection.thread(for: target, parents: posts, membership: { _ in .disabled }))
        let gap = try XCTUnwrap(selection.thread(for: target, parents: [posts[2]], membership: membership))
        XCTAssertTrue(gap.omissions.missing)
        XCTAssertFalse(gap.omissions.filtered)
        XCTAssertNil(selection.explanation(for: posts[3], parents: [], quotes: [], membership: membership))
        XCTAssertNil(selection.explanation(for: posts[7], parents: [], quotes: [], membership: membership))
        XCTAssertNil(selection.explanation(for: target, parents: [], quotes: [], membership: { _ in .loading }))
        XCTAssertNil(selection.explanation(for: target, parents: [], quotes: [], membership: { _ in .disabled }))
    }

    func testTruncatedFeedLoadsOnlyAncestorsAndRetriesMissingLink() async throws {
        guard #available(iOS 26, macCatalyst 26, *) else { return }
        let (target, visible, stored) = await withBgContext { _ in
            var parents = [StoredThreadParent]()
            for index in 0..<18 {
                var note = NEvent(publicKey: String(repeating: "a", count: 64),
                                  content: "Ancestor \(index)", kind: .textNote)
                let event = createPreviewEvent(note.withId(), insertIntoContext: false)
                event.replyToId = parents.last?.id
                parents.append(StoredThreadParent(event: event))
            }
            var reply = NEvent(publicKey: String(repeating: "b", count: 64), content: "Reply", kind: .textNote)
            var last = NEvent(publicKey: String(repeating: "c", count: 64), content: "Last", kind: .textNote)
            return (NRPost(event: createPreviewEvent(last.withId(), insertIntoContext: false), withFooter: false),
                    NRPost(event: createPreviewEvent(reply.withId(), insertIntoContext: false), withFooter: false), parents)
        }
        target.replyToId = visible.id
        target.replyToRootId = stored[0].id
        visible.replyToId = stored.last?.id
        var sent = [String]()
        let loaded = try await ThreadParentLoader.load(post: target, visible: [visible]) { reference, request in
            if request { sent.append(reference) }
            if reference == stored[7].id && sent.isEmpty { return nil }
            return stored.first { $0.id == reference }
        }
        XCTAssertEqual(sent, [stored[7].id])
        XCTAssertEqual(loaded.count, stored.count)
        XCTAssertEqual(Set(loaded.map(\.id)), Set(stored.map(\.id)))
        let selection = PostModelSelection(blocked: [], muted: [], deleted: [], words: [], hashtags: [])
        var parents: [any SummaryPost] = loaded
        parents.append(visible)
        let input = try XCTUnwrap(selection.thread(for: target, parents: parents) { .ready($0) })
        XCTAssertEqual(input.parents.map(\.id), stored.map(\.id) + [visible.id])
        XCTAssertFalse(input.omissions.missing)
        XCTAssertTrue(target.postOrThreadAttributes.parentPosts.isEmpty)

        // The intermediate reply never arrives. Still recover the root within
        // the same timeout, without issuing duplicate requests on every poll.
        sent.removeAll()
        let incomplete = try await ThreadParentLoader.load(post: target, visible: [visible]) { ref, request in
            if request { sent.append(ref) }
            return ref == stored[0].id && sent.contains(ref) ? stored[0] : nil
        }
        XCTAssertEqual(incomplete.map(\.id), [stored[0].id])
        XCTAssertEqual(sent.sorted(), [stored[0].id, stored[17].id].sorted())
        let partial = try XCTUnwrap(selection.thread(for: target, parents: [visible, stored[0]]) { .ready($0) })
        XCTAssertTrue(partial.omissions.missing)
    }

    func testModelErrorsAndShorterRetry() async throws {
        guard #available(iOS 26, macCatalyst 26, *) else { return }
        XCTAssertEqual(PostModelIssue(OnDevicePostModel.Failure.noSources), .empty)
        XCTAssertEqual(PostModelIssue(OnDevicePostModel.Failure.unavailable), .unavailable)
        if #available(iOS 27, macCatalyst 27, *) {
            XCTAssertEqual(PostModelIssue(LanguageModelSession.Error.concurrentRequests), .busy)
            XCTAssertEqual(PostModelIssue(LanguageModelError.contextSizeExceeded(
                .init(contextSize: 4096, tokenCount: 5000, debugDescription: "Test"))), .tooLong)
        }
        let long = String(repeating: "text ", count: 500)
        let input = PostExplanationInput(post: long, isThread: true,
            parents: [.init(id: "parent", speaker: "[[parent1]]", text: long)], quotes: [])
        let retry = try XCTUnwrap(input.shortened())
        XCTAssertTrue(retry.isThread)
        XCTAssertLessThan(retry.post.count, input.post.count)
        XCTAssertEqual(retry.parents.first?.speaker, "[[parent1]]")
        XCTAssertEqual(retry.parents.first?.id, "parent")
        XCTAssertLessThan(try XCTUnwrap(retry.parents.first).text.count, long.count)
        XCTAssertNil(PostExplanationInput(post: "Short", parents: [], quotes: []).shortened())
    }

    func testSpeakerMarkers() async {
        guard #available(iOS 26, macCatalyst 26, *) else { return }
        let allowed: Set<String> = ["[[author]]", "[[quote1]]"]
        XCTAssertEqual(ExplanationPart.parse("The author agrees with [[quote1]].", allowed: allowed),
                       [.speaker("[[author]]"), .prose(" agrees with "), .speaker("[[quote1]]"), .prose(".")])
        XCTAssertEqual(ExplanationPart.parse("Según [[author]], sí.", allowed: allowed),
                       [.prose("Según "), .speaker("[[author]]"), .prose(", sí.")])
        XCTAssertEqual(ExplanationPart.parse("The authority", allowed: allowed), [.prose("The authority")])
        XCTAssertFalse(ExplanationPart.parse("[[parent2]]", allowed: allowed).contains(.speaker("[[parent2]]")))
    }

    func testExplanationWhenAvailable() async throws {
        guard #available(iOS 26, macCatalyst 26, *),
              await OnDevicePostModel.shared.available(language: "en") else {
            throw XCTSkip("On-device Foundation Model unavailable on this destination.")
        }
        let input = PostExplanationInput(post: "That ship has sailed.", parents: [.init(id: "example", speaker: "[[parent1]]", text: "Can we still apply after the deadline?")], quotes: [])
        let response = try await OnDevicePostModel.shared.explain(input, language: "en")
        XCTAssertFalse(response.isEmpty)
    }
}
