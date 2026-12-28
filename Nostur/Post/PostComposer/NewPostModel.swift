//
//  NewPostModel.swift
//  Nostur
//
//  Created by Fabian Lachman on 14/06/2023.
//

import Foundation
import SwiftUI
import Combine
import AVFoundation
import NostrEssentials

public final class TypingTextModel: ObservableObject {
    @Published var anonMode = false
    var text: String = "" {
        didSet {
            if oldValue.isEmpty != text.isEmpty
                || (poll != nil && oldValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    != text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) {
                objectWillChange.send()
            }
            textChanges.send(text)
        }
    }
    let textChanges = PassthroughSubject<String, Never>()
    private(set) var document = ComposerDraft()
    @Published private(set) var documentRevision = 0
    private var savedRealDraft = ComposerDraft()

    func loadDocument(_ document: ComposerDraft) {
        self.document = document
        documentRevision += 1
        text = document.text
    }

    func rememberDocument(_ document: ComposerDraft) {
        self.document = document
    }

    func savedRealDraftSnapshotAndClear(_ document: ComposerDraft) {
        savedRealDraft = document
        anonMode = true
        loadDocument(ComposerDraft())
    }

    func restoreRealDraft() {
        anonMode = false
        loadDocument(savedRealDraft)
        savedRealDraft = ComposerDraft()
    }

    func clearAnonState() { anonMode = false; savedRealDraft = ComposerDraft() }
    @Published var pastedImages: [PostedImageMeta] = []
    @Published var pastedImageUploadStates: [String: ComposerMediaUploadState] = [:]
    @Published var isImportingSelectedVideo = false
    @Published var videoImportError: String?
    @Published var isImportingSelectedImages = false
    @Published var importingSelectedImageCount = 0
    @Published var pastedVideos: [PostedVideoMeta] = []
    
    @Published var voiceRecording: VoiceRecording?
    
    var vineVideoDuration: Double? // Duration in seconds for vine (short video) posts
    var vineVideoDim: String? // Dimensions string "WxH" for vine (short video) posts
    
    public var compressedVideoFiles: [URL] = [] // need a place to track tmp files created so we can clean up after upload
    @Published var selectedMentions: Set<NRContact> = [] // will become p-tags in the final post
    @Published var unselectedMentions: Set<NRContact> = [] // unselected from reply-p's, but maybe mentioned as nostr:npub, so should not be put back in p
    @Published var sending = false
    @Published var uploading = false
    /// Present while this post is a NIP-88 poll. Nil for an ordinary note.
    @Published var poll: PollDraft? = nil
    init() {
        loadDocument(Drafts.shared.activeDocument)
    }
}

struct SavedCustomEmojiSet: Codable, Hashable {
    let ownerPubkey: String
    let dTag: String
    let eventId: String

    var setKey: String {
        SavedCustomEmojiSetsStore.setKey(ownerPubkey: ownerPubkey, dTag: dTag, eventId: eventId)
    }
}

final class SavedCustomEmojiSetsStore {
    static let shared = SavedCustomEmojiSetsStore()

    private init() {}

    func savedSets(for accountPubkey: String) -> [SavedCustomEmojiSet] {
        guard !accountPubkey.isEmpty else { return [] }
        guard let data = UserDefaults.standard.data(forKey: defaultsKey(for: accountPubkey)) else { return [] }
        return (try? JSONDecoder().decode([SavedCustomEmojiSet].self, from: data)) ?? []
    }

    func savedSetKeys(for accountPubkey: String) -> Set<String> {
        Set(savedSets(for: accountPubkey).map { $0.setKey })
    }

    func savedOwnerPubkeys(for accountPubkey: String) -> Set<String> {
        Set(savedSets(for: accountPubkey).map { $0.ownerPubkey })
    }

    func isSaved(ownerPubkey: String, dTag: String, eventId: String, for accountPubkey: String) -> Bool {
        guard !accountPubkey.isEmpty else { return false }
        let key = Self.setKey(ownerPubkey: ownerPubkey, dTag: dTag, eventId: eventId)
        return savedSetKeys(for: accountPubkey).contains(key)
    }

    func save(ownerPubkey: String, dTag: String, eventId: String, for accountPubkey: String) {
        guard !accountPubkey.isEmpty else { return }
        var sets = savedSets(for: accountPubkey)
        let newSet = SavedCustomEmojiSet(ownerPubkey: ownerPubkey, dTag: normalizedTag(dTag), eventId: eventId)
        guard !sets.contains(where: { $0.setKey == newSet.setKey }) else { return }
        sets.insert(newSet, at: 0)
        persist(sets, for: accountPubkey)
    }

    func remove(ownerPubkey: String, dTag: String, eventId: String, for accountPubkey: String) {
        guard !accountPubkey.isEmpty else { return }
        let key = Self.setKey(ownerPubkey: ownerPubkey, dTag: dTag, eventId: eventId)
        let filtered = savedSets(for: accountPubkey).filter { $0.setKey != key }
        persist(filtered, for: accountPubkey)
    }

    private func persist(_ sets: [SavedCustomEmojiSet], for accountPubkey: String) {
        if let data = try? JSONEncoder().encode(sets) {
            UserDefaults.standard.set(data, forKey: defaultsKey(for: accountPubkey))
        }
    }

    private func defaultsKey(for accountPubkey: String) -> String {
        "saved_custom_emoji_sets_\(accountPubkey)"
    }

    private func normalizedTag(_ dTag: String) -> String {
        dTag.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func setKey(ownerPubkey: String, dTag: String, eventId: String) -> String {
        let normalizedDTag = dTag.trimmingCharacters(in: .whitespacesAndNewlines)
        let setIdentifier = normalizedDTag.isEmpty ? eventId : normalizedDTag
        return "\(ownerPubkey):\(setIdentifier)"
    }
}

func enableAuthAndSendChallengeOnSingleRelay(usingAccount: CloudAccount? = nil) {
    guard let singleRelay = Drafts.shared.lockToThisRelay else { return }
    if ( !(ConnectionPool.shared.connections[singleRelay.id]?.isConnected ?? true) ) {
        ConnectionPool.shared.connections[singleRelay.id]?.connect()
    }
    ConnectionPool.shared.connections[singleRelay.id]?.relayData.setAuth(true)
    ConnectionPool.shared.connections[singleRelay.id]?.sendAuthResponse(usingAccount: usingAccount, force: true)
}

public final class NewPostModel: ObservableObject {
    enum ReplyPrivacy: Equatable {
        case publicReply
        case privateReply(to: String, locked: Bool)
    }

    private enum DraftSendState: Equatable {
        case idle
        case committing
        case committed
    }

    @Published var lockToSingleRelay: Bool = false {
        didSet {
            if lockToSingleRelay {
                enableAuthAndSendChallengeOnSingleRelay(usingAccount: activeAccount)
            }
        }
    }
    
    // For remote included images we need to download and fetch dimensions/blurhash
    var remoteIMetas: [String: iMetaInfo] = [:]
    
    @AppStorage("nip96_api_url") private var nip96apiUrl = ""
    public var uploader = Nip96Uploader()
    
    public var typingTextModel = TypingTextModel()
    private var mentioning = false
    @Published var showMentioning = false // To reduce rerendering, use this flag instead of (vm.mentioning && !vm.filteredContactSearchResults.isEmpty)
    private var term: String = ""
    var nEvent: NEvent?
    weak var textView: SystemTextView?
    
    @Published var uploadError: String?
    private var uploadedImageImetasById: [String: Imeta] = [:]
    private var imageUploadCancellablesById: [String: AnyCancellable] = [:]
    var videoPostTask: Task<Void, Never>?
    var videoPostAttemptID = UUID()
    var completedVideoPostUploads: [String: Imeta] = [:]
    private var draftSendState: DraftSendState = .idle
    var requiredP: String? = nil
    private var privateReplyRecipient: String? = nil
    @Published var availableContacts: Set<NRContact> = [] // are available to toggle on/off for notifications
    
    @Published var previewNEvent: NEvent? // needed for AutoPilot preview (and probably should use this more and reduce use of Event)
    @Published var previewNRPost: NRPost?
    @Published var gifSheetShown = false
    @Published private(set) var replyPrivacy: ReplyPrivacy = .publicReply
    @Published var recipientDMRelays: Set<String> = []
    @Published var ownDMRelays: Set<String> = []
    /// True while kind 10050 is being requested so the lock can stay visible but disabled.
    @Published private(set) var isFetchingRecipientDMRelays: Bool = false

    var replyInPrivateTo: String? {
        guard case let .privateReply(pubkey, _) = replyPrivacy else { return nil }
        return pubkey
    }

    var isReplyInPrivate: Bool {
        replyInPrivateTo != nil
    }

    var isPrivateReplyLocked: Bool {
        guard case let .privateReply(_, locked) = replyPrivacy else { return false }
        return locked
    }
    
    var canReplyInPrivate: Bool {
        isReplyInPrivate || (!recipientDMRelays.isEmpty && !(activeAccount?.isNC ?? false))
    }

    @MainActor
    func togglePrivateReply() {
        guard !isPrivateReplyLocked else { return }
        if isReplyInPrivate {
            replyPrivacy = .publicReply
        }
        else if let privateReplyRecipient {
            replyPrivacy = .privateReply(to: privateReplyRecipient, locked: false)
        }
    }
    
    @Published var contactSearchResults: [NRContact] = []
    @Published var showCustomEmojiPicker = false
    @Published var customEmojiSearchResults: [ComposerCustomEmoji] = []
    @Published var isFindingMoreEmojiSets = false
    @Published var anonMode: Bool = false
    @Published var showAnonExplainer: Bool = false
    @Published var activeAccount: CloudAccount? = nil {
        didSet {
            if anonMode {
                anonMode = false
                typingTextModel.restoreRealDraft()
            }
            loadCustomEmojisFromFollowedSets()
            if lockToSingleRelay {
                enableAuthAndSendChallengeOnSingleRelay(usingAccount: activeAccount)
            }
            else {
                // Update DM relays
                Task { @MainActor in
                    if let activeAccount {
                        let accountPubkey = activeAccount.publicKey
                        let ownRelays = await getDMrelays(for: accountPubkey)
                        guard self.activeAccount?.publicKey == accountPubkey else { return }
                        if !ownRelays.isEmpty {
                            self.ownDMRelays = ownRelays
                        }
                    }
                }
            }
        }
    }

    @MainActor func enterAnonMode() {
        guard !anonMode else { return }
        guard !isPrivateReplyLocked else { return }
        textView?.unmarkText()
        flushDraft()
        anonMode = true
        typingTextModel.savedRealDraftSnapshotAndClear(typingTextModel.document)
        selectedCustomEmojiURLByShortcode = [:]
        resetCompletion()
        replyPrivacy = .publicReply
        typingTextModel.pastedImages = []
        typingTextModel.pastedVideos = []
        typingTextModel.voiceRecording = nil
        remoteIMetas = [:]
        lockToSingleRelay = false
    }

    @MainActor func exitAnonMode() {
        guard anonMode else { return }
        anonMode = false
        typingTextModel.restoreRealDraft()
        selectedCustomEmojiURLByShortcode = typingTextModel.document.emojiURLs
        resetCompletion()
    }

    @MainActor func requestAnonMode() {
        if UserDefaults.standard.bool(forKey: "anonReplyExplainerAccepted") { enterAnonMode() }
        else { showAnonExplainer = true }
    }
    
    @Published var selectedAuthor: Contact? // To include in 9802 highlight
    
    private var subscriptions = Set<AnyCancellable>()
    private var contactSearchRevision = 0
    private var contactSearchTask: Task<Void, Never>?
    private var contactSearchCancellationToken: SearchCancellationToken?
    private var emojiTypingTerm: String = ""
    private var availableCustomEmojis: [ComposerCustomEmoji] = []
    private var customEmojiURLByShortcode: [String: URL] = [:]
    private var selectedCustomEmojiURLByShortcode: [String: URL] = [:]
    private var recentCustomEmojiIds: [String] = []
    private var didAutoFetchEmptyEmojiPickerForAccountPubkeys = Set<String>()

