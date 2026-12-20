//
//  DMConversationVM.swift
//  Nostur
//
//  Created by Fabian Lachman on 09/12/2025.
//

import SwiftUI
import CoreData
import NostrEssentials
import Combine

struct PendingFileAttachment {
    let fileURL: URL
    let fileSize: Int64
    let mimeType: String
    let imageDimensions: String?
    let fileName: String?
    let thumbnailImage: UIImage?
    
    var isImage: Bool { mimeType.hasPrefix("image/") }
    
    var fileExtension: String {
        switch mimeType {
        case "image/jpeg": return "JPG"
        case "image/png": return "PNG"
        case "image/gif": return "GIF"
        case "image/webp": return "WEBP"
        case "application/pdf": return "PDF"
        default:
            if let sub = mimeType.split(separator: "/").last {
                return String(sub).uppercased()
            }
            return "FILE"
        }
    }
    
    var formattedFileSize: String {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useKB, .useMB, .useGB]
        formatter.countStyle = .file
        return formatter.string(fromByteCount: fileSize)
    }
}

struct ShownOutgoingDM {
    let messageId: String
    fileprivate let rumorEvent: NostrEssentials.Event
    fileprivate let added: NRChatMessage?
    fileprivate let keys: NostrEssentials.Keys
    fileprivate let expiresAt: Int?
    fileprivate let recipientCount: Int
}

class ConversionVM: ObservableObject {
    private final class WeakConversionVMBox {
        weak var value: ConversionVM?
        
        init(_ value: ConversionVM) {
            self.value = value
        }
    }
    
    @MainActor private static var liveInstances: [ObjectIdentifier: WeakConversionVMBox] = [:]
    
    static func restoreSubscriptions() {
        Task { @MainActor in
            cleanupLiveInstances()
            for vm in liveInstances.values.compactMap(\.value) {
                await vm.restoreSubscriptions()
            }
        }
    }
    
    @MainActor
    private static func register(_ vm: ConversionVM) {
        cleanupLiveInstances()
        liveInstances[ObjectIdentifier(vm)] = WeakConversionVMBox(vm)
    }
    
    @MainActor
    private static func unregister(_ id: ObjectIdentifier) {
        liveInstances.removeValue(forKey: id)
    }
    
    @MainActor
    private static func cleanupLiveInstances() {
        liveInstances = liveInstances.filter { $0.value.value != nil }
    }
    
    public var participants: Set<String> // all participants (including sender)
    public var ourAccountPubkey: String {
        didSet {
            self.account = AccountsState.shared.accounts.first(where: { $0.publicKey == ourAccountPubkey })
        }
    }
    public var receivers: Set<String> {
        participants.subtracting([ourAccountPubkey])
    }
    public var conversationId: String
    
    @Published var viewState: ConversionVMViewState = .initializing
    @Published var lastMessageId: String? = nil
    @Published var scrollToId: String? = nil
    @Published var navigationTitle = "To: ..."
    @Published var receiverContacts: [NRContact] = []
    
    @Published var isAccepted = false
    
    // 4 = NIP-04, 17 = NIP-17
    @Published var conversationVersion: Int = 0 {
        didSet {
            if oldValue == 17 && conversationVersion == 4 {
                Task { @MainActor in
                    self.fetchNip04DMs()
                }
            }
        }
    }
    
    // For DMChatInputField
    @Published var quotingNow: NRChatMessage? = nil {
        didSet { // can only have quote OR reply, so unset other
            if quotingNow == nil { return } // but not if already unsetting
            if replyingNow != nil {
                replyingNow = nil
            }
        }
    }
    @Published var replyingNow: NRChatMessage? = nil {
        didSet { // can only have quote OR reply, so unset other
            if replyingNow == nil { return } // but not if already unsetting
            if quotingNow != nil {
                quotingNow = nil
            }
        }
    }
    @Published var pendingFileAttachment: PendingFileAttachment? = nil {
        didSet {
            if pendingFileAttachment == nil { return }
            replyingNow = nil
            quotingNow = nil
        }
    }

    // MARK: - NIP-40 message expiration

    // Pubkey of the participant whose expiring message should trigger the opt-in prompt while
    // the disappearing messages setting is still undecided. nil = no prompt.
    @Published var disappearingMessagesRequestPubkey: String? = nil
    @Published private(set) var expiryDuration: Int? = nil

    @MainActor
    func refreshExpiryDuration() {
        expiryDuration = resolvedExpiryDuration()
    }

    @MainActor
    private func checkForDisappearingMessagesRequest(_ messages: [NRChatMessage]) {
        guard disappearingMessagesRequestPubkey == nil else { return }
        guard dmState?.disappearingMessagesSetting == .undecided else { return }
        guard let request = messages.first(where: {
            $0.expiresAt != nil &&
            $0.pubkey != ourAccountPubkey
        }) else { return }
        disappearingMessagesRequestPubkey = request.pubkey
    }

    @MainActor
    public func respondToDisappearingMessagesRequest(enable: Bool) {
        disappearingMessagesRequestPubkey = nil
        dmState?.disappearingMessagesSetting = enable ? .sevenDays : .off
        refreshExpiryDuration()
        if enable {
            sweepExpiredMessages()
            // Persist the flag first so the bg purge sees it, then trim expired messages from the database.
            DataProvider.shared().saveToDiskNow(.viewContext) {
                Task { await Maintenance.purgeExpiredDMsNow() }
            }
        }
        else {
            DataProvider.shared().saveToDiskNow(.viewContext)
        }
    }

    // Duration (seconds) that will be applied to sent messages in this conversation.
    func resolvedExpiryDuration() -> Int? {
        guard let setting = dmState?.disappearingMessagesSetting, setting.enabled else { return nil }
        return DMExpiry.isValidDuration(setting.durationSeconds) ? setting.durationSeconds : nil
    }

    public var account: CloudAccount? = nil
    
    private let dayIdFormatter: DateFormatter
    private let yearIdFormatter: DateFormatter
    
    private var subscriptions: Set<AnyCancellable> = []
    private var foregroundRestoreCompletionSubscription: AnyCancellable?
    private var foregroundRestoreRefreshTask: Task<Void, Never>?
    
    public var dmState: CloudDMState? = nil
    
    private var parentDMsVM: DMsVM
    
    init(participants: Set<String>, ourAccountPubkey: String, parentDMsVM: DMsVM) {
        self.participants = participants
        self.ourAccountPubkey = ourAccountPubkey
        self.conversationId = CloudDMState.getConversationId(for: participants)
        
        let dayIdFormatter = DateFormatter()
        dayIdFormatter.dateFormat = "yyyy-MM-dd"          // note: lowercase yyyy
        dayIdFormatter.locale = Locale(identifier: "en_US_POSIX") // ensures consistent format
        self.dayIdFormatter = dayIdFormatter
        
        let yearIdFormatter = DateFormatter()
        yearIdFormatter.dateFormat = "yyyy"          // note: lowercase yyyy
        yearIdFormatter.locale = Locale(identifier: "en_US_POSIX") // ensures consistent format
        self.yearIdFormatter = yearIdFormatter
        
        self.parentDMsVM = parentDMsVM
        
        Task { @MainActor [weak self] in
            if let self {
                Self.register(self)
            }
        }
    }
    
