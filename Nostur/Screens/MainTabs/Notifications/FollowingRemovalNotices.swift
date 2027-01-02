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

    func allows(_ selected: Set<String>, individual: Bool, from snapshot: FollowingStore.Snapshot) -> Bool {
        let eligible = missing(from: snapshot)
        return individual ? selected.count == 1 && selected.isSubset(of: eligible)
                          : !selected.isEmpty && selected == eligible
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
    let handle: String?
    var label: String { name ?? handle ?? String(npub(id).prefix(12)) + "…" }

    static func load(_ keys: [String]) async -> [Self] {
        let context = DataProvider.shared().container.newBackgroundContext()
        return await context.perform {
            let contacts = Contact.fetchByPubkeys(keys, context: context)
            let lookup = Dictionary(contacts.map { ($0.pubkey, $0) }, uniquingKeysWith: { first, _ in first })
            return keys.map { key in
                let contact = lookup[key]
                let name = contact?.anyName
                return Self(id: key, name: name == contact?.authorKey || name?.isEmpty == true ? nil : name,
                            picture: contact?.pictureUrl, handle: contact?.nip05veried == true ? contact?.nip05 : nil)
            }
        }
    }
}

struct FollowingRemovalCard: View {
    @Environment(\.theme) private var theme
    let group: FollowingRemovalGroup
    @Binding var navPath: NBNavigationPath
    @State private var preview = [RemovalProfile]()

    @EnvironmentObject private var la: LoggedInAccount

    private func acknowledge() {
        guard !group.unread.isEmpty else { return }
        Task { @MainActor in
            try? await FollowingNoticeID.markRead(group.unread, in: DataProvider.shared().container)
        }
    }

