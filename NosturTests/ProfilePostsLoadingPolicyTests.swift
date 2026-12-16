import CoreData
import Foundation
import Testing
@testable import Nostur

@Suite("Profile posts loading policy")
struct ProfilePostsLoadingPolicyTests {
    @Test("Profile search matches all words in authored posts and replies only")
    func profileSearch() {
        let predicate = SearchModel.profilePostPredicate(pubkey: "alice", query: "  café  SUN ")
        func matches(_ kind: Int, author: String = "alice", content: String = "Sunny cafe") -> Bool {
            predicate.evaluate(with: ["kind": kind, "pubkey": author, "content": content] as NSDictionary)
        }
        #expect(matches(1))
        #expect(matches(1111))
        #expect(!matches(1, author: "bob"))
        #expect(!matches(1, content: "Sunny"))
        for kind in [0, 4, 5, 6, 7, 16] {
            #expect(!matches(kind))
        }
        #expect(!SearchModel.profilePostPredicate(pubkey: "alice", query: " ").evaluate(with: nil))
    }

    @MainActor
    @Test("Opening a profile does not wait for the importer context")
    func openingDoesNotWaitForImporter() {
        let backgroundWorkStarted = DispatchSemaphore(value: 0)
        let releaseBackgroundWork = DispatchSemaphore(value: 0)

        bg().perform {
            backgroundWorkStarted.signal()
            _ = releaseBackgroundWork.wait(timeout: .now() + 2)
        }
        #expect(backgroundWorkStarted.wait(timeout: .now() + 1) == .success)

        let viewModel = ProfilePostsViewModel(String(repeating: "a", count: 64), type: .articles)
        let startedAt = Date()
        viewModel.load()
        let elapsed = Date().timeIntervalSince(startedAt)

        viewModel.cancel()
        releaseBackgroundWork.signal()
        #expect(elapsed < 0.1)
    }

    @Test("First paint waits for a small validated batch")
    func firstPaintThreshold() {
        #expect(!ProfilePostsLoadingPolicy.shouldReveal(postCount: 0, force: false))
        #expect(!ProfilePostsLoadingPolicy.shouldReveal(postCount: 2, force: false))
        #expect(ProfilePostsLoadingPolicy.shouldReveal(postCount: 3, force: false))
    }

    @Test("Relay completion reveals a sparse profile")
    func forceRevealSparseProfile() {
        #expect(ProfilePostsLoadingPolicy.shouldReveal(postCount: 1, force: true))
    }

    @Test("Cold profile relays get a full connection window")
    func coldRelayDeadline() {
        #expect(ProfilePostsLoadingPolicy.connectedRelayDeadline >= 9.0)
        #expect(
            ProfilePostsLoadingPolicy.connectingRelayDeadline
                > ProfilePostsLoadingPolicy.connectedRelayDeadline
        )
    }

    @Test("Relay completion distinguishes an empty response from a timeout")
    func noImportTerminalDecision() {
        #expect(
            ProfilePostsLoadingPolicy.terminalDecision(
                timedOut: false,
                receivedImport: false
            ) == .readyEmpty
        )
        #expect(
            ProfilePostsLoadingPolicy.terminalDecision(
                timedOut: true,
                receivedImport: false
            ) == .timeout
        )
        #expect(
            ProfilePostsLoadingPolicy.terminalDecision(
                timedOut: true,
                receivedImport: true
            ) == .revealImportedPosts
        )
    }

    @Test("Completed profile requests can show newer standalone posts found by Search")
    func completedRequestIncludesCachedStandalonePosts() async throws {
        let context = bg()
        try await context.perform {
            let pubkey = UUID().uuidString
            let olderPost = Event(context: context)
            let newerPost = Event(context: context)
            let reply = Event(context: context)
            let events = [olderPost, newerPost, reply]
            defer { events.forEach(context.delete) }

            for (index, event) in events.enumerated() {
                event.id = UUID().uuidString
                event.pubkey = pubkey
                event.kind = 1
                event.created_at = Int64(index + 1)
            }
            reply.replyToRootId = olderPost.id

            let request = Event.fetchRequest()
            request.sortDescriptors = [NSSortDescriptor(keyPath: \Event.created_at, ascending: false)]
            let returnedIds: Set<String> = [olderPost.id, reply.id]

            request.predicate = ProfilePostsLoadingPolicy.standalonePostsPredicate(
                pubkey: pubkey, validatedEventIds: returnedIds, requestCompleted: false
            )
            let initialIds = try context.fetch(request).map(\.id)
            #expect(initialIds == [olderPost.id])

            for validatedIds in [returnedIds, []] {
                request.predicate = ProfilePostsLoadingPolicy.standalonePostsPredicate(
                    pubkey: pubkey, validatedEventIds: validatedIds, requestCompleted: true
                )
                let completedIds = try context.fetch(request).map(\.id)
                #expect(completedIds == [newerPost.id, olderPost.id])
            }
        }
    }

    @Test("Profile requests use bounded preferred-relay fan-out")
    func profileFanOutIsBounded() {
        #expect(usesBoundedPreferredRelayFanOut("prio-PROFILEPOSTS-test"))
        #expect(!usesBoundedPreferredRelayFanOut("PROFILE-test"))
    }

    @Test("Pagination waits for its relay page before supplementing from cache")
    func paginationSequencesCacheAfterRelay() {
        let candidates = ProfilePostsLoadingPolicy.paginationCandidateIds(
            validatedEventIds: ["visible", "relay-page"],
            visibleEventIds: ["visible", "old-bookmark"]
        )

        #expect(candidates == ["relay-page"])
        #expect(!candidates.contains("old-bookmark"))
        #expect(!ProfilePostsLoadingPolicy.shouldIncludeLocalCache(pageCompleted: false))
        #expect(ProfilePostsLoadingPolicy.shouldIncludeLocalCache(pageCompleted: true))
    }
}