    private var didLoad = false
    
    private var onScreenIds: Set<String> = []
    
    @MainActor
    public func load(force: Bool = false) async {
        guard force || !didLoad else { return }
        self.subscriptions.removeAll()
        self.didLoad = true
        self.viewState = .loading
        self.receiverContacts = receivers.map { NRContact.instance(of: $0) }
        self.dmState = getGroupState()
        self.isAccepted = self.dmState?.accepted ?? false
        refreshExpiryDuration()

        if let dmState { // Should always exists because getGroupState() gets existing or creates new
            let visibleMessages = await localMessages(for: dmState)
            applyVisibleMessages(visibleMessages)

            // NIP-40: live-hide + purge messages as they expire while the conversation is open.
            AppState.shared.agoShouldUpdateSubject
                .sink { [weak self] _ in
                    Task { @MainActor in self?.sweepExpiredMessages() }
                }
                .store(in: &subscriptions)

            // add DM state to parent vm
            parentDMsVM.addDMState(dmState)
            
            Task { @MainActor in
                if dmState.version == 0 {
                    if participants.count == 2, let receiver = participants.subtracting([ourAccountPubkey]).first, !receiver.isEmpty {
                        // Check DM relays
    #if DEBUG
                        L.og.debug("💌💌 Checking for DM relays for \(nameOrPubkey(receiver)) (useOutbox: true)")
    #endif
                        _ = try? await relayReq(Filters(
                            authors: [receiver],
                            kinds: [10050],
                            limit: 167
                        ), timeout: 2.2, useOutbox: true)
                        
                        let foundRelays = await hasDMrelays(pubkey: receiver)
                        
                        // No relays found? Check search relays
                        if !foundRelays {
    #if DEBUG
                        L.og.debug("💌💌 No DM relays found for \(nameOrPubkey(receiver)), checking .SEARCH_ONLY relays")
    #endif
                            _ = try? await relayReq(Filters(
                                authors: [receiver],
                                kinds: [10050],
                                limit: 167
                            ), timeout: 2.2, relayType: .SEARCH_ONLY)
                        }
                    }
                    let conversationVersion = await self.resolveConversationVersion(participants, messages: visibleMessages)
                    Task { @MainActor in
                        self.conversationVersion = conversationVersion
                        dmState.version = conversationVersion
                    }
                }
            }
        }
        
        
        self.fetchNip04DMs() // Always fetch for older DMs also in case of earlier older messages or older clients
        // newer giftwraps will be fetched from general DMsVM.fetchGiftWraps(), can't query conversation specific with metadata hidden
        self.fetchDMrelays()
        self.listenForNewMessages()
    }
    
    @MainActor
    public func restoreSubscriptions() async {
        guard didLoad else { return }
        startForegroundRestoreRefresh()
        try? await Task.sleep(nanoseconds: 2_200_000_000)
        guard !Task.isCancelled else { return }
        await load(force: true)
    }
    
    @MainActor
    private func refreshFromLocalMessages() async {
        guard let dmState else { return }
        let visibleMessages = await localMessages(for: dmState)
        applyVisibleMessages(visibleMessages, preservingRenderedMessages: true)
    }
    
    @MainActor
    private func startForegroundRestoreRefresh() {
        foregroundRestoreCompletionSubscription?.cancel()
        foregroundRestoreCompletionSubscription = Importer.shared.importedMessagesFromSubscriptionIds
            .receive(on: RunLoop.main)
            .filter { subscriptionIds in
                subscriptionIds.contains(where: { $0.hasPrefix("-OPEN-59-") })
            }
            .debounce(for: .seconds(0.5), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    await self?.refreshFromLocalMessages()
                    self?.foregroundRestoreCompletionSubscription?.cancel()
                    self?.foregroundRestoreCompletionSubscription = nil
                }
            }
        
        foregroundRestoreRefreshTask?.cancel()
        foregroundRestoreRefreshTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled else { return }
            await self?.refreshFromLocalMessages()
            
            try? await Task.sleep(nanoseconds: 8_500_000_000)
            guard !Task.isCancelled else { return }
            self?.foregroundRestoreCompletionSubscription?.cancel()
            self?.foregroundRestoreCompletionSubscription = nil
        }
    }
    
    private func listenForNewMessages() {
        Importer.shared.importedDMSub
            .filter { $0.conversationId == self.conversationId }
            .sink { (_, event, nEvent, newDMStateCreated) in
                guard !self.onScreenIds.contains(nEvent.id) else { return }
#if DEBUG
                    L.og.debug("💌💌 Calling self.addToView from importedDMsub: rumor.id: \(nEvent.id)")
#endif
                if nEvent.kind == .reaction {
                    self.addReactionToView(nEvent)
                }
                else if nEvent.kind == .directMessage { // already decrypted by unwrap, don't need keypair here
                    _ = self.addToView(nEvent, nil, Date(timeIntervalSince1970: Double(nEvent.createdAt.timestamp)))
                } else {
                    guard let privKey = AccountManager.shared.getPrivateKeyHex(pubkey: self.ourAccountPubkey), let ourKeys = try? NostrEssentials.Keys(privateKeyHex: privKey) else { return }
                    _ = self.addToView(nEvent, ourKeys, Date(timeIntervalSince1970: Double(nEvent.createdAt.timestamp)))
                }
                
                
            }
            .store(in: &subscriptions)
    }
    
    private func resolveConversationVersion(_ participants: Set<String>, messages: [NRChatMessage]) async -> Int {
        // More than 2 participants = NIP-17
        if participants.count > 2 {
            return 17 // NIP-17
        }
        
        // Last message is kind 7? = NIP17
        if messages.last?.nEvent.kind == .reaction {
            return 17 // NIP-17
        }
        
        // Last message is kind 14? = NIP17
        if messages.last?.nEvent.kind == .directMessage {
            return 17 // NIP-17
        }
        
        // Last message is kind 15? = NIP17
        if messages.last?.nEvent.kind == .fileMessage {
            return 17 // NIP-17
        }
        
        // no messages yet, but has DM relay (both us and them)? NIP-17
        if messages.isEmpty, let receiverPubkey = participants.subtracting([ourAccountPubkey]).first {
            let receiverHasDMRelays = await hasDMrelays(pubkey: receiverPubkey)
#if DEBUG
            L.og.debug("💌💌 resolveConversationVersion, receiver (\(nameOrPubkey(receiverPubkey))) \(receiverHasDMRelays ? "has" : "has NO") relays")
#endif
            let weHaveDMrelays = await hasDMrelays(pubkey: ourAccountPubkey)
            if receiverHasDMRelays && weHaveDMrelays {
                return 17 // NIP-17
            }
        }
        
        if messages.isEmpty { // We don't know, maybe still need to fetch messages
            return 0
        }
        
        // No indication of NIP-17 support so fall back to NIP-04
        return 4 // NIP-04
    }
    
