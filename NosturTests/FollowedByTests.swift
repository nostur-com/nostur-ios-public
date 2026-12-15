import CoreData
import Foundation
import Testing
@testable import Nostur

@Suite("Profile mutual followers")
struct FollowedByTests {
    @Test("An initially empty profile refreshes when a follow list or picture arrives", arguments: [true, false])
    func lateData(listFirst: Bool) async {
        let context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
        context.persistentStoreCoordinator = bg().persistentStoreCoordinator
        let target = String(repeating: "b", count: 64)
        let author = UUID().uuidString
        let query = FollowedByQuery(target: target, profileFollows: [author])
        let addData: (Bool) -> Void = { addList in
            if addList {
                let event = Event(context: context)
                event.id = UUID().uuidString
                event.kind = 3
                event.pubkey = author
                event.tagsSerialized = #"[["p","\#(target)"]]"#
            } else {
                let contact = Contact(context: context)
                contact.pubkey = author
                contact.picture = "https://example.com/avatar.jpg"
            }
            context.processPendingChanges()
        }
        await context.perform { addData(listFirst) }
        let updates = query.updates(in: context)
        var iterator = updates.makeAsyncIterator()
        _ = await iterator.next()
        await context.perform {
            #expect(FollowedByQuery.pictures(for: target, follows: [author], in: context).isEmpty)
            addData(!listFirst)
        }
        let refreshed = await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                for await _ in updates { return true }
                return false
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                return false
            }
            defer { group.cancelAll() }
            return await group.next() ?? false
        }
        #expect(refreshed)
        await context.perform {
            let pictures = FollowedByQuery.pictures(for: target, follows: [author], in: context)
            #expect(pictures.map { $0.0 } == [author])
            #expect(FollowedByQuery.pictures(for: target, follows: ["other"], in: context).isEmpty)
        }
    }
}
