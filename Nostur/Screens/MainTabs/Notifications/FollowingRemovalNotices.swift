import CoreData
import NavigationBackport
import SwiftUI

struct FollowingRemovalGroup: Identifiable, Sendable {
    let owner: String
    let timestamp: Int
    let eventIDs: [String]
    let people: [String]
    let unread: [FollowingNoticeID]
    var id: String { eventIDs[0] }
    var date: Date { Date(timeIntervalSince1970: TimeInterval(timestamp)) }

    typealias Notice = FollowingRemovalReceipt.Notice

    func missing(from snapshot: FollowingStore.Snapshot) -> Set<String> {
        guard owner == snapshot.key else { return [] }
        return Set(people).subtracting(snapshot.people).subtracting(snapshot.silent).subtracting([owner])
    }

    static func load(_ owner: String, in container: NSPersistentContainer) async throws -> [Self] {
        let notices = try await FollowingRemovalReceipt.notices(owner: owner, in: container)
        return try groups(owner: owner, notices: notices)
    }

    // Anchor each window at its newest event. A continuous stream must
    // not combine unrelated changes hours apart.
    static func groups(owner: String, notices: [Notice]) throws -> [Self] {
        let sorted = notices.filter { $0.receipt.owner == owner }.sorted {
            let lhs = $0.receipt, rhs = $1.receipt
            return lhs.timestamp == rhs.timestamp ? lhs.eventID < rhs.eventID : lhs.timestamp > rhs.timestamp
        }
        var groups = [Self]()
        var remaining = sorted[...]
        while let first = remaining.first {
            let window = remaining.prefix { Double(first.receipt.timestamp) - Double($0.receipt.timestamp) <= 60 }
            groups.append(try Self(owner: owner, window: window))
            remaining = remaining.dropFirst(window.count)
        }
        return groups
    }

    // Reopen exactly the events tapped, even if a late delivery regrouped
    // the timeline. Never acknowledge a new event that wasn't displayed.
    static func detail(owner: String, eventIDs: [String], notices: [Notice]) throws -> Self? {
        let ids = Set(eventIDs)
        let selected = notices.filter { $0.receipt.owner == owner && ids.contains($0.receipt.eventID) }
        guard !ids.isEmpty, Set(selected.map { $0.receipt.eventID }) == ids else { return nil }
        return try Self(owner: owner, window: selected[...])
    }

    private init(owner: String, window: ArraySlice<Notice>) throws {
        self.owner = owner
        timestamp = window[window.startIndex].receipt.timestamp
        eventIDs = window.map { $0.receipt.eventID }
        unread = window.filter { !$0.isRead }.map { $0.receipt.noticeID }
        var keys = Set<String>()
        for notice in window { keys.formUnion(try notice.receipt.removed()) }
        people = keys.sorted()
    }
}

// Observe immutable receipt and read-marker arrivals on the main context.
// Decode and combine their contents away from the UI.
struct FollowingRemovalTimeline<Content: View>: View {
    private let owner: String
    private let content: ([FollowingRemovalGroup]) -> Content
    @FetchRequest private var tasks: FetchedResults<CloudTask>
    @State private var groups = [FollowingRemovalGroup]()

    init(owner: String, @ViewBuilder content: @escaping ([FollowingRemovalGroup]) -> Content) {
        self.owner = owner
        self.content = content
        _tasks = FetchRequest(sortDescriptors: [], predicate: NSPredicate(
            format: "accountPubkey_ == %@ AND type_ IN %@", owner,
            [CloudTask.CloudTaskType.followingRemoval.rawValue, CloudTask.CloudTaskType.followingNoticeRead.rawValue]))
    }

    var body: some View {
        content(groups.filter { $0.owner == owner })
            .task(id: tasks.map(\.objectID)) {
                let container = DataProvider.shared().container
                do {
                    let result = try await FollowingRemovalGroup.load(owner, in: container)
                    if !Task.isCancelled { groups = result }
                } catch { if !Task.isCancelled { groups = [] } }
            }
    }

}

private struct RemovalProfile: Identifiable, Sendable {
    let id: String
    let name: String?
    let picture: URL?
    var shortKey: String { String(id.prefix(8)) + "…" + String(id.suffix(6)) }

    static func load(_ keys: [String]) async -> [Self] {
        let context = DataProvider.shared().container.newBackgroundContext()
        return await context.perform {
            let contacts = Contact.fetchByPubkeys(keys, context: context)
            let lookup = Dictionary(contacts.map { ($0.pubkey, $0) }, uniquingKeysWith: { first, _ in first })
            return keys.map { key in
                let contact = lookup[key]
                let name = contact?.anyName
                return Self(id: key, name: name == contact?.authorKey || name?.isEmpty == true ? nil : name,
                            picture: contact?.pictureUrl)
            }
        }
    }
}

struct FollowingRemovalSummary: View {
    let owner: String
    @Binding var navPath: NBNavigationPath

    var body: some View {
        FollowingRemovalTimeline(owner: owner) { groups in
            VStack(spacing: 0) {
                if let group = groups.first(where: { !$0.unread.isEmpty }) {
                    FollowingRemovalCard(group: group, navPath: $navPath)
                }
            }
        }
    }
}

struct FollowingRemovalCard: View {
    @Environment(\.theme) private var theme
    let group: FollowingRemovalGroup
    @Binding var navPath: NBNavigationPath
    @State private var preview = [RemovalProfile]()

