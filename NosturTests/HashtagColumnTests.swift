import Foundation
import Testing
@testable import Nostur

struct HashtagColumnTests {
    @Test func pasteKeepsOrderAndDropsDuplicates() {
        #expect(HashtagFeed.adding(" #Art, #NOSTR  swift\n#art #東京 #", to: ["nostr"]) == ["nostr", "art", "swift", "東京"])
        #expect(HashtagFeed.adding("# , ##", to: []).isEmpty)
    }

    @Test func columnLayoutRoundTrip() throws {
        let columns = [
            MacColumnConfig(type: .search),
            MacColumnConfig(type: .hashtags(["art", "swift"], wotEnabled: true)),
            MacColumnConfig(type: .hashtags(["art"], wotEnabled: false))
        ]
        let data = try JSONEncoder().encode(MacListStateSerialized(columns: columns))
        #expect(try JSONDecoder().decode(MacListStateSerialized.self, from: data).columns == columns)
    }

    @Test func previouslySavedHashtagsRemainUnfiltered() throws {
        let data = Data(#"{"hashtags":{"_0":["art","swift"]}}"#.utf8)
        let type = try JSONDecoder().decode(MacColumnType.self, from: data)
        #expect(type == .hashtags(["art", "swift"]))
    }

    @MainActor
    @Test func hashtagFilterIsIndependentOfCloudFeeds() {
        var config = NXColumnConfig(id: "test", columnType: .hashtags(wotEnabled: true), name: "#art")
        #expect(config.feed == nil)
        #expect(config.wotEnabled)
        config.wotEnabled = false
        #expect(!config.wotEnabled)
    }

    @Test func matchesEitherExactTag() {
        let predicate = HashtagFeed.predicate(["art", "c++", "a/b"])
        func matches(_ tags: String) -> Bool {
            predicate.evaluate(with: ["tagsSerialized": tags])
        }
        #expect(matches(#"[["t","ART"]]"#))
        #expect(matches(#"[["t","a/b"]]"#))
        #expect(matches(#"[["p","abc"],["t","c++","extra"]]"#))
        #expect(!matches(#"[["t","artist"],["p","art"]]"#))
        #expect(!matches(#"[["t","c"]]"#))
    }

    @Test func relayRequestUsesOneBoundedTagFilter() throws {
        #expect(HashtagFeed.filter([], limit: 25) == nil)
        let filter = try #require(HashtagFeed.filter(["swift", "art"], since: 20, until: 80, limit: 25))
        let message = try #require(CM(type: .REQ, subscriptionId: "test", filters: [filter]).json())
        let parts = try #require(JSONSerialization.jsonObject(with: Data(message.utf8)) as? [Any])
        #expect(parts.count == 3)
        let object = try #require(parts.last as? [String: Any])
        #expect(object["#t"] as? [String] == ["art", "swift"])
        #expect(object["since"] as? Int == 20)
        #expect(object["until"] as? Int == 80)
        #expect(object["limit"] as? Int == 25)
        #expect(object["authors"] == nil)
    }
}
