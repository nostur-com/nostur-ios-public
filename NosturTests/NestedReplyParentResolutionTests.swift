import Foundation
import CoreData
import Testing
@testable import Nostur

struct NestedReplyParentResolutionTests {
    @Test func parentOnlyRepliesReachTheWoTPartition() async {
        let context = DataProvider.preview.newTaskContext()
        let found = await context.perform {
            let parent = UUID().uuidString
            func insert(_ id: String, root: String?, author: String = "outside", kind: Int64 = 1) {
                let row = Event(context: context)
                row.id = id
                row.pubkey = author
                row.created_at = 100
                row.kind = kind
                row.replyToId = parent
                row.replyToRootId = root
            }
            insert("legacy", root: parent)
            insert("unmarked", root: nil)
            insert("different-thread", root: "other")
            insert("blocked", root: parent, author: "blocked")
            insert("reaction", root: nil, kind: 7)
            let rows = NRPost.parentOnlyReplies(under: [parent], after: 0, blocked: ["blocked"], context: context)
            return rows.map(\.id)
        }
        let lists = NestedReplyWoTPartition.partition(
            found, isInWoT: { _ in false }, author: { $0 },
            children: { _ in [] }, replacingChildren: { node, _ in node }
        )
        #expect(lists.main.isEmpty)
        #expect(Set(lists.more) == ["legacy", "unmarked"])
    }

    @Test func unavailable_intermediate_parent_is_reported() {
        let missing = NestedReplyParentResolution.missingParentId(
            preferredParentId: "intermediate",
            detailPostId: "detail",
            knownPostIds: ["detail", "descendant"]
        )

        #expect(missing == "intermediate")
    }

    @Test func direct_reply_has_no_missing_parent() {
        let missing = NestedReplyParentResolution.missingParentId(
            preferredParentId: "detail",
            detailPostId: "detail",
            knownPostIds: ["detail"]
        )

        #expect(missing == nil)
    }

    @Test func available_intermediate_parent_has_no_missing_parent() {
        let missing = NestedReplyParentResolution.missingParentId(
            preferredParentId: "intermediate",
            detailPostId: "detail",
            knownPostIds: ["detail", "intermediate", "descendant"]
        )

        #expect(missing == nil)
    }
}


extension NestedReplyParentResolutionTests {
    @Test func replyUsesLoadedNameBeforeMainActorPublishesIt() async {
        let context = bg()
        await context.perform {
            let key = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased() + String(repeating: "a", count: 32)
            let contact = Contact(context: context)
            contact.pubkey = key
            contact.display_name = "YODL"
            let reply = Event(context: context)
            reply.kind = 1
            reply.replyToId = String(repeating: "b", count: 64)
            reply.tagsSerialized = "[[\"p\",\"\(key)\"]]"
            defer {
                context.delete(reply)
                context.delete(contact)
                NRContactCache.shared.removeValue(forKey: key)
                PubkeyUsernameCache.shared.removeValue(forKey: key)
            }
            PubkeyUsernameCache.shared.setObject(for: key, value: String(key.suffix(11)))
            _ = NRContact.instance(of: key, contact: contact)
            #expect(PubkeyUsernameCache.shared.retrieveObject(at: key) == "YODL")
            let label = NRReplyingToBuilder.shared.replyingToUsernamesMarkDownString(reply)
            #expect(label?.contains("[@YODL](nostur:p:\(key))") == true)
        }
    }

    @Test @MainActor func liveNameRepairsCachedPlaceholders() {
        let key = String(repeating: "c", count: 64)
        let contact = NRContact.instance(of: key)
        defer {
            NRContactCache.shared.removeValue(forKey: key)
            PubkeyUsernameCache.shared.removeValue(forKey: key)
        }
        contact.anyName = "YODL"
        for placeholder in ["...", String(key.suffix(11))] {
            PubkeyUsernameCache.shared.setObject(for: key, value: placeholder)
            #expect(contactUsername(fromPubkey: key) == "YODL")
            #expect(PubkeyUsernameCache.shared.retrieveObject(at: key) == "YODL")
        }
    }
}