    var body: some View {
        if group.owner == la.pubkey, let first = group.people.first {
            let single = group.people.count == 1
            HStack(alignment: .top, spacing: 10) {
                if single {
                    Button {
                        navPath.append(ContactPath(key: first, navigationTitle: preview.first?.name))
                        acknowledge()
                    } label: {
                        PFP(pubkey: first, pictureUrl: preview.first?.picture, size: 44)
                    }.buttonStyle(.plain)
                    .accessibilityLabel("View profile")
                }
                VStack(alignment: .leading, spacing: 8) {
                    Button {
                        if single {
                            navPath.append(ContactPath(key: first, navigationTitle: preview.first?.name))
                            acknowledge()
                        } else {
                            navPath.append(ViewPath.FollowingRemovals(owner: group.owner, eventIDs: group.eventIDs))
                        }
                    } label: {
                        HStack(alignment: .top, spacing: 10) {
                            if !single {
                                HStack(spacing: -12) {
                                    ForEach(group.people.prefix(3), id: \.self) { key in
                                        PFP(pubkey: key, pictureUrl: preview.first { $0.id == key }?.picture, size: 32)
                                            .overlay(Circle().stroke(theme.listBackground, lineWidth: 2))
                                    }
                                }.accessibilityHidden(true)
                            }
                            VStack(alignment: .leading, spacing: 4) {
                                if single {
                                    Text("You unfollowed \(Text(preview.first?.label ?? String(npub(first).prefix(12)) + "…").bold())")
                                } else {
                                    Text("You unfollowed \(group.people.count) people").fontWeight(.semibold)
                                    Text(preview.map(\.label).formatted(.list(type: .and)))
                                        .font(.subheadline).foregroundColor(theme.secondary)
                                }
                            }.multilineTextAlignment(.leading)
                            Spacer(minLength: 0)
                            HStack(spacing: 5) {
                                if !group.unread.isEmpty {
                                    Circle().fill(theme.accent).frame(width: 7, height: 7).accessibilityLabel("Unread")
                                }
                                Ago(group.date).font(.caption).foregroundColor(theme.secondary)
                            }.fixedSize()
                        }.foregroundColor(theme.primary).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                    if single {
                        RefollowAction(group: group, key: first, account: la.account, inline: true, acknowledge: acknowledge)
                    }
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 12)
            .background(theme.listBackground)
            .task(id: group.people) {
                preview = []
                let result = await RemovalProfile.load(group.people)
                if !Task.isCancelled { preview = result }
            }
        }
    }
}

private struct RefollowAction: View {
    let group: FollowingRemovalGroup
    let key: String
    @ObservedObject var account: CloudAccount
    var inline = false
    var acknowledge: () -> Void = {}
    @ObservedObject private var guardian = FollowingGuardian.shared
    @Environment(\.theme) private var theme
    @State private var failed = false

    @State private var submitting = false

    var body: some View {
        let snapshot = account.displayedFollows
        if snapshot.key == group.owner, !snapshot.silent.contains(key), account.isFullAccount {
            if snapshot.people.contains(key) {
                Label(inline ? LocalizedStringKey("Following again") : LocalizedStringKey("Following"), systemImage: "checkmark")
                    .font(.subheadline).foregroundColor(theme.secondary)
            } else {
                Button(failed ? "Retry refollow" : "Refollow") {
                    submitting = true
                    Task { @MainActor in
                        let accepted = await guardian.requestRefollow(group, selected: [key], on: account, individual: true)
                        submitting = false
                        failed = !accepted
                        if accepted { acknowledge() }
                    }
                }
                .disabled(submitting)
                .buttonStyle(.borderedProminent).buttonBorderShape(.capsule).tint(theme.primary)
                .foregroundColor(theme.listBackground)
                .font(.subheadline.weight(.semibold))
                .accessibilityHint("Publicly follow this person again")
            }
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

    var body: some View {
        Group {
            if la.pubkey != owner {
                Text("Switch back to the original account to view this list.")
            } else if let people {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(people) { person in
                            HStack(spacing: 10) {
                                Button {
                                    navPath.append(ContactPath(key: person.id, navigationTitle: person.name))
                                } label: {
                                    HStack {
                                        PFP(pubkey: person.id, pictureUrl: person.picture, size: 40)
                                        VStack(alignment: .leading, spacing: 3) {
                                            Text(person.label).font(.headline).lineLimit(1)
                                            if let handle = person.handle, handle != person.label {
                                                Text(handle).font(.caption).foregroundColor(theme.secondary).lineLimit(1)
                                            }
                                        }
                                        Spacer(minLength: 0)
                                    }.contentShape(Rectangle())
                                }.buttonStyle(.plain)
                                if let group {
                                    RefollowAction(group: group, key: person.id, account: la.account)
                                }
                            }.padding(.horizontal, 16).padding(.vertical, 10)
                            Divider().padding(.leading, 66)
                        }
                        if let group, group.people.count > 1 {
                            RefollowAllButton(group: group, account: la.account)
                        }
                    }
                }
            } else if failed {
                Text("This list is unavailable.")
            } else { ProgressView() }
        }
        .navigationTitle("Unfollowed")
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
                    try? await FollowingNoticeID.markRead(group.unread, in: container)
                }
            } catch { if !Task.isCancelled { failed = true } }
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
    @State private var submitting = false

    var body: some View {
        let missing = group.missing(from: account.displayedFollows)
        if !missing.isEmpty, account.isFullAccount {
            Button(changed ? "Retry refollow all" : "Refollow all") { confirmation = missing }
                .disabled(submitting)
                .buttonStyle(.borderedProminent)
                .padding()
                .alert("Refollow all?", isPresented: Binding(get: { confirmation != nil },
                    set: { if !$0 { confirmation = nil } }), presenting: confirmation) { selected in
                    Button("Refollow all") {
                        submitting = true
                        Task { @MainActor in
                            let accepted = await FollowingGuardian.shared.requestRefollow(group, selected: selected, on: account, individual: false)
                            changed = !accepted
                            submitting = false
                        }
                    }
                    Button("Cancel", role: .cancel) {}
                } message: { selected in
                    if selected.count == 1 { Text("You’ll publicly follow 1 person.") }
                    else { Text("You’ll publicly follow \(selected.count) people.") }
                }
        }
    }
}

// The proposal belongs to this account and these exact edits. Closing the
// sheet leaves the accepted list alone. Reopening always shows the latest diff.
struct FollowingChangeNotice: View {
    let owner: String
    @Environment(\.theme) private var theme
    @ObservedObject private var guardian = FollowingGuardian.shared
    @EnvironmentObject private var la: LoggedInAccount
    @State private var shown: FollowingRecoveryHistory.Reconciliation?
    @ObservedObject private var store = FollowingGuardian.shared.followingStore

