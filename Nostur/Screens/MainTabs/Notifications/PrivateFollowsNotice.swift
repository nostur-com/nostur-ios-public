import CoreData
import NavigationBackport
import SwiftUI

/// Stable across devices. Acknowledgements are separate from recovery data
/// so later updates to a receipt cannot accidentally make it unread.
struct FollowingNoticeID: Hashable, Sendable {
    let owner: String
    let value: String

    static func privateFollows(owner: String) -> Self {
        Self(owner: owner, value: "private-follows-v1")
    }

    private var readPredicate: NSPredicate {
        NSPredicate(format: "accountPubkey_ == %@ AND type_ == %@ AND value_ == %@",
                    owner, CloudTask.CloudTaskType.followingNoticeRead.rawValue, value)
    }

    var migrationPredicate: NSPredicate {
        NSCompoundPredicate(orPredicateWithSubpredicates: [
            readPredicate,
            NSPredicate(format: "accountPubkey_ == %@ AND type_ == %@", owner,
                        CloudTask.CloudTaskType.silentFollowsCopied.rawValue)
        ])
    }

    /// Any read marker wins, including one imported before the receipt.
    /// Wait for reconciliation if different receipts disagree on the count.
    func unreadReceipt(_ tasks: some Sequence<CloudTask>) -> String? {
        var receipt: String?
        for task in tasks where task.accountPubkey_ == owner && !task.isDeleted {
            if task.type == .followingNoticeRead && task.value == value { return nil }
            guard task.type == .silentFollowsCopied else { continue }
            if let receipt, receipt != task.value { return nil }
            receipt = task.value
        }
        return receipt
    }

    func markRead(in container: NSPersistentContainer) async throws {
        try await Self.markRead([self], in: container)
    }

    static func markRead(_ notices: [Self], in container: NSPersistentContainer) async throws {
        guard let owner = notices.first?.owner, notices.allSatisfy({ $0.owner == owner }) else {
            throw FollowingMigration.Failure.wrongAccount
        }
        let values = Set(notices.map(\.value))
        let context = container.newBackgroundContext()
        try await context.perform {
            let request = CloudTask.fetchRequest()
            request.predicate = NSPredicate(format: "accountPubkey_ == %@ AND type_ == %@ AND value_ IN %@",
                owner, CloudTask.CloudTaskType.followingNoticeRead.rawValue, Array(values))
            let existing = try context.fetch(request).map(\.value)
            for value in values.subtracting(existing) {
                let task = NSEntityDescription.insertNewObject(forEntityName: "CloudTask", into: context) as! CloudTask
                task.accountPubkey_ = owner
                task.type = .followingNoticeRead
                task.value = value
                task.createdAt = Date()
            }
            if context.hasChanges { try context.save() }
        }
    }
}

/// Resolve the current feed independently at both ends of navigation.
/// Names, pin state and managed object IDs can change during sync.
struct PrivateFollowsLookup: DynamicProperty {
    let owner: String
    @EnvironmentObject private var la: LoggedInAccount
    @AppStorage("activeAccountPublicKey") private var activeOwner = ""
    @FetchRequest private var feeds: FetchedResults<CloudFeed>

    init(owner: String) {
        self.owner = owner
        _feeds = FetchRequest(sortDescriptors: [], predicate: NSPredicate(
            format: "id == %@", CloudFeed.silentFollowsID(owner: owner) as NSUUID))
    }

    var feed: CloudFeed? {
        guard owner == activeOwner, owner == la.account.publicKey else { return nil }
        return Self.resolve(feeds, owner: owner)
    }

    static func resolve(_ feeds: some Collection<CloudFeed>, owner: String) -> CloudFeed? {
        guard feeds.count == 1, let feed = feeds.first, !feed.isDeleted,
              feed.id == CloudFeed.silentFollowsID(owner: owner), feed.isVisible(to: owner) else { return nil }
        return feed
    }
}

struct PrivateFollowsDestination: View {
    private var lookup: PrivateFollowsLookup

    init(owner: String) {
        lookup = PrivateFollowsLookup(owner: owner)
    }

    var body: some View {
        if let feed = lookup.feed {
            CloudFeedColumn(feed: feed)
                .id(feed.objectID)
                .navigationTitle(feed.name_)
        } else {
            Text("This private list is unavailable.")
                .foregroundColor(.secondary)
        }
    }
}

struct PrivateFollowsNotice: View {
    @Environment(\.theme) private var theme
    @Binding private var navPath: NBNavigationPath
    @FetchRequest private var tasks: FetchedResults<CloudTask>
    private let notice: FollowingNoticeID
    private var lookup: PrivateFollowsLookup
    @State private var validated: (value: String, count: Int)?
    @State private var saving = false
    @State private var saveFailed = false

    init(owner: String, navPath: Binding<NBNavigationPath>) {
        let notice = FollowingNoticeID.privateFollows(owner: owner)
        self.notice = notice
        self._navPath = navPath
        lookup = PrivateFollowsLookup(owner: owner)
        _tasks = FetchRequest(sortDescriptors: [], predicate: notice.migrationPredicate)
    }

    var body: some View {
        let receipt = notice.unreadReceipt(tasks)
        VStack(spacing: 0) {
            if let validated, validated.value == receipt, let feed = lookup.feed {
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: "lock.fill")
                        .foregroundColor(theme.accent)
                    VStack(alignment: .leading, spacing: 6) {
                        if validated.count == 1 {
                            Text("Your silent follow moved to “\(feed.name_)”. Your public follows haven’t changed.")
                        } else {
                            Text("Your \(validated.count) silent follows moved to “\(feed.name_)”. Your public follows haven’t changed.")
                        }
                        Button("View list") { acknowledge(open: true) }
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(theme.accent)
                    }
                    .font(.footnote)
                    .foregroundColor(theme.primary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Button { acknowledge(open: false) } label: {
                        Image(systemName: "xmark")
                            .foregroundColor(theme.secondary)
                            .frame(width: 32, height: 32)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("Dismiss migration notification")
                }
                .buttonStyle(.plain)
                .disabled(saving)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(theme.secondaryBackground)
            }
        }
        .task(id: receipt) {
            guard let receipt, let count = await SilentFollowMigration.copiedCount(value: receipt, owner: notice.owner),
                  !Task.isCancelled else { return }
            validated = (receipt, count)
        }
        .alert("Couldn’t mark this notification as read", isPresented: $saveFailed) {
            Button("OK", role: .cancel) {}
        }
    }

    private func acknowledge(open: Bool) {
        guard !saving, lookup.feed != nil, let validated, validated.value == notice.unreadReceipt(tasks) else { return }
        saving = true
        if open { navPath.append(ViewPath.PrivateFollows(owner: notice.owner)) }
        Task { @MainActor in
            defer { saving = false }
            do { try await notice.markRead(in: DataProvider.shared().container) }
            catch { saveFailed = true }
        }
    }
}
