import Foundation
import SwiftUI
import Combine
import NostrEssentials
import CoreData

enum YearReviewRecentProfiles {
    static let storageKey = "year-review-recent-profiles"
    static let displayLimit = 3
    private static let storageLimit = 12

    static func pubkeys(defaults: UserDefaults = .standard) -> [String] {
        defaults.stringArray(forKey: storageKey) ?? []
    }

    /// Most recent first. Profiles already listed under Your accounts are omitted.
    static func visible(stored: [String], accountPubkeys: Set<String>, limit: Int = displayLimit) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for pubkey in stored {
            guard !pubkey.isEmpty, !accountPubkeys.contains(pubkey), seen.insert(pubkey).inserted else { continue }
            result.append(pubkey)
            if result.count == limit { break }
        }
        return result
    }

    static func remember(_ pubkey: String, defaults: UserDefaults = .standard) {
        let pubkey = pubkey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pubkey.isEmpty else { return }
        var stored = pubkeys(defaults: defaults).filter { $0 != pubkey }
        stored.insert(pubkey, at: 0)
        if stored.count > storageLimit { stored.removeLast(stored.count - storageLimit) }
        defaults.set(stored, forKey: storageKey)
    }
}

struct YearReviewPreferences: Codable, Equatable {
    var cardSelectionVersion: Int? = 6
    var relayDefaultsVersion: Int? = 1
    let cards: Set<YearReviewCard>
    let hiddenPeople: Set<String>
    let shareFormat: YearReviewShareFormat
    let selectedRelays: Set<String>
    let relays: [YearReviewCollection.RelayDataSnapshot]
    var relayAuthOverrides: [String: Bool]? = nil
    var includeRestrictedContent: Bool? = nil

    var selectedCards: Set<YearReviewCard> {
        if (cardSelectionVersion ?? 0) < 2 { return YearReviewCard.defaultSelection }
        var selected = cards
        if (cardSelectionVersion ?? 0) < 3 { selected.insert(.polls) }
        if (cardSelectionVersion ?? 0) < 4 { selected.formUnion([.returningThread, .newConversations]) }
        if (cardSelectionVersion ?? 0) < 5 { selected.formUnion([.articles, .recipes]) }
        return selected
    }

    static func applyingAuth(to relays: [RelayData], configured: [RelayData], overrides: [String: Bool]) -> [RelayData] {
        var defaults: [String: Bool] = [:]
        for relay in configured { defaults[normalizeRelayUrl(relay.url)] = relay.auth }
        return relays.map { relay in
            var value = relay
            let url = normalizeRelayUrl(relay.url)
            value.auth = overrides[url] ?? defaults[url] ?? relay.auth
            return value
        }
    }

    func save(owner: String, defaults: UserDefaults = .standard) {
        guard let data = try? JSONEncoder().encode(self) else { return }
        defaults.set(data, forKey: "year-review-preferences-" + owner)
    }

    static func load(owner: String, defaults: UserDefaults = .standard) -> Self? {
        guard let data = defaults.data(forKey: "year-review-preferences-" + owner) else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }
}

extension YearReviewPreferences {
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        cardSelectionVersion = try values.decodeIfPresent(Int.self, forKey: .cardSelectionVersion)
        relayDefaultsVersion = try values.decodeIfPresent(Int.self, forKey: .relayDefaultsVersion)
        // Ignore retired card IDs without losing the rest of the saved preferences.
        let storedCards = try values.decode([String].self, forKey: .cards)
        var decodedCards = Set(storedCards.compactMap(YearReviewCard.init(rawValue:)))
        if storedCards.contains("writing") { decodedCards.formUnion([.articles, .recipes]) }
        if storedCards.contains("mostZapValue") { decodedCards.insert(.mostZapped) }
        cards = decodedCards
        hiddenPeople = try values.decode(Set<String>.self, forKey: .hiddenPeople)
        shareFormat = try values.decode(YearReviewShareFormat.self, forKey: .shareFormat)
        selectedRelays = try values.decode(Set<String>.self, forKey: .selectedRelays)
        relays = try values.decode([YearReviewCollection.RelayDataSnapshot].self, forKey: .relays)
        relayAuthOverrides = try values.decodeIfPresent([String: Bool].self, forKey: .relayAuthOverrides)
        includeRestrictedContent = try values.decodeIfPresent(Bool.self, forKey: .includeRestrictedContent)
    }
}

@available(iOS 16.0, *)
@MainActor
final class YearReviewModel: ObservableObject {
    static let shared = YearReviewModel()

    enum Stage: Equatable {
        case ready, local, posts, interactions, references, parents, zaps, analyzing, paused, finished
        enum Phase: Int, CaseIterable, Identifiable {
            case history = 1, gaps, highlights
            var id: Int { rawValue }
            var title: LocalizedStringKey {
                switch self {
                case .history: "History"
                case .gaps: "Fill gaps"
                case .highlights: "Highlights"
                }
            }
        }
        var phase: Phase {
            switch self {
            case .ready, .local, .posts, .interactions, .paused: .history
            case .references, .parents: .gaps
            case .zaps, .analyzing, .finished: .highlights
            }
        }
        var detail: LocalizedStringKey {
            switch self {
            case .ready, .paused: "Your saved progress is ready to continue."
            case .local: "Starting with history already saved on this device."
            case .posts: "Collecting your posts, month by month."
            case .interactions: "Collecting conversations, reactions, reposts and zaps."
            case .references: "Finding replies, reactions, reposts, quotes and zaps linked directly to your posts."
            case .parents: "Loading missing posts so replies can be matched to the right people."
            case .zaps: "Checking zap receipts before counting lightning totals."
            case .analyzing: "Choosing your standout posts and people."
            case .finished: "Your highlights are ready to share."
            }
        }
        var label: LocalizedStringKey {
            switch self {
            case .ready: "Ready to gather your year"
            case .local: "Saving your existing history…"
            case .posts: "Gathering your posts…"
            case .interactions: "Gathering replies and support…"
            case .references: "Finding missed interactions…"
            case .parents: "Filling in conversations…"
            case .zaps: "Adding up zaps…"
            case .analyzing: "Finding your highlights…"
            case .paused: "History collection paused"
            case .finished: "Your preview is ready"
            }
        }
    }

    @Published var year = YearReviewPeriod.defaultYear()
    @Published var relays: [RelayData] = []
    @Published var selectedRelays: Set<String> = [] { didSet { savePreferences() } }
    @Published var enabledCards = YearReviewCard.defaultSelection { didSet { savePreferences() } }
    @Published var hiddenPeople: Set<String> = [] { didSet { savePreferences() } }
    @Published var selectedShareFormat = YearReviewShareFormat.report { didSet { savePreferences() } }
    @Published var relayAuthOverrides: [String: Bool] = [:]
    @Published var includeRestrictedContent = false {
        didSet {
            guard oldValue != includeRestrictedContent else { return }
            savePreferences()
            guard !restoringPreferences else { return }
            detailTask?.cancel()
            reactionRefresh?.cancel()
            invalidatePreview()
            loadSavedReportIfNeeded()
        }
    }
    private var restoringPreferences = false