@Suite("Profile history search")
struct ProfileHistorySearchTests {
    @Test("Six consecutive months include leap day and roll back across years")
    func months() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = try #require(calendar.date(from: DateComponents(year: 2024, month: 3, day: 10)))
        var page = ProfileSearchWindow(endingAt: Int(now.timeIntervalSince1970), calendar: calendar)
        var months = [Int]()
        for _ in 0..<ProfileSearchWindow.batchSize {
            months.append(calendar.component(.month, from: page.month))
            let previous = ProfileSearchWindow(endingAt: page.start - 1, calendar: calendar)
            #expect(previous.until + 1 == page.since)
            if months.count == 1 { #expect(previous.end - previous.start + 1 == 29 * 86400) }
            page = previous
        }
        #expect(months == [3, 2, 1, 12, 11, 10])
    }

    @Test("Profile history requests carry no search text and use bounded author routing")
    func request() throws {
        let page = ProfileSearchWindow(endingAt: 1_700_000_000)
        let id = ProfileHistoryResponse.prefix + UUID().uuidString
        #expect(usesBoundedPreferredRelayFanOut(id))
        #expect(!subCanHaveHashtags(id))
        let filter = try #require(page.request(author: "alice", id: id).filters?.first)
        #expect(filter.authors == ["alice"])
        #expect(filter.since == page.start)
        #expect(filter.until == page.end)
        #expect(filter.limit == 50)
        #expect(filter.kinds == ProfileSearchWindow.kinds)
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(filter)) as? [String: Any]
        #expect(Set(json?.keys.map { $0 } ?? []) == ["authors", "kinds", "since", "until", "limit"])
    }

    @Test("A sparse relay cannot skip a busy relay's history or pin the cursor")
    func pagination() {
        var window = ProfileSearchWindow(endingAt: 1_700_000_000)
        let end = window.end
        let times = ["a": end, "b": end - 10, "c": end - 400, "d": end - 200]
        #expect(window.nextUntil(pages: [["a","b"], ["c","d"]], timestamps: times) == end - 10)
        window.until = end - 10
        #expect(window.nextUntil(pages: [["b"]], timestamps: times) == end - 11)
        #expect(window.nextUntil(pages: [["unknown","a"]], timestamps: times) == nil)
        #expect(window.nextUntil(pages: [], timestamps: times) == nil)
        window.until = window.start
        #expect(window.nextUntil(pages: [["x"]], timestamps: ["x": window.start]) == nil)
    }
}

@MainActor
private final class ScriptedHistory: ProfileHistoryProviding {
    var requests: [ProfileSearchWindow] = []
    var respond: ((ProfileHistoryPage?) -> Void)?
    var cancelled = false

    func fetch(window: ProfileSearchWindow, author: Pubkey, account: Pubkey,
               completion: @escaping (ProfileHistoryPage?) -> Void) {
        requests.append(window)
        respond = completion
    }

    func cancel() { cancelled = true }
}

extension ProfileHistorySearchTests {
    @MainActor
    @Test("Page within a month, stop at six, resume older, ignore late replies, and reuse coverage")
    func session() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let author = UUID().uuidString
        let stub = ScriptedHistory()
        let history = ProfileSearchHistory(author: author, now: now, provider: stub)
        let empty = ProfileHistoryPage(pages: [], timestamps: [:], cacheable: true)
        history.resume()
        history.resume()
        #expect(stub.requests.count == 1)
        let first = try #require(stub.requests.first)
        stub.respond?(.init(pages: [["a","b"]], timestamps: ["a": first.end, "b": first.end - 50], cacheable: true))
        #expect(history.window.until == first.end - 50)
        #expect(history.window.since == first.since)
        #expect(history.revision == 1)
        for _ in 0..<6 { stub.respond?(empty) }
        #expect(!history.loading)
        #expect(stub.requests.count == 7)
        let oldest = history.window.start
        history.older()
        #expect(history.loading)
        #expect(history.window.until == oldest - 1)
        history.stop()
        #expect(stub.cancelled)
        stub.respond?(empty)
        #expect(stub.requests.count == 8)

        let reopened = ProfileSearchHistory(author: author, now: now.addingTimeInterval(60), provider: stub)
        reopened.resume()
        #expect(reopened.window.since == first.end + 1)
        stub.respond?(empty)
        #expect(!reopened.loading)
        #expect(stub.requests.count == 9)
        reopened.older()
        #expect(reopened.window.until == oldest - 1)
        reopened.stop()
    }

    @MainActor
    @Test("Relay failures can be retried and partial months are not cached")
    func retry() {
        let stub = ScriptedHistory()
        let now = Date.now
        let author = UUID().uuidString
        let history = ProfileSearchHistory(author: author, now: now, provider: stub)
        let start = history.window.start
        history.resume()
        stub.respond?(nil)
        #expect(history.failed && !history.loading)
        history.resume()
        #expect(history.loading && !history.failed)
        #expect(history.window.start == start)
        stub.respond?(.init(pages: [], timestamps: [:], cacheable: false))
        history.stop()
        let next = ProfileSearchHistory(author: author, now: now, provider: stub)
        next.resume()
        #expect(next.window.start == start)
        next.stop()
    }
}