    var isCustomEmojiFiltering: Bool {
        !emojiTypingTerm.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var customEmojiShouldGroupResults: Bool {
        if !isCustomEmojiFiltering { return true }
        return Set(customEmojiSearchResults.map { $0.setId }).count <= 1
    }

    var isAutoFetchingInitialEmojiSets: Bool {
        guard let activeAccount else { return false }
        return showCustomEmojiPicker
            && isFindingMoreEmojiSets
            && customEmojiSearchResults.isEmpty
            && didAutoFetchEmptyEmojiPickerForAccountPubkeys.contains(activeAccount.publicKey)
    }
    
    private let completionDelay: TimeInterval
    private var completionWork: DispatchWorkItem?
    private var draftSaveWork: DispatchWorkItem?
    private var draftNeedsSave = false
    private var attachedDocumentRevision: Int?
    private(set) var shownMention: ComposerCompletion?
    private(set) var shownEmoji: ComposerCompletion?

    public init(dueTime: TimeInterval = 0.2) {
        completionDelay = dueTime
        selectedCustomEmojiURLByShortcode = typingTextModel.document.emojiURLs
    }

    func editorDidChange(_ view: UITextView) {
        guard view === textView, attachedDocumentRevision == typingTextModel.documentRevision else { return }
        if !typingTextModel.text.utf16.elementsEqual(view.text.utf16) {
            typingTextModel.text = view.text
        }
        scheduleDraftSave()
        scheduleCompletion()
    }

    func scheduleCompletion() {
        completionWork?.cancel()
        guard let view = textView, !typingTextModel.anonMode else { return }
        let work = DispatchWorkItem { [weak self, weak view] in
            guard let self, let view, view === self.textView else { return }
            self.refreshCompletion(in: view)
        }
        completionWork = work
        let delay = min(completionDelay, 0.06)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func resetCompletion() {
        completionWork?.cancel()
        cancelContactSearch()
        shownMention = nil
        shownEmoji = nil
        if mentioning { mentioning = false }
        if showMentioning { showMentioning = false }
        if showCustomEmojiPicker { dismissCustomEmojiPicker() }
    }

    private func scheduleDraftSave() {
        guard !typingTextModel.anonMode, draftSendState == .idle else { return }
        draftNeedsSave = true
        draftSaveWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.flushDraft() }
        draftSaveWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    func flushDraft() {
        draftSaveWork?.cancel()
        draftSaveWork = nil
        guard draftNeedsSave, !typingTextModel.anonMode, textView?.markedTextRange == nil else { return }
        draftNeedsSave = false
        let document = currentDocument()
        typingTextModel.rememberDocument(document)
        Drafts.shared.activeDocument = document
    }

    var filteredContactSearchResults: [NRContact] {
        let terms = SearchModel.normalizedTerms(term)
        let matchingResults = terms.isEmpty
            ? contactSearchResults
            : contactSearchResults.filter { contact in
                SearchModel.matches(
                    terms: terms,
                    searchableValues: [
                        contact.anyName,
                        contact.fixedName,
                        contact.nip05
                    ].compactMap { $0 }
                )
            }
        let wot = WebOfTrust.shared
        if WOT_FILTER_ENABLED() {
            return matchingResults
                // WoT enabled, so put in-WoT before non-WoT
                .sorted(by: { wot.isAllowed($0.pubkey) && !wot.isAllowed($1.pubkey) })
                // Put following before non-following
                .sorted(by: { isFollowing($0.pubkey) && !isFollowing($1.pubkey) })
                // TODO: Put mentioned in thread before all
        }
        else {
            // WoT disabled, just following before non-following
            return matchingResults
                .sorted(by: { isFollowing($0.pubkey) && !isFollowing($1.pubkey) })
                // TODO: Put mention in thread before all
        }
    }
    
    static let rules: [HighlightRule] = [
        HighlightRule(pattern: NewPostModel.hashtagRegex, formattingRules: [
            TextFormattingRule(key: .foregroundColor, value: UIColor(Themes.default.theme.accent)),
            TextFormattingRule(fontTraits: .traitBold)
        ])
    ]
    static let hashtagRegex = try! NSRegularExpression(pattern: "(?<![/\\?])#\\S*", options: [])

    @MainActor
    func removePastedImage(_ image: PostedImageMeta) {
        typingTextModel.pastedImages.removeAll { $0.uniqueId == image.uniqueId }
        typingTextModel.pastedImageUploadStates[image.uniqueId] = nil
        uploadedImageImetasById[image.uniqueId] = nil
        imageUploadCancellablesById[image.uniqueId]?.cancel()
        imageUploadCancellablesById[image.uniqueId] = nil
        uploadError = nil
    }

    @MainActor
    private func pruneImageUploadState() {
        let currentIds = Set(typingTextModel.pastedImages.map(\.uniqueId))
        typingTextModel.pastedImageUploadStates = typingTextModel.pastedImageUploadStates.filter { currentIds.contains($0.key) }
        uploadedImageImetasById = uploadedImageImetasById.filter { currentIds.contains($0.key) }
        for id in imageUploadCancellablesById.keys where !currentIds.contains(id) {
            imageUploadCancellablesById[id]?.cancel()
            imageUploadCancellablesById[id] = nil
        }
    }

    @MainActor
    private func sendWithUploadedImagesIfComplete(replyTo: ReplyTo?, quotePost: QuotePost?, onDismiss: @escaping () -> Void) -> Bool {
        pruneImageUploadState()
        let orderedIMetas = typingTextModel.pastedImages.compactMap { uploadedImageImetasById[$0.uniqueId] }
        guard orderedIMetas.count == typingTextModel.pastedImages.count else { return false }
        _sendNow(imetas: orderedIMetas, replyTo: replyTo, quotePost: quotePost, onDismiss: onDismiss)
        return true
    }

    @MainActor
    private func finishImageUploadAttempt() {
        let hasActiveUploads = typingTextModel.pastedImageUploadStates.values.contains { $0.isActive }
        typingTextModel.uploading = hasActiveUploads
        typingTextModel.sending = hasActiveUploads
    }

    @MainActor
    func failImageUpload(_ message: String) {
        typingTextModel.uploading = false
        typingTextModel.sending = false
        uploadError = message
        sendNotification(.anyStatus, (message, "NewPost"))
    }

    @MainActor
    private func beginDraftSend() -> Bool {
        guard draftSendState == .idle else { return false }
        draftSendState = .committing
        return true
    }

    @MainActor
    private func finishDraftSend() {
        draftSendState = .committed
    }

    @MainActor
    private func uploadBlossomImages(pubkey: String, account: CloudAccount, blossomServerURL: URL, replyTo: ReplyTo?, quotePost: QuotePost?, onDismiss: @escaping () -> Void) async {
        pruneImageUploadState()
        uploadError = nil

        if sendWithUploadedImagesIfComplete(replyTo: replyTo, quotePost: quotePost, onDismiss: onDismiss) {
            return
        }

        let pendingImages = typingTextModel.pastedImages.filter { image in
            uploadedImageImetasById[image.uniqueId] == nil && !(typingTextModel.pastedImageUploadStates[image.uniqueId]?.isActive ?? false)
        }

        guard !pendingImages.isEmpty else {
            failImageUpload("Waiting for media upload")
            return
        }

        for image in pendingImages {
            typingTextModel.pastedImageUploadStates[image.uniqueId] = .preparing
        }

        let uploadItems = await prepareUploadItems(
            pubkey: pubkey,
            images: pendingImages,
            typingTextModel: typingTextModel,
            uploadMethod: .blossom
        )

        let idByIndex = pendingImages.reduce(into: [Int: String]()) { result, image in
            result[image.index] = image.uniqueId
        }
        let uploadTuples = uploadItems.compactMap { tuple -> (String, (Data, String, String?, Int, NEvent))? in
            guard let imageId = idByIndex[tuple.3] else { return nil }
            return (imageId, tuple)
        }

        let preparedImageIds = Set(uploadTuples.map { $0.0 })
        for image in pendingImages where !preparedImageIds.contains(image.uniqueId) {
            typingTextModel.pastedImageUploadStates[image.uniqueId] = .failed("Could not prepare image")
        }

        guard !uploadTuples.isEmpty else {
            for image in pendingImages {
                typingTextModel.pastedImageUploadStates[image.uniqueId] = .failed("Could not prepare image")
            }
            failImageUpload("Could not prepare image")
            return
        }

        let unsignedAuthHeaderEvents = uploadTuples.map { $0.1.4 }
        let mirrorServerStrings = SettingsStore.shared.blossomServerList

        batchSignEvents(unsignedAuthHeaderEvents, account: account) { [weak self] signedEventsDict in
            Task { @MainActor in
                guard let self else { return }
                guard let testTuple = uploadTuples.first,
                      let signedEvent = signedEventsDict[testTuple.1.4.id],
                      let testAuthHeader = toHttpAuthHeader(signedEvent),
                      let testHash = signedEvent.tags.first(where: { $0.type == "x" })?.value
                else {
                    for (imageId, _) in uploadTuples {
                        self.typingTextModel.pastedImageUploadStates[imageId] = .failed("Signing failed")
                    }
                    self.failImageUpload("Signing failed")
                    return
                }

                let blossomType = (try? await NostrEssentials.testBlossomServer(blossomServerURL, authorization: testAuthHeader, sha256: testHash)) ?? .none
                guard blossomType != .none else {
                    for (imageId, _) in uploadTuples {
                        self.typingTextModel.pastedImageUploadStates[imageId] = .failed("Blossom server not compatible")
                    }
                    self.failImageUpload("Blossom server not compatible")
                    return
                }
                guard blossomType != .unauthorized else {
                    for (imageId, _) in uploadTuples {
                        self.typingTextModel.pastedImageUploadStates[imageId] = .failed("Blossom: Unauthorized")
                    }
                    self.failImageUpload("Blossom: Unauthorized")
                    return
                }

                var uploadItemById: [String: BlossomUploadItem] = [:]
                for (imageId, tuple) in uploadTuples {
                    guard let signedEvent = signedEventsDict[tuple.4.id], let authHeader = toHttpAuthHeader(signedEvent) else {
                        self.typingTextModel.pastedImageUploadStates[imageId] = .failed("Problem with remote signer")
                        continue
                    }
                    let uploadItem = BlossomUploadItem(data: tuple.0, index: tuple.3, contentType: tuple.1, authorizationHeader: authHeader, blurhash: tuple.2, verb: blossomType == .upload ? .upload : nil)
                    uploadItemById[imageId] = uploadItem
                    self.typingTextModel.pastedImageUploadStates[imageId] = .uploading(percentage: 0)
                }

                guard !uploadItemById.isEmpty else {
                    self.failImageUpload("Problem with remote signer")
                    return
                }

                for (imageId, uploadItem) in uploadItemById {
                    let stateCancellable = uploadItem.$state
                        .receive(on: DispatchQueue.main)
                        .sink { [weak self] state in
                            guard let self else { return }
                            switch state {
                            case .initializing:
                                self.typingTextModel.pastedImageUploadStates[imageId] = .preparing
                            case .uploading(let percentage):
                                self.typingTextModel.pastedImageUploadStates[imageId] = percentage == 100 ? .waitingForServer : .uploading(percentage: percentage)
                            case .processing:
                                self.typingTextModel.pastedImageUploadStates[imageId] = .readingDimensions
                            case .success:
                                break // The completed publisher stores metadata before marking the image uploaded.
                            case .error(let message):
                                self.typingTextModel.pastedImageUploadStates[imageId] = .failed(message)
                            }
                        }

                    self.subscriptions.insert(stateCancellable)

                    let uploadCancellable = uploadBlossomPostPublisher(for: uploadItem, server: blossomServerURL)
                        .receive(on: DispatchQueue.main)
                        .sink(receiveCompletion: { [weak self] result in
                            guard let self else { return }
                            self.imageUploadCancellablesById[imageId] = nil
                            switch result {
                            case .failure(let error as URLError) where error.code == .userAuthenticationRequired:
                                self.typingTextModel.pastedImageUploadStates[imageId] = .failed("Media upload authorization error")
                                self.uploadError = "Some media failed to upload"
                                self.finishImageUploadAttempt()
                                sendNotification(.anyStatus, ("Media upload authorization error", "NewPost"))
                            case .failure(let error):
                                self.typingTextModel.pastedImageUploadStates[imageId] = .failed(error.localizedDescription)
                                self.uploadError = "Some media failed to upload"
                                self.finishImageUploadAttempt()
                                sendNotification(.anyStatus, ("Upload error: \(error.localizedDescription)", "NewPost"))
                            case .finished:
                                break
                            }
                        }, receiveValue: { [weak self] uploadItem in
                            guard let self else { return }
                            guard let url = uploadItem.downloadUrl else { return }
                            self.uploadedImageImetasById[imageId] = Imeta(
                                url: url,
                                dim: uploadItem.dim,
                                hash: uploadItem.sha256processed,
                                blurhash: uploadItem.blurhash,
                                alt: self.typingTextModel.pastedImages.first(where: { $0.uniqueId == imageId })?.altText,
                                fallbackURLs: BlossomPostMirrorPlan(sourceURL: url, hash: uploadItem.sha256processed, serverStrings: mirrorServerStrings)?.fallbackURLs ?? []
                            )
                            self.typingTextModel.pastedImageUploadStates[imageId] = .uploaded
                            if self.sendWithUploadedImagesIfComplete(replyTo: replyTo, quotePost: quotePost, onDismiss: onDismiss) {
                                self.typingTextModel.uploading = false
                            }
                            else {
                                self.finishImageUploadAttempt()
                            }
                            self.mirrorBlossomUploads([uploadItem], account: account, serverStrings: mirrorServerStrings)
                        })

                    self.imageUploadCancellablesById[imageId] = uploadCancellable
                }
            }
        }
    }

    @MainActor
    func mirrorBlossomUploads(_ items: [BlossomUploadItem], account: CloudAccount, serverStrings: [String]) {
        let plans = items.compactMap { item -> BlossomPostMirrorPlan? in
            guard let url = item.downloadUrl else { return nil }
            return BlossomPostMirrorPlan(sourceURL: url, hash: item.sha256processed, serverStrings: serverStrings)
        }.filter { !$0.servers.isEmpty }
        guard !plans.isEmpty else { return }
        let events = plans.map { getUnsignedAuthorizationHeaderEvent(pubkey: account.publicKey, sha256hex: $0.hash) }
        batchSignEvents(events, account: account) { signedEvents in
            for (plan, event) in zip(plans, events) {
                guard let signed = signedEvents[event.id], let authHeader = toHttpAuthHeader(signed) else { continue }
                for server in plan.servers {
                    Task {
                        do {
                            _ = try await blossomMirror(authHeader: authHeader, url: plan.sourceURL.absoluteString, hash: plan.hash, contentType: "application/octet-stream", blossomServer: server)
                        }
                        catch {
                            L.og.error("Blossom mirror failed for \(server.host ?? "unknown server"): \(error.localizedDescription)")
                        }
                    }
                }
            }
        }
    }

    @MainActor
    private func uploadEncryptedPrivateReplyMedia(pubkey: String, replyTo: ReplyTo?, quotePost: QuotePost?, onDismiss: @escaping () -> Void, attempt: UUID) async {
        let selectedVideoIDs = typingTextModel.pastedVideos.map(\.id)
        let selectedImageIDs = typingTextModel.pastedImages.map(\.uniqueId)
        guard SettingsStore.shared.defaultMediaUploadService.name == BLOSSOM_LABEL,
              let serverString = SettingsStore.shared.blossomServerList.first,
              let blossomServer = URL(string: serverString) else {
            failImageUpload("Encrypted private-reply media requires a Blossom server")
            return
        }
        guard let privateKey = AccountManager.shared.getPrivateKeyHex(pubkey: pubkey) else {
            failImageUpload("Could not access private key for encrypted media upload")
            return
        }

        let preparedItems = await prepareUploadItems(
            pubkey: pubkey,
            images: typingTextModel.pastedImages,
            videos: typingTextModel.pastedVideos,
            voiceMessage: typingTextModel.voiceRecording,
            typingTextModel: typingTextModel,
            isVineVideoPost: nEvent?.kind == .shortVideos,
            uploadMethod: .blossom
        )

        guard !Task.isCancelled, videoPostAttemptID == attempt else { return }
        guard !preparedItems.isEmpty else {
            failImageUpload("Could not prepare media for encrypted upload")
            return
        }

        do {
            var imetas: [Imeta] = []
            imetas.reserveCapacity(preparedItems.count)

            for item in preparedItems {
                try Task.checkCancellation()
                guard videoPostAttemptID == attempt else { throw CancellationError() }
                for video in typingTextModel.pastedVideos { video.uploadState = .uploading(percentage: nil) }
                let originalData = item.0
                let encrypted = try await videoFileWork {
                    try encryptFileForDM(data: originalData)
                }
                let blossomFile = BlossomUploadFile(
                    data: encrypted.encryptedData,
                    contentType: "application/octet-stream"
                )
                let authHeader = try await getBlossomAuthHeader(
                    keys: Keys(privateKeyHex: privateKey),
                    blossomFile: blossomFile
                )
                let downloadURL = try await uploadEncryptedPostVideoFile(data: encrypted.encryptedData,
                    authHeader: authHeader, server: blossomServer) { [weak self] percent in
                        guard let self, videoPostAttemptID == attempt else { return }
                        for video in typingTextModel.pastedVideos {
                            video.uploadState = percent == 100 ? .waitingForServer : .uploading(percentage: percent)
                        }
                    }

                let dimensions = UIImage(data: originalData).map {
                    "\(Int($0.size.width))x\(Int($0.size.height))"
                }
                imetas.append(Imeta(
                    url: downloadURL,
                    dim: dimensions,
                    hash: encrypted.encryptedHash,
                    blurhash: item.2,
                    mimeType: item.1,
                    encryptedFile: encrypted
                ))
            }

            try Task.checkCancellation()
            guard videoPostAttemptID == attempt, isReplyInPrivate,
                  activeAccount?.publicKey == pubkey,
                  selectedVideoIDs == typingTextModel.pastedVideos.map(\.id),
                  selectedImageIDs == typingTextModel.pastedImages.map(\.uniqueId) else { throw CancellationError() }
            videoPostAttemptID = UUID()
            for video in typingTextModel.pastedVideos { video.uploadState = .uploaded }
            videoPostTask = nil
            _sendNow(imetas: imetas, replyTo: replyTo, quotePost: quotePost, onDismiss: onDismiss)
            for videoURL in typingTextModel.compressedVideoFiles {
                try? FileManager.default.removeItem(at: videoURL)
            }
        }
        catch {
            guard videoPostAttemptID == attempt else { return }
            for video in typingTextModel.pastedVideos { video.uploadState = .failed(error.localizedDescription) }
            videoPostTask = nil
            failImageUpload("Encrypted media upload failed: \(error.localizedDescription)")
        }
    }

    private func filename(for contentType: String) -> String {
        switch contentType {
        case PostedImageMeta.ImageType.jpeg.rawValue:
            return "media.jpg"
        case PostedImageMeta.ImageType.png.rawValue:
            return "media.png"
        case PostedImageMeta.ImageType.gif.rawValue:
            return "media.gif"
        case "video/mp4":
            return "media.mp4"
        case "audio/mp4":
            return "media.m4a"
        default:
            return "media"
        }
    }

    @MainActor
    private func uploadNip96Images(pubkey: String, account: CloudAccount, nip96apiURL: URL, replyTo: ReplyTo?, quotePost: QuotePost?, onDismiss: @escaping () -> Void) async {
        pruneImageUploadState()
        uploadError = nil

        if sendWithUploadedImagesIfComplete(replyTo: replyTo, quotePost: quotePost, onDismiss: onDismiss) {
            return
        }

        let pendingImages = typingTextModel.pastedImages.filter { image in
            uploadedImageImetasById[image.uniqueId] == nil && !(typingTextModel.pastedImageUploadStates[image.uniqueId]?.isActive ?? false)
        }

        guard !pendingImages.isEmpty else {
            failImageUpload("Waiting for media upload")
            return
        }

        for image in pendingImages {
            typingTextModel.pastedImageUploadStates[image.uniqueId] = .preparing
        }

        let boundary = UUID().uuidString
        let uploadItems = await prepareUploadItems(
            pubkey: pubkey,
            images: pendingImages,
            typingTextModel: typingTextModel,
            uploadMethod: .nip96(nip96apiURL)
        )

        let idByIndex = pendingImages.reduce(into: [Int: String]()) { result, image in
            result[image.index] = image.uniqueId
        }
        let uploadTuples = uploadItems.compactMap { tuple -> (String, (Data, String, String?, Int, NEvent))? in
            guard let imageId = idByIndex[tuple.3] else { return nil }
            return (imageId, tuple)
        }

        let preparedImageIds = Set(uploadTuples.map { $0.0 })
        for image in pendingImages where !preparedImageIds.contains(image.uniqueId) {
            typingTextModel.pastedImageUploadStates[image.uniqueId] = .failed("Could not prepare image")
        }

        guard !uploadTuples.isEmpty else {
            failImageUpload("Could not prepare image")
            return
        }

        let unsignedAuthHeaderEvents = uploadTuples.map { $0.1.4 }

        batchSignEvents(unsignedAuthHeaderEvents, account: account) { [weak self] signedEventsDict in
            Task { @MainActor in
                guard let self else { return }
                var mediaRequestBagsById: [String: MediaRequestBag] = [:]

                for (imageId, tuple) in uploadTuples {
                    guard let signedEvent = signedEventsDict[tuple.4.id], let authHeader = toHttpAuthHeader(signedEvent) else {
                        self.typingTextModel.pastedImageUploadStates[imageId] = .failed("Problem with remote signer")
                        continue
                    }

                    let bag = MediaRequestBag(
                        apiUrl: nip96apiURL,
                        method: "POST",
                        uploadtype: "media",
                        filename: self.filename(for: tuple.1),
                        mediaData: tuple.0,
                        index: tuple.3,
                        authorizationHeader: authHeader,
                        boundary: boundary,
                        blurhash: tuple.2
                    )
                    mediaRequestBagsById[imageId] = bag
                    self.typingTextModel.pastedImageUploadStates[imageId] = .uploading(percentage: 0)
                }

                guard !mediaRequestBagsById.isEmpty else {
                    self.failImageUpload("Problem with remote signer")
                    return
                }

                for (imageId, mediaRequestBag) in mediaRequestBagsById {
                    let stateCancellable = mediaRequestBag.$state
                        .receive(on: DispatchQueue.main)
                        .sink { [weak self] state in
                            guard let self else { return }
                            switch state {
                            case .initializing:
                                self.typingTextModel.pastedImageUploadStates[imageId] = .preparing
                            case .uploading(let percentage):
                                self.typingTextModel.pastedImageUploadStates[imageId] = percentage == 100 ? .waitingForServer : .uploading(percentage: percentage)
                            case .processing(let percentage):
                                self.typingTextModel.pastedImageUploadStates[imageId] = .processing(percentage: percentage)
                            case .success:
                                guard let url = mediaRequestBag.downloadUrl else { return }
                                self.uploadedImageImetasById[imageId] = Imeta(
                                    url: url,
                                    dim: mediaRequestBag.dim,
                                    hash: mediaRequestBag.sha256,
                                    blurhash: mediaRequestBag.blurhash,
                                    alt: self.typingTextModel.pastedImages.first(where: { $0.uniqueId == imageId })?.altText
                                )
                                self.typingTextModel.pastedImageUploadStates[imageId] = .uploaded
                                if self.sendWithUploadedImagesIfComplete(replyTo: replyTo, quotePost: quotePost, onDismiss: onDismiss) {
                                    self.typingTextModel.uploading = false
                                }
                                else {
                                    self.finishImageUploadAttempt()
                                }
                            case .error(let message):
                                self.typingTextModel.pastedImageUploadStates[imageId] = .failed(message)
                                self.uploadError = "Some media failed to upload"
                                self.finishImageUploadAttempt()
                            }
                        }
                    self.subscriptions.insert(stateCancellable)

                    let uploadCancellable = uploadNip96PostPublisher(for: mediaRequestBag)
                        .receive(on: DispatchQueue.main)
                        .sink(receiveCompletion: { [weak self] result in
                            guard let self else { return }
                            self.imageUploadCancellablesById[imageId] = nil
                            switch result {
                            case .failure(let error as URLError) where error.code == .userAuthenticationRequired:
                                self.typingTextModel.pastedImageUploadStates[imageId] = .failed("Media upload authorization error")
                                self.uploadError = "Some media failed to upload"
                                self.finishImageUploadAttempt()
                                sendNotification(.anyStatus, ("Media upload authorization error", "NewPost"))
                            case .failure(let error):
                                self.typingTextModel.pastedImageUploadStates[imageId] = .failed(error.localizedDescription)
                                self.uploadError = "Some media failed to upload"
                                self.finishImageUploadAttempt()
                                sendNotification(.anyStatus, ("Upload error: \(error.localizedDescription)", "NewPost"))
                            case .finished:
                                break
                            }
                        }, receiveValue: { [weak self] mediaRequestBag in
                            guard let self else { return }
                            self.uploader.processResponse(mediaRequestBag: mediaRequestBag)
                        })

                    self.imageUploadCancellablesById[imageId] = uploadCancellable
                }
            }
        }
    }

    @MainActor
    private func uploadLegacyImages(replyTo: ReplyTo?, quotePost: QuotePost?, onDismiss: @escaping () -> Void) {
        pruneImageUploadState()
        uploadError = nil

        if sendWithUploadedImagesIfComplete(replyTo: replyTo, quotePost: quotePost, onDismiss: onDismiss) {
            return
        }

        let pendingImages = typingTextModel.pastedImages.filter { image in
            uploadedImageImetasById[image.uniqueId] == nil && !(typingTextModel.pastedImageUploadStates[image.uniqueId]?.isActive ?? false)
        }

        guard !pendingImages.isEmpty else {
            failImageUpload("Waiting for media upload")
            return
        }

        for image in pendingImages {
            typingTextModel.pastedImageUploadStates[image.uniqueId] = .uploading(percentage: nil)

            let uploadCancellable = uploadImage(image: image)
                .receive(on: DispatchQueue.main)
                .sink(receiveCompletion: { [weak self] result in
                    guard let self else { return }
                    self.imageUploadCancellablesById[image.uniqueId] = nil
                    switch result {
                    case .failure(let error):
                        self.typingTextModel.pastedImageUploadStates[image.uniqueId] = .failed(error.localizedDescription)
                        self.uploadError = "Some media failed to upload"
                        self.finishImageUploadAttempt()
                        sendNotification(.anyStatus, ("Upload error: \(error.localizedDescription)", "NewPost"))
                    case .finished:
                        break
                    }
                }, receiveValue: { [weak self] url in
                    guard let self else { return }
                    self.uploadedImageImetasById[image.uniqueId] = Imeta(url: url, alt: image.altText)
                    self.typingTextModel.pastedImageUploadStates[image.uniqueId] = .uploaded
                    if self.sendWithUploadedImagesIfComplete(replyTo: replyTo, quotePost: quotePost, onDismiss: onDismiss) {
                        self.typingTextModel.uploading = false
                    }
                    else {
                        self.finishImageUploadAttempt()
                    }
                })

            imageUploadCancellablesById[image.uniqueId] = uploadCancellable
        }
    }
    
    func sendNow(isNC: Bool, pubkey: String, account: CloudAccount, replyTo: ReplyTo? = nil, quotePost: QuotePost? = nil, onDismiss: @escaping () -> Void) async {
        Importer.shared.delayProcessing()
        if typingTextModel.poll == nil && (!typingTextModel.pastedImages.isEmpty || !typingTextModel.pastedVideos.isEmpty || typingTextModel.voiceRecording != nil) {
            Task { @MainActor in
                typingTextModel.uploading = true

                if isReplyInPrivate {
                    videoPostTask?.cancel()
                    let attempt = UUID()
                    videoPostAttemptID = attempt
                    videoPostTask = Task { @MainActor in
                        await uploadEncryptedPrivateReplyMedia(pubkey: pubkey, replyTo: replyTo,
                            quotePost: quotePost, onDismiss: onDismiss, attempt: attempt)
                    }
                    return
                }
                
                // Convert older api url to nip96 endpoint
                if (nip96apiUrl.isEmpty && SettingsStore.shared.defaultMediaUploadService.name == "nostrcheck.me") { // upgrade nostrcheck.me v1 to v2
                    nip96apiUrl = "https://nostrcheck.me/api/v2/media"
                }
                
                // Convert older api url to nip96 endpoint
                if (nip96apiUrl.isEmpty && SettingsStore.shared.defaultMediaUploadService.name == "nostr.build") {
                    nip96apiUrl = "https://nostr.build/api/v2/nip96/upload"
                }
                
                // Blossom upload method
                if SettingsStore.shared.defaultMediaUploadService.name == BLOSSOM_LABEL {
                    guard let blossomServer = SettingsStore.shared.blossomServerList.first, let blossomServerURL = URL(string: blossomServer) else {
                        typingTextModel.uploading = false
                        typingTextModel.sending = false
                        sendNotification(.anyStatus, ("Blossom server list is empty", "NewPost"))
                        return
                    }

                    if !typingTextModel.pastedVideos.isEmpty {
                        uploadPostWithVideos(pubkey: pubkey, account: account, method: .blossom,
                                             server: blossomServerURL, replyTo: replyTo, quotePost: quotePost, onDismiss: onDismiss)
                        return
                    }
                    if !typingTextModel.pastedImages.isEmpty && typingTextModel.pastedVideos.isEmpty && typingTextModel.voiceRecording == nil {
                        await uploadBlossomImages(pubkey: pubkey, account: account, blossomServerURL: blossomServerURL, replyTo: replyTo, quotePost: quotePost, onDismiss: onDismiss)
                        return
                    }
                    // TODO: remove hashing same data over and over, clean up a bit
                    
                    // [(resizedImage, type, blurhash, index, unsignedAuthHeaderEvent)]
                    let uploadItems: [(Data, String, String?, Int, NEvent)] = await prepareUploadItems(
                        pubkey: pubkey,
                        images: typingTextModel.pastedImages,
                        videos: typingTextModel.pastedVideos,
                        voiceMessage: typingTextModel.voiceRecording,
                        typingTextModel: typingTextModel,
                        isVineVideoPost: nEvent?.kind == .shortVideos,
                        uploadMethod: .blossom
                    )
                    
                    let unsignedAuthHeaderEvents: [NEvent] = uploadItems.map { $0.4 }
                    
                    batchSignEvents(unsignedAuthHeaderEvents, account: account) { signedEventsDict in
                        Task {
                            guard let testItem = uploadItems.first,
                                  let signedEvent = signedEventsDict[testItem.4.id],
                                  let testAuthHeader = toHttpAuthHeader(signedEvent),
                                  let testHash = signedEvent.tags.first(where: { $0.type == "x" })?.value
                            else {
                                Task { @MainActor in
                                    self.uploadError = "Error 153"
                                    sendNotification(.anyStatus, ("Error 153", "NewPost"))
                                }
                                return
                            }
                            
                            let blossomType = (try? await NostrEssentials.testBlossomServer(blossomServerURL, authorization: testAuthHeader, sha256: testHash)) ?? .none
                            
                            if blossomType == .none {
                                L.og.error("Error: blossomType .none")
                                Task { @MainActor in
                                    self.uploadError = "Blossom server not compatible"
                                    sendNotification(.anyStatus, ("Upload error: Blossom server not compatible", "NewPost"))
                                }
                                return
                            }
                            
                            if blossomType == .unauthorized {
                                L.og.error("Error: blossomType .unauthorized")
                                Task { @MainActor in
                                    self.uploadError = "Blossom: Unauthorized"
                                    sendNotification(.anyStatus, ("Blossom error: Unauthorized", "NewPost"))
                                }
                                return
                            }
                             
                            let blossomUploader = BlossomUploader(blossomServerURL)
                            blossomUploader.queued = uploadItems.compactMap { tuple in
                                if let signedEvent = signedEventsDict[tuple.4.id], let authHeader = toHttpAuthHeader(signedEvent) {
                                    // Will use /upload endpoint if set, else uses default /media unless its video (See BlossomUploadItem .verb getter)
                                    return BlossomUploadItem(data: tuple.0, index: tuple.3, contentType: tuple.1, authorizationHeader: authHeader, blurhash: tuple.2, verb: blossomType == .upload ? .upload : nil)
                                } else {
                                    sendNotification(.anyStatus, ("Problem with remote signer", "NewPost"))
                                    return nil
                                }
                            }
                            
                            guard !blossomUploader.queued.isEmpty else {
                                self.uploadError = "Problem with remote signer"
                                return
                            }

                            let mirrorServerStrings = SettingsStore.shared.blossomServerList
                            let finishBlossomUploads = {
                                let imetas: [Nostur.Imeta] = blossomUploader.queued
                                    .compactMap {
                                        guard let url = $0.downloadUrl else { return nil }
                                        return Imeta(url: url, dim: $0.dim, hash: $0.sha256processed, blurhash: $0.blurhash, fallbackURLs: BlossomPostMirrorPlan(sourceURL: url, hash: $0.sha256processed, serverStrings: mirrorServerStrings)?.fallbackURLs ?? [])
                                    }
                                
                                Task { @MainActor in
                                    self._sendNow(imetas: imetas, replyTo: replyTo, quotePost: quotePost, onDismiss: onDismiss)
                                }
                                
                                Task { @MainActor in
                                    self.mirrorBlossomUploads(blossomUploader.queued, account: account, serverStrings: mirrorServerStrings)
                                }

                                // clean up video tmp files (compressed videos)
                                for videoURL in self.typingTextModel.compressedVideoFiles {
                                    try? FileManager.default.removeItem(at: videoURL)
                                }
                            }
                            
                            Publishers.MergeMany(blossomUploader.queued.map { uploadBlossomPostPublisher(for: $0, server: blossomServerURL) })
                                .collect()
                                .receive(on: RunLoop.main)
                                .sink(receiveCompletion: { result in
                                    switch result {
                                    case .failure(let error as URLError) where error.code == .userAuthenticationRequired:
                                        L.og.error("Error uploading images (401): \(error.localizedDescription)")
                                        Task { @MainActor in
                                            self.uploadError = "Media upload authorization error"
                                            sendNotification(.anyStatus, ("Media upload authorization error", "NewPost"))
                                        }
                                    case .failure(let error):
                                        L.og.error("Error uploading images: \(error.localizedDescription)")
                                        Task { @MainActor in
                                            self.uploadError = "Image upload error"
                                            sendNotification(.anyStatus, ("Upload error: \(error.localizedDescription)", "NewPost"))
                                        }
                                    case .finished:
        #if DEBUG
                                        L.og.debug("All images uploaded successfully")
        #endif
                                        break
                                    }
                                }, receiveValue: { _ in
                                    finishBlossomUploads()
                                })
                                .store(in: &self.subscriptions)
                        }
                    }
                }
                else if !nip96apiUrl.isEmpty { // nip96 upload method
                    guard let nip96apiURL = URL(string: nip96apiUrl) else {
                        typingTextModel.uploading = false
                        typingTextModel.sending = false
                        sendNotification(.anyStatus, ("Problem with Custom File Storage Server", "NewPost"))
                        return
                    }

                    if !typingTextModel.pastedVideos.isEmpty {
                        uploadPostWithVideos(pubkey: pubkey, account: account, method: .nip96(nip96apiURL),
                                             server: nip96apiURL, replyTo: replyTo, quotePost: quotePost, onDismiss: onDismiss)
                        return
                    }
                    if !typingTextModel.pastedImages.isEmpty && typingTextModel.pastedVideos.isEmpty && typingTextModel.voiceRecording == nil {
                        await uploadNip96Images(pubkey: pubkey, account: account, nip96apiURL: nip96apiURL, replyTo: replyTo, quotePost: quotePost, onDismiss: onDismiss)
                        return
                    }
                    let boundary = UUID().uuidString
                    
                    // [(resizedImage, type, blurhash, index, unsignedAuthHeaderEvent)]
                    let uploadItems: [(Data, String, String?, Int, NEvent)] = await prepareUploadItems(
                        pubkey: pubkey,
                        images: typingTextModel.pastedImages,
                        videos: typingTextModel.pastedVideos,
                        voiceMessage: typingTextModel.voiceRecording,
                        typingTextModel: typingTextModel,
                        isVineVideoPost: nEvent?.kind == .shortVideos,
                        uploadMethod: .nip96(nip96apiURL)
                    )
                    

                    let unsignedAuthHeaderEvents: [NEvent] = uploadItems.map { $0.4 }
                    
                    batchSignEvents(unsignedAuthHeaderEvents, account: account) { signedEventsDict in
                        // TODO: Note, self.upload, different from blossom uploader
                        self.uploader.queued = uploadItems.compactMap { tuple in
                            if let signedEvent = signedEventsDict[tuple.4.id], let authHeader = toHttpAuthHeader(signedEvent) {
                                let filename = switch(tuple.1) {
                                case PostedImageMeta.ImageType.jpeg.rawValue:
                                    "media.jpg"
                                case PostedImageMeta.ImageType.png.rawValue:
                                    "media.png"
                                case "video/mp4":
                                    "media.mp4"
                                case "audio/mp4":
                                    "media.m4a"
                                default:
                                    "media"
                                }
                                return MediaRequestBag(apiUrl: nip96apiURL, method: "POST", uploadtype: "media", filename: filename, mediaData: tuple.0, index: tuple.3, authorizationHeader: authHeader, boundary: boundary, blurhash: tuple.2)
                            } else {
                                sendNotification(.anyStatus, ("Problem with remote signer", "NewPost"))
                                return nil
                            }
                        }
                        
                        self.uploader.onFinish = {
                            let imetas: [Nostur.Imeta] = self.uploader.queued
                                .compactMap {
                                    guard let url = $0.downloadUrl else { return nil }
                                    return Imeta(url: url, dim: $0.dim, hash: $0.sha256, blurhash: $0.blurhash)
                                }
                            
                            Task { @MainActor in
                                self._sendNow(imetas: imetas, replyTo: replyTo, quotePost: quotePost, onDismiss: onDismiss)
                            }
                            
                            // clean up video tmp files (compressed videos)
                            for videoURL in self.typingTextModel.compressedVideoFiles {
                                try? FileManager.default.removeItem(at: videoURL)
                            }
                        }
                        
                        self.uploader.uploadingPublishers(for: self.uploader.queued)
                            .receive(on: RunLoop.main)
                            .sink(receiveCompletion: { result in
                                switch result {
                                case .failure(let error as URLError) where error.code == .userAuthenticationRequired:
                                    L.og.error("Error uploading images (401): \(error.localizedDescription)")
                                    self.uploadError = "Media upload authorization error"
                                    sendNotification(.anyStatus, ("Media upload authorization error", "NewPost"))
                                case .failure(let error):
                                    L.og.error("Error uploading images: \(error.localizedDescription)")
                                    self.uploadError = "Image upload error"
                                    sendNotification(.anyStatus, ("Upload error: \(error.localizedDescription)", "NewPost"))
                                case .finished:
    #if DEBUG
                                    L.og.debug("All images uploaded successfully")
    #endif
                                    break
                                }
                            }, receiveValue: { mediaRequestBags in
                                for mediaRequestBag in mediaRequestBags {
                                    self.uploader.processResponse(mediaRequestBag: mediaRequestBag)
                                }
                            })
                            .store(in: &self.subscriptions)
                    }
                }
                else { // old media upload services
                    if !typingTextModel.pastedImages.isEmpty && typingTextModel.pastedVideos.isEmpty && typingTextModel.voiceRecording == nil {
                        uploadLegacyImages(replyTo: replyTo, quotePost: quotePost, onDismiss: onDismiss)
                        return
                    }

                    uploadImages(images: typingTextModel.pastedImages)
                        .receive(on: RunLoop.main)
                        .sink(receiveCompletion: { result in
                            switch result {
                            case .failure(let error):
                                L.og.error("Error uploading images: \(error.localizedDescription)")
                                self.uploadError = "Image upload error"
                                sendNotification(.anyStatus, ("Upload error: \(error.localizedDescription)", "NewPost"))
                            case .finished:
    #if DEBUG
                                L.og.debug("All images uploaded successfully")
    #endif
                                break
                            }
                        }, receiveValue: { urls in
                            if (self.typingTextModel.pastedImages.count == urls.count) {
                                let imetas = urls.map { Imeta(url: $0) }
                                Task { @MainActor in
                                    self._sendNow(imetas: imetas, replyTo: replyTo, quotePost: quotePost, onDismiss: onDismiss)
                                }
                            }
                        })
                        .store(in: &subscriptions)
                }
            }
        }
        else {
            // Link-only posts use metadata already collected by image previews.
            // Never wait for preview downloads or metadata generation here.
            Task { @MainActor in
                self._sendNow(imetas: [], replyTo: replyTo, quotePost: quotePost, onDismiss: onDismiss)
            }
        }
    }
    
    @MainActor
    func _sendNow(imetas: [Imeta], replyTo: ReplyTo? = nil, quotePost: QuotePost? = nil, onDismiss: @escaping () -> Void) {
        guard draftSendState == .idle else { return }
        textView?.unmarkText()
        Importer.shared.delayProcessing()
        guard let account = activeAccount else { return }
        account.lastLoginAt = .now
        guard isFullAccount(account) else { showReadOnlyMessage(); return }
        
        
        let document = currentDocument()
        guard var finalEvent = buildFinalEvent(imetas: imetas, replyTo: replyTo, quotePost: quotePost, document: document) else {
            typingTextModel.sending = false
            if typingTextModel.poll != nil {
                sendNotification(.anyStatus, (String(localized: "Couldn’t create this poll. Check the question and answers and try again."), "NewPost"))
            }
            return
        }

        if !isReplyInPrivate, !typingTextModel.anonMode, let target = PostProofOfWork.configuredTarget {
            guard beginDraftSend() else { return }
            var recoveryDraft = document
            for attachment in imetas where !recoveryDraft.text.contains(attachment.url) {
                if !recoveryDraft.text.isEmpty { recoveryDraft.text += "\n" }
                recoveryDraft.text += attachment.url
            }
            let relay = lockToSingleRelay ? Drafts.shared.lockToThisRelay : nil
            PostProofOfWorkOutbox.shared.queue(finalEvent, target: target, account: account,
                                              relay: relay, replyToID: replyTo?.nrPost.id, draft: recoveryDraft) {
                Self.recordPublishedInteractions(replyTo: replyTo, quotePost: quotePost)
            }
            finishDraftSend()
            clearActiveDraftKeepingUndoSnapshot()
            onDismiss()
            sendNotification(.didSend)
            return
        }

        // Snapshot the same committed document that preview and publication read.
        draftSaveWork?.cancel()
        draftNeedsSave = false
        typingTextModel.rememberDocument(document)
        Drafts.shared.activeDocument = document
        Drafts.shared.preserveDraftForUndoSend()
        
        // MARK: - Private Reply (giftwrapped kind 1/1111/1244)
        if let recipientPubkey = replyInPrivateTo {
            guard !account.isNC else {
                sendNotification(.anyStatus, ("Private replies not yet supported with remote signer", "NewPost"))
                return
            }
            guard let privKey = AccountManager.shared.getPrivateKeyHex(pubkey: account.publicKey),
                  let ourkeys = try? NostrEssentials.Keys(privateKeyHex: privKey) else {
                sendNotification(.anyStatus, ("Could not access private key for giftwrapping", "NewPost"))
                return
            }
            
            // Build the NEvent normally, convert to NostrEssentials.Event, create rumor
            finalEvent.publicKey = account.publicKey
            let neEvent = finalEvent.toNostrEssentialsEvent()
            let rumorEvent = createRumor(neEvent)
            
            let ourPubkey = account.publicKey
            let recipientRelays = self.recipientDMRelays
            let ownRelays = self.ownDMRelays
            let writeRelays = Set(
                ConnectionPool.shared.connections
                    .filter { $0.value.relayData.write }
                    .map(\.key)
            )
            let fallbackRelays = recipientRelays
                .union(ownRelays)
                .union(writeRelays)
            let relaysForSelf = ownRelays.isEmpty ? fallbackRelays : ownRelays
            let relaysForRecipient = recipientRelays.isEmpty ? fallbackRelays : recipientRelays

            guard !relaysForRecipient.isEmpty else {
                sendNotification(.anyStatus, ("No relay is available for this private reply. Nothing was sent.", "NewPost"))
                return
            }

            guard beginDraftSend() else { return }
            Task {
                // Wrap and send to self (backup)
                do {
                    let selfWrap = try createGiftWrap(rumorEvent, receiverPubkey: ourPubkey, keys: ourkeys)
                    let selfWrapId = selfWrap.fallbackId()
                    
                    // Save rumor locally
                    await bg().perform {
                        let savedRumor = Event.saveEvent(event: rumorEvent, wrapId: selfWrapId, context: bg())
                        Importer.shared.existingIds[savedRumor.id] = EventState(status: .SAVED)
                        MessageParser.shared.pendingOkWrapToRumorIdMap[selfWrapId] = rumorEvent.fallbackId()
                    }
                    
                    self.sendGiftWrapToRelays(wrappedEvent: selfWrap, relays: relaysForSelf)
                    
                }
                catch {
                    L.og.error("Error wrapping private reply for self: \(error)")
                }
                
                // Wrap and send to recipient
                do {
                    let recipientWrap = try createGiftWrap(rumorEvent, receiverPubkey: recipientPubkey, keys: ourkeys)
                    
                    MessageParser.shared.pendingOkWrapToRumorIdMap[recipientWrap.fallbackId()] = rumorEvent.fallbackId()
                    
                    self.sendGiftWrapToRelays(wrappedEvent: recipientWrap, relays: relaysForRecipient)
                }
                catch {
                    L.og.error("Error wrapping private reply for recipient: \(error)")
                }
                
                await MainActor.run {
                    // Clear draft
                    Drafts.shared.draft = ""
                    Drafts.shared.restoreDraft = ""
                    
                    // Notify that this reply was saved
                    bg().perform {
                        if let savedEvent = try? Event.fetchEvent(id: rumorEvent.fallbackId(), context: bg()) {
                            if ([1,1111,1222,1244].contains(savedEvent.kind)) {
                                savedEvent.flags = "sent"
                                ViewUpdates.shared.updateNRPost.send(savedEvent)
                                DataProvider.shared().saveToDisk()
                                DispatchQueue.main.async {
                                    sendNotification(.newPostSaved, savedEvent)
                                }
                            }
                        }
                    }
                }
            }
            finishDraftSend()
            clearActiveDraftKeepingUndoSnapshot()
            
            if let replyTo {
                InteractionRecorder.shared.recordDirectInteraction(with: replyTo.nrPost.pubkey, kind: .reply)
                bg().perform { // update ui
                    guard let bgEvent = replyTo.nrPost.event else { return }
                    let replyToId = bgEvent.id
                    DispatchQueue.main.async {
                        sendNotification(.postAction, PostActionNotification(type: .replied, eventId: replyToId))
                    }
                }
            }
            
            onDismiss()
            sendNotification(.didSend)
            return
        }
        
        let lockToThisRelay: RelayData? = Drafts.shared.lockToThisRelay
        
        let cancellationId = UUID()
        if account.isNC {
            finalEvent = finalEvent.withId()

            guard beginDraftSend() else { return }
            // Save unsigned event:
            let bgContext = bg()
            bgContext.perform {
                let savedEvent = Event.saveEvent(event: finalEvent, flags: "nsecbunker_unsigned", context: bgContext)
                savedEvent.cancellationId = cancellationId
                if ([1,1111,1222,1244,6,20,22,1068,9802,30023,34235,34236].contains(savedEvent.kind)) {
                    DispatchQueue.main.async {
                        if let lockToThisRelay = lockToThisRelay, self.lockToSingleRelay {
                            sendNotification(.newSingleRelayPostSaved, (savedEvent, lockToThisRelay))
                        }
                        else {
                            sendNotification(.newPostSaved, savedEvent)
                        }
                    }
                }
                DataProvider.shared().saveToDiskNow(.bgContext)
                
                DispatchQueue.main.async {
                    RemoteSignerManager.shared.requestSignature(forEvent: finalEvent, usingAccount: account, whenSigned: { signedEvent in
                        bg().perform {
                            guard finalEvent.id == signedEvent.id else {
#if DEBUG
                                L.og.error("🏰🏰 🔴🔴 Signed event id: \(signedEvent.id) does not match what we requested \(finalEvent.id)")
#endif
                                savedEvent.flags = "nsecbunker_unsigned"
                                DispatchQueue.main.async {
                                    sendNotification(.anyStatus, ("Remote Signer altered your post before signing. Not publishing", "APP_NOTICE"))
                                }
                                return
                            }
                            savedEvent.sig = signedEvent.signature
                            savedEvent.flags = "awaiting_send"
                            savedEvent.cancellationId = cancellationId
                            ViewUpdates.shared.updateNRPost.send(savedEvent)
                            DispatchQueue.main.async {
                                _ = Unpublisher.shared.publish(signedEvent, cancellationId: cancellationId, lockToThisRelay: Drafts.shared.lockToThisRelay)
                            }
                        }
                    })
                }
            }
        }
        else {
            guard let signedEvent = try? account.signEvent(finalEvent) else {
                typingTextModel.sending = false
                sendNotification(.anyStatus, ("Could not sign post", "NewPost"))
                return
            }
            guard beginDraftSend() else { return }
            let bgContext = bg()
            bgContext.perform {
                let savedEvent = Event.saveEvent(event: signedEvent, flags: "awaiting_send", context: bgContext)
                savedEvent.cancellationId = cancellationId
                // UPDATE THINGS THAT THIS EVENT RELATES TO. LIKES CACHE ETC (REACTIONS)
                if finalEvent.kind == .reaction {
                    Event.updateReactionTo(savedEvent, context: bg()) // TODO: Revert this on 'undo'
                }
                
                DataProvider.shared().saveToDiskNow(.bgContext)
                if ([1,1111,1222,1244,6,20,22,1068,9802,30023,34235,34236].contains(savedEvent.kind)) {
                    DispatchQueue.main.async {
                        if let lockToThisRelay = lockToThisRelay, self.lockToSingleRelay {
                            sendNotification(.newSingleRelayPostSaved, (savedEvent, lockToThisRelay))
                        }
                        else {
                            sendNotification(.newPostSaved, savedEvent)
                        }
                    }
                }
            }
            _ = Unpublisher.shared.publish(signedEvent, cancellationId: cancellationId, lockToThisRelay: Drafts.shared.lockToThisRelay)
        }
        finishDraftSend()
        clearActiveDraftKeepingUndoSnapshot()

        Self.recordPublishedInteractions(replyTo: replyTo, quotePost: quotePost)
        onDismiss()
        sendNotification(.didSend)
    }

    @MainActor
    private static func recordPublishedInteractions(replyTo: ReplyTo?, quotePost: QuotePost?) {
        if let replyTo {
            InteractionRecorder.shared.recordDirectInteraction(with: replyTo.nrPost.pubkey, kind: .reply)
            let shouldRepublish = !replyTo.nrPost.isRestricted && !replyTo.nrPost.isPrivate
            
            bg().perform {
                guard let bgEvent = replyTo.nrPost.event else { return }
                let replyToNEvent = bgEvent.toNEvent()
                let replyToId = bgEvent.id
                DispatchQueue.main.async {
                    // update ui
                    sendNotification(.postAction, PostActionNotification(type: .replied, eventId: replyToId))
                    
                    // Republish post being replied to
                    if shouldRepublish {
                        Unpublisher.shared.publishNow(replyToNEvent)
                    }
                }
            }
        }
        
        if let quotePost {
            let shouldRepublish = !quotePost.nrPost.isRestricted && !quotePost.nrPost.isPrivate
            bg().perform {
                guard let bgEvent = quotePost.nrPost.event else { return }
                let quotingNEvent = bgEvent.toNEvent()
                let quotingEventId = bgEvent.id
                DispatchQueue.main.async {
                    // update ui
                    sendNotification(.postAction, PostActionNotification(type: .reposted, eventId: quotingEventId))
                    
                    // Republish post being quoted
                    if shouldRepublish {
                        Unpublisher.shared.publishNow(quotingNEvent)
                    }
                }
            }
        }
    }

    @MainActor
    private func clearActiveDraftKeepingUndoSnapshot() {
        draftSaveWork?.cancel()
        draftNeedsSave = false
        typingTextModel.loadDocument(ComposerDraft())
        Drafts.shared.clearActiveDraftAfterSchedulingSend()
    }

    @MainActor
    func sendNowAnon(replyTo: ReplyTo, onDismiss: @escaping () -> Void) async {
        guard draftSendState == .idle else { return }
        textView?.unmarkText()
        let keys: Keys
        do { keys = try Keys.newKeys() }
        catch { typingTextModel.sending = false
                sendNotification(.anyStatus, ("Could not create anon identity", "NewPost")); return }

        guard var finalEvent = buildFinalEvent(imetas: [], replyTo: replyTo, anonPubkey: keys.publicKeyHex) else {
            typingTextModel.sending = false
            sendNotification(.anyStatus, ("Could not build reply", "NewPost")); return
        }
        finalEvent.createdAt = NTimestamp(date: Date())
        guard let signed = try? finalEvent.sign(keys) else {
            typingTextModel.sending = false
            sendNotification(.anyStatus, ("Could not sign anon reply", "NewPost")); return
        }

        let realPubkeys = Set(AccountsState.shared.accounts.map { $0.publicKey })
        guard AnonReplyHelper.isAnonSendSafe(signedEvent: signed, expectedKeys: keys, realAccountPubkeys: realPubkeys) else {
            typingTextModel.sending = false
            sendNotification(.anyStatus, ("Anon reply blocked: identity check failed", "NewPost")); return
        }

        guard beginDraftSend() else { return }
        AnonReplySession.shared.register(keys.publicKeyHex)
        let parentAuthor = replyTo.nrPost.kind == 9735 ? (replyTo.nrPost.fromPubkey ?? replyTo.nrPost.pubkey) : replyTo.nrPost.pubkey
#if DEBUG
        L.og.debug("🕶️ ANON reply id: \(signed.id) anon-pubkey: \(signed.publicKey) → publishing (parentAuthor: \(parentAuthor))")
#endif
        AnonPublisher.shared.publish(signedEvent: signed, parentAuthorPubkey: parentAuthor)
        // `keys` goes out of scope here → private key discarded. publish() returns immediately;
        // relay delivery runs in the background so the composer dismisses without waiting on relays.
        finishDraftSend()
        typingTextModel.sending = false
        onDismiss()
    }

    private func buildFinalEvent(imetas: [Imeta], replyTo: ReplyTo? = nil, quotePost: QuotePost? = nil, isPreviewContext: Bool = false, anonPubkey: String? = nil, document: ComposerDraft? = nil) -> NEvent? {
        guard var nEvent = self.nEvent else { return nil }
        let publicKey: String
        if let anonPubkey {
            publicKey = anonPubkey
        } else {
            guard let account = activeAccount else { return nil }
            publicKey = account.publicKey
        }

        nEvent.publicKey = publicKey
        var pTags: [String] = []
        nEvent.createdAt = NTimestamp.init(date: Date())
        
        if nEvent.kind == .highlight {
            if let selectedAuthor = selectedAuthor {
                nEvent.tags.append(NostrTag(["p", selectedAuthor.pubkey]))
            }
        }
        
        let document = document ?? currentDocument()
        var content = replaceSemanticMentionsWithNpubs(document.semanticText)

        let publishingPoll = typingTextModel.poll != nil && anonPubkey == nil

        // Handle voice message
        if publishingPoll {
            // A poll's content is the question. Pictures and video stay on ordinary posts.
        }
        else if (nEvent.kind == .shortVoiceMessage || nEvent.kind == .shortVoiceMessageComment), let imeta = imetas.first {
            content = imeta.url
            
            var imetaParts: [String] = ["imeta", "url \(imeta.url)"]
            appendEncryptedIMetaFields(for: imeta, to: &imetaParts)
            appendFallbackIMetaFields(for: imeta, to: &imetaParts)
            if let duration = typingTextModel.voiceRecording?.duration {
                imetaParts.append("duration \(duration)")
            }
            if let waveform = typingTextModel.voiceRecording?.samples, !waveform.isEmpty {
                imetaParts.append("waveform \(waveform.map { String($0) }.joined(separator: " "))")
            }
            if let hash = imeta.hash, !hash.isEmpty {
                imetaParts.append("sha256 \(hash)")
            }

            nEvent.tags.append(NostrTag(imetaParts))
        }
        
        // Handle short video (vine)
        else if nEvent.kind == .shortVideos, let videoImeta = imetas.first(where: { isLikelyVideoURL($0.url) }) ?? imetas.first {
            // title tag holds the caption, content is left empty (openvine convention)
            let caption = content
            content = ""
            
            // d tag - use hash as identifier
            let dValue = videoImeta.hash ?? UUID().uuidString
            nEvent.tags.append(NostrTag(["d", dValue]))
            
            // title tag (caption)
            nEvent.tags.append(NostrTag(["title", caption]))
            
            // published_at
            let publishedAt = String(Int(Date().timeIntervalSince1970))
            nEvent.tags.append(NostrTag(["published_at", publishedAt]))
            
            // duration tag
            if let videoDuration = typingTextModel.vineVideoDuration {
                nEvent.tags.append(NostrTag(["duration", String(Int(videoDuration))]))
            }
            
            // alt tag
            nEvent.tags.append(NostrTag(["alt", caption.isEmpty ? "Vertical Video" : caption]))
            
            // client tag
            nEvent.tags.append(NostrTag(["client", "nostur"]))
            
            // imeta tag
            var imetaParts: [String] = ["imeta", "url \(videoImeta.url)"]
            appendEncryptedIMetaFields(for: videoImeta, defaultMimeType: "video/mp4", to: &imetaParts)
            appendFallbackIMetaFields(for: videoImeta, to: &imetaParts)
            if let thumbnailURL = imetas.first(where: { !isLikelyVideoURL($0.url) })?.url, !thumbnailURL.isEmpty {
                imetaParts.append("image \(thumbnailURL)")
            }
            if let dim = videoImeta.dim, !dim.isEmpty {
                imetaParts.append("dim \(dim)")
            }
            else if let dim = typingTextModel.vineVideoDim, !dim.isEmpty {
                imetaParts.append("dim \(dim)")
            }
            if let hash = videoImeta.hash, !hash.isEmpty {
                imetaParts.append("x \(hash)")
            }
            if let blurhash = videoImeta.blurhash, !blurhash.isEmpty {
                imetaParts.append("blurhash \(blurhash)")
            }
            nEvent.tags.append(NostrTag(imetaParts))
        }
        
        // Handle images
        else if !imetas.isEmpty || !remoteIMetas.isEmpty {
            
            var prepend: String = ""
            
            // imetas from local uploaded / pasted images
            for imeta in imetas {
              
                
                // kind:20 should not have pictures in .content, but we make backward compatible kind:1 + k-tag=20 so we add images at the top (if only 1 image)
                if nEvent.kind == .picture && imetas.count < 2 {
                    prepend += "\(imeta.url)\n"
                }
                else { // Add pictures at the end. (normal kind 1) or if there are multiple images
                    content += "\n\(imeta.url)"
                }
                
                var imetaParts: [String] = ["imeta", "url \(imeta.url)"]
                appendEncryptedIMetaFields(for: imeta, to: &imetaParts)
                appendFallbackIMetaFields(for: imeta, to: &imetaParts)
                if let dim = imeta.dim, !dim.isEmpty {
                    imetaParts.append("dim \(dim)")
                }
                if let blurhash = imeta.blurhash, !blurhash.isEmpty {
                    imetaParts.append("blurhash \(blurhash)")
                }
                if let hash = imeta.hash, !hash.isEmpty {
                    imetaParts.append("sha256 \(hash)")
                }
                if let alt = imeta.alt, !alt.isEmpty {
                    imetaParts.append("alt \(alt)")
                }

                nEvent.tags.append(NostrTag(imetaParts))
            }
            
            if nEvent.kind == .picture {
                content = prepend + content
            }
            
            // imetas from included image urls (generated from MediaContentView)
            for (key: imageUrl, value: imeta) in remoteIMetas {
                if content.contains(imageUrl) {
                    
                    let imetaParts = PreviewMediaMetadata.tag(url: imageUrl, metadata: imeta)
                    nEvent.tags.append(NostrTag(imetaParts))
                    
                }
            }
        }
        
        // Handle preview images
        if isPreviewContext && !publishingPoll {
            // Preview doesn't have image urls yet (is before upload), so we still render from local
            
            // kind:20 (images on top)
            if nEvent.kind == .picture {
                var images = ""
                for index in typingTextModel.pastedImages.indices {
                    images = images + "\n--@!^@\(index)@^!@--"
                }
                
                // More than 1 image? Put text first
                if typingTextModel.pastedImages.count > 1 {
                    content = content + images
                }
                else { // Else picture first, text caption below
                    content = images + content
                }
            }
            else { // other kinds (images below content)
                for index in typingTextModel.pastedImages.indices {
                    content = content + "\n--@!^@\(index)@^!@--"
                }
                
                for index in typingTextModel.pastedVideos.indices {
                    content = content + "\n-V-@!^@\(index)@^!@-V-"
                }
                
            }
        }
        
        // @npubs to nostr:npub and return pTags
        let (contentNpubsReplaced, atNpubs) = replaceAtWithNostr(content)
        content = contentNpubsReplaced
        let atPtags = atNpubs.compactMap { Keys.hex(npub: $0) }
        
        // Scan for any nostr:npub and return pTags
        let npubs = getNostrNpubs(content)
        let nostrNpubTags = npubs.compactMap { Keys.hex(npub: $0) }
        
        // Scan for any nostr:note1 or nevent1 and return q tags
        let qTags = Set(getQuoteTags(content)) // TODO: Should resolve p-tags from quoted events and include those too.
        
        // #hashtags to .t tags
        nEvent = putHashtagsInTags(nEvent, content: content)

        var unselectedPtags = typingTextModel.unselectedMentions.map { $0.pubkey }
        
        // always include the .p of pubkey we are replying to (not required by spec, but more healthy for nostr)
        if let requiredP = requiredP { // when replying to zap requiredP is already set from .fromPubkey (not .pubkey) in .loadReplyTo()
            pTags.append(requiredP)
            unselectedPtags.removeAll(where: { $0 == requiredP })
        }
        
        if let replyTo, let replyToMain = replyTo.nrPost.event?.toMain()  {
            // pTags from replyTo.pTags
            let replyToPTags = if replyTo.nrPost.kind == 9735 {
                replyToMain.pTags() // don't include .pubkey (zapper wallet) when replying to zap
            } else {
                replyToMain.pTags() + [replyToMain.pubkey]
            }
            pTags.append(contentsOf: replyToPTags)
        }
        
        // Merge and deduplicate all p pubkeys, remove all unselected p pubkeys and turn into NostrTag
        let nostrTags = Set(pTags + atPtags + nostrNpubTags)
            .subtracting(Set(unselectedPtags))
            .map { NostrTag(["p", $0]) }
        
        nEvent.tags.append(contentsOf: nostrTags)
        
        // If we are quote reposting, include the quoted post as nostr:nevent at the end
        if let quotePost, let quotePostMain = quotePost.nrPost.event?.toMain() {
            
            let relayHint: String? = resolveRelayHint(forPubkey: quotePost.nrPost.pubkey, receivedFromRelays: quotePostMain.relays_).first
            
            if let si = try? NostrEssentials.ShareableIdentifier("nevent", id: quotePost.nrPost.id, kind: Int(quotePost.nrPost.kind), pubkey: quotePost.nrPost.pubkey, relays: [relayHint].compactMap { $0 }) {
                content = (content + "\nnostr:" + si.identifier)
            }
            else if let note1id = note1(quotePost.nrPost.id) {
                content = (content + "\nnostr:" + note1id)
            }
            
            nEvent.tags.insert(NostrTag(["q", quotePost.nrPost.id, relayHint ?? "", quotePost.nrPost.pubkey]), at: 0)
            
            if !nEvent.pTags().contains(quotePost.nrPost.pubkey) {
                nEvent.tags.append(NostrTag(["p", quotePost.nrPost.pubkey]))
            }
        }
        
        qTags.forEach { qTag in
            nEvent.tags.append(NostrTag(["q", qTag]))
        }
        
        if let replyTo, NIP22_COMMENT_KINDS.contains(nEvent.kind.id) { // NIP-22 COMMENT HANDLING
            nEvent = addRootScopeTags(nEvent: nEvent, replyTo: replyTo, anon: anonPubkey != nil)
            nEvent = addReplyToTags(nEvent: nEvent, replyTo: replyTo, anon: anonPubkey != nil)
        }

        if let recipientPubkey = replyInPrivateTo {
            nEvent = restrictPrivateReplyPTags(nEvent, to: recipientPubkey)
        }
        
        if (SettingsStore.shared.replaceNsecWithHunter2Enabled) {
            content = replaceNsecWithHunter2(content)
        }

        if anonPubkey == nil {
            let usedEmojiShortcodes = extractCustomEmojiShortcodes(from: content)
            for shortcode in usedEmojiShortcodes {
                guard let emojiURL = document.emojiURLs[shortcode] ?? customEmojiURLByShortcode[shortcode] else { continue }
                let emojiTag = NostrTag(["emoji", shortcode, emojiURL.absoluteString])
                let alreadyPresent = nEvent.tags.contains(where: {
                    $0.type == "emoji" && $0.tag[safe: 1] == shortcode && $0.tag[safe: 2] == emojiURL.absoluteString
                })
                if !alreadyPresent {
                    nEvent.tags.append(emojiTag)
                }
            }
        }
        
        let lockToThisRelay: RelayData? = Drafts.shared.lockToThisRelay

        if anonPubkey == nil, lockToThisRelay != nil, lockToSingleRelay {
            nEvent.tags.append(NostrTag(["-"]))
        }
        
        if nEvent.kind == .picture { // Turn kind:20 picture-first event into backward compatible kind:1
            nEvent.kind = .textNote
            nEvent.tags.append(NostrTag(["k", "20"]))
        }
        var pollContent: String?
        if publishingPoll, let poll = typingTextModel.poll {
            guard let built = poll.builtEvent(question: content, relays: pollAdvertisedRelays(accountPubkey: publicKey), now: Date(timeIntervalSince1970: TimeInterval(nEvent.createdAt.timestamp))) else {
                return nil
            }
            nEvent.kind = .poll
            nEvent.tags.append(contentsOf: built.tags.map { NostrTag($0) })
            pollContent = built.content
        }

        if anonPubkey == nil,
           SettingsStore.shared.postUserAgentEnabled,
           !SettingsStore.shared.excludedUserAgentPubkeys.contains(nEvent.publicKey) {
            nEvent.tags.append(NostrTag(["client", NIP89_APP_NAME, NIP89_APP_REFERENCE]))
        }
        
        if nEvent.kind == .highlight { // for highlight the content is in the comment tag
            nEvent.tags.append(NostrTag(["comment", content]))
        }
        else {
            nEvent.content = pollContent ?? content
        }
        
        return nEvent
    }

    /// Relays named on the poll. The event itself still publishes through the normal write path.
    private func pollAdvertisedRelays(accountPubkey: String) -> [String] {
        let lockURL = lockToSingleRelay ? Drafts.shared.lockToThisRelay?.url : nil
        return PollRelayContext.advertisedRelays(accountPubkey: accountPubkey, lockURL: lockURL)
    }
    
    private func sendGiftWrapToRelays(wrappedEvent: NostrEssentials.Event, relays: Set<String>) {
        for relay in relays {
            if ConnectionPool.shared.connections[relay] != nil {
                ConnectionPool.shared.sendMessage(
                    NosturClientMessage(
                        clientMessage: NostrEssentials.ClientMessage(type: .EVENT, event: wrappedEvent),
                        relayType: .WRITE,
                        nEvent: NEvent.fromNostrEssentialsEvent(wrappedEvent)
                    ),
                    relays: [RelayData(read: false, write: true, search: false, auth: false, url: relay, excludedPubkeys: [])]
                )
            }
            else {
                if let msg = NostrEssentials.ClientMessage(type: .EVENT, event: wrappedEvent).json() {
                    Task { @MainActor in
                        ConnectionPool.shared.sendEphemeralMessage(
                            msg,
                            relay: relay,
                            write: true
                        )
                    }
                }
            }
        }
    }
    
    func showPreview(quotePost: QuotePost? = nil, replyTo: ReplyTo? = nil) {
        textView?.unmarkText()
        
        guard var finalNEventWithId = buildFinalEvent(imetas: [], replyTo: replyTo, quotePost: quotePost, isPreviewContext: true) else { return }
        if finalNEventWithId.id.isEmpty {
            finalNEventWithId = finalNEventWithId.withId()
        }
        let isPrivatePreview = isReplyInPrivate

        bg().perform { [weak self] in
            guard let self else { return }
            let previewEvent = createPreviewEvent(finalNEventWithId, isPrivate: isPrivatePreview)
            if (!self.typingTextModel.pastedImages.isEmpty) {
                previewEvent.previewImages = self.typingTextModel.pastedImages
            }
            if (!self.typingTextModel.pastedVideos.isEmpty) {
                previewEvent.previewVideos = self.typingTextModel.pastedVideos
            }
            let nrPost = NRPost(event: previewEvent, withFooter: false)
            DispatchQueue.main.async { [weak self] in
                self?.previewNEvent = finalNEventWithId
                self?.previewNRPost = nrPost
            }
            bg().delete(previewEvent)
        }
    }
    
    func selectContactSearchResult(_ nrContact: NRContact, for query: ComposerCompletion) {
        guard let textView, shownMention == query,
              activeCompletion(trigger: "@", in: textView) == query else { return }
        let mentionName = nrContact.anyName
        let replacement = composerMention(
            name: mentionName,
            pubkey: nrContact.pubkey
        )
        guard textView.replaceTextStorageCharacters(
            in: query.range,
            with: replacement,
            undoActionName: "Mention"
        ) != nil else { return }

        // Update the available contacts and selected mentions
        availableContacts.insert(nrContact)
        typingTextModel.selectedMentions.insert(nrContact)
        resetCompletion()
        contactSearchResults = []
        term = ""
    }
    
    private func refreshCompletion(in textView: UITextView) {
        guard textView.markedTextRange == nil, !anonMode else {
            resetCompletion()
            return
        }
        if let query = activeCompletion(trigger: ":", in: textView) {
            guard shownEmoji != query else { return }
            shownEmoji = query
            shownMention = nil
            let emojiTerm = query.term
            mentioning = false
            cancelContactSearch()
            term = ""
            emojiTypingTerm = emojiTerm
            refreshCustomEmojiSearchResults(for: emojiTerm)
            let shouldShow = true
            if shouldShow != showCustomEmojiPicker {
                showCustomEmojiPicker = shouldShow
            }
            maybeAutoFetchEmojiSetsIfNeeded()
            if showMentioning {
                showMentioning = false
            }
            return
        }
        else if showCustomEmojiPicker {
            dismissCustomEmojiPicker()
        }

        if let query = activeCompletion(trigger: "@", in: textView) {
            guard shownMention != query else { return }
            shownMention = query
            mentioning = true
            term = query.term
            let normalizedTerm = query.term.trimmingCharacters(in: .whitespacesAndNewlines)
            if normalizedTerm.isEmpty {
                cancelContactSearch()
                contactSearchResults = []
            } else {
                // Refine the previous results while the new bounded lookup is running.
                searchContacts(normalizedTerm)
            }
        }
        else {
            shownMention = nil
            if mentioning {
                mentioning = false
            }
            cancelContactSearch()
        }
        
        let showMentioning = mentioning && !filteredContactSearchResults.isEmpty
        if showMentioning != self.showMentioning { // check first to reduce rerendering
            self.showMentioning = showMentioning
        }
    }

    func dismissCustomEmojiPicker() {
        shownEmoji = nil
        showCustomEmojiPicker = false
        emojiTypingTerm = ""
    }

    func selectCustomEmoji(_ customEmoji: ComposerCustomEmoji, for query: ComposerCompletion) {
        guard let textView, shownEmoji == query,
              activeCompletion(trigger: ":", in: textView) == query else { return }
        let replacement = ":\(customEmoji.shortcode): "
        guard textView.replaceTextStorageCharacters(
            in: query.range,
            with: replacement,
            undoActionName: "Emoji"
        ) != nil else { return }

        selectedCustomEmojiURLByShortcode[customEmoji.shortcode] = customEmoji.url
        markCustomEmojiAsRecentlyUsed(customEmoji)
        dismissCustomEmojiPicker()
    }
    
    private func searchContacts(_ mentionTerm: String) {
        contactSearchRevision += 1
        let searchRevision = contactSearchRevision
        contactSearchTask?.cancel()
        contactSearchCancellationToken?.cancel()
        let cancellationToken = SearchCancellationToken()
        contactSearchCancellationToken = cancellationToken
        contactSearchTask = Task { @MainActor [weak self] in
            let contactStage = await SearchModel.searchContacts(
                mentionTerm,
                cancellationToken: cancellationToken
            )
            guard let self,
                  !Task.isCancelled,
                  !cancellationToken.isCancelled,
                  self.contactSearchRevision == searchRevision,
                  self.mentioning,
                  let view = self.textView, let shownMention = self.shownMention,
                  activeCompletion(trigger: "@", in: view) == shownMention else {
                return
            }
            self.contactSearchResults = contactStage.contacts
            self.showMentioning = !self.filteredContactSearchResults.isEmpty
        }
    }

    private func cancelContactSearch() {
        contactSearchTask?.cancel()
        contactSearchTask = nil
        contactSearchCancellationToken?.cancel()
        contactSearchCancellationToken = nil
    }

    private func loadCustomEmojisFromFollowedSets() {
        guard let activeAccount else {
            availableCustomEmojis = []
            customEmojiURLByShortcode = [:]
            customEmojiSearchResults = []
            return
        }

        let accountPubkey = activeAccount.publicKey
        loadRecentCustomEmojiIds(for: accountPubkey)
        let followedPubkeys = activeAccount.followingPubkeys.union(activeAccount.privateFollowingPubkeys)
        let savedSetKeys = SavedCustomEmojiSetsStore.shared.savedSetKeys(for: accountPubkey)
        let savedSetOwnerPubkeys = SavedCustomEmojiSetsStore.shared.savedOwnerPubkeys(for: accountPubkey)
        let candidatePubkeys = Array(followedPubkeys.union(savedSetOwnerPubkeys))

        guard !candidatePubkeys.isEmpty else {
            availableCustomEmojis = []
            customEmojiURLByShortcode = [:]
            customEmojiSearchResults = []
            return
        }

        bg().perform {
            let fr = Event.fetchRequest()
            fr.sortDescriptors = [NSSortDescriptor(keyPath: \Event.created_at, ascending: false)]
            fr.predicate = NSPredicate(format: "kind == 30030 AND mostRecentId == nil AND pubkey IN %@", candidatePubkeys)
            fr.fetchLimit = 1500

            let events = (try? bg().fetch(fr)) ?? []
            var seen = Set<String>()
            var loaded: [ComposerCustomEmoji] = []
            var urlMap: [String: URL] = [:]

            for event in events {
                let setKey = SavedCustomEmojiSetsStore.setKey(ownerPubkey: event.pubkey, dTag: event.dTag, eventId: event.id)
                let isFromFollow = followedPubkeys.contains(event.pubkey)
                let isSavedSet = savedSetKeys.contains(setKey)
                guard isFromFollow || isSavedSet else { continue }

                let setTitle = self.customEmojiSetTitle(for: event)
                let setId = "\(event.pubkey):\(event.dTag.isEmpty ? event.id : event.dTag)"
                let setAuthor = self.customEmojiSetAuthor(forPubkey: event.pubkey)
                for tag in event.fastTags where tag.0 == "emoji" {
                    let shortcode = tag.1
                    guard NIP30CustomEmoji.isValidShortcode(shortcode) else { continue }
                    guard let rawURL = tag.2, let url = URL(string: rawURL) else { continue }
                    let id = "\(setId)|\(ComposerCustomEmoji.id(shortcode: shortcode, url: url))"
                    guard !seen.contains(id) else { continue }
                    seen.insert(id)
                    loaded.append(ComposerCustomEmoji(shortcode: shortcode, url: url, pubkey: event.pubkey, createdAt: event.created_at, setId: setId, setTitle: setTitle, setAuthor: setAuthor))
                    if urlMap[shortcode] == nil {
                        urlMap[shortcode] = url
                    }
                }
            }

            Task { @MainActor in
                self.availableCustomEmojis = loaded
                self.customEmojiURLByShortcode = urlMap
                self.refreshCustomEmojiSearchResults(for: self.emojiTypingTerm)
            }
        }
    }

    func findMoreEmojiSetsFromRelays() {
        guard !isFindingMoreEmojiSets else { return }
        guard let activeAccount else { return }
        let followedPubkeys = activeAccount.followingPubkeys.union(activeAccount.privateFollowingPubkeys)
            .union([activeAccount.publicKey])
        guard !followedPubkeys.isEmpty else { return }

        isFindingMoreEmojiSets = true
        let authors = Set(followedPubkeys)
        let filters = Filters(authors: authors, kinds: [30030], limit: 500)

        let reqTask = ReqTask(
            debounceTime: 2.5,
            timeout: 8.0,
            prefix: "EMOJISETS-",
            reqCommand: { taskId in
                nxReq(filters, subscriptionId: taskId, isActiveSubscription: false, useOutbox: true)
                nxReq(filters, subscriptionId: "\(taskId)-S", isActiveSubscription: false, relayType: .SEARCH_ONLY)
            },
            processResponseCommand: { [weak self] _, _, _ in
                Task { @MainActor [weak self] in
                    self?.isFindingMoreEmojiSets = false
                    self?.loadCustomEmojisFromFollowedSets()
                }
            },
            timeoutCommand: { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.isFindingMoreEmojiSets = false
                    self?.loadCustomEmojisFromFollowedSets()
                }
            }
        )

        Backlog.shared.add(reqTask)
        reqTask.fetch()
    }

    private func maybeAutoFetchEmojiSetsIfNeeded() {
        guard showCustomEmojiPicker else { return }
        guard customEmojiSearchResults.isEmpty else { return }
        guard !isFindingMoreEmojiSets else { return }
        guard let activeAccount else { return }

        let accountPubkey = activeAccount.publicKey
        guard !didAutoFetchEmptyEmojiPickerForAccountPubkeys.contains(accountPubkey) else { return }

        let followedPubkeys = activeAccount.followingPubkeys
            .union(activeAccount.privateFollowingPubkeys)
            .union([accountPubkey])
        guard !followedPubkeys.isEmpty else { return }

        didAutoFetchEmptyEmojiPickerForAccountPubkeys.insert(accountPubkey)
        findMoreEmojiSetsFromRelays()
    }

    private func refreshCustomEmojiSearchResults(for searchTerm: String) {
        let normalizedTerm = searchTerm.lowercased()
        let filtered: [ComposerCustomEmoji] = if normalizedTerm.isEmpty {
            availableCustomEmojis
        }
        else {
            availableCustomEmojis.filter { $0.shortcode.lowercased().contains(normalizedTerm) }
        }

        let recentIndex = Dictionary(uniqueKeysWithValues: recentCustomEmojiIds.enumerated().map { ($1, $0) })
        customEmojiSearchResults = filtered.sorted { lhs, rhs in
            let lhsId = ComposerCustomEmoji.id(shortcode: lhs.shortcode, url: lhs.url)
            let rhsId = ComposerCustomEmoji.id(shortcode: rhs.shortcode, url: rhs.url)
            let lhsRecent = recentIndex[lhsId]
            let rhsRecent = recentIndex[rhsId]
            if lhsRecent != nil || rhsRecent != nil {
                return (lhsRecent ?? Int.max) < (rhsRecent ?? Int.max)
            }
            if lhs.shortcode != rhs.shortcode {
                return lhs.shortcode.localizedCaseInsensitiveCompare(rhs.shortcode) == .orderedAscending
            }
            return lhs.createdAt > rhs.createdAt
        }
    }

    private func markCustomEmojiAsRecentlyUsed(_ customEmoji: ComposerCustomEmoji) {
        guard let activeAccount else { return }
        let id = ComposerCustomEmoji.id(shortcode: customEmoji.shortcode, url: customEmoji.url)
        recentCustomEmojiIds.removeAll(where: { $0 == id })
        recentCustomEmojiIds.insert(id, at: 0)
        if recentCustomEmojiIds.count > 120 {
            recentCustomEmojiIds = Array(recentCustomEmojiIds.prefix(120))
        }
        UserDefaults.standard.set(recentCustomEmojiIds, forKey: recentCustomEmojiDefaultsKey(pubkey: activeAccount.publicKey))
    }

    private func loadRecentCustomEmojiIds(for pubkey: String) {
        recentCustomEmojiIds = UserDefaults.standard.stringArray(forKey: recentCustomEmojiDefaultsKey(pubkey: pubkey)) ?? []
    }

    private func recentCustomEmojiDefaultsKey(pubkey: String) -> String {
        "recent_custom_emojis_\(pubkey)"
    }

    private func extractCustomEmojiShortcodes(from content: String) -> Set<String> {
        let range = NSRange(content.startIndex..<content.endIndex, in: content)
        var shortcodes = Set<String>()
        for match in NIP30CustomEmoji.shortcodeRegex.matches(in: content, options: [], range: range) {
            guard let shortcodeRange = Range(match.range(at: 1), in: content) else { continue }
            shortcodes.insert(String(content[shortcodeRange]))
        }
        return shortcodes
    }

    private func customEmojiSetTitle(for event: Event) -> String {
        if let titleTag = event.fastTags.first(where: { $0.0 == "title" })?.1.trimmingCharacters(in: .whitespacesAndNewlines), !titleTag.isEmpty {
            return titleTag
        }
        if !event.dTag.isEmpty {
            return event.dTag
        }
        return "Emoji set"
    }

    private func customEmojiSetAuthor(forPubkey pubkey: String) -> String {
        if let contact = Contact.fetchByPubkey(pubkey, context: bg()) {
            return contact.anyName
        }
        return String(pubkey.prefix(12))
    }
    
    func loadQuotingEvent(initialText: String? = nil) {
        // Keep untouched suggestions out of the shared draft until the user edits them.
        if let initialText, typingTextModel.document == ComposerDraft(), typingTextModel.poll == nil {
            typingTextModel.loadDocument(ComposerDraft(text: initialText + "\n\n"))
        }
        anonMode = false
        typingTextModel.clearAnonState()
        var newQuoteRepost = NEvent(content: typingTextModel.text)
        newQuoteRepost.kind = .textNote
        nEvent = newQuoteRepost
    }

    @MainActor
    func loadReplyTo(_ replyTo: ReplyTo) {
        anonMode = false
        typingTextModel.clearAnonState()
        requiredP = if replyTo.nrPost.kind == 9735 { // if we reply to zap then the requiredP is not the zapper (wallet). Use fromPubkey.
            replyTo.nrPost.fromPubkey ?? replyTo.nrPost.pubkey
        } else {
            replyTo.nrPost.pubkey
        }
        
        var newReply = NEvent(content: typingTextModel.text)
        
        if Set([1222,1244]).contains(replyTo.nrPost.kind) {
            newReply.kind = .shortVoiceMessageComment // 1244
        }
        else if NIP22_ROOT_KINDS.contains(Int(replyTo.nrPost.kind)) {
            newReply.kind = .comment // 1111
        }
        else if Int(replyTo.nrPost.kind) == 1111 { // comment on comment should also be 1111
            newReply.kind = .comment // 1111
        }
        else {
            newReply.kind = .textNote // 1
        }
        
        // If we reply to ourselve we need to walk up to the parents until we find the original author who needs to receive the private reply
        guard let activeAccountPubkey = activeAccount?.publicKey ?? account()?.publicKey else {
            return
        }
        
        // Fetch DM relays for recipient to enable private reply option
        let recipientPubkey = if replyTo.nrPost.pubkey == activeAccountPubkey {
            (originalPrivateReplyTo(replyTo.nrPost) ?? replyTo.nrPost.pubkey)
        } else {
            replyTo.nrPost.pubkey
        }
        privateReplyRecipient = recipientPubkey
        
        // Private replies carry their recipient as part of the privacy state. This
        // makes "private, but recipient unknown" an unrepresentable state.
        if replyTo.nrPost.isPrivate {
            replyPrivacy = .privateReply(to: recipientPubkey, locked: true)
            requiredP = recipientPubkey
        }
        
        
        Task { @MainActor in
            var recipientRelays = await getDMrelays(for: recipientPubkey)
            let ownRelays = await getDMrelays(for: activeAccountPubkey)
            self.recipientDMRelays = recipientRelays
            self.ownDMRelays = ownRelays
            
            // Local-only lookup is not enough: kind 10050 (DM relay list) is only
            // fetched when opening a profile (or DM flows). Without it, canReplyInPrivate
            // stays false and the lock stays disabled. Fetch from relays when missing.
            // Outbox + search run in parallel (timeout 2.0s each) so worst case is ~2s,
            // not sequential 5s.
            guard recipientRelays.isEmpty, !(self.activeAccount?.isNC ?? false) else { return }
            
            self.isFetchingRecipientDMRelays = true
            defer { self.isFetchingRecipientDMRelays = false }
            
            let filters = Filters(
                authors: [recipientPubkey],
                kinds: [10050],
                limit: 5
            )
            await withTaskGroup(of: Void.self) { group in
                group.addTask {
                    _ = try? await relayReq(filters, timeout: 2.0, useOutbox: true)
                }
                group.addTask {
                    _ = try? await relayReq(filters, timeout: 2.0, relayType: .SEARCH_ONLY)
                }
            }
            
            recipientRelays = await getDMrelays(for: recipientPubkey)
            
            // Composer may have switched to another reply while we were fetching
            guard self.privateReplyRecipient == recipientPubkey else { return }
            if !recipientRelays.isEmpty {
                self.recipientDMRelays = recipientRelays
            }
        }
        
        bg().perform {
            guard let replyToEvent = replyTo.nrPost.event else { return }
            let existingPtags = replyToEvent.pTags() + [replyTo.nrPost.pubkey]
            
            let availableContacts: [NRContact] = Set(Contact.fetchByPubkeys(existingPtags, context: bg()))
                .map { NRContact.instance(of: $0.pubkey, contact: $0) }
            
            if replyTo.nrPost.kind == 9735 { // When replying to zap, only notify .fromPubkey. Unselect all other Ps (including zapper wallet .pubkey)
                let unselectedMentions = Set(availableContacts.filter { $0.pubkey != replyTo.nrPost.fromPubkey })
                Task { @MainActor in
                    self.typingTextModel.unselectedMentions = unselectedMentions
                }
            }
            
            let replyToNrContact: NRContact? = if replyTo.nrPost.kind == 9735, let fromPubkey = replyTo.nrPost.fromPubkey {
                NRContact.fetch(fromPubkey) // replying to zap is always notifying only .fromPubkey
            } else if replyTo.nrPost.kind != 9735, let contact = replyToEvent.contact {
                NRContact.fetch(contact.pubkey, contact: contact)
            }
            else {
                nil
            }
            
            Task { @MainActor in
                if replyTo.nrPost.kind == 9735 { // When replying to zap, only notify .fromPubkey.
                    self.availableContacts = Set([replyToNrContact].compactMap { $0 } + [])
                    self.typingTextModel.selectedMentions = Set([replyToNrContact].compactMap { $0 } + [])
                }
                else {
                    self.availableContacts = Set([replyToNrContact].compactMap { $0 } + availableContacts)
                    self.typingTextModel.selectedMentions = Set([replyToNrContact].compactMap { $0 } + availableContacts)
                }
            }
            
            if !NIP22_COMMENT_KINDS.contains(newReply.kind.id) { // Original NIP-10 root/reply handling for non-NIP-22 kinds
                        
                let root = TagsHelpers(replyToEvent.tags()).replyToRootEtag()
                
                if (root != nil) { // ADD "ROOT" + "REPLY"
                    let newRootTag = NostrTag(["e", root!.tag[1], "", "root"]) // TODO RECOMMENDED RELAY HERE
                    newReply.tags.append(newRootTag)
                    
                    let newReplyTag = NostrTag(["e", replyToEvent.id, "", "reply"])
                    
                    newReply.tags.append(newReplyTag)
                }
                else { // ADD ONLY "ROOT"
                    let newRootTag = NostrTag(["e", replyToEvent.id, "", "root"])
                    newReply.tags.append(newRootTag)
                }
                
                let rootA = replyToEvent.toNEvent().replyToRootAtag()
                
                if (rootA != nil) { // ADD EXISTING "ROOT" (aTag) FROM REPLYTO
                    let newRootATag = NostrTag(["a", rootA!.tag[1], "", "root"]) // TODO RECOMMENDED RELAY HERE
                    newReply.tags.append(newRootATag)
                }
                else if replyToEvent.kind == 30023 { // ADD ONLY "ROOT" (aTag) (DIRECT REPLY TO ARTICLE)
                    let newRootTag = NostrTag(["a", replyToEvent.aTag, "", "root"]) // TODO RECOMMENDED RELAY HERE
                    newReply.tags.append(newRootTag)
                }
            }

            Task { @MainActor in
                self.nEvent = newReply
            }
        }
    }
    
    func prepareDocument(initialText: String?, directMention: NRContact?, accountPubkey: String?, restoreProofDraft: Bool = false) {
        if initialText == nil, directMention == nil {
            if restoreProofDraft {
                if let recovered = Drafts.shared.loadRecoveredProofPostIfNeeded() {
                    selectedCustomEmojiURLByShortcode = recovered.emojiURLs
                    typingTextModel.loadDocument(recovered)
                }
                typingTextModel.poll = typingTextModel.document.poll
            }
            return
        }
        var document = initialText.map { ComposerDraft(text: $0) } ?? typingTextModel.document
        if let directMention, let accountPubkey, accountPubkey != directMention.pubkey {
            let prefix = composerMention(name: directMention.anyName, pubkey: directMention.pubkey)
            let offset = prefix.length
            document.mentions = prefix.nosturMentionRuns().map {
                ComposerMentionRecord(location: $0.range.location, length: $0.range.length, pubkey: $0.pubkey, text: $0.text)
            } + document.mentions.map {
                ComposerMentionRecord(location: $0.location + offset, length: $0.length, pubkey: $0.pubkey, text: $0.text)
            }
            document.text = prefix.string + document.text
            availableContacts.insert(directMention)
            typingTextModel.selectedMentions.insert(directMention)
        }
        selectedCustomEmojiURLByShortcode = document.emojiURLs
        typingTextModel.loadDocument(document)
        scheduleDraftSave()
    }

    func attachTextView(_ textView: SystemTextView) {
        self.textView = textView
        attachedDocumentRevision = typingTextModel.documentRevision
    }

    func detachTextView(_ textView: UITextView) {
        guard self.textView === textView else { return }
        flushDraft()
        completionWork?.cancel()
        self.textView = nil
    }

    func insertGIFURL(_ url: String) {
        guard let textView else { return }
        textView.unmarkText()
        _ = textView.replaceTextStorageCharacters(
            in: NSRange(location: textView.textStorage.length, length: 0),
            with: url + "\n",
            undoActionName: String(localized: "GIF")
        )
    }

    private func currentDocument() -> ComposerDraft {
        let text = typingTextModel.text
        let mentions: [ComposerMentionRecord]
        if let textView, attachedDocumentRevision == typingTextModel.documentRevision, textView.markedTextRange == nil,
           textView.text.utf16.elementsEqual(text.utf16) {
            mentions = textView.textStorage.nosturMentionRuns().map {
                ComposerMentionRecord(location: $0.range.location, length: $0.range.length, pubkey: $0.pubkey, text: $0.text)
            }
        } else if typingTextModel.document.text.utf16.elementsEqual(text.utf16) {
            mentions = typingTextModel.document.mentions
        } else {
            mentions = []
        }
        return ComposerDraft(text: text, mentions: mentions, emojiURLs: selectedCustomEmojiURLByShortcode, poll: typingTextModel.poll)
    }

#if DEBUG
    /// Build a reply NEvent fixture synchronously, bypassing loadReplyTo's async assignment.
    func buildAnonEventForTesting(replyToEventId: String, replyToPubkey: String, content: String, anonPubkey: String) -> NEvent? {
        var reply = NEvent(content: content)
        reply.kind = .textNote
        reply.tags = [
            NostrTag(["e", replyToEventId, "", "root"]),
            NostrTag(["p", replyToPubkey]),
        ]
        self.nEvent = reply
        self.typingTextModel.text = content
        return buildFinalEvent(imetas: [], anonPubkey: anonPubkey)
    }
#endif
}

func composerMention(name: String, pubkey: String) -> NSAttributedString {
    let visibleMention = "@\(name)"
    let attributedMention = NSMutableAttributedString(string: visibleMention + " ")
    attributedMention.addAttribute(
        .nosturMentionPubkey,
        value: pubkey,
        range: NSRange(location: 0, length: (visibleMention as NSString).length)
    )
    return attributedMention
}

func mentionTerm(_ text: String, textView: SystemTextView?) -> String? {
    guard let textView else { return nil }
    return mentionQueryTerm(
        in: text,
        cursorUTF16Location: textView.selectedRange.location,
        attributedText: textView.textStorage
    )
}

func mentionQueryTerm(
    in text: String,
    cursorUTF16Location: Int,
    attributedText: NSAttributedString? = nil
) -> String? {
    let nsText = text as NSString
    guard cursorUTF16Location <= nsText.length else { return nil }
    let start = max(0, cursorUTF16Location - 256)
    let queryRange = NSRange(location: start, length: cursorUTF16Location - start)
    let atRange = nsText.range(of: "@", options: .backwards, range: queryRange)
    guard atRange.location != NSNotFound else { return nil }

    if atRange.location > 0 {
        let previousUTF16Unit = nsText.character(at: atRange.location - 1)
        guard let scalar = UnicodeScalar(previousUTF16Unit),
              CharacterSet.whitespacesAndNewlines.contains(scalar) else {
            return nil
        }
    }

    if let attributedText,
       atRange.location < attributedText.length,
       attributedText.attribute(
        .nosturMentionPubkey,
        at: atRange.location,
        effectiveRange: nil
       ) != nil {
        return nil
    }

    let termRange = NSRange(
        location: NSMaxRange(atRange),
        length: cursorUTF16Location - NSMaxRange(atRange)
    )
    let term = nsText.substring(with: termRange)
    guard !term.contains("@"),
          term.rangeOfCharacter(from: .newlines) == nil,
          !term.contains("\u{2063}"),
          !term.contains("\u{2064}") else {
        return nil
    }
    return term
}

func customEmojiTerm(_ text: String, textView: SystemTextView?) -> String? {
    guard let textView else { return nil }
    let cursorPosition = textView.selectedRange.location
    let nsText = text as NSString
    guard cursorPosition <= nsText.length else { return nil }
    let start = max(0, cursorPosition - 256)
    let searchRange = NSRange(location: start, length: cursorPosition - start)
    let colon = nsText.range(of: ":", options: .backwards, range: searchRange)
    guard colon.location != NSNotFound else { return nil }
    if colon.location > 0 {
        guard let scalar = UnicodeScalar(nsText.character(at: colon.location - 1)),
              CharacterSet.whitespacesAndNewlines.contains(scalar) else { return nil }
    }

    let textAfterColon = nsText.substring(with: NSRange(location: NSMaxRange(colon), length: cursorPosition - NSMaxRange(colon)))
    guard textAfterColon.range(of: #"^[A-Za-z0-9_-]*$"#, options: .regularExpression) != nil else { return nil }
    return textAfterColon
}

struct ComposerCompletion: Equatable {
    let term: String
    let range: NSRange
}

private func activeCompletion(trigger: String, in textView: UITextView) -> ComposerCompletion? {
    guard textView.markedTextRange == nil, textView.selectedRange.length == 0 else { return nil }
    let term = trigger == "@" ? mentionTerm(textView.text, textView: textView) : customEmojiTerm(textView.text, textView: textView)
    guard let term, let range = autocompleteReplacementRange(trigger: trigger, term: term, textView: textView) else { return nil }
    return ComposerCompletion(term: term, range: range)
}

func autocompleteReplacementRange(
    trigger: String,
    term: String,
    textView: SystemTextView
) -> NSRange? {
    guard textView.markedTextRange == nil, textView.selectedRange.length == 0 else { return nil }

    let token = trigger + term
    let tokenLength = (token as NSString).length
    let cursorPosition = textView.selectedRange.location
    guard tokenLength <= cursorPosition else { return nil }

    let range = NSRange(location: cursorPosition - tokenLength, length: tokenLength)
    let text = textView.text as NSString
    guard NSMaxRange(range) <= text.length, text.substring(with: range) == token else { return nil }
    return range
}

struct Imeta {
    let url: String
    var dim: String?
    var hash: String?
    var blurhash: String?
    var duration: Int?
    var waveform: [Int]?
    var alt: String?
    var mimeType: String? = nil
    var encryptedFile: EncryptedFileResult? = nil
    var fallbackURLs: [String] = []
}

func appendFallbackIMetaFields(for imeta: Imeta, to parts: inout [String]) {
    guard imeta.encryptedFile == nil else { return }
    var seen: Set<String> = [imeta.url]
    for fallback in imeta.fallbackURLs where seen.insert(fallback).inserted {
        parts.append("fallback \(fallback)")
    }
}

func appendEncryptedIMetaFields(
    for imeta: Imeta,
    defaultMimeType: String? = nil,
    to parts: inout [String]
) {
    if let mimeType = imeta.mimeType ?? defaultMimeType, !mimeType.isEmpty {
        parts.append("m \(mimeType)")
    }
    guard let encrypted = imeta.encryptedFile else { return }

    parts.append("decryption-key \(encrypted.key.hexEncodedString())")
    parts.append("decryption-nonce \(encrypted.nonce.hexEncodedString())")
    parts.append("ox \(encrypted.originalHash)")
}


public func toHttpAuthHeader(_ nEvent: NEvent) -> String? {
    let jsonString = nEvent.eventJson()
    guard let jsonData = jsonString.data(using: .utf8, allowLossyConversion: true) else {
        return nil
    }
    let base64 = jsonData.base64EncodedString()
    return "Nostr \(base64)"
}

// BLOSSOM
public func getUnsignedAuthorizationHeaderEvent(pubkey: String, sha256hex: String, action: BlossomUploader.Verb = .upload) -> NEvent {
    // 5 minutes from now timestamp
    let expirationTimestamp = Int(Date().timeIntervalSince1970) + 300
    
    var unsignedEvent = NEvent(content: "Upload", kind: .blossomAuth, tags: [
        NostrTag(["t", action.rawValue]),
        NostrTag(["x", sha256hex]),  // hash of file
        NostrTag(["expiration", expirationTimestamp.description])
    ])
    unsignedEvent.publicKey = pubkey
    unsignedEvent = unsignedEvent.withId()
    return unsignedEvent
}


// NIP-96
public func getUnsignedAuthorizationHeaderEvent96(pubkey: String, sha256hex: String, method: String, apiUrl: URL) -> NEvent {
    var unsignedEvent = NEvent(content: "", kind: .custom(27235), tags: [
        NostrTag(["u", apiUrl.absoluteString]),
        NostrTag(["method", method]),
        NostrTag(["payload", sha256hex]), // hash of entire request.httpBody
    ])
    unsignedEvent.publicKey = pubkey
    unsignedEvent = unsignedEvent.withId()
    return unsignedEvent
}


@MainActor
public func prepareUploadItems(pubkey: String, images: [PostedImageMeta] = [], videos: [PostedVideoMeta] = [], voiceMessage: VoiceRecording? = nil, typingTextModel: TypingTextModel, isVineVideoPost: Bool = false, uploadMethod: UploadMethod) async -> [(Data, String, String?, Int, NEvent)] {
    if let voiceMessage = voiceMessage {
        guard let recordingData = try? Data(contentsOf: voiceMessage.localFileURL) else { return [] }
        
        if case .nip96(let nip96apiURL) = uploadMethod {
            let unsignedAuthHeaderEvent = getUnsignedAuthorizationHeaderEvent96(pubkey: pubkey, sha256hex: recordingData.sha256().hexEncodedString(), method: "POST", apiUrl: nip96apiURL)
            return [(recordingData, "audio/mp4", nil, 0, unsignedAuthHeaderEvent)]
        }
        else if SettingsStore.shared.defaultMediaUploadService.name == BLOSSOM_LABEL {
            let unsignedAuthHeaderEvent = getUnsignedAuthorizationHeaderEvent(pubkey: pubkey, sha256hex: recordingData.sha256().hexEncodedString())
            return [(recordingData, "audio/mp4", nil, 0, unsignedAuthHeaderEvent)]
        }
        else {
            return []
        }
    }
    else {
        let maxWidth: CGFloat = 2800.0
        
        if case .nip96(let nip96apiURL) = uploadMethod {
            
            let boundary = UUID().uuidString
            
            var result: [(Data, String, String?, Int, NEvent)] = await Task.detached(priority: .userInitiated) {
                images.compactMap({ (imageMeta: PostedImageMeta) -> (Data, String, String?, Int, NEvent)? in // Resize images
                    autoreleasepool {
                    
                        // .GIF
                        if imageMeta.type == .gif {
                        
                            let filename = "media.gif"
                            let contentType = contentType(for: filename)
                            let httpBody = makeHttpBody(mediaData: imageMeta.data, contentType: contentType, boundary: boundary)
                            let sha256hex = httpBody.sha256().hexEncodedString()
                            let unsignedAuthHeaderEvent = getUnsignedAuthorizationHeaderEvent96(pubkey: pubkey, sha256hex: sha256hex, method: "POST", apiUrl: nip96apiURL)
                        
                            // Resize first for faster blurhash
                            if let scaledImage = UIImage(data: imageMeta.data) {
                                let resized = scaledImage.resized(to: CGSize(width: 32, height: 32))
                                let blurhash: String? = resized.blurHash(numberOfComponents: (4, 3))

                                return (imageMeta.data, PostedImageMeta.ImageType.gif.rawValue, blurhash, imageMeta.index, unsignedAuthHeaderEvent)
                            }
                        
                            return (imageMeta.data, PostedImageMeta.ImageType.gif.rawValue, nil, imageMeta.index, unsignedAuthHeaderEvent)
                        }
                    
                        // NOT .GIF
                        guard let imageData = imageMeta.uiImage else { return nil }
                        let scale = imageData.size.width > maxWidth ? imageData.size.width / maxWidth : 1
                        let size = CGSize(width: imageData.size.width / scale, height: imageData.size.height / scale)
                    
                        let format = UIGraphicsImageRendererFormat()
                        format.scale = 1 // 1x scale, for 2x use 2, and so on
                        let renderer = UIGraphicsImageRenderer(size: size, format: format)
                        let scaledImage = renderer.image { _ in
                            imageData.draw(in: CGRect(origin: .zero, size: size))
                        }
                    
                        if let scaledData = scaledImage.jpegData(compressionQuality: 0.85) {
                            // Resize first for faster blurhash
                            let resized = scaledImage.resized(to: CGSize(width: 32, height: 32))
                            let blurhash: String? = resized.blurHash(numberOfComponents: (4, 3))
                        
                            let filename = "media.jpg"
                            let contentType = contentType(for: filename)
                            let httpBody = makeHttpBody(mediaData: scaledData, contentType: contentType, boundary: boundary)
                            let sha256hex = httpBody.sha256().hexEncodedString()
                            let unsignedAuthHeaderEvent = getUnsignedAuthorizationHeaderEvent96(pubkey: pubkey, sha256hex: sha256hex, method: "POST", apiUrl: nip96apiURL)
                        
                            return (scaledData, PostedImageMeta.ImageType.jpeg.rawValue, blurhash, imageMeta.index, unsignedAuthHeaderEvent)
                        }
                        return nil
                    }
                })
            }.value
            
            for videoMeta in videos {
                if let (url, compressedVideoData) = await prepareComposerVideoData(videoMeta, shortVideo: isVineVideoPost) {

                    // Get video dimensions from compressed file for imeta
                    if let dimensions = await getVideoDimensions(asset: AVAsset(url: url)) {
                        typingTextModel.vineVideoDim = "\(Int(dimensions.width))x\(Int(dimensions.height))"
                    }

                    let filename = "media.mp4"
                    let contentType = contentType(for: filename)
                    let httpBody = makeHttpBody(mediaData: compressedVideoData, contentType: contentType, boundary: boundary)
                    let sha256hex = httpBody.sha256().hexEncodedString()
                    let unsignedAuthHeaderEvent = getUnsignedAuthorizationHeaderEvent96(pubkey: pubkey, sha256hex: sha256hex, method: "POST", apiUrl: nip96apiURL)

                    result.append((compressedVideoData, "video/mp4", nil, (typingTextModel.pastedImages.count + videoMeta.index), unsignedAuthHeaderEvent))

                    if isVineVideoPost,
                       let firstFrame = await getVideoFirstFrame(asset: AVAsset(url: url)),
                       let thumbnailData = firstFrame.jpegData(compressionQuality: 0.85) {
                        let thumbBlurhash = firstFrame
                            .resized(to: CGSize(width: 32, height: 32))
                            .blurHash(numberOfComponents: (4, 3))
                        let thumbContentType = "image/jpeg"
                        let thumbHttpBody = makeHttpBody(mediaData: thumbnailData, contentType: thumbContentType, boundary: boundary)
                        let thumbSha256hex = thumbHttpBody.sha256().hexEncodedString()
                        let thumbAuthEvent = getUnsignedAuthorizationHeaderEvent96(pubkey: pubkey, sha256hex: thumbSha256hex, method: "POST", apiUrl: nip96apiURL)
                        result.append((thumbnailData, PostedImageMeta.ImageType.jpeg.rawValue, thumbBlurhash, (typingTextModel.pastedImages.count + videoMeta.index + 10000), thumbAuthEvent))
                    }
                } else {
                    return []
                }
            }

            return result
        }
        else { // case == .blossom
            var result: [(Data, String, String?, Int, NEvent)] = await Task.detached(priority: .userInitiated) {
                images.compactMap { imageMeta -> (Data, String, String?, Int, NEvent)? in // Resize images
                    autoreleasepool {
                    
                        // .GIF
                        if imageMeta.type == .gif {
                            // Resize first for faster blurhash
                            if let scaledImage = UIImage(data: imageMeta.data) {
                                let resized = scaledImage.resized(to: CGSize(width: 32, height: 32))
                                let blurhash: String? = resized.blurHash(numberOfComponents: (4, 3))
                            
                                let unsignedAuthHeaderEvent = getUnsignedAuthorizationHeaderEvent(pubkey: pubkey, sha256hex: imageMeta.data.sha256().hexEncodedString())
                            
                                return (imageMeta.data, PostedImageMeta.ImageType.gif.rawValue, blurhash, imageMeta.index, unsignedAuthHeaderEvent)
                            }
                        
                            let unsignedAuthHeaderEvent = getUnsignedAuthorizationHeaderEvent(pubkey: pubkey, sha256hex: imageMeta.data.sha256().hexEncodedString())
                        
                            return (imageMeta.data, PostedImageMeta.ImageType.gif.rawValue, nil, imageMeta.index, unsignedAuthHeaderEvent)
                        }
                    
                        // NOT .GIF
                        guard let imageData = imageMeta.uiImage else { return nil }
                        let scale = imageData.size.width > maxWidth ? imageData.size.width / maxWidth : 1
                        let size = CGSize(width: imageData.size.width / scale, height: imageData.size.height / scale)
                    
                        let format = UIGraphicsImageRendererFormat()
                        format.scale = 1 // 1x scale, for 2x use 2, and so on
                        let renderer = UIGraphicsImageRenderer(size: size, format: format)
                        let scaledImage = renderer.image { _ in
                            imageData.draw(in: CGRect(origin: .zero, size: size))
                        }
                    
                        if let scaledData = scaledImage.jpegData(compressionQuality: 0.85) {
                            // Resize first for faster blurhash
                            let resized = scaledImage.resized(to: CGSize(width: 32, height: 32))
                            let blurhash: String? = resized.blurHash(numberOfComponents: (4, 3))
                        
                            let unsignedAuthHeaderEvent = getUnsignedAuthorizationHeaderEvent(pubkey: pubkey, sha256hex: scaledData.sha256().hexEncodedString())
                        
                            return (scaledData, PostedImageMeta.ImageType.jpeg.rawValue, blurhash, imageMeta.index, unsignedAuthHeaderEvent)
                        }
                        return nil
                    }
                }
            }.value
            
            for videoMeta in videos {
                if let (url, compressedVideoData) = await prepareComposerVideoData(videoMeta, shortVideo: isVineVideoPost) {

                    // Get video dimensions from compressed file for imeta
                    if let dimensions = await getVideoDimensions(asset: AVAsset(url: url)) {
                        typingTextModel.vineVideoDim = "\(Int(dimensions.width))x\(Int(dimensions.height))"
                    }

                    let unsignedAuthHeaderEvent = getUnsignedAuthorizationHeaderEvent(pubkey: pubkey, sha256hex: compressedVideoData.sha256().hexEncodedString())

                    result.append((compressedVideoData, "video/mp4", nil, images.count + videoMeta.index, unsignedAuthHeaderEvent))

                    if isVineVideoPost,
                       let firstFrame = await getVideoFirstFrame(asset: AVAsset(url: url)),
                       let thumbnailData = firstFrame.jpegData(compressionQuality: 0.85) {
                        let thumbBlurhash = firstFrame
                            .resized(to: CGSize(width: 32, height: 32))
                            .blurHash(numberOfComponents: (4, 3))
                        let thumbAuthEvent = getUnsignedAuthorizationHeaderEvent(pubkey: pubkey, sha256hex: thumbnailData.sha256().hexEncodedString())
                        result.append((thumbnailData, PostedImageMeta.ImageType.jpeg.rawValue, thumbBlurhash, images.count + videoMeta.index + 10000, thumbAuthEvent))
                    }
                } else {
                    return []
                }
            }

            return result
        }
    }
}

private func isLikelyVideoURL(_ urlString: String) -> Bool {
    if let url = URL(string: urlString) {
        let ext = url.pathExtension.lowercased()
        if ["mp4", "mov", "m4v", "webm", "m3u8"].contains(ext) {
            return true
        }
    }
    let lower = urlString.lowercased()
    return lower.contains(".mp4") || lower.contains(".mov") || lower.contains(".m3u8")
}

public enum UploadMethod {
    case nip96(URL) // URL = nip96apiURL
    case blossom
}


// All reply or comment kinds that should use NIP-22
let NIP22_COMMENT_KINDS: Set<Int> = [1111,1244] // default and voice message comment

// All roots that use NIP22 replies/comments
let NIP22_ROOT_KINDS: Set<Int> = [1222,20,30023,32267,34236,9735] // voice messages / pictures / articles / software applications / vines

func restrictPrivateReplyPTags(_ input: NEvent, to recipientPubkey: String) -> NEvent {
    var nEvent = input
    nEvent.tags.removeAll(where: { $0.type == "p" })
    nEvent.tags.append(NostrTag(["p", recipientPubkey]))
    return nEvent
}

// NIP-22
// Comments MUST point to the root scope using uppercase tag names (e.g. K, E, A or I)
func addRootScopeTags(nEvent input: NEvent, replyTo: ReplyTo, anon: Bool = false) -> NEvent {
    var nEvent = input

    // Tags K MUST be present to define the event kind of the root item.

    // When replying to a reply, we may not have or know the root K/P/E/A. But that reply should already have it, so we take that
    if NIP22_COMMENT_KINDS.contains(Int(replyTo.nrPost.kind)) {
        if let rootK = replyTo.nrPost.fastTags.first(where: { $0.0 == "K" }) {
            nEvent.tags.append(NostrTag(["K", rootK.1]))
        }
        if let rootP = replyTo.nrPost.fastTags.first(where: { $0.0 == "P" }) {
            nEvent.tags.append(NostrTag(["P", rootP.1]))
        }


        // Add E or A, but not both
        if let rootE = replyTo.nrPost.fastTags.first(where: { $0.0 == "E" }) {
            nEvent.tags.append(NostrTag(["E", rootE.1]))
        }
        else if let rootA = replyTo.nrPost.fastTags.first(where: { $0.0 == "A" }) {
            nEvent.tags.append(NostrTag(["A", rootA.1]))
        }
    }
    else if !NIP22_COMMENT_KINDS.contains(Int(replyTo.nrPost.kind)) { // probably replying to a ROOT
        nEvent.tags.append(NostrTag(["K", String(replyTo.nrPost.kind)]))
        nEvent.tags.append(NostrTag(["P", replyTo.nrPost.pubkey]))


        // Add A or E, but not both
        let relayHint: String? = anon ? nil : resolveRelayHint(forPubkey: replyTo.nrPost.pubkey, receivedFromRelays: replyTo.nrPost.footerAttributes.relays).first
        if (replyTo.nrPost.kind >= 30000 && replyTo.nrPost.kind < 40000) {
            nEvent.tags.append(NostrTag(["A", replyTo.nrPost.aTag, relayHint ?? "", replyTo.nrPost.pubkey]))
        }
        else {
            nEvent.tags.append(NostrTag(["E", replyTo.nrPost.id, relayHint ?? "", replyTo.nrPost.pubkey]))
        }
    }

    return nEvent
}

// and MUST point to the parent item with lowercase ones (e.g. k, e, a or i).
func addReplyToTags(nEvent input: NEvent, replyTo: ReplyTo, anon: Bool = false) -> NEvent {
    var nEvent = input

    // for replying to zaps the we are replying to a zap receipt from a wallet service, so don't use that .pubkey, use .fromPubkey instead
    let replyToPubkey = if replyTo.nrPost.kind == 9735, let fromPubkey = replyTo.nrPost.fromPubkey {
        fromPubkey
    } else {
        replyTo.nrPost.pubkey
    }

    // Tags k MUST be present to define the event kind of the parent items.
    nEvent.tags.append(NostrTag(["k", String(replyTo.nrPost.kind)]))

    // Comments MUST point to the authors when one is available (i.e. tagging a nostr event). p for the author of the parent item.
    if !nEvent.pTags().contains(replyToPubkey) {
        nEvent.tags.append(NostrTag(["p", replyToPubkey]))
    }

    let relayHint: String? = anon ? nil : resolveRelayHint(forPubkey: replyToPubkey, receivedFromRelays: replyTo.nrPost.footerAttributes.relays).first

    // Add a (in addition to e)
    if (replyTo.nrPost.kind >= 30000 && replyTo.nrPost.kind < 40000) {
        nEvent.tags.append(NostrTag(["a", replyTo.nrPost.aTag, relayHint ?? "", replyToPubkey]))
    }

    nEvent.tags.append(NostrTag(["e", replyTo.nrPost.id, relayHint ?? "", replyToPubkey]))


    return nEvent
}


// keep walking up to parent until we find .pubkey that is not nrPost.pubkey
@MainActor
func originalPrivateReplyTo(_ nrPost: NRPost) -> String? {
    if let replyTo = nrPost.replyTo {
        if replyTo.pubkey != nrPost.pubkey {
            return replyTo.pubkey
        }
        return originalPrivateReplyTo(replyTo)
    }
    
    guard let replyToId = nrPost.replyToId else { return nil }
    let originPubkey = nrPost.pubkey
    let recursionLimit = 35
    
    func walkReplyChain(replyToId: String, depth: Int) -> String? {
        guard depth < recursionLimit else { return nil }
        
        let parentData: (pubkey: String, nextReplyToId: String?)? = bg().performAndWait {
            if replyToId.contains(":"),
               let parent = Event.fetchReplacableEvent(aTag: replyToId, context: bg()) {
                return (parent.pubkey, parent.replyToId)
            }
            if let parent = Event.fetchEvent(id: replyToId, context: bg()) {
                return (parent.pubkey, parent.replyToId)
            }
            return nil
        }
        
        guard let parentData else { return nil }
        if parentData.pubkey != originPubkey {
            return parentData.pubkey
        }
        guard let nextReplyToId = parentData.nextReplyToId else { return nil }
        return walkReplyChain(replyToId: nextReplyToId, depth: depth + 1)
    }
    
    return walkReplyChain(replyToId: replyToId, depth: 0)
}