    var body: some View {
        if let notice = guardian.wipeNotices[owner] {
            FollowingWipeNotice(owner: owner, notice: notice)
        } else if let review = store.reviews[owner], !store.resolvingReview(owner) {
            FollowingWipeNotice(owner: owner, notice: .init(kind: .ignored, people: review.pubkeys.sorted(), unread: guardian.unreadWipe.contains(owner)))
                .onAppear {
                    guard let account = AccountsState.shared.loggedInAccount?.account,
                          account.publicKey == owner else { return }
                    guardian.applyOrdinaryRemoval(on: account)
                    guardian.announceWipeIfNeeded(on: account)
                }
        }
        if let retry = guardian.signingRetries[owner] {
            HStack {
                Text("Your follows are saved here but haven’t been published.")
                Button("Retry") {
                    guardian.signingRetries[owner] = nil
                    retry()
                }
            }.padding()
        }
        if let proposal = guardian.changeReviews[owner] {
            Button { shown = proposal } label: {
                HStack(spacing: 12) {
                    Image(systemName: "person.2").foregroundColor(theme.accent)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Your devices have different follows").foregroundColor(theme.primary)
                        Text("Review changes").font(.subheadline).foregroundColor(theme.accent)
                    }
                    Spacer()
                }
                .multilineTextAlignment(.leading)
                .padding().background(theme.listBackground).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .sheet(item: $shown) { selected in
                FollowingChangeReview(changes: selected.differences) {
                    shown = nil
                    guard let account = AccountsState.shared.loggedInAccount?.account,
                          account.publicKey == owner,
                          guardian.followingStore.acceptChanges(selected, on: account)
                    else { guardian.needsFollowRefresh.insert(owner); return }
                }
            }
        }
    }
}

private struct FollowingWipeNotice: View {
    let owner: String
    let notice: FollowingGuardian.WipeNotice
    @Environment(\.theme) private var theme
    @EnvironmentObject private var la: LoggedInAccount
    @ObservedObject private var guardian = FollowingGuardian.shared
    @State private var preview = [RemovalProfile]()
    @State private var shown = false

    var body: some View {
        Button {
            shown = true
            guardian.markWipeRead(owner)
            if var current = guardian.wipeNotices[owner] {
                current.unread = false
                guardian.wipeNotices[owner] = current
            }
        } label: {
            HStack(alignment: .top, spacing: 10) {
                HStack(spacing: -12) {
                    ForEach(notice.people.prefix(3), id: \.self) { key in
                        PFP(pubkey: key, pictureUrl: preview.first { $0.id == key }?.picture, size: 32)
                            .overlay(Circle().stroke(theme.listBackground, lineWidth: 2))
                    }
                }.accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).fontWeight(.semibold)
                    if !preview.isEmpty {
                        Text(preview.map(\.label).formatted(.list(type: .and)))
                            .font(.subheadline).foregroundColor(theme.secondary)
                    }
                }.multilineTextAlignment(.leading)
                Spacer(minLength: 0)
                if notice.unread || guardian.unreadWipe.contains(owner) {
                    Circle().fill(theme.accent).frame(width: 7, height: 7).accessibilityLabel("Unread")
                }
            }
            .foregroundColor(theme.primary)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding().background(theme.listBackground)
        .task(id: notice.people) {
            preview = await RemovalProfile.load(Array(notice.people.prefix(3)))
        }
        .sheet(isPresented: $shown) {
            FollowingWipeReview(owner: owner, notice: guardian.wipeNotices[owner] ?? notice)
                .environmentObject(la)
        }
    }

