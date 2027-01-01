import XCTest
@testable import Nostur

final class ThreadSummaryTests: XCTestCase {
    typealias Input = ThreadSummaryInput

    private func sample(_ count: Int) -> Input {
        let root = Input.Post(id: "root", author: "alice", parent: nil, text: "Post")
        let posts = (1...count).map { n in
            Input.Post(id: "p\(n)", author: n == 1 ? "alice" : "bob",
                       parent: n == 1 ? "root" : "p1", text: "Reply \(n)")
        }
        let key = Input.Key(root: root.id, replies: posts.map(\.id), language: "en")
        return Input(key: key, root: root, posts: posts)
    }

    func testReplyNumbersPreserveContextWithoutPublishingIdentifiers() throws {
        let input = sample(10)
        XCTAssertEqual(input.replies.map(\.number), Array(1...10))
        XCTAssertEqual(input.replies[0].author, 0)
        XCTAssertEqual(input.replies[0].parent, 0)
        XCTAssertEqual(input.replies[1].parent, 1)
        XCTAssertEqual(input.replies[1].author, input.replies[2].author)
        let json = String(decoding: try JSONEncoder().encode(input.replies), as: UTF8.self)
        XCTAssertFalse(json.contains("alice"))
        XCTAssertFalse(json.contains("bob"))
    }

    func testOverviewRejectsUnseenSourcesAndRepeatedDiscussion() {
        let input = sample(40)
        let result = input.validated(topic: " Topic ", responses: "People agree.", discussion: "People agree.",
                                     sources: [0, 2, 2, 11, 10], count: 10)
        XCTAssertEqual(result?.topic, "Topic")
        XCTAssertNil(result?.discussion)
        XCTAssertEqual(result?.sourceIDs, ["p2", "p10"])
        XCTAssertNil(input.validated(topic: "Topic", responses: "Views", discussion: nil, sources: [-1, 41], count: 10))
        XCTAssertNil(input.validated(topic: " ", responses: "Views", discussion: nil, sources: [1], count: 10))
    }

    func testLongExchangeLeavesRoomForOtherVoicesAndMapsSourcesToSelectedReplies() {
        let root = Input.Post(id: "post", author: "alice", parent: nil, text: "Question")
        var posts = (1...40).map { Input.Post(id: "p\($0)", author: "bob", parent: "post", text: "Again") }
        posts.append(.init(id: "last", author: "carol", parent: "post", text: "Another view"))
        let key = Input.Key(root: root.id, replies: posts.map(\.id), language: "en")
        let input = Input(key: key, root: root, posts: posts)
        let summary = input.validated(topic: "Topic", responses: "Views", discussion: "A difference",
                                      sources: [1, 32], count: 32)
        XCTAssertEqual(summary?.sourceIDs, ["p1", "last"])
        XCTAssertEqual(summary?.discussion, "A difference")
    }

    func testLongThreadsBoundInputAndInvalidateCacheBeyondLimit() {
        let input = sample(50)
        XCTAssertEqual(input.replies.count, 32)
        XCTAssertNotEqual(input.key, sample(51).key)
        XCTAssertEqual(Input.excerpt("日本語", bytes: 7), "日本…")
        XCTAssertEqual(Input.excerpt("🍉🍇", bytes: 4), "🍉…")
    }

    @MainActor
    func testEligibilityCountsOnlyDistinctAllowedRepliesInBothLayouts() async {
        let posts = await withBgContext { _ in
            (0...15).map { index -> NRPost in
                let author = String(repeating: index == 11 ? "2" : (index == 15 ? "3" : "1"), count: 64)
                var event = NEvent(publicKey: author, content: "Comment \(index)", kind: .textNote)
                let preview = createPreviewEvent(event.withId(), insertIntoContext: false)
                return NRPost(event: preview, withFooter: false)
            }
        }
        let root = posts[0]
        let primary = Array(posts[1...15]) + [posts[1]]
        root.groupedRepliesSorted = primary
        root.groupedRepliesNotWoT = [posts[12]]
        root.nestedRepliesSorted = [NestedReplyNode(nrPost: posts[1], children:
            primary.dropFirst().map { NestedReplyNode(nrPost: $0) })]
        root.nestedRepliesNotWoT = [NestedReplyNode(nrPost: posts[12])]
        for nested in [true, false] {
            func selection(muted: Set<String>) -> PostModelSelection {
                PostModelSelection(blocked: [posts[11].pubkey],
                                       muted: muted, deleted: [posts[13].id], words: ["comment 14"], hashtags: [])
            }
            // The blocked author is trusted. The outsider is in the primary list.
            let trusted: (Set<String>) -> WebOfTrust.Membership = { _ in .ready([root.pubkey, posts[11].pubkey]) }
            let policy = selection(muted: [posts[12].id])
            XCTAssertTrue(policy.replies(for: root, nested: nested, membership: { _ in .disabled }).isEmpty)
            XCTAssertTrue(policy.replies(for: root, nested: nested, membership: { _ in .loading }).isEmpty)
            XCTAssertTrue(policy.replies(for: root, nested: nested, membership: { _ in .ready([]) }).isEmpty)
            let eligible = policy.replies(for: root, nested: nested, membership: trusted)
            XCTAssertEqual(eligible.map(\.id), posts[1...10].map(\.id))
            XCTAssertTrue(selection(muted: [posts[12].id, posts[10].id]).replies(for: root, nested: nested, membership: trusted).isEmpty)
            XCTAssertTrue(selection(muted: [root.id]).replies(for: root, nested: nested, membership: trusted).isEmpty)
        }
    }

    func testOnDeviceGenerationWhenAvailable() async throws {
        guard #available(iOS 26, macCatalyst 26, *),
              await OnDevicePostModel.shared.available(language: "en") else {
            throw XCTSkip("On-device Foundation Model unavailable on this destination.")
        }
        let root = Input.Post(id: "club", author: "host", parent: nil, text: "When and where should the book club meet?")
        let comments = [
            "The library has a quiet room.", "Saturday afternoon works for me.", "The library closes at four.",
            "Could we meet at two?", "Two is fine for me.", "The cafe is another option.",
            "The cafe is noisy on weekends.", "I prefer the library.", "I can reserve a room.",
            "I am only free on Sunday."
        ]
        let posts = comments.enumerated().map { index, text in
            Input.Post(id: "reply\(index)", author: "reader\(index)", parent: root.id, text: text)
        }
        let key = Input.Key(root: root.id, replies: posts.map(\.id), language: "en")
        let input = Input(key: key, root: root, posts: posts)
        let result = try await OnDevicePostModel.shared.generate(input, refresh: true)
        XCTAssertFalse(result.responses.isEmpty)
        XCTAssertTrue(result.sourceIDs.allSatisfy { key.replies.contains($0) })
        let cached = try await OnDevicePostModel.shared.generate(input, refresh: false)
        XCTAssertEqual(cached, result)
    }
}