//    @MainActor
//    public func reload(participants: Set<String>, ourAccountPubkey: String) async {
//        self.participants = participants
//        self.ourAccountPubkey = ourAccountPubkey
//        self.conversationId = CloudDMState.getConversationId(for: participants)
//        
//        await self.load(force: true)
//    }
    
    private func getGroupState() -> CloudDMState {
        // Get existing or create new
        let participants = self.participants
        if let groupDMState = CloudDMState.fetchByParticipants(participants: participants, andAccountPubkey: self.ourAccountPubkey, context: viewContext()) {
            self.conversationVersion = groupDMState.version
            return groupDMState
        }
        let newDMState = CloudDMState.create(accountPubkey: self.ourAccountPubkey, participants: participants, context: viewContext())
        newDMState.accepted = true
        newDMState.initiatorPubkey_ = self.ourAccountPubkey
        newDMState.version = participants.count > 2 ? 17 : 0
        DataProvider.shared().saveToDisk(.bgContext)
        self.conversationVersion = participants.count > 2 ? 17 : 0
        return newDMState
    }
    
    private func getMessages(conversationId: String, keyPair: (publicKey: String, privateKey: String)? = nil, honorExpiration: Bool) async -> [NRChatMessage] {

        let dmEvents = await withBgContext { bgContext in
            let request = NSFetchRequest<Event>(entityName: "Event")
            request.predicate = NSPredicate(format: "groupId = %@ AND kind IN {4,14,15}", conversationId)
            request.sortDescriptors = [NSSortDescriptor(keyPath: \Event.created_at, ascending: true)]


            return ((try? bgContext.fetch(request)) ?? [])
                .filter { event in
                    // NIP-40: hide messages whose expiration has passed (even if not yet purged),
                    // but only when disappearing messages is enabled for this conversation (opt-in).
                    guard honorExpiration else { return true }
                    guard let expString = event.fastTags.first(where: { $0.0 == "expiration" })?.1,
                          let exp = Int64(expString)
                    else { return true }
                    return exp > Int64(Date.now.timeIntervalSince1970)
                }
                .map {
                    NEvent(id: $0.id,
                           publicKey: $0.pubkey,
                           createdAt: NTimestamp(timestamp: $0.created_at),
                           content: $0.content ?? "",
                           kind: NEventKind(id: $0.kind),
                           tags: $0.tags(),
                           signature: ""
                    )
                }
                .map {
                    NRChatMessage(nEvent: $0, keyPair: keyPair)
                }
        }
        
        return dmEvents
    }
    
    @MainActor
    private func localMessages(for dmState: CloudDMState) async -> [NRChatMessage] {
        let keyPair: (publicKey: String, privateKey: String)? = if let account = AccountsState.shared.fullAccounts.first(where: { $0.publicKey == self.ourAccountPubkey }), let privateKey = account.privateKey {
            (publicKey: account.publicKey, privateKey: privateKey)
        } else {
            nil
        }
        
        var visibleMessages = await getMessages(conversationId: dmState.conversationId, keyPair: keyPair, honorExpiration: dmState.disappearingMessagesSetting.enabled)
        await attachReactions(to: &visibleMessages)
        return visibleMessages
    }
    
    @MainActor
    private func applyVisibleMessages(_ visibleMessages: [NRChatMessage], preservingRenderedMessages: Bool = false) {
        let messages = preservingRenderedMessages ? mergedWithRenderedMessages(visibleMessages) : visibleMessages
        self.onScreenIds = Set(messages.map { $0.id })
        
        let calendar = Calendar.current
        
        var messagesByDay: [Date: [NRChatMessage]] {
            return Dictionary(grouping: messages) { nrChatMessage in
                calendar.startOfDay(for: nrChatMessage.createdAt)
            }
        }
        
        let days = messagesByDay.map { (date, messages) in
            ConversationDay(
                dayId: dayIdFormatter.string(from: date),
                date: date,
                messages: messages
            )
        }.sorted(by: { $0.dayId > $1.dayId })
        
        var daysByYear: [String: [ConversationDay]] {
            return Dictionary(grouping: days) { day in
                yearIdFormatter.string(from: day.date)
            }
        }
        
        let years = daysByYear.map { (year, days) in
            ConversationYear(
                year: year,
                days: days
            )
        }.sorted(by: { $0.year > $1.year })
        
        viewState = .ready(years)
        lastMessageId = messages.last?.id

        checkForDisappearingMessagesRequest(messages)
    }

    // NIP-40: remove messages whose expiration has passed from the visible conversation (with a
    // fade/collapse animation) and purge them from the local store. Runs on the shared minute timer
    // and on foreground; complements the load-time filter in getMessages and the maintenance sweep.
    // Only when disappearing messages is enabled for this conversation (opt-in).
    @MainActor
    func sweepExpiredMessages() {
        guard dmState?.disappearingMessagesSetting.enabled == true else { return }
        guard case .ready(let years) = viewState else { return }
        let now = Int(Date.now.timeIntervalSince1970)
        var removedAny = false

        for year in years {
            for day in year.days {
                let kept = day.messages.filter { message in
                    guard let expiresAt = message.expiresAt else { return true }
                    return !DMExpiry.isExpired(expiresAt: expiresAt, now: now)
                }
                if kept.count != day.messages.count {
                    removedAny = true
                    withAnimation { day.messages = kept }
                }
            }
        }

        guard removedAny else { return }

        // Drop days/years that emptied out so we don't leave dangling date headers.
        let prunedYears = years.compactMap { year -> ConversationYear? in
            let nonEmptyDays = year.days.filter { !$0.messages.isEmpty }
            guard !nonEmptyDays.isEmpty else { return nil }
            year.days = nonEmptyDays
            return year
        }
        withAnimation { viewState = .ready(prunedYears) }

        onScreenIds = Set(prunedYears.flatMap { $0.days }.flatMap { $0.messages }.map { $0.id })
        Task { await Maintenance.purgeExpiredDMsNow() }
    }

    @MainActor
    private func mergedWithRenderedMessages(_ localMessages: [NRChatMessage]) -> [NRChatMessage] {
        guard case .ready(let years) = viewState else {
            return localMessages
        }
        
        let renderedMessages = years
            .flatMap { $0.days }
            .flatMap { $0.messages }
        
        let renderedById = renderedMessages.reduce(into: [String: NRChatMessage]()) { result, message in
            result[message.id] = message
        }
        var mergedMessages = localMessages.map { renderedById[$0.id] ?? $0 }
        let localIds = Set(localMessages.map { $0.id })
        
        mergedMessages.append(contentsOf: renderedMessages.filter { !localIds.contains($0.id) })
        return mergedMessages.sorted(by: { $0.createdAt < $1.createdAt })
    }

    private func fetchReactions(forMessageIds messageIds: [String]) async -> [NEvent] {
        guard !messageIds.isEmpty else { return [] }

        return await withBgContext { bgContext in
            let request = NSFetchRequest<Event>(entityName: "Event")
            request.predicate = NSPredicate(format: "kind == 7 AND reactionToId IN %@", messageIds)
            request.sortDescriptors = [NSSortDescriptor(keyPath: \Event.created_at, ascending: true)]

            return ((try? bgContext.fetch(request)) ?? [])
                .map {
                    NEvent(id: $0.id,
                           publicKey: $0.pubkey,
                           createdAt: NTimestamp(timestamp: $0.created_at),
                           content: $0.content ?? "",
                           kind: NEventKind(id: $0.kind),
                           tags: $0.tags(),
                           signature: ""
                    )
                }
        }
    }

    private func attachReactions(to messages: inout [NRChatMessage]) async {
        let messageIds = messages.map { $0.id }
        let reactions = await fetchReactions(forMessageIds: messageIds)
        guard !reactions.isEmpty else { return }

        let messageById = Dictionary(uniqueKeysWithValues: messages.map { ($0.id, $0) })
        for reaction in reactions {
            guard let reactingToId = reaction.firstE(), let target = messageById[reactingToId] else { continue }
            target.addReaction(reaction)
        }
    }
    
    private var lastAddedIds: RecentSet<String> = .init(capacity: 10)

    private func addReactionToView(_ reactionNEvent: NEvent) {
        guard reactionNEvent.kind == .reaction else { return }
        guard let reactingToId = reactionNEvent.firstE() else { return }

        if case .ready(let years) = self.viewState {
            for year in years {
                for day in year.days {
                    if let message = day.messages.first(where: { $0.id == reactingToId }) {
                        message.addReaction(reactionNEvent)
                        return
                    }
                }
            }
        }
    }
    
    private func addToView(_ rumorNEvent: NEvent, _ ourkeys: Keys? = nil, _ messageDate: Date) -> NRChatMessage? {
        guard !self.onScreenIds.contains(rumorNEvent.id) else { return nil }
        if lastAddedIds.contains(rumorNEvent.id) {
            // rumorId (if added from local submit, don't add again when receiving from relay)
#if DEBUG
            L.og.debug("💌💌 Don't add to view again rumor.id: \(rumorNEvent.id) ")
#endif
            return nil
        }
        lastAddedIds.insert(rumorNEvent.id)
        self.onScreenIds.insert(rumorNEvent.id)
        
        let keyPair: (publicKey: String, privateKey: String)? = if let ourkeys {
            (publicKey: ourkeys.publicKeyHex, privateKey: ourkeys.privateKeyHex)
        } else {
            nil
        }
        
        let newChatMessage = NRChatMessage(
            nEvent: rumorNEvent,
            keyPair: keyPair
        )

        Task { @MainActor in
            self.checkForDisappearingMessagesRequest([newChatMessage])
        }

        // Sending already runs on the main thread. Another hop would wait until
        // gift-wrap encryption finishes, so the bubble would appear late.
        if Thread.isMainThread {
            insertIntoConversation(newChatMessage, id: rumorNEvent.id, date: messageDate)
        } else {
            let messageDate = messageDate
            let messageId = rumorNEvent.id
            DispatchQueue.main.async {
                self.insertIntoConversation(newChatMessage, id: messageId, date: messageDate)
            }
        }
        
        return newChatMessage
    }

    private func insertIntoConversation(_ message: NRChatMessage, id: String, date messageDate: Date) {
        let yearId = yearIdFormatter.string(from: messageDate)
        let dayId = dayIdFormatter.string(from: messageDate)

        if case .ready(let years) = viewState {
            if let year = years.first(where: { $0.year == yearId }) {
                if let day = year.days.first(where: { $0.dayId == dayId }) {
                    withAnimation(.easeOut(duration: 0.2)) {
                        lastMessageId = id
                        objectWillChange.send()
                        day.messages = (day.messages + [message]).sorted(by: { $0.createdAt < $1.createdAt })
                    }
                } else {
                    withAnimation(.easeOut(duration: 0.2)) {
                        lastMessageId = id
                        objectWillChange.send()
                        year.days = [ConversationDay(dayId: dayId, date: messageDate, messages: [message])] + year.days
                    }
                }
            } else {
                withAnimation(.easeOut(duration: 0.2)) {
                    lastMessageId = id
                    objectWillChange.send()
                    viewState = .ready(
                        (years + [
                            ConversationYear(
                                year: yearId,
                                days: [ConversationDay(dayId: dayId, date: messageDate, messages: [message])]
                            )
                        ]).sorted(by: { $0.year > $1.year })
                    )
                }
            }
        } else {
            withAnimation(.easeOut(duration: 0.2)) {
                objectWillChange.send()
                viewState = .ready([
                    ConversationYear(
                        year: yearId,
                        days: [ConversationDay(dayId: dayId, date: messageDate, messages: [message])]
                    )
                ])
            }
        }
    }

    private func removeFromView(_ id: String) {
        onScreenIds.remove(id)
        guard case .ready(let years) = viewState else { return }
        for year in years {
            for day in year.days where day.messages.contains(where: { $0.id == id }) {
                withAnimation(.easeOut(duration: 0.2)) {
                    objectWillChange.send()
                    day.messages.removeAll { $0.id == id }
                }
                return
            }
        }
    }
    
    @MainActor public func sendMessage(_ message: String, quotingNow: NRChatMessage? = nil, replyingNow: NRChatMessage? = nil) async throws {
        if self.conversationVersion == 17 {
            let shown = try showOutgoingMessage(message, quotingNow: quotingNow, replyingNow: replyingNow)
            try await deliverOutgoingMessage(shown)
        }
        else {
            try await self.sendMessage04(message)
        }
    }

    /// Puts the bubble on screen before any encryption or proof-of-work.
    @MainActor
    func showOutgoingMessage(_ message: String, quotingNow quoted: NRChatMessage? = nil, replyingNow replyingTo: NRChatMessage? = nil) throws -> ShownOutgoingDM {
        guard let privKey = AccountManager.shared.getPrivateKeyHex(pubkey: ourAccountPubkey), let ourkeys = try? NostrEssentials.Keys(privateKeyHex: privKey) else { throw DMError.PrivateKeyMissing }

        let content = if (SettingsStore.shared.replaceNsecWithHunter2Enabled) {
            replaceNsecWithHunter2(message)
        }
        else { message }

        // Include ourselves. Others are sorted and our key is last, so a client that keys the
        // sender's copy off the first p tag does not file it as a chat with ourselves.
        var tags: [Tag] = dmRumorParticipantOrder(participants: participants, ourPubkey: ourAccountPubkey).map { Tag(["p", $0]) }

        if let quoted {
            tags.append(Tag(["q", quoted.id]))
        }

        if let replyingTo {
            tags.append(Tag(["e", replyingTo.id]))
        }

        // NIP-40: resolve a single expiration anchor for this message. The tag goes on the gift
        // wrap (1059) so relays/other clients honor it, and on the stored rumor so our own local
        // copy shows the countdown and gets purged. Strategy A: anchor to a randomized past time.
        let expiresAt: Int? = resolvedExpiryDuration().map { DMExpiry.expiresAt(createdAt: nip59CreatedAt(), durationSeconds: $0) }
        if let expiresAt {
            tags.append(Tag(["expiration", String(expiresAt)]))
        }

        let messageDate = Date()
        let rumor = NostrEssentials.Event(
            pubkey: ourAccountPubkey,
            content: content,
            kind: 14,
            created_at: Int(messageDate.timeIntervalSince1970),
            tags: tags
        )
        let rumorEvent = createRumor(rumor)
        let rumorNEvent = NEvent.fromNostrEssentialsEvent(rumorEvent)
        let added = addToView(rumorNEvent, ourkeys, messageDate)
        return ShownOutgoingDM(
            messageId: rumorNEvent.id,
            rumorEvent: rumorEvent,
            added: added,
            keys: ourkeys,
            expiresAt: expiresAt,
            recipientCount: participants.subtracting([ourAccountPubkey]).count
        )
    }

    @MainActor
    func deliverOutgoingMessage(_ shown: ShownOutgoingDM) async throws {
        await Task.yield()
        let rumorEvent = shown.rumorEvent
        let ourkeys = shown.keys
        let expiresAt = shown.expiresAt
        let addedChatMessage = shown.added
        let recipientPubkeysCount = shown.recipientCount
        let minedWraps: [String: DMGiftWrapDetails]
        do {
            minedWraps = try await prepareMinedDMWraps(rumorEvent, keys: ourkeys, expiresAt: expiresAt)
        } catch {
            if addedChatMessage != nil {
                removeFromView(shown.messageId)
            }
            throw error
        }

        // Wrap and create send jobs for all receivers (including self)
        // Keep jobs local so successive or overlapping sends cannot share wraps or delivery status.
        var sendJobs: [(receiver: String, wrappedEvent: NostrEssentials.Event, relays: Set<String>, details: DMGiftWrapDetails?)] = []
        for (n, receiverPubkey) in participants.enumerated() {
            do {
                let details = try await outgoingWrap(for: receiverPubkey, rumor: rumorEvent, keys: ourkeys, expiresAt: expiresAt, mined: minedWraps)
                let giftWrap = details.giftWrap
                let giftWrapId = giftWrap.fallbackId()
                if receiverPubkey == ourAccountPubkey {
                    // save message to local db and giftwrap to ourselve (relay backup)  (we can't unwrap sent to receipents, can only unwrap received to our pubkey)
                    await bg().perform {
                        _ = Event.saveEvent(event: rumorEvent, wrapId: giftWrapId, context: bg())
                        MessageParser.shared.pendingOkWrapIds.insert(giftWrapId) // When "OK" comes back, "relays" on rumor need to be updated, not on wrap.
                    }
                }

                let relays = await getDMrelays(for: receiverPubkey)
#if DEBUG
                L.og.debug("💌💌 1. (\(n+1)/\(recipientPubkeysCount)) Preparing sendJobs. To: \(nameOrPubkey(receiverPubkey)) relays: \(relays)")
#endif

                // If receiver has no relays, use our own relays as fallback for sending
                let relaysWithFallback = if relays.isEmpty {
                    await getDMrelays(for: ourAccountPubkey)
                } else {
                    relays
                }

                if relaysWithFallback.isEmpty {
                    addedChatMessage?.dmSendResult[receiverPubkey] = RecipientResult(recipientPubkey: receiverPubkey, relayResults: [:])
                }

                sendJobs.append((receiver: receiverPubkey, wrappedEvent: giftWrap, relays: relaysWithFallback, details: details))
            }
            catch {
#if DEBUG
                L.og.debug("🔴🔴 💌💌 error while trying to wrap \(error)")
#endif
            }
        }

        addedChatMessage?.dmSendResult = sendJobs.reduce(into: [:]) { dmSendJobs, sendJob in
            dmSendJobs[sendJob.receiver] = RecipientResult(
                recipientPubkey: sendJob.receiver,
                relayResults: sendJob.relays.reduce(into: [:]) { relays, relay in
                    relays[relay] = .sending
                },
                giftWrapDetails: sendJob.details
            )
        }

        for sendJob in sendJobs {
            addedChatMessage?.dmSendResult[sendJob.receiver]?.retryHandler = { [weak self, weak addedChatMessage] relay in
                guard let self, let addedChatMessage else { return }
                self.sendToDMRelays(receiverPubkey: sendJob.receiver, wrappedEvent: sendJob.wrappedEvent, relays: [relay], rumorId: rumorEvent.fallbackId(), addedChatMessage: addedChatMessage)
            }
        }

        guard let addedChatMessage else { return }
        let rumorEventId = rumorEvent.fallbackId()

        for job in sendJobs {
            sendToDMRelays(receiverPubkey: job.receiver, wrappedEvent: job.wrappedEvent, relays: job.relays, rumorId: rumorEventId, addedChatMessage: addedChatMessage)
        }
    }

    @MainActor
    public func sendReaction(_ reactionContent: String, to message: NRChatMessage) async {
        guard conversationVersion == 17 else { return }
        guard let privKey = AccountManager.shared.getPrivateKeyHex(pubkey: ourAccountPubkey),
              let ourkeys = try? NostrEssentials.Keys(privateKeyHex: privKey) else { return }

        let normalizedReaction = reactionContent.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalizedReaction.isEmpty else { return }

        guard !message.reactions.contains(where: { $0.authorPubkey == ourAccountPubkey && $0.content == normalizedReaction }) else {
            return
        }

        var tags: [Tag] = dmRumorParticipantOrder(participants: participants, ourPubkey: ourAccountPubkey).map { Tag(["p", $0]) }
        tags.append(Tag(["e", message.id]))
        // NIP-25: identify the kind being reacted to. Required so giftwrapped DM
        // reactions (kind 14/15) are not confused with private post reactions.
        tags.append(Tag(["k", String(message.nEvent.kind.id)]))

        if SettingsStore.shared.postUserAgentEnabled && !SettingsStore.shared.excludedUserAgentPubkeys.contains(ourAccountPubkey) {
            tags.append(Tag(["client", NIP89_APP_NAME, NIP89_APP_REFERENCE]))
        }

        let reactionEvent = NostrEssentials.Event(
            pubkey: ourAccountPubkey,
            content: normalizedReaction,
            kind: 7,
            created_at: Int(Date().timeIntervalSince1970),
            tags: tags
        )
        let rumorEvent = createRumor(reactionEvent)
        let rumorNEvent = NEvent.fromNostrEssentialsEvent(rumorEvent)

        let minedWraps: [String: DMGiftWrapDetails]
        do {
            minedWraps = try await prepareMinedDMWraps(rumorEvent, keys: ourkeys, expiresAt: nil)
        } catch {
            sendNotification(.anyStatus, (String(localized: "Couldn’t send your reaction. Try again."), "APP_NOTICE"))
            return
        }
        guard !message.reactions.contains(where: { $0.authorPubkey == ourAccountPubkey && $0.content == normalizedReaction }) else { return }

        message.addReaction(rumorNEvent)

        for receiverPubkey in participants {
            do {
                let giftWrap = try minedWraps[receiverPubkey]?.giftWrap ?? createGiftWrap(rumorEvent, receiverPubkey: receiverPubkey, keys: ourkeys)
                let giftWrapId = giftWrap.fallbackId()

                if receiverPubkey == ourAccountPubkey {
                    await bg().perform {
                        _ = Event.saveEvent(event: rumorEvent, wrapId: giftWrapId, context: bg())
                        MessageParser.shared.pendingOkWrapIds.insert(giftWrapId)
                    }
                }

                let relays = await getDMrelays(for: receiverPubkey)
                let relaysWithFallback = if relays.isEmpty {
                    await getDMrelays(for: ourAccountPubkey)
                } else {
                    relays
                }

                sendWrappedEventToDMRelays(giftWrap, relays: relaysWithFallback)
            }
            catch {
#if DEBUG
                L.og.debug("🔴🔴 💌💌 error while trying to wrap reaction \(error)")
#endif
            }
        }
    }
    
    @MainActor private func sendMessage04(_ message: String) async throws {
        guard let privKey = AccountManager.shared.getPrivateKeyHex(pubkey: ourAccountPubkey) else { throw DMError.PrivateKeyMissing }
        guard let theirPubkey = participants.subtracting([ourAccountPubkey]).first else { throw DMError.Unknown }
        let keys = try Keys(privateKeyHex: privKey)
        let messageDate = Date()
        var nEvent = NEvent(content: message)
        if (SettingsStore.shared.replaceNsecWithHunter2Enabled) {
            nEvent.content = replaceNsecWithHunter2(nEvent.content)
        }
        nEvent.kind = .legacyDirectMessage
        guard let encrypted = Keys.encryptDirectMessageContent(withPrivatekey: privKey, pubkey: theirPubkey, content: nEvent.content) else {
            L.og.error("🔴🔴 Could encrypt content")
            throw DMError.Unknown
        }
        
        nEvent.content = encrypted
        nEvent.tags.append(NostrTag(["p", theirPubkey]))

        // NIP-40: attach expiration on the (publicly visible) kind-4 event itself.
        if let duration = resolvedExpiryDuration() {
            let expiresAt = DMExpiry.expiresAt(createdAt: Int(messageDate.timeIntervalSince1970), durationSeconds: duration)
            nEvent.tags.append(NostrTag(["expiration", String(expiresAt)]))
        }

        if let target = PostProofOfWork.configuredDMTarget() {
            nEvent.publicKey = keys.publicKeyHex
            do {
                nEvent = try await PostProofOfWork.mine(nEvent, target: target)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw DMError.proofOfWorkFailed
            }
        }

        if let signedEvent = try? nEvent.sign(keys) {
            _ = addToView(signedEvent, keys, messageDate)
            await Task.yield()
            Unpublisher.shared.publishNow(signedEvent)
            return
        }
        throw DMError.Unknown
    }

    @MainActor
    private func prepareMinedDMWraps(_ rumor: NostrEssentials.Event, keys: NostrEssentials.Keys,
                                     expiresAt: Int?) async throws -> [String: DMGiftWrapDetails] {
        guard let target = PostProofOfWork.configuredDMTarget() else { return [:] }
        var wraps: [String: DMGiftWrapDetails] = [:]
        do {
            for receiver in participants {
                wraps[receiver] = try await createMinedDMGiftWrap(rumor, receiverPubkey: receiver, keys: keys,
                                                                  expiresAt: expiresAt, target: target)
            }
            return wraps
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw DMError.proofOfWorkFailed
        }
    }

    private func outgoingWrap(for receiver: String, rumor: NostrEssentials.Event, keys: NostrEssentials.Keys,
                              expiresAt: Int?, mined: [String: DMGiftWrapDetails]) async throws -> DMGiftWrapDetails {
        if let prepared = mined[receiver] {
            return prepared
        }
        return try await makeOutgoingDMWrapOffMain(rumor, receiver: receiver, keys: keys, expiresAt: expiresAt)
    }

    /// NIP-44 sealing is slow. Keep it off the main thread so the new bubble can animate.
    private func makeOutgoingDMWrapOffMain(_ rumor: NostrEssentials.Event, receiver: String, keys: NostrEssentials.Keys,
                                           expiresAt: Int?) async throws -> DMGiftWrapDetails {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    continuation.resume(returning: try Self.wrapDM(rumor, receiver: receiver, keys: keys, expiresAt: expiresAt))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private static func wrapDM(_ rumor: NostrEssentials.Event, receiver: String, keys: NostrEssentials.Keys,
                               expiresAt: Int?) throws -> DMGiftWrapDetails {
        var seal: NostrEssentials.Event?
        let wrap = try createGiftWrapWithExpiration(rumor, receiverPubkey: receiver, keys: keys, expiresAt: expiresAt, onSeal: { seal = $0 })
        guard let seal else { throw DMError.Unknown }
        return DMGiftWrapDetails(giftWrap: wrap, seal: seal, rumor: rumor)
    }
    
    // MARK: - File Message Sending (Kind 15)
    
    @Published var isUploadingFile = false
    
    @MainActor
    public func sendFileMessage17(fileURL: URL, mimeType: String, imageDimensions: String? = nil) async throws {
        guard SettingsStore.shared.defaultMediaUploadService.name == BLOSSOM_LABEL else {
            throw DMFileError.blossomNotConfigured
        }
        guard let privKey = AccountManager.shared.getPrivateKeyHex(pubkey: ourAccountPubkey), let ourkeys = try? NostrEssentials.Keys(privateKeyHex: privKey) else { throw DMError.PrivateKeyMissing }
        let blossomServers = SettingsStore.shared.blossomServerList
        guard !blossomServers.isEmpty else {
            throw DMFileError.blossomNotConfigured
        }
        
        isUploadingFile = true
        defer { isUploadingFile = false }
        
        // Read and encrypt off the main actor so large attachments don't block the UI.
        let encrypted = try await Task.detached(priority: .userInitiated) {
            let fileData = try Data(contentsOf: fileURL, options: [.mappedIfSafe])
            return try encryptFileForDM(data: fileData)
        }.value
        
        // 2. Upload encrypted data to Blossom
        let blossomFile = BlossomUploadFile(data: encrypted.encryptedData, contentType: "application/octet-stream")
        let authHeader = try await getBlossomAuthHeader(keys: Keys(privateKeyHex: privKey), blossomFile: blossomFile)
        let downloadUrl = try await uploadDMFile(serverStrings: blossomServers) { server in
            try await blossomUpload(authHeader: authHeader, blossomFile: blossomFile, contentType: "application/octet-stream", blossomServer: server, timeout: 60.0)
        }
        
        // 3. Build kind 15 rumor tags
        var tags: [Tag] = dmRumorParticipantOrder(participants: participants, ourPubkey: ourAccountPubkey).map { Tag(["p", $0]) }
        tags.append(Tag(["file-type", mimeType]))
        tags.append(Tag(["encryption-algorithm", "aes-gcm"]))
        tags.append(Tag(["decryption-key", encrypted.key.map { String(format: "%02x", $0) }.joined()]))
        tags.append(Tag(["decryption-nonce", encrypted.nonce.map { String(format: "%02x", $0) }.joined()]))
        tags.append(Tag(["x", encrypted.encryptedHash]))
        tags.append(Tag(["ox", encrypted.originalHash]))
        tags.append(Tag(["size", String(encrypted.fileSize)]))
        
        if let imageDimensions {
            tags.append(Tag(["dim", imageDimensions]))
        }
        
        // 4. Create kind 15 rumor event
        let messageDate = Date()
        // NIP-40: attach expiration on the gift wrap + rumor (strategy A, randomized anchor).
        let expiresAt: Int? = resolvedExpiryDuration().map { DMExpiry.expiresAt(createdAt: nip59CreatedAt(), durationSeconds: $0) }
        if let expiresAt {
            tags.append(Tag(["expiration", String(expiresAt)]))
        }
        let message = NostrEssentials.Event(
            pubkey: ourAccountPubkey,
            content: downloadUrl,
            kind: 15,
            created_at: Int(messageDate.timeIntervalSince1970),
            tags: tags
        )
        let rumorEvent = createRumor(message)
        let rumorNEvent = NEvent.fromNostrEssentialsEvent(rumorEvent)
        let addedChatMessage = addToView(rumorNEvent, ourkeys, messageDate)
        await Task.yield()
        let minedWraps: [String: DMGiftWrapDetails]
        do {
            minedWraps = try await prepareMinedDMWraps(rumorEvent, keys: ourkeys, expiresAt: expiresAt)
        } catch {
            if addedChatMessage != nil {
                removeFromView(rumorNEvent.id)
            }
            throw error
        }
        
        // 5. Gift wrap and send to all participants (same as sendMessage17)
        var sendJobs: [(receiver: String, wrappedEvent: NostrEssentials.Event, relays: Set<String>, details: DMGiftWrapDetails?)] = []
        for (n, receiverPubkey) in participants.enumerated() {
            do {
                let details = try await outgoingWrap(for: receiverPubkey, rumor: rumorEvent, keys: ourkeys, expiresAt: expiresAt, mined: minedWraps)
                let giftWrap = details.giftWrap
                let giftWrapId = giftWrap.fallbackId()
                if receiverPubkey == ourAccountPubkey {
                    await bg().perform {
                        _ = Event.saveEvent(event: rumorEvent, wrapId: giftWrapId, context: bg())
                        MessageParser.shared.pendingOkWrapIds.insert(giftWrapId)
                    }
                }
                
                let relays = await getDMrelays(for: receiverPubkey)
#if DEBUG
                L.og.debug("📎💌 1. (\(n+1)/\(self.participants.count)) Preparing file sendJobs. To: \(nameOrPubkey(receiverPubkey)) relays: \(relays)")
#endif
                
                let relaysWithFallback = if relays.isEmpty {
                    await getDMrelays(for: ourAccountPubkey)
                } else {
                    relays
                }
                
                if relaysWithFallback.isEmpty {
                    addedChatMessage?.dmSendResult[receiverPubkey] = RecipientResult(recipientPubkey: receiverPubkey, relayResults: [:])
                }
                
                sendJobs.append((receiver: receiverPubkey, wrappedEvent: giftWrap, relays: relaysWithFallback, details: details))
            }
            catch {
#if DEBUG
                L.og.debug("🔴🔴 📎💌 error while trying to wrap file message \(error)")
#endif
            }
        }
        
        addedChatMessage?.dmSendResult = sendJobs.reduce(into: [:]) { dmSendJobs, sendJob in
            dmSendJobs[sendJob.receiver] = RecipientResult(
                recipientPubkey: sendJob.receiver,
                relayResults: sendJob.relays.reduce(into: [:]) { relays, relay in
                    relays[relay] = .sending
                },
                giftWrapDetails: sendJob.details
            )
        }

        for sendJob in sendJobs {
            addedChatMessage?.dmSendResult[sendJob.receiver]?.retryHandler = { [weak self, weak addedChatMessage] relay in
                guard let self, let addedChatMessage else { return }
                self.sendToDMRelays(receiverPubkey: sendJob.receiver, wrappedEvent: sendJob.wrappedEvent, relays: [relay], rumorId: rumorEvent.fallbackId(), addedChatMessage: addedChatMessage)
            }
        }
        
        guard let addedChatMessage else { return }
        let rumorEventId = rumorEvent.fallbackId()
        
        for job in sendJobs {
            sendToDMRelays(receiverPubkey: job.receiver, wrappedEvent: job.wrappedEvent, relays: job.relays, rumorId: rumorEventId, addedChatMessage: addedChatMessage)
        }
    }
    
    @Published var relayLogs: String = ""
    
    @MainActor
    private var nxJobs: [DMSendJob] = []
    
    private func sendToDMRelays(receiverPubkey: String, wrappedEvent: NostrEssentials.Event, relays: Set<String>, rumorId: String, addedChatMessage: NRChatMessage) {
        guard !relays.isEmpty else { return }
        let targets = Set(relays.map { normalizeRelayUrl($0) })
        let nxJob = DMSendJob(
            timeout: DMSendResult.timeoutInterval,
            setup: { job in
                MessageParser.shared.commandResultSub
                    .filter { $0.id == wrappedEvent.id && targets.contains($0.relay) }
                    .receive(on: DispatchQueue.main)
                    .sink { [weak job] message in
                        guard let job else { return }
#if DEBUG
                        L.og.debug("\(message.success ? "✅✅" : "🔴🔴") 💌💌 3.A message.id: \(message.id) message.relayId: \(message.relay) success: \(message.success) response: \(message.message) - receiverPubkey: \(nameOrPubkey(receiverPubkey))")
#endif
                        if let recipientResult = addedChatMessage.dmSendResult[receiverPubkey] {
                            let relay = normalizeRelayUrl(message.relay)
                            guard recipientResult.relayResults[relay] != nil else { return }
                            if message.success {
                                recipientResult.relayResults[relay] = .success(message: message.message)
                            }
                            else {
                                recipientResult.relayResults[relay] = .rejected(message: message.message)
                            }
                            addedChatMessage.objectWillChange.send()

                            if !targets.contains(where: { recipientResult.relayResults[$0] == .sending }) {
                                job.onDidSucceed()
                            }
                        }
                    }
                    .store(in: &job.subscriptions)
            },
            onTimeout: { job in
                var didActuallyTimeout = false
                if let recipientResult: RecipientResult = addedChatMessage.dmSendResult[receiverPubkey] {
                    for relay in targets {
                        if recipientResult.relayResults[relay] == .sending {
                            recipientResult.relayResults[relay] = .timeout
                            didActuallyTimeout = true
#if DEBUG
                            L.og.debug("🔴🔴 💌💌 3.B TIMEOUT wrapped.id: \(wrappedEvent.id) receiverPubkey: \(nameOrPubkey(receiverPubkey)) - \(relay)")
#endif
                        }
                    }
                }
                
                guard didActuallyTimeout else { return }
                Task { @MainActor in
                    addedChatMessage.objectWillChange.send()
                }
            },
            onFinally: { [weak self] job in
                Task { @MainActor [weak self, weak job] in
                    guard let self, let job else { return }
                    if job.didSucceed {
                        self.nxJobs.removeAll(where: { $0 == job })
                    }
                    else {
                        DispatchQueue.main.asyncAfter(deadline: .now() + DMSendResult.lateResponseRetentionInterval) { [weak self, weak job] in
                            guard let job else { return }
                            self?.nxJobs.removeAll(where: { $0 == job })
                        }
                    }
                }
            })
        
        Task { @MainActor in
            self.nxJobs.append(nxJob)
            self.sendWrappedEventToDMRelays(wrappedEvent, relays: targets)
        }
    }

    @MainActor
    public func fetchNip04DMs() {
        guard participants.count == 2, let receiver = participants.subtracting([ourAccountPubkey]).first, !receiver.isEmpty else { return }

        let conversationId = self.conversationId
        let ourAccountPubkey = self.ourAccountPubkey

        Task { @MainActor in
            // Only backfill messages newer than what we already have stored locally, instead of
            // re-downloading up to 999 messages every time the conversation is (re)opened.
            // NIP-04 (kind 4) timestamps are not randomized, so the newest stored created_at is a
            // safe lower bound. (NIP-17 randomizes created_at up to 2 days; NIP-04 does not.)
            let since: Int? = await withBgContext { bgContext in
                let fr = NSFetchRequest<Event>(entityName: "Event")
                fr.predicate = NSPredicate(format: "groupId == %@ AND kind == 4", conversationId)
                fr.sortDescriptors = [NSSortDescriptor(keyPath: \Event.created_at, ascending: false)]
                fr.fetchLimit = 1
                return (try? bgContext.fetch(fr))?.first.map { Int($0.created_at) }
            }

            nxReq(
                Filters(
                    authors: [ourAccountPubkey],
                    kinds: [4],
                    tagFilter: TagFilter(tag: "p", values: [receiver]),
                    since: since,
                    limit: 999
                ),
                subscriptionId: "DM-S-\(conversationId.prefix(16))-\(conversationId.suffix(16))"
            )
            
            nxReq(
                Filters(
                    authors: [receiver],
                    kinds: [4],
                    tagFilter: TagFilter(tag: "p", values: [ourAccountPubkey]),
                    since: since,
                    limit: 999
                ),
                subscriptionId: "DM-R-\(conversationId.prefix(16))-\(conversationId.suffix(16))"
            )
        }
    }
    
    private func fetchDMrelays() {
        let reqFilters = Filters(
            authors: receivers,
            kinds: [10050],
            limit: 199
        )
        nxReq(
            reqFilters,
            subscriptionId: "DM-" + UUID().uuidString.prefix(48),
            relayType: .READ
        )
        nxReq(
            reqFilters,
            subscriptionId: "DM-" + UUID().uuidString.prefix(48),
            relayType: .SEARCH_ONLY
        )
    }
    
    // DM sending queue, status, errors
    
//    private var sendJobs: [String: OutgoingDM] = [:] // rumor.id: sada s
    private var sendErrors: [String: String] = [:] // rumor.id: fsdfdsd
    
    
    @MainActor
    public func markAsRead() {
        if let dmState { parentDMsVM.markAsRead(dmState) }
    }

    private func sendWrappedEventToDMRelays(_ wrappedEvent: NostrEssentials.Event, relays: Set<String>) {
        let message = NosturClientMessage(
            clientMessage: NostrEssentials.ClientMessage(type: .EVENT, event: wrappedEvent),
            relayType: .WRITE,
            nEvent: NEvent.fromNostrEssentialsEvent(wrappedEvent),
            isDM: true
        )
        ConnectionPool.shared.sendDirectMessage(message, to: relays)
    }

    deinit {
        foregroundRestoreCompletionSubscription?.cancel()
        foregroundRestoreRefreshTask?.cancel()
        let instanceId = ObjectIdentifier(self)
        Task { @MainActor in
            Self.unregister(instanceId)
        }
    }
}