    private var summary: Text {
        let names = preview.map { $0.name ?? $0.shortKey }
        if let first = names.first {
            if group.people.count == 1 { return Text("\(first) was removed from Following.") }
            if names.count > 1 {
                if group.people.count == 2 { return Text("\(first) and \(names[1]) were removed from Following.") }
                if group.people.count == 3 { return Text("\(first), \(names[1]) and one other were removed from Following.") }
                return Text("\(first), \(names[1]) and \(group.people.count - 2) others were removed from Following.")
            }
        }
        return Text("Removed from Following")
    }

    var body: some View {
        Button {
            navPath.append(ViewPath.FollowingRemovals(owner: group.owner, eventIDs: group.eventIDs))
        } label: {
            HStack(spacing: 12) {
                HStack(spacing: -10) {
                    ForEach(preview) { person in
                        PFP(pubkey: person.id, pictureUrl: person.picture, size: 32)
                    }
                }
                .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    summary.font(.subheadline).foregroundColor(theme.primary)
                        .multilineTextAlignment(.leading)
                    HStack(spacing: 6) {
                        if !group.unread.isEmpty {
                            Circle().fill(theme.accent).frame(width: 7, height: 7).accessibilityLabel("Unread")
                        }
                        Text("View list").foregroundColor(theme.accent)
                        Ago(group.date).foregroundColor(theme.secondary)
                    }.font(.caption)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.caption).foregroundColor(theme.secondary)
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
            .background(theme.secondaryBackground)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .task(id: group.eventIDs) {
            let result = await RemovalProfile.load(Array(group.people.prefix(2)))
            if !Task.isCancelled { preview = result }
        }
    }
}

struct FollowingRemovalDetail: View {
    @Environment(\.theme) private var theme
    @EnvironmentObject private var la: LoggedInAccount
    let owner: String
    let eventIDs: [String]
    @Binding var navPath: NBNavigationPath
    @State private var people: [RemovalProfile]?
    @State private var group: FollowingRemovalGroup?
    @State private var failed = false
    @State private var readFailed = false

    var body: some View {
        Group {
            if la.pubkey != owner {
                Text("Switch back to the original account to view this list.")
            } else if let people {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        if let group {
                            RefollowAllButton(group: group, account: la.account)
                        }
                        ForEach(people) { person in
                            HStack(spacing: 10) {
                                Button {
                                    navPath.append(ContactPath(key: person.id, navigationTitle: person.name))
                                } label: {
                                    HStack {
                                        PFP(pubkey: person.id, pictureUrl: person.picture, size: 40)
                                        VStack(alignment: .leading, spacing: 3) {
                                            if let name = person.name { Text(name).font(.headline).lineLimit(1) }
                                            Text(person.shortKey).font(.caption).foregroundColor(theme.secondary)
                                        }
                                        Spacer(minLength: 0)
                                    }.contentShape(Rectangle())
                                }.buttonStyle(.plain)
                                FollowButton(pubkey: person.id, forAccountPubkey: owner)
                            }.padding(.horizontal, 16).padding(.vertical, 10)
                            Divider()
                        }
                    }
                }
            } else if failed {
                Text("This list is unavailable.")
            } else { ProgressView() }
        }
        .navigationTitle("Removed from Following")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: la.pubkey) {
            guard la.pubkey == owner else { people = nil; return }
            failed = false
            let container = DataProvider.shared().container
            do {
                guard let group = try await Self.load(owner, eventIDs, in: container) else { failed = true; return }
                let result = await RemovalProfile.load(group.people)
                guard !Task.isCancelled, la.pubkey == owner else { return }
                self.group = group
                people = result
                if !group.unread.isEmpty {
                    do { try await FollowingNoticeID.markRead(group.unread, in: container) }
                    catch { readFailed = true }
                }
            } catch { if !Task.isCancelled { failed = true } }
        }
        .alert("Couldn’t mark this notification as read", isPresented: $readFailed) {
            Button("OK", role: .cancel) {}
        }
    }

    nonisolated private static func load(_ owner: String, _ ids: [String], in container: NSPersistentContainer) async throws -> FollowingRemovalGroup? {
        let notices = try await FollowingRemovalReceipt.notices(owner: owner, in: container)
        return try FollowingRemovalGroup.detail(owner: owner, eventIDs: ids, notices: notices)
    }
}

private struct RefollowAllButton: View {
    let group: FollowingRemovalGroup
    @ObservedObject var account: CloudAccount
    @State private var confirmation: Set<String>?
    @State private var changed = false

    var body: some View {
        let missing = group.missing(from: FollowingStore.Snapshot(account))
        if !missing.isEmpty, account.isFullAccount {
            Button("Refollow all") { confirmation = missing }
                .buttonStyle(.borderedProminent)
                .padding()
                .alert("Refollow all?", isPresented: Binding(get: { confirmation != nil },
                    set: { if !$0 { confirmation = nil } }), presenting: confirmation) { selected in
                    Button("Refollow all") {
                        if !FollowingGuardian.shared.followingStore.refollow(group, confirmed: selected, on: account) {
                            changed = true
                        }
                    }
                    Button("Cancel", role: .cancel) {}
                } message: { selected in
                    if selected.count == 1 { Text("You’ll publicly follow 1 person.") }
                    else { Text("You’ll publicly follow \(selected.count) people.") }
                }
                .alert("Couldn’t refollow", isPresented: $changed) {
                    Button("OK", role: .cancel) {}
                } message: { Text("Check your current follows and try again when your list is ready.") }
        }
    }
}