    private func savePreferences() {
        guard !owner.isEmpty, !restoringPreferences else { return }
        YearReviewPreferences(cards: enabledCards, hiddenPeople: hiddenPeople,
            shareFormat: selectedShareFormat, selectedRelays: selectedRelays,
            relays: relays.map { .init(url: $0.url, auth: $0.auth) }, relayAuthOverrides: relayAuthOverrides,
            includeRestrictedContent: includeRestrictedContent).save(owner: owner)
    }
    @Published var postPreviews: [String: YearReviewPostPreview] = [:]
    @Published var report: YearReviewReport?
    @Published var collection: YearReviewCollection?
    @Published var reportCollection: YearReviewReportCoverage?
    @Published var activities: [String: YearReviewActivity] = [:]
    var activeActivities: [YearReviewActivity] { activities.values.sorted { $0.work.relay < $1.work.relay } }
    var activity: YearReviewActivity? { activeActivities.first }
    var calendarActivity: [YearReviewWork] {
        let scanningMonths = isRunning && (stage == .posts || stage == .interactions)
        return collection?.calendarActivity(active: activeActivities.map(\.work), scanningMonths: scanningMonths) ?? []
    }
    @Published var lastResponse: (received: Int, added: Int)?
    @Published private(set) var newlySavedDuringDownload = 0
    @Published var stage: Stage = .ready
    @Published var zapStatus: LocalizedStringKey?
    var savedReportProgressLabel: LocalizedStringKey {
        switch stage {
        case .local: "Reading saved history…"
        case .parents: "Piecing together conversations…"
        case .zaps: "Loading saved zap information…"
        case .analyzing: "Finding your highlights…"
        default: "Preparing saved report…"
        }
    }
    var progressLabel: LocalizedStringKey { stage.label }
    @Published var isRunning = false
    @Published private(set) var isConfiguring = false
    @Published var isDownloading = false
    @Published var queuedMonth: Int?
    @Published var lastFetchedDate: Date?
    @Published var archivedCounts = YearReviewArchivedCounts()
    @Published var relayAdditionError: YearReviewRelayAdditionError?
    @Published var errorMessage: String?
    @Published var names: [String: String] = [:]
    @Published var pictures: [String: URL] = [:]
    @Published var ownerName = ""
    @Published var ownerPicture: URL?
    @Published var owner = ""
    @Published var viewer = ""
    private func selectedPeriod(year: Int) -> YearReviewPeriod {
        YearReviewPeriod(year: year)
    }

    var currentPeriod: YearReviewPeriod { collection?.period ?? report?.period ?? selectedPeriod(year: year) }

    private func checkpointKey(_ period: YearReviewPeriod) -> String {
        "collection-\(period.year)" + (period.monthLimit.map { "-\($0)-months-from-\(period.monthStart ?? 1)" } ?? "")
    }
    @Published var exportURL: URL?
    @Published var isExporting = false
    @Published var isDeleting = false

    private var profileTask: Task<Void, Never>?
    private var profileUpdates: AnyCancellable?
    private var reactionUpdates: AnyCancellable?
    private var reactionRefresh: Task<Void, Never>?