enum ConversionVMViewState {
    case initializing
    case loading
    case ready([ConversationYear])
    case timeout
    case error(String)
}

class ConversationYear: Identifiable, Equatable, ObservableObject {
    
    static func == (lhs: ConversationYear, rhs: ConversationYear) -> Bool {
        lhs.id == rhs.id
    }
    
    var id: String { year }
    let year: String
    
    @Published var days: [ConversationDay]
    
    init(year: String, days: [ConversationDay]) {
        self.year = year
        self.days = days
    }
}

class ConversationDay: Identifiable, Equatable, ObservableObject {
    
    static func == (lhs: ConversationDay, rhs: ConversationDay) -> Bool {
        lhs.id == rhs.id
    }
    
    var id: UUID
    let dayId: String // 2025-12-10
    let date: Date
    @Published var messages: [NRChatMessage]
    
    init(dayId: String, date: Date, messages: [NRChatMessage]) {
        self.id = UUID()
        self.dayId = dayId
        self.date = date
        self.messages = messages
    }
}

struct BalloonError: Identifiable, Equatable, Hashable {
    var id: String { messageId + receiverPubkey + relay }
    let messageId: String
    let receiverPubkey: String
    let relay: String
    let errorText: String
}

struct BalloonSuccess: Identifiable, Equatable, Hashable {
    var id: String { messageId + receiverPubkey + relay }
    let messageId: String
    let receiverPubkey: String
    let relay: String
}

public enum DMError: LocalizedError {
    case Unknown
    case PrivateKeyMissing
    case proofOfWorkFailed

    public var errorDescription: String? {
        if case .proofOfWorkFailed = self {
            return String(localized: "Couldn’t prepare this message. Try again.")
        }
        return nil
    }
}