    private var title: String {
        switch notice.kind {
        case .restored: "\(notice.people.count) follows restored"
        case .accepted, .ignored: "\(notice.people.count) people removed from your follow list"
        }
    }
}

private struct FollowingWipeReview: View {
    let owner: String
    let notice: FollowingGuardian.WipeNotice
    @Environment(\.dismiss) private var dismiss
    @Environment(\.theme) private var theme
    @EnvironmentObject private var la: LoggedInAccount
    @State private var people: [RemovalProfile]?
    @State private var confirmingUnfollowAll = false

    var body: some View {
        NavigationView {
            Group {
                if la.pubkey != owner {
                    Text("Switch back to the original account to view this list.")
                } else if let people {
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            if notice.kind != .restored {
                                Button("Refollow all") {
                                    FollowingGuardian.shared.refollowIgnoredWipe(on: la.account)
                                    dismiss()
                                }
                                .buttonStyle(.borderedProminent)
                                .padding()
                            }
                            ForEach(people) { person in
                                HStack(spacing: 10) {
                                    PFP(pubkey: person.id, pictureUrl: person.picture, size: 40)
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(person.label).font(.headline).lineLimit(1)
                                        if let handle = person.handle, handle != person.label {
                                            Text(handle).font(.caption).foregroundColor(theme.secondary).lineLimit(1)
                                        }
                                    }
                                    Spacer(minLength: 0)
                                    if notice.kind == .restored {
                                        FollowButton(pubkey: person.id)
                                    }
                                }
                                .padding(.horizontal, 16)
                                .padding(.vertical, 10)
                                Divider().padding(.leading, 66)
                            }
                            if notice.kind == .restored {
                                Button("Unfollow all", role: .destructive) { confirmingUnfollowAll = true }
                                    .padding()
                            }
                        }
                    }
                } else { ProgressView() }
            }
            .background(theme.listBackground)
            .navigationTitle(notice.kind == .restored ? "Restored" : "Unfollowed")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }
                        .accessibilityLabel("Close")
                }
            }
            .alert("Unfollow all?", isPresented: $confirmingUnfollowAll) {
                Button("Unfollow all", role: .destructive) {
                    FollowingGuardian.shared.unfollowRestored(Set(notice.people), on: la.account)
                    dismiss()
                }
                Button("Cancel", role: .cancel) {}
            }
        }
        .navigationViewStyle(.stack)
        .task(id: notice.people) {
            let loaded = await RemovalProfile.load(notice.people)
            if !Task.isCancelled { people = loaded }
        }
    }
}

struct FollowingLatestChangesNotice: View {
    let owner: String
    @Environment(\.theme) private var theme
    @EnvironmentObject private var la: LoggedInAccount
    @ObservedObject private var store = FollowingGuardian.shared.followingStore
    @State private var preview = [RemovalProfile]()
    @State private var shown: FollowingStore.AppliedFollowChanges?

    var body: some View {
        if let changes = store.appliedChanges[owner], !changes.added.isEmpty || !changes.removed.isEmpty {
            Button { shown = changes } label: {
                HStack(alignment: .top, spacing: 10) {
                    HStack(spacing: -12) {
                        ForEach(changes.people.prefix(3), id: \.self) { key in
                            PFP(pubkey: key, pictureUrl: preview.first { $0.id == key }?.picture, size: 32)
                                .overlay(Circle().stroke(theme.listBackground, lineWidth: 2))
                        }
                    }.accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        title(changes)
                        if !preview.isEmpty {
                            Text(preview.map(\.label).formatted(.list(type: .and)))
                                .font(.subheadline).foregroundColor(theme.secondary)
                        }
                    }.multilineTextAlignment(.leading)
                    Spacer(minLength: 0)
                    Ago(changes.date).font(.caption).foregroundColor(theme.secondary)
                }
                .foregroundColor(theme.primary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 12).padding(.vertical, 12)
            .background(theme.listBackground)
            .task(id: changes.people) {
                preview = await RemovalProfile.load(changes.people)
            }
            .sheet(item: $shown) { selected in
                FollowingAppliedChanges(owner: owner, changes: selected)
                    .environmentObject(la)
            }
        }
    }