    private init() {
        profileUpdates = ViewUpdates.shared.profileUpdates.sink { [weak self] info in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if info.pubkey == self.owner {
                    if let name = info.anyName { self.ownerName = name }
                    if let picture = info.pfpUrl { self.ownerPicture = picture }
                }
                guard self.report != nil, self.names[info.pubkey] != nil else { return }
                if let name = info.anyName { self.names[info.pubkey] = name }
                if let picture = info.pfpUrl { self.pictures[info.pubkey] = picture }
            }
        }
        reactionUpdates = ViewUpdates.shared.eventStatChanged
            .receive(on: RunLoop.main)
            .filter { [weak self] change in change.likes != nil && change.id == self?.report?.mostReacted?.id }
            .debounce(for: .milliseconds(300), scheduler: RunLoop.main)
            .sink { [weak self] _ in self?.refreshMostLovedCount() }
    }

    private var livePacing = YearReviewRelayPacing()
    private var archive: YearReviewArchive?
    private var task: Task<Void, Never>?
    private var detailTask: Task<Void, Never>?
    private var ownerProvider: YearReviewZapProvider?
    private var trusted: Set<String> = []
    private var generation = UUID()
    private var previewRevision = 0
    private var savedReportNeedsRefresh = false

    var selectedHistorySources: [RelayData] {
        Array(relays.filter { selectedRelays.contains($0.url) }.prefix(20))
    }

    private static let publicHistoryRelays = [
        "wss://relay.damus.io",
        "wss://relay.primal.net",
        "wss://nos.lol",
        "wss://relay.ditto.pub"
    ]

    private var publicHistoryRelaysToAdd: [String] {
        let availableSlots = max(0, 20 - selectedRelays.count)
        return Array(Self.publicHistoryRelays.filter {
            !selectedRelays.contains($0) && !DisabledRelaysStore.isDisabled($0)
        }.prefix(availableSlots))
    }

    var canAddPublicHistoryRelays: Bool {
        !isRunning && !isConfiguring && !isDeleting && !publicHistoryRelaysToAdd.isEmpty
    }

    func addPublicHistoryRelays() {
        guard canAddPublicHistoryRelays else { return }
        let urls = publicHistoryRelaysToAdd
        for url in urls where !relays.contains(where: { $0.url == url }) {
            relays.append(.new(url: url, read: true))
        }
        refreshHistoryRelayAuth()
        selectedRelays.formUnion(urls)
        relayAdditionError = nil
    }

    var hasNewHistorySources: Bool {
        hasNewHistorySources(in: nil)
    }

    func hasNewHistorySources(in month: Int?) -> Bool {
        guard let collection, collection.period.year == year else { return false }
        return collection.hasNewRelaySources(Set(selectedHistorySources.map(\.url)), month: month)
    }

    var canResume: Bool {
        collection?.period.year == year
            && (hasNewHistorySources || collection?.phase != .finished || !(collection?.failed.isEmpty ?? true))
    }

    func configure(account: LoggedInAccount, contact: Contact? = nil, reportAccount: CloudAccount? = nil, loadSaved: Bool = true) async {
        // Snapshot managed values on the main actor before any suspension.
        let cloudAccount = account.account
        let selectedViewer = cloudAccount.publicKey
        let profileAccount = reportAccount ?? cloudAccount
        let selectedOwner = contact?.pubkey ?? profileAccount.publicKey
        let selectedName = contact?.anyName ?? profileAccount.anyName
        let selectedPicture = contact?.pictureUrl ?? (contact == nil ? profileAccount.pictureUrl : nil)
        let selectedTrust = contact.map { Set($0.followingPubkeys) } ?? profileAccount.followingPubkeys
        let advertisedRelays = profileAccount.accountRelays.map { RelayData.new(url: $0.url, read: true) }
        let isOtherProfile = contact != nil
        let selectedProvider = YearReviewZapProvider(pubkey: selectedOwner, keys: [],
            lud16: contact?.lud16 ?? (contact == nil ? profileAccount.lud16 : nil),
            lud06: contact?.lud06 ?? (contact == nil ? profileAccount.lud06 : nil))
        guard isConfiguring || owner != selectedOwner || viewer != selectedViewer else {
            refreshHistoryRelayAuth()
            return
        }
        let previousTask = task
        generation = UUID()
        let token = generation
        isConfiguring = true
        restoringPreferences = true
        defer {
            if generation == token {
                restoringPreferences = false
                isConfiguring = false
            }
        }
        pause()
        profileTask?.cancel()
        await previousTask?.value
        guard generation == token else { return }
        isRunning = false
        isDownloading = false
        queuedMonth = nil
        task = nil
        archive = nil
        owner = selectedOwner
        viewer = selectedViewer
        ownerName = selectedName
        ownerPicture = selectedPicture
        trusted = selectedTrust
        ownerProvider = selectedProvider
        report = nil
        savedReportNeedsRefresh = false
        collection = nil
        reportCollection = nil
        archivedCounts = YearReviewArchivedCounts()
        errorMessage = nil
        isDeleting = false
        isExporting = false
        exportURL = nil
        stage = .ready
        activities.removeAll()
        lastResponse = nil
        newlySavedDuringDownload = 0
        await HistoryArchiveSync.shared.start()
        let selectedArchive = await YearReviewArchives.shared.archive(owner: selectedOwner)
        guard generation == token else { return }
        archive = selectedArchive

        let configured = CloudRelay.fetchAll().map { $0.toStruct() }
        var advertised = advertisedRelays
        if isOtherProfile {
            let selectedPubkey = owner
            let context = DataProvider.shared().newTaskContext()
            let cachedProfileLists = await context.perform { () -> (follows: Set<String>?, relays: [RelayData]) in
                var follows: Set<String>?
                var relays: [RelayData] = []
                for kind in [3, 10002] {
                    let request = Event.fetchRequest()
                    request.predicate = NSPredicate(format: "pubkey == %@ AND kind == %d AND otherId == nil", selectedPubkey, kind)
                    request.sortDescriptors = [NSSortDescriptor(key: "created_at", ascending: false)]
                    request.fetchLimit = 1
                    guard let event = (try? context.fetch(request))?.first else { continue }
                    if kind == 3 { follows = Set(event.fastTags.filter { $0.0 == "p" }.map { $0.1 }) }
                    else { relays = event.fastTags.filter { $0.0 == "r" }.map { .new(url: $0.1, read: true) } }
                }
                return (follows, relays)
            }
            guard generation == token else { return }
            if let follows = cachedProfileLists.follows { trusted = follows }
            advertised = cachedProfileLists.relays + advertised
        }
        let reportTrust = await YearReviewLocalSeed.expandedTrust(owner: selectedOwner, follows: trusted,
            context: DataProvider.shared().newTaskContext())
        guard generation == token else { return }
        trusted = reportTrust
        var choices: [String: RelayData] = [:]
        for relay in advertised + configured where relay.read || relay.write {
            guard !relay.excludedPubkeys.contains(owner), !DisabledRelaysStore.isDisabled(relay.url) else { continue }
            guard let validated = ScannedProfile.relayHints([relay.url], limit: 1).first else { continue }
            var value = relay
            value.url = validated
            value.read = true
            choices[validated] = value
        }
        if choices.isEmpty {
            for url in ["wss://nos.lol", "wss://relay.damus.io", "wss://relay.primal.net"] where !DisabledRelaysStore.isDisabled(url) {
                choices[url] = .new(url: url, read: true)
            }
        }
        relays = choices.values.sorted { $0.url < $1.url }
        let receiveRelays = Set(configured.filter { $0.read }.compactMap { relay -> String? in
            guard !relay.excludedPubkeys.contains(owner), !DisabledRelaysStore.isDisabled(relay.url),
                  let url = ScannedProfile.relayHints([relay.url], limit: 1).first,
                  choices[url] != nil else { return nil }
            return url
        })
        selectedRelays = Set(relays.prefix(3).map(\.url)).union(receiveRelays)
        let preferences = YearReviewPreferences.load(owner: owner)
        relayAuthOverrides = preferences?.relayAuthOverrides ?? [:]
        includeRestrictedContent = preferences?.includeRestrictedContent ?? false
        enabledCards = preferences?.selectedCards ?? YearReviewCard.defaultSelection
        hiddenPeople = preferences?.hiddenPeople ?? []
        selectedShareFormat = preferences?.shareFormat ?? .report
        if let preferences {
            for relay in preferences.relays where !relays.contains(where: { $0.url == relay.url }) {
                relays.append(relay.relayData)
            }
            selectedRelays = preferences.selectedRelays.filter { !DisabledRelaysStore.isDisabled($0) }
            if preferences.relayDefaultsVersion == nil { selectedRelays.formUnion(receiveRelays) }
        } else {
            selectedRelays.formUnion(receiveRelays)
        }
        do {
            if let archive {
                try await restoreSavedReport(archive: archive, period: selectedPeriod(year: year), token: token)
                let saved = try await archive.load(YearReviewCollection.self, key: checkpointKey(selectedPeriod(year: year)))
                guard generation == token else { return }
                if saved?.schemaVersion == YearReviewCollection.currentSchemaVersion, saved?.owner == owner {
                    collection = saved
                    if let saved {
                        for relay in saved.relays where !relays.contains(where: { $0.url == relay.url }) {
                            relays.append(relay.relayData)
                        }
                        if preferences == nil { selectedRelays = Set(saved.relays.map(\.url)).union(receiveRelays) }
                    }
                }
            }
        } catch { if generation == token { errorMessage = error.localizedDescription } }
        guard generation == token else { return }
        refreshHistoryRelayAuth()
        isConfiguring = false
        if loadSaved, !Task.isCancelled { loadSavedReportIfNeeded() }
    }

    func loadSavedReportIfNeeded() {
        guard report == nil || savedReportNeedsRefresh, !isRunning, !owner.isEmpty else { return }
        start(download: false)
    }

    func addRelay(_ value: String) -> Bool {
        do {
            let url = try YearReviewRelayAdditionError.validate(value, selected: selectedRelays,
                disabled: DisabledRelaysStore.isDisabled)
            if !relays.contains(where: { $0.url == url }) { relays.append(.new(url: url, read: true)) }
            selectedRelays.insert(url)
            relayAdditionError = nil
            return true
        } catch {
            relayAdditionError = error as? YearReviewRelayAdditionError ?? .invalidURL
            return false
        }
    }

    func setHistoryRelayAuth(_ url: String, enabled: Bool) {
        guard !isRunning, let index = relays.firstIndex(where: { $0.url == url }) else { return }
        relayAuthOverrides[normalizeRelayUrl(url)] = enabled
        relays[index].auth = enabled
        savePreferences()
    }

    func refreshHistoryRelayAuth() {
        guard !isRunning, !relays.isEmpty else { return }
        relays = YearReviewPreferences.applyingAuth(to: relays,
            configured: CloudRelay.fetchAll().map { $0.toStruct() }, overrides: relayAuthOverrides)
    }

    func resetHistoryRelayAuth() {
        guard !isRunning else { return }
        relayAuthOverrides = [:]
        // Report-only sources have no app default: reset those to off too.
        relays = relays.map { relay in
            var value = relay
            value.auth = false
            return value
        }
        refreshHistoryRelayAuth()
        savePreferences()
    }

    private func recordArchived(_ result: YearReviewImportResult) {
        archivedCounts.fromYou += result.addedFromYou
        archivedCounts.fromOthers += result.addedFromOthers
    }

    func fetchMonth(_ month: Int, refresh: Bool = false) {
        if isRunning {
            if isDownloading && !refresh { queuedMonth = month }
            return
        }
        start(download: true, resume: true, month: month, refreshMonth: refresh)
    }

    func start(download: Bool, resume: Bool = false, month: Int? = nil, refreshMonth: Bool = false) {
        refreshHistoryRelayAuth()
        guard !isConfiguring, !isRunning, !isDeleting, let archive, !owner.isEmpty else { return }
        if download && selectedRelays.isEmpty {
            errorMessage = String(localized: "Choose at least one relay, or preview your saved history.")
            return
        }
        profileTask?.cancel()
        isRunning = true
        isDownloading = download
        stage = .local
        queuedMonth = nil
        activities.removeAll()
        lastResponse = nil
        newlySavedDuringDownload = 0
        errorMessage = nil
        // Keep the previous report and its coverage together until the replacement is ready.
        exportURL = nil
        let token = generation
        let owner = owner
        let includeRestricted = includeRestrictedContent
        let previous = resume ? collection : nil
        if download && !resume {
            collection = nil
        }
        let fetchDate = Date.now
        let startingPeriod = (resume || !download ? collection?.period : nil) ?? selectedPeriod(year: year)
        let sources = selectedHistorySources
        task = Task { [self] in
            defer {
                if generation == token { isRunning = false; isDownloading = false; queuedMonth = nil; activities.removeAll(); task = nil }
            }
            do {
                stage = .local
                let trust = await reportTrust()
                try Task.checkCancellation()
                guard generation == token else { return }
                var period = startingPeriod
                var preparedCollection: YearReviewCollection?
                if download {
                    // Report trust is evaluated separately from the resumable relay requests.
                    var job = previous ?? YearReviewCollection(owner: owner, period: period, relays: sources, trusted: [])
                    let scope = month ?? job.monthScope
                    let retryFailed = scope == nil && resume && job.pending.isEmpty
                    job.reconcileRelays(sources, month: scope, now: fetchDate)
                    if let month { job.prepareMonth(month, refresh: refreshMonth, now: fetchDate) }
                    if retryFailed && !job.failed.isEmpty {
                        let retryCategories = Set(job.failed.map(\.category))
                        job.pending.append(contentsOf: job.failed)
                        job.failed = []
                        job.sourceFailures = nil
                        // Newly recovered posts can reveal new target IDs and parents.
                        if job.pending.contains(where: { YearReviewCollection.isPrimary($0.category) }) { job.phase = .primary }
                        else if !retryCategories.isDisjoint(with: [.references, .quoteReferences, .addressReferences]) { job.phase = .references }
                        else { job.phase = .parents }
                    }
                    period = job.period
                    preparedCollection = job
                }
                var savedZapKeys: [String: Set<String>] = [:]
                if !download {
                    let revision = previewRevision
                    savedZapKeys = try await savedZapProviderKeys(archive: archive)
                    let cached = try await archive.savedReport(key: "report-\(checkpointKey(period))",
                        period: period, trusted: trust, blocked: CloudBlocked.blockedPubkeys(),
                        zapperKeys: savedZapKeys,
                        restoringSavedSelection: collection == nil, includeRestricted: includeRestricted)
                    try Task.checkCancellation()
                    guard generation == token else { return }
                    if let cached, previewRevision == revision,
                       cached.snapshot.blocked == CloudBlocked.blockedPubkeys() {
                        let saved = cached.snapshot
                        displaySavedReport(saved)
                        if cached.isCurrent {
                            savedReportNeedsRefresh = false
                            stage = .finished
                            prepareHighlightedDetails(report: saved.report, archive: archive)
                            return
                        }
                    }
                }
                let counts = try await archive.archivedCounts()
                try Task.checkCancellation()
                guard generation == token else { return }
                archivedCounts = counts
                lastFetchedDate = try await archive.load(Date.self, key: "last-fetched-\(period.year)")
                let context = DataProvider.shared().newTaskContext()
                var offset = 0
                var invalidSeedEvents = 0
                while offset < YearReviewArchive.maximumEvents {
                    try Task.checkCancellation()
                    let batch = try await YearReviewLocalSeed.batch(owner: owner, period: period, offset: offset, context: context)
                    if batch.fetchedCount == 0 { break }
                    try await archive.recordLocalDeletions(batch.deletedIds)
                    let result: YearReviewImportResult
                    do {
                        result = try await archive.ingest(batch.events, source: "local-cache")
                    } catch YearReviewError.archiveLimit {
                        if download { throw YearReviewError.archiveLimit }
                        errorMessage = YearReviewError.archiveLimit.localizedDescription
                        break // Existing archived events remain previewable.
                    }
                    recordArchived(result)
                    invalidSeedEvents += result.invalid
                    offset += batch.fetchedCount
                    if batch.fetchedCount < 200 { break }
                }
                var pollCursor = ""
                while true {
                    try Task.checkCancellation()
                    let page = await PollArchive.shared.historyPage(owner: owner, after: pollCursor)
                    guard let last = page.last else { break }
                    pollCursor = last.id
                    recordArchived(try await archive.ingest(page, source: "poll-archive"))
                }
                if var job = preparedCollection {
                    try await recoverConnectedHistoryRelays(&job, archive: archive)
                    job.invalidEvents += invalidSeedEvents
                    try await collect(&job, archive: archive)
                    stage = .parents
                    collection = job
                    period = job.period
                    let fetchedAt = Date.now
                    lastFetchedDate = fetchedAt
                    try await archive.save(fetchedAt, key: "last-fetched-\(period.year)")
                }
                try Task.checkCancellation()
                // Local parent resolution also makes saved-history-only previews useful.
                if !download { stage = .parents }
                let inventory = try await archive.inventory(owner: owner, period: period)
                for ids in Array(inventory.missingParentIds.filter { YearReviewEvent.isHex($0, length: 64) }.prefix(20_000)).chunks(of: 128) {
                    try Task.checkCancellation()
                    let parents = try await YearReviewLocalSeed.parents(ids: ids, context: context)
                    try await archive.recordLocalDeletions(parents.deletedIds)
                    do {
                        let result = try await archive.ingest(parents.events, source: "local-cache")
                        recordArchived(result)
                    } catch YearReviewError.archiveLimit {
                        if download { throw YearReviewError.archiveLimit }
                        errorMessage = YearReviewError.archiveLimit.localizedDescription
                        break
                    }
                }
                activities.removeAll()
                stage = .zaps
                let zapperKeys: [String: Set<String>]
                if download {
                    _ = try await resolveZapProviders(archive: archive, period: period, sources: sources, context: context)
                    zapperKeys = try await savedZapProviderKeys(archive: archive)
                } else {
                    zapperKeys = savedZapKeys
                }
                stage = .analyzing
                let revision = previewRevision
                let ownPosts = try await archive.inventory(owner: owner, period: period).ownPostIds
                try await seedCachedPostReactions(ids: ownPosts, archive: archive)
                try await seedCachedPollVotes(ids: ownPosts, archive: archive)
                let blocked = CloudBlocked.blockedPubkeys()
                let archiveRevision = try await archive.reportRevision()
                let report = try await archive.report(owner: owner, period: period, trusted: trust,
                                                     blocked: blocked, zapperKeys: zapperKeys, includeRestricted: includeRestricted)
                try Task.checkCancellation()
                guard generation == token else { return }
                guard previewRevision == revision else { stage = .paused; return }
                let previews = try await loadPostPreviews(report: report, archive: archive)
                let refreshedCounts = try await archive.archivedCounts()
                try Task.checkCancellation()
                guard generation == token, previewRevision == revision else { return }
                postPreviews = previews
                self.report = report
                reportCollection = collection.map(YearReviewReportCoverage.init)
                savedReportNeedsRefresh = false
                archivedCounts = refreshedCounts
                let people = report.people
                loadReportPeople(people)
                stage = .finished
                prepareHighlightedDetails(report: report, archive: archive)
                let saved = YearReviewSavedReport(version: YearReviewSavedReport.currentVersion,
                    owner: owner, revision: archiveRevision, report: report, previews: previews,
                    names: names, pictures: pictures, collection: reportCollection, counts: archivedCounts,
                    lastFetchedDate: lastFetchedDate, trusted: trust, blocked: blocked, zapperKeys: zapperKeys,
                    includeRestrictedContent: includeRestricted)
                // A derived cache failure must not discard a successfully prepared report.
                try? await archive.save(saved, key: "report-\(checkpointKey(period))")
                if download, generation == token, previewRevision == revision { resolveMissingProfiles(people: people) }
            } catch is CancellationError {
                if generation == token { stage = .paused }
            } catch {
                if generation == token { errorMessage = error.localizedDescription; stage = .paused }
            }
        }
    }

    private func savedZapProviderKeys(archive: YearReviewArchive) async throws -> [String: Set<String>] {
        var keys = try await archive.load([String: Set<String>].self, key: "zap-providers") ?? [:]
        let shared = await YearReviewZapProviderCache.shared.snapshot()
        for (recipient, signers) in shared.keys { keys[recipient, default: []].formUnion(signers) }
        return keys
    }

    private func reportTrust() async -> Set<String> {
        let profileTrust = trusted
        return await Task.detached(priority: .utility) {
            profileTrust.union(WebOfTrust.shared.explicitMembershipSnapshot())
        }.value
    }

    private func restoreSavedReport(archive: YearReviewArchive, period: YearReviewPeriod, token: UUID) async throws {
        let revision = previewRevision
        let trust = await reportTrust()
        let keys = try await savedZapProviderKeys(archive: archive)
        let cached = try await archive.savedReport(key: "report-\(checkpointKey(period))",
            period: period, trusted: trust, blocked: CloudBlocked.blockedPubkeys(),
            zapperKeys: keys, restoringSavedSelection: true, includeRestricted: includeRestrictedContent)
        guard !Task.isCancelled, generation == token, year == period.year, previewRevision == revision,
              let cached, cached.snapshot.blocked == CloudBlocked.blockedPubkeys() else { return }
        displaySavedReport(cached.snapshot)
        savedReportNeedsRefresh = !cached.isCurrent
        stage = .finished
        if cached.isCurrent { prepareHighlightedDetails(report: cached.snapshot.report, archive: archive) }
        // Compact older snapshots after publishing the report. The resumable
        // request queue remains in its separate collection checkpoint.
        try? await archive.save(cached.snapshot, key: "report-\(checkpointKey(period))")
    }

    private func displaySavedReport(_ saved: YearReviewSavedReport) {
        postPreviews = saved.previews
        report = saved.report
        reportCollection = saved.collection
        archivedCounts = saved.counts
        lastFetchedDate = saved.lastFetchedDate
        loadReportPeople(saved.report.people, fallbackNames: saved.names, fallbackPictures: saved.pictures)
    }

    private func loadReportPeople(_ people: Set<String>, fallbackNames: [String: String] = [:],
                                  fallbackPictures: [String: URL] = [:]) {
        var names: [String: String] = [:]
        var pictures: [String: URL] = [:]
        for pubkey in people {
            let contact = Contact.fetchByPubkey(pubkey, context: Nostur.context())
            names[pubkey] = contact?.anyName ?? fallbackNames[pubkey] ?? String(npub(pubkey).prefix(16)) + "…"
            pictures[pubkey] = contact?.pictureUrl ?? fallbackPictures[pubkey]
        }
        self.names = names
        self.pictures = pictures
    }

    // Metadata goes through the normal importer and profile cache, independently of analysis.
    private func resolveMissingProfiles(people: Set<String>) {
        let missing = people.filter { key in
            guard let contact = Contact.fetchByPubkey(key, context: Nostur.context()) else { return true }
            return contact.metadata_created_at == 0 || contact.pictureUrl == nil
                || (contact.name ?? "").isEmpty && (contact.display_name ?? "").isEmpty
        }
        guard !missing.isEmpty else { return }
        let owner = owner
        let sources = Array(relays.filter { selectedRelays.contains($0.url) && (collection?.pacing?.delay(for: $0.url) ?? 0) <= 3 }.prefix(3))
        profileTask = Task {
            for relay in sources {
                let limit = await YearReviewRelayLimits.shared.pageSize(for: relay.url)
                guard limit > 0 else { continue }
                for authors in Array(missing).sorted().chunks(of: min(64, limit)) {
                    guard !Task.isCancelled, AccountsState.shared.activeAccountPublicKey == viewer else { return }
                    do { try await Task.sleep(for: .seconds(2.2)) } catch { return }
                    let id = "review-profiles-" + UUID().uuidString
                    let destinations: Set<RelayData> = [relay]
                    nxReq(Filters(authors: Set(authors), kinds: [0], limit: authors.count),
                        subscriptionId: id, relays: destinations, accountPubkey: owner)
                    try? await Task.sleep(for: .seconds(6))
                    req(ClientMessage.close(subscriptionId: id), relays: destinations, accountPubkey: owner)
                }
            }
        }
    }

    private func resolveZapProviders(archive: YearReviewArchive, period: YearReviewPeriod,
                                     sources: [RelayData], context: NSManagedObjectContext) async throws -> [String: Set<String>] {
        let signers = try await archive.zapSigners(period: period, relevantTo: owner, blocked: CloudBlocked.blockedPubkeys(),
            includeRestricted: includeRestrictedContent)
        let recipients = Set(signers.keys)
        zapStatus = "Preparing zap totals…"
        defer { zapStatus = nil }
        guard !recipients.isEmpty else { return [:] }
        let shared = await YearReviewZapProviderCache.shared.snapshot()
        var keys = try await archive.load([String: Set<String>].self, key: "zap-providers") ?? [:]
        for recipient in recipients { keys[recipient, default: []].formUnion(shared.keys[recipient, default: []]) }
        let contacts: [YearReviewZapProvider] = try await context.perform {
            let query = Contact.fetchRequest()
            query.predicate = NSPredicate(format: "pubkey IN %@", Array(recipients))
            return try context.fetch(query).map { YearReviewZapProvider(pubkey: $0.pubkey, keys: $0.zapperPubkeys, lud16: $0.lud16, lud06: $0.lud06) }
        }
        var providers = try await archive.load([String: YearReviewZapProvider].self, key: "zap-provider-profiles") ?? [:]
        var checks = try await archive.load([String: YearReviewZapProviderCheck].self, key: "zap-provider-checks") ?? [:]
        for recipient in recipients {
            if let profile = shared.profiles[recipient] { providers[recipient] = profile }
            if let check = shared.checks[recipient], check.checkedAt > (checks[recipient]?.checkedAt ?? .distantPast) { checks[recipient] = check }
        }
        for contact in contacts {
            if contact.endpoint == nil, let cached = providers[contact.pubkey] {
                providers[contact.pubkey] = YearReviewZapProvider(pubkey: contact.pubkey,
                    keys: contact.keys.union(cached.keys), lud16: cached.lud16, lud06: cached.lud06)
            } else { providers[contact.pubkey] = contact }
        }
        if let ownerProvider, providers[owner]?.endpoint == nil, ownerProvider.endpoint != nil {
            providers[owner] = YearReviewZapProvider(pubkey: owner, keys: providers[owner]?.keys ?? [],
                lud16: ownerProvider.lud16, lud06: ownerProvider.lud06)
        }
        var unknown = recipients.filter {
            providers[$0]?.endpoint == nil
                && !signers[$0, default: []].isSubset(of: keys[$0, default: []].union(providers[$0]?.keys ?? []))
                && (checks[$0]?.shouldRetry(endpoint: nil, signers: signers[$0, default: []]) ?? true)
        }
        if !unknown.isEmpty { zapStatus = "Checking missing zap providers…" }
        for relay in sources.prefix(3) where !unknown.isEmpty && (collection?.pacing?.delay(for: relay.url) ?? 0) <= 3 {
            let limit = await YearReviewRelayLimits.shared.pageSize(for: relay.url)
            guard limit > 0 else { continue }
            for authors in Array(unknown).sorted().chunks(of: min(64, limit)) {
                try Task.checkCancellation()
                try await Task.sleep(for: .seconds(2.2))
                guard let page = try? await YearReviewRelayInbox.request(relay: relay,
                    filter: ["authors": authors, "kinds": [0], "limit": authors.count]) else { break }
                let discovered = await YearReviewZapProvider.from(events: page.events, authors: Set(authors))
                try Task.checkCancellation()
                for provider in discovered {
                    providers[provider.pubkey] = provider
                    unknown.remove(provider.pubkey)
                }
            }
        }
        try await archive.save(providers, key: "zap-provider-profiles")
        for recipient in recipients { keys[recipient, default: []].formUnion(providers[recipient]?.keys ?? []) }
        try await archive.save(keys, key: "zap-providers")
        try? await YearReviewZapProviderCache.shared.remember(keys: keys, profiles: providers, checks: checks)
        let missing = recipients.sorted().filter { recipient in
            guard providers[recipient]?.endpoint != nil else { return false }
            return !signers[recipient, default: []].isSubset(of: keys[recipient, default: []])
                && (checks[recipient]?.shouldRetry(endpoint: providers[recipient]?.endpoint?.absoluteString, signers: signers[recipient, default: []]) ?? true)
        }
        for (index, recipient) in missing.enumerated() {
            try Task.checkCancellation()
            zapStatus = "Checking missing zap providers: \(index + 1) of \(missing.count)…"
            guard let provider = providers[recipient] else { continue }
            let resolved = await provider.resolve()
            keys[recipient, default: []].formUnion(resolved)
            let check = YearReviewZapProviderCheck(checkedAt: .now, endpoint: provider.endpoint?.absoluteString, signers: signers[recipient, default: []])
            try? await YearReviewZapProviderCache.shared.remember(keys: [recipient: keys[recipient, default: []]], profiles: [recipient: provider], checks: [:])
            try await archive.save(keys, key: "zap-providers")
            // Keep successful keys on cancellation, without treating a cancelled
            // request as an unresolved provider that must cool down for a day.
            try Task.checkCancellation()
            checks[recipient] = check
            try? await YearReviewZapProviderCache.shared.remember(keys: [:], profiles: [:], checks: [recipient: check])
            try await archive.save(checks, key: "zap-provider-checks")
            if index + 1 < missing.count { try await Task.sleep(for: .seconds(1)) }
        }
        // Cache unsuccessful profile discovery too, without inventing authorization.
        for recipient in recipients where providers[recipient]?.endpoint == nil {
            if checks[recipient]?.shouldRetry(endpoint: nil, signers: signers[recipient, default: []]) ?? true {
                checks[recipient] = .init(checkedAt: .now, endpoint: nil, signers: signers[recipient, default: []])
            }
        }
        try await archive.save(checks, key: "zap-provider-checks")
        try? await YearReviewZapProviderCache.shared.remember(keys: keys, profiles: providers, checks: checks)
        try await archive.save(keys, key: "zap-providers")
        return keys
    }

    func recoverConnectedHistoryRelays(_ job: inout YearReviewCollection, archive: YearReviewArchive,
                                      pool: ConnectionPool = .shared) async throws {
        var pacing = job.pacing ?? YearReviewRelayPacing()
        if let stored = try await archive.load(YearReviewRelayPacing.self, key: "relay-pacing") { pacing.merge(stored) }
        let previous = pacing
        for relay in job.relays where pacing.delay(for: relay.url) > 3
            && pacing.canRecoverConnection(relay.url, legacyFailures: job.sourceFailures ?? []) {
            let connection = try await pool.existingHistoryConnection(for: relay.relayData, connectedOnly: true)
            try Task.checkCancellation()
            if connection != nil { pacing.recoveredConnection(relay.url) }
        }
        job.pacing = pacing
        if pacing != previous { try await archive.savePacing(pacing) }
    }

    private func collect(_ job: inout YearReviewCollection, archive: YearReviewArchive) async throws {
        var requestsThisRun = 0
        var priorityMonth = job.monthScope
        var timedPhase = job.phase
        var phaseStartedAt = Date.now
        let timeLimitMessage = String(localized: "Your month scans are saved. Some extra checks remain; resume later to improve the report.")
        job.issues.removeAll { $0 == timeLimitMessage }
        var unavailableThisRun = Set<String>()
        var failuresThisRun: [String: YearReviewSourceFailure] = [:]
        if let previous = try await archive.load(YearReviewRelayPacing.self, key: "relay-pacing") {
            var pacing = job.pacing ?? YearReviewRelayPacing()
            pacing.merge(previous)
            job.pacing = pacing
        }
        livePacing = job.pacing ?? YearReviewRelayPacing()
        try await archive.save(job, key: checkpointKey(job.period))
        collection = job
        while true {
            try Task.checkCancellation()
            if let month = queuedMonth {
                queuedMonth = nil
                let wasScoped = job.monthScope != nil
                let now = Date.now
                job.reconcileRelays(job.relays.map(\.relayData), month: month, now: now)
                job.prepareMonth(month, now: now)
                if !wasScoped { job.monthScope = nil }
                priorityMonth = month
            }
            if let month = priorityMonth {
                if job.pending.contains(where: { job.belongsToMonth($0, month: month) }) { job.prioritizeMonth(month) }
                else { priorityMonth = nil }
            }
            if let month = job.monthScope {
                if !job.pending.contains(where: { job.belongsToMonth($0, month: month) }) {
                    job.monthScope = nil
                    try await archive.save(job, key: checkpointKey(job.period))
                    return // Other months and extra checks stay saved for later.
                }
                job.prioritizeMonth(month)
            }
            if job.phase == .primary, !job.pending.isEmpty,
               !job.pending.contains(where: { YearReviewCollection.isPrimary($0.category) }) {
                job.phase = job.pending.contains(where: { [.references, .quoteReferences, .addressReferences].contains($0.category) }) ? .references : .parents
            }
            if job.pending.isEmpty {
                switch job.phase {
                case .primary:
                    stage = .references
                    let inventory = try await archive.inventory(owner: job.owner, period: job.period)
                    job.phase = .references
                    let targets = inventory.ownPostIds // Do not backfill everyone else’s reactions to posts we merely liked.
                    for relay in job.relays {
                        for ids in targets.chunks(of: 64) {
                            for kinds in [Array(YearReviewKinds.content.union(YearReviewKinds.support)).sorted()] {
                                job.pending.append(YearReviewWork(relay: relay.url, category: .references,
                                    since: job.period.start, until: job.period.end - 1, ids: ids, kinds: kinds))
                            }
                            job.pending.append(YearReviewWork(relay: relay.url, category: .quoteReferences,
                                since: job.period.start, until: job.period.end - 1, ids: ids))
                        }
                        for ids in inventory.ownCoordinates.chunks(of: 64) {
                            job.pending.append(YearReviewWork(relay: relay.url, category: .addressReferences,
                                since: job.period.start, until: job.period.end - 1, ids: ids))
                            job.pending.append(YearReviewWork(relay: relay.url, category: .quoteReferences,
                                since: job.period.start, until: job.period.end - 1, ids: ids))
                        }
                    }
                case .references:
                    stage = .parents
                    let inventory = try await archive.inventory(owner: job.owner, period: job.period)
                    let missing = Array(inventory.missingParentIds.prefix(20_000))
                    job.parentsLimited = inventory.missingParentIds.count > 20_000
                    job.phase = .parents
                    for relay in job.relays {
                        for ids in Array(missing.filter { YearReviewEvent.isHex($0, length: 64) }.prefix(20_000)).chunks(of: 64) {
                            job.pending.append(YearReviewWork(relay: relay.url, category: .parents,
                                since: 0, until: job.period.end - 1, ids: ids))
                        }
                        for address in missing.filter({ !YearReviewEvent.isHex($0, length: 64) }).prefix(20_000) {
                            job.pending.append(YearReviewWork(relay: relay.url, category: .parents,
                                since: 0, until: job.period.end - 1, ids: [address]))
                        }
                    }
                case .parents: job.phase = .finished
                case .finished:
                    try await archive.save(job, key: checkpointKey(job.period))
                    collection = job
                    return
                }
                try await archive.save(job, key: checkpointKey(job.period))
                collection = job
                continue
            }
            if timedPhase != job.phase {
                timedPhase = job.phase
                phaseStartedAt = .now
            }
            if !YearReviewCollection.canContinueSupplementaryWork(phase: job.phase, startedAt: phaseStartedAt) {
                job.recordIssue(timeLimitMessage)
                try await archive.save(job, key: checkpointKey(job.period))
                collection = job
                return // Show saved results; remaining extra checks stay resumable.
            }
            // Bound one foreground session; Resume continues the durable work list.
            guard requestsThisRun < 1_200 else {
                try await archive.save(job, key: checkpointKey(job.period))
                collection = job
                job.recordIssue(String(localized: "Your history is saved. Resume to continue gathering the remaining sources."))
                try await archive.save(job, key: checkpointKey(job.period))
                collection = job
                return // Produce a useful partial report instead of discarding the preview.
            }
            guard AccountsState.shared.activeAccountPublicKey == viewer else { throw CancellationError() }
            let cooled = job.pending.filter { (job.pacing ?? YearReviewRelayPacing()).delay(for: $0.relay) > 3 }.map(\.relay)
            unavailableThisRun.formUnion(cooled)
            if !cooled.isEmpty { job.recordIssue(String(localized: "A relay is cooling down. Resume later to collect its remaining history.")) }
            for relay in Set(job.pending.filter { unavailableThisRun.contains($0.relay) }.map(\.relay)) {
                let cause = failuresThisRun[relay]
                job.markRelayUnavailable(relay,
                    reason: cause?.reason ?? String(localized: "This relay is cooling down after an earlier failure. Retry later."),
                    trigger: cause?.work)
            }
            if job.pending.isEmpty { continue }
            let batch = Array(job.nextBatch(excluding: unavailableThisRun).prefix(1_200 - requestsThisRun))
            guard !batch.isEmpty else { continue }
            switch batch[0].category {
            case .authored: stage = .posts
            case .incoming, .supportIncoming, .rootIncoming, .outgoing, .outgoingZaps: stage = .interactions
            case .references, .quoteReferences, .addressReferences: stage = .references
            case .parents: stage = .parents
            }
            let batchOwner = job.owner
            let zone = job.period.timeZoneIdentifier
            var prepared: [(YearReviewWork, YearReviewCollection.RelayDataSnapshot)] = []
            for work in batch {
                guard let relay = job.relays.first(where: { $0.url == work.relay }) else { throw YearReviewError.database("relay") }
                activities[work.relay] = YearReviewActivity(work: work, timeZoneIdentifier: zone, step: .pacing)
                prepared.append((work, relay))
            }
            // Work stays pending until each response commits; cancellation can safely resume it.
            try await archive.save(job, key: checkpointKey(job.period))
            try await withThrowingTaskGroup(of: YearReviewFetchResult.self) { group in
                var activeRequests = prepared.count
                for (work, relay) in prepared {
                    let notBefore = (job.pacing ?? YearReviewRelayPacing()).nextRequest[work.relay] ?? .distantPast
                    group.addTask { @MainActor [self] in
                        try await fetchHistory(work: work, relay: relay, owner: batchOwner, zone: zone, notBefore: notBefore, archive: archive)
                    }
                }
                for try await response in group {
                    activeRequests -= 1
                    let work = response.work
                    // Pace from actual dispatch, including time spent discovering relay limits.
                    job.pacing = livePacing
                    switch response.result {
                    case .success(let page):
                        livePacing.succeeded(work.relay)
                        job.pacing = livePacing
                        activities[work.relay]?.received = page.events.count
                        activities[work.relay]?.step = .saving
                        activities[work.relay]?.startedAt = .now
                        let matching = page.events.filter { work.accepts($0, owner: batchOwner) }
                        let result = try await archive.ingest(matching, source: work.relay)
                        lastResponse = (received: page.events.count, added: result.added)
                        if YearReviewCollection.isPrimary(work.category) { newlySavedDuringDownload += result.added }
                        recordArchived(result)
                        job.invalidEvents += result.invalid + page.events.count - matching.count
                        if let index = job.pending.firstIndex(of: work) { job.pending.remove(at: index) }
                        if work.category == .parents {
                            let returned = Set(matching.map(\.id))
                            let remaining = work.ids.filter { YearReviewEvent.isHex($0, length: 64) && !returned.contains($0) }
                            if !matching.isEmpty && !remaining.isEmpty {
                                job.pending.insert(YearReviewWork(relay: work.relay, category: .parents,
                                    since: work.since, until: work.until, ids: remaining), at: 0)
                            }
                        } else if !page.isExhaustive {
                            if page.hasMore || page.events.count >= response.limit {
                                let parts = work.adaptiveSubdivisions(timeZoneIdentifier: zone)
                                if parts.isEmpty {
                                    job.failed.append(work)
                                    job.sourceFailures = job.sourceFailures ?? []
                                    job.sourceFailures?.append(.init(work: work, status: .capped,
                                        reason: String(localized: "The relay capped a one-second history window. Splitting it further cannot safely recover the remaining items."),
                                        trigger: work, received: page.events.count, date: .now))
                                    job.recordIssue(String(localized: "A source capped one timestamp. Some history remains unresolved."))
                                } else { job.pending.insert(contentsOf: parts, at: 0) }
                            } else if !page.events.isEmpty {
                                // A short response is an estimate, not proof against an unadvertised relay cap.
                                job.estimatedResponses += 1
                            }
                        }
                        job.requestsChecked += 1
                        if job.phase == .references { job.referenceQueriesChecked = (job.referenceQueriesChecked ?? 0) + 1 }
                        job.recordMonthlyQuery(work)
                    case .failure(let error):
                        if case YearReviewError.processingTimeout = error { throw error }
                        if case YearReviewError.connectionBusy = error { throw error }
                        let scope: YearReviewRelayPacing.FailureScope
                        if case YearReviewError.relayConnection = error { scope = .connection }
                        else { scope = .request }
                        livePacing.failed(work.relay, scope: scope)
                        job.pacing = livePacing
                        unavailableThisRun.insert(work.relay)
                        let received = activities[work.relay]?.received ?? 0
                        failuresThisRun[work.relay] = .init(work: work, status: .failed,
                            reason: error.localizedDescription, trigger: work, received: received, date: .now)
                        job.markRelayUnavailable(work.relay, reason: error.localizedDescription, trigger: work, received: received)
                        job.recordIssue(String(localized: "One or more relays could not finish. Retry incomplete sources to gather more history."))
                    }
                    requestsThisRun += 1
                    job.recordMonthlyReceived(work, count: activities[work.relay]?.received ?? 0)
                    activities.removeValue(forKey: work.relay)
                    collection = job
                    job.pacing = livePacing
                    try await archive.savePacing(livePacing)
                    try await archive.save(job, key: checkpointKey(job.period))
                    collection = job
                    // Refill this relay immediately, instead of waiting for the slowest peer.
                    if requestsThisRun + activeRequests < 1_200,
                       YearReviewCollection.canContinueSupplementaryWork(phase: job.phase, startedAt: phaseStartedAt),
                       !unavailableThisRun.contains(work.relay),
                       let next = job.nextWork(for: work.relay, inMonthOf: batch[0]),
                       let relay = job.relays.first(where: { $0.url == work.relay }) {
                        let notBefore = (job.pacing ?? YearReviewRelayPacing()).nextRequest[work.relay] ?? .distantPast
                        activities[work.relay] = YearReviewActivity(work: next, timeZoneIdentifier: zone, step: .pacing)
                        activeRequests += 1
                        group.addTask { @MainActor [self] in
                            try await fetchHistory(work: next, relay: relay, owner: batchOwner, zone: zone, notBefore: notBefore, archive: archive)
                        }
                    }
                }
            }
        }
    }

    private func fetchHistory(work: YearReviewWork, relay: YearReviewCollection.RelayDataSnapshot,
                              owner: String, zone: String, notBefore: Date, archive: YearReviewArchive) async throws -> YearReviewFetchResult {
        try Task.checkCancellation()
        activities[work.relay] = YearReviewActivity(work: work, timeZoneIdentifier: zone, step: .pacing)
        let delay = notBefore.timeIntervalSinceNow
        if delay > 0 { try await Task.sleep(for: .seconds(delay)) }
        activities[work.relay]?.step = .relayInfo
        activities[work.relay]?.startedAt = .now
        let limit = await YearReviewRelayLimits.shared.pageSize(for: work.relay)
        try Task.checkCancellation()
        let dispatchedAt = Date.now
        livePacing.started(work.relay, now: dispatchedAt, jitter: 0.5)
        try await archive.savePacing(livePacing)
        try Task.checkCancellation()
        activities[work.relay]?.step = .fetching
        activities[work.relay]?.startedAt = dispatchedAt
        do {
            guard limit > 0 else { throw YearReviewError.relay(String(localized: "This relay does not allow historical queries.")) }
            var filter = work.filter(owner: owner)
            filter["limit"] = limit
            let page = try await YearReviewRelayInbox.request(relay: relay.relayData, filter: filter) { [weak self] count in
                guard self?.activities[work.relay]?.work == work else { return }
                self?.activities[work.relay]?.received = count
            }
            try Task.checkCancellation()
            return YearReviewFetchResult(work: work, limit: limit, dispatchedAt: dispatchedAt, result: .success(page))
        } catch is CancellationError { throw CancellationError() }
        catch { return YearReviewFetchResult(work: work, limit: limit, dispatchedAt: dispatchedAt, result: .failure(error)) }
    }

    private func loadPostPreviews(report: YearReviewReport, archive: YearReviewArchive) async throws -> [String: YearReviewPostPreview] {
        let posts = [report.conversation, report.mostReacted, report.mostZapped, report.polls?.mostVoted, report.returningThread?.post, report.newConversations?.post]
        let publications = (report.articles?.highlights ?? []) + (report.recipes?.highlights ?? [])
        let ids = Set(posts.compactMap { $0?.id } + publications.map(\.id))
        var events: [YearReviewEvent] = []
        for id in ids { if let event = try await archive.event(id: id) { events.append(event) } }
        let snapshots = events
        let context = DataProvider.shared().newTaskContext()
        return try await context.perform {
            defer { context.reset() } // Preview objects never enter the feed database or relation queues.
            return try Dictionary(uniqueKeysWithValues: snapshots.map { snapshot in
                (snapshot.id, try YearReviewPostPreview.build(snapshot: snapshot, context: context))
            })
        }
    }

    /// Promote only the tapped archived post to the normal detail-view cache.
    func postForNavigation(_ post: YearReviewPost) async throws -> NRPost? {
        guard let snapshot = try await archive?.event(id: post.id) else { return nil }
        let context = bg()
        return try await context.perform {
            let event: Event
            if let existing = Event.fetchEvent(id: post.id, context: context) { event = existing }
            else {
                let original = try JSONDecoder().decode(NEvent.self, from: JSONEncoder().encode(snapshot))
                event = Event.saveEvent(event: original, context: context)
                DataProvider.shared().saveToDiskNow(.bgContext)
            }
            return NRPost(event: event, withReplyTo: true)
        }
    }

    private func seedCachedPostReactions(ids: [String], archive: YearReviewArchive) async throws {
        let cache = DataProvider.shared().newTaskContext()
        for targets in ids.chunks(of: 128) {
            var cursor = ""
            while true {
                try Task.checkCancellation()
                let page = try await YearReviewLocalSeed.postReactions(ids: targets, after: cursor, context: cache)
                guard let last = page.lastId, last != cursor else { break }
                cursor = last
                _ = try await archive.ingest(page.events, source: "local-post-reactions")
                try await archive.recordLocalDeletions(page.deletedIds)
                await cache.perform { cache.reset() }
            }
        }
    }

    private func seedCachedPollVotes(ids: [String], archive: YearReviewArchive) async throws {
        let cache = DataProvider.shared().newTaskContext()
        for targets in ids.chunks(of: 128) {
            var cursor = ""
            while true {
                try Task.checkCancellation()
                let page = try await YearReviewLocalSeed.pollVotes(ids: targets, after: cursor, context: cache)
                guard let last = page.lastId, last != cursor else { break }
                cursor = last
                recordArchived(try await archive.ingest(page.events, source: "local-poll-votes"))
                try await archive.recordLocalDeletions(page.deletedIds)
                await cache.perform { cache.reset() }
            }
        }
    }

    private func refreshMostLovedCount() {
        guard let post = report?.mostReacted, let archive else { return }
        reactionRefresh?.cancel()
        let token = generation
        reactionRefresh = Task {
            do {
                try await seedCachedPostReactions(ids: [post.id], archive: archive)
                let count = try await archive.reactionCount(to: post.id, blocked: CloudBlocked.blockedPubkeys(),
                    includeRestricted: includeRestrictedContent)
                guard !Task.isCancelled, generation == token, report?.mostReacted?.id == post.id else { return }
                report?.mostReacted?.reactions = count
            } catch is CancellationError { }
            catch { if generation == token { errorMessage = error.localizedDescription } }
        }
    }

    private func prepareHighlightedDetails(report: YearReviewReport, archive: YearReviewArchive) {
        detailTask?.cancel()
        let posts = enabledCards.compactMap { $0.post(in: report) }.uniqued(on: { $0.id })
        let blocked = AppState.shared.bgAppState.blockedPubkeys
        let token = generation
        detailTask = Task {
            do {
                for post in posts {
                    try Task.checkCancellation()
                    try await YearReviewDetailHydrator.restore(post: post, archive: archive, blocked: blocked, context: bg(),
                        includeRestricted: includeRestrictedContent)
                }
            } catch is CancellationError { }
            catch { if generation == token { errorMessage = error.localizedDescription } }
        }
    }

    /// Runs after navigation; only the selected highlight is copied into the feed cache.
    func loadArchivedDetails(for post: YearReviewPost, displayedPost: NRPost?) async throws {
        guard let archive else { return }
        let blocked = AppState.shared.bgAppState.blockedPubkeys
        try await YearReviewDetailHydrator.restore(post: post, archive: archive, blocked: blocked, context: bg(),
            includeRestricted: includeRestrictedContent)
        displayedPost?.loadGroupedReplies()
        refreshMostLovedCount()
    }

    func pause() { task?.cancel(); detailTask?.cancel(); reactionRefresh?.cancel() }

    func invalidatePreview() {
        profileTask?.cancel()
        previewRevision += 1
        report = nil
        savedReportNeedsRefresh = false
        reportCollection = nil
        if !isRunning { stage = .ready }
    }

    func recordDeletion(_ id: String) {
        invalidatePreview()
        guard let archive else { return }
        let token = generation
        Task {
            do { try await archive.recordLocalDeletions([id]) }
            catch { if generation == token { errorMessage = error.localizedDescription } }
        }
    }

    func selectYear() async {
        guard !isConfiguring, !isRunning, let archive else { return }
        profileTask?.cancel()
        report = nil
        savedReportNeedsRefresh = false
        collection = nil
        lastFetchedDate = nil
        reportCollection = nil
        stage = .ready
        let requestedYear = year
        let token = generation
        do {
            try await restoreSavedReport(archive: archive, period: selectedPeriod(year: requestedYear), token: token)
            let saved = try await archive.load(YearReviewCollection.self, key: checkpointKey(selectedPeriod(year: requestedYear)))
            if generation == token, year == requestedYear, saved?.schemaVersion == YearReviewCollection.currentSchemaVersion { collection = saved }
        } catch { errorMessage = error.localizedDescription }
        guard generation == token, year == requestedYear else { return }
        loadSavedReportIfNeeded()
    }

    func exportArchive() {
        guard let archive, !isExporting, !isDeleting else { return }
        isExporting = true
        errorMessage = nil
        let token = generation
        Task {
            defer { if generation == token { isExporting = false } }
            do {
                let url = try await archive.export()
                if generation == token { exportURL = url }
            } catch { if generation == token { errorMessage = error.localizedDescription } }
        }
    }

    func deleteArchive() {
        let target = owner
        Task {
            do { try await deleteArchive(owner: target) }
            catch { errorMessage = error.localizedDescription }
        }
    }

    func deleteArchive(owner target: String) async throws {
        guard !isDeleting else { return }
        isDeleting = true
        defer { isDeleting = false }
        let token = generation
        if target == owner {
            profileTask?.cancel()
            pause()
            await task?.value
            await detailTask?.value
            await reactionRefresh?.value
        }
        // Finish pending capture first so old queued events cannot immediately
        // recreate an archive that the user just cleared. A failing archive can
        // still be deleted to recover from a corrupt/full store.
        try await YearReviewArchives.shared.clear(owner: target)
        if generation == token, target == owner {
            report = nil; collection = nil; reportCollection = nil
            archivedCounts = YearReviewArchivedCounts(); exportURL = nil; stage = .ready
        }
    }

}

private extension Array {
    func chunks(of count: Int) -> [[Element]] {
        stride(from: 0, to: self.count, by: count).map { Array(self[$0..<Swift.min($0 + count, self.count)]) }
    }
}
