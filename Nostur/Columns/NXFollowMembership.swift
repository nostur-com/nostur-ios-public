import Foundation

/// The live author filter for one mounted column. Keep older posts from new
/// follows out of automatic catch-up until the next intentional load.
struct NXFollowMembership {
    let account: String
    private(set) var authors: Set<String>
    private var since: [String: Int64] = [:]
    private var recent: [String] = []

    init(_ snapshot: FollowingStore.Snapshot) {
        account = snapshot.key
        authors = snapshot.people.union(snapshot.silent).union([account])
    }

    mutating func update(_ snapshot: FollowingStore.Snapshot, at timestamp: Int64, hasRows: Bool) -> Bool {
        guard account == snapshot.key else { return false }
        let next = snapshot.people.union(snapshot.silent).union([account])
        guard next != authors else { return false }
        let added = next.subtracting(authors)
        since = since.filter { next.contains($0.key) }
        if hasRows {
            for author in added { since[author] = timestamp }
        }
        recent = Array((added.sorted() + recent.filter(next.contains)).prefix(1999))
        authors = next
        return true
    }

    func accepts(_ author: String, createdAt: Int64) -> Bool {
        authors.contains(author) && createdAt >= (since[author] ?? .min)
    }

    /// Keep newly followed authors in the next live request even at the relay cap.
    func realtimeAuthors() -> Set<String> {
        guard authors.count > 2000 else { return authors }
        let priority = Set(recent).union([account])
        return priority.union(authors.subtracting(priority).shuffled().prefix(2000 - priority.count))
    }
}