    @ViewBuilder
    private func title(_ changes: FollowingStore.AppliedFollowChanges) -> some View {
        if changes.added.isEmpty, !changes.removed.isEmpty {
            if changes.removed.count == 1 {
                Text("You unfollowed \(Text(preview.first?.label ?? "1 person").bold())")
            } else {
                Text("You unfollowed \(changes.removed.count) people").fontWeight(.semibold)
            }
        } else if changes.removed.isEmpty, !changes.added.isEmpty {
            if changes.added.count == 1 {
                Text("You followed \(Text(preview.first?.label ?? "1 person").bold())")
            } else {
                Text("You followed \(changes.added.count) people").fontWeight(.semibold)
            }
        } else {
            Text("Following was updated").fontWeight(.semibold)
        }
    }
}

extension FollowingStore.AppliedFollowChanges: Identifiable {
    var id: String { people.joined(separator: ",") }
}

private struct FollowingAppliedChanges: View {
    let owner: String
    let changes: FollowingStore.AppliedFollowChanges
    @Environment(\.dismiss) private var dismiss
    @Environment(\.theme) private var theme
    @EnvironmentObject private var la: LoggedInAccount
    @State private var people: [RemovalProfile]?

    var body: some View {
        NavigationView {
            Group {
                if la.pubkey != owner {
                    Text("Switch back to the original account to view this list.")
                } else if let people {
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(people) { person in
                                HStack(spacing: 10) {
                                    PFP(pubkey: person.id, pictureUrl: person.picture, size: 40)
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(person.label).font(.headline).lineLimit(1)
                                        if let handle = person.handle, handle != person.label {
                                            Text(handle).font(.caption).foregroundColor(theme.secondary).lineLimit(1)
                                        }
                                    }
                                    Spacer(minLength: 0)
                                    FollowButton(pubkey: person.id)
                                }
                                .padding(.horizontal, 16)
                                .padding(.vertical, 10)
                                Divider().padding(.leading, 66)
                            }
                        }
                    }
                } else { ProgressView() }
            }
            .background(theme.listBackground)
            .navigationTitle("Review changes")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }
                        .accessibilityLabel("Close")
                }
            }
        }
        .navigationViewStyle(.stack)
        .task(id: changes.people) {
            let loaded = await RemovalProfile.load(changes.people)
            if !Task.isCancelled { people = loaded }
        }
    }
}

private struct FollowingChangeReview: View {
    let changes: FollowingRecoveryHistory.Edits
    let apply: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var people: [RemovalProfile]?

    var body: some View {
        NavigationView {
            List {
                if let people {
                    section("Follow", people: people.filter { changes.added.contains($0.id) }, tags: changes.followedTags)
                    section("Unfollow", people: people.filter { changes.removed.contains($0.id) }, tags: changes.unfollowedTags)
                    Button("Apply changes", action: apply)
                        .frame(maxWidth: .infinity)
                        .buttonStyle(.borderedProminent)
                } else { ProgressView() }
            }
            .navigationTitle("Review changes")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }
                        .accessibilityLabel("Close")
                }
            }
        }
        .navigationViewStyle(.stack)
        .task(id: changes.added.union(changes.removed)) {
            let loaded = await RemovalProfile.load(changes.added.union(changes.removed).sorted())
            if !Task.isCancelled { people = loaded }
        }
    }

    @ViewBuilder
    private func section(_ title: LocalizedStringKey, people: [RemovalProfile], tags: Set<String>) -> some View {
        if !people.isEmpty || !tags.isEmpty {
            Section(header: Text(title)) {
                ForEach(people) { person in
                    HStack {
                        PFP(pubkey: person.id, pictureUrl: person.picture, size: 36)
                        Text(person.label)
                    }
                }
                ForEach(tags.sorted(), id: \.self) { tag in Text(verbatim: "#" + tag) }
            }
        }
    }
}
