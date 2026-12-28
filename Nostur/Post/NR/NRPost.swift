//
//  NRPost.swift
//  Nostur
//
//  Created by Fabian Lachman on 11/05/2023.
//

import SwiftUI
import Combine
import CoreData

public typealias NRPostID = String

// NRPost SHOULD BE CREATED IN BACKGROUND THREAD
class NRPost: ObservableObject, Identifiable, Hashable, Equatable, IdentifiableDestination {
    
    @Published var groupedRepliesSorted: [NRPost] = []
    @Published var groupedRepliesNotWoT: [NRPost] = []
    /// Root nodes for nested reply rendering (when `SettingsStore.nestedRepliesEnabled`).
    @Published var nestedRepliesSorted: [NestedReplyNode] = []
    @Published var nestedRepliesNotWoT: [NestedReplyNode] = []
    

    // Separate ObservableObjects for view performance optimization
    var nrLiveEvent: NRLiveEvent?
    var postOrThreadAttributes: PostOrThreadAttributes
    var postRowDeletableAttributes: PostRowDeletableAttributes
    var noteRowAttributes: NoteRowAttributes
    var highlightAttributes: HighlightAttributes = HighlightAttributes()
    var replyingToAttributes: ReplyingToAttributes
    var footerAttributes: FooterAttributes
    var ownPostAttributes: OwnPostAttributes
    
    let SPAM_LIMIT_P: Int = 50
 
    static func == (lhs: NRPost, rhs: NRPost) -> Bool {
        lhs.id == rhs.id
    }
    
    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }

    private static let recursiveDebugStackKey = "NRPost.recursiveDebugStackKey"
    private static let recursiveDebugStackPreviewLimit = 8
    static let defaultEmbeddedDepthLimit = 10

    private static func buildNestedNRPost(
        event: Event,
        parentId: String,
        source: String,
        withFooter: Bool = true,
        withReplyTo: Bool = false,
        withParents: Bool = false,
        withReplies: Bool = false,
        plainText: Bool = false,
        withRepliesCount: Bool = false,
        isPreview: Bool = false,
        cancellationId: UUID? = nil,
        rNRContacts: [NRContact] = [],
        maxEmbeddedDepth: Int = defaultEmbeddedDepthLimit
    ) -> NRPost? {
        let threadDictionary = Thread.current.threadDictionary
        let stack: NSMutableArray

        if let existingStack = threadDictionary[recursiveDebugStackKey] as? NSMutableArray {
            stack = existingStack
        }
        else {
            stack = NSMutableArray()
            threadDictionary[recursiveDebugStackKey] = stack
        }

        guard let childIdString = event.value(forKey: "id") as? String, !childIdString.isEmpty else {
#if DEBUG
//            L.og.debug("NRPost recurse skipped source=\(source) parent=\(parentId) reason=missing-child-id")
#endif
            return nil
        }

        let childId = childIdString as NSString
        let depth = stack.count + 1
        var duplicateCountInPath = 0
        for item in stack {
            if let item = item as? NSString, item == childId {
                duplicateCountInPath += 1
            }
        }

        let stackPreviewStart = max(0, stack.count - recursiveDebugStackPreviewLimit)
        let stackPreview = (stack.subarray(with: NSRange(location: stackPreviewStart, length: stack.count - stackPreviewStart)) as? [NSString] ?? [])
            .map { String($0) }
            .joined(separator: " -> ")

#if DEBUG
//        L.og.debug("NRPost recurse source=\(source) depth=\(depth) parent=\(parentId) child=\(event.id) dupInPath=\(duplicateCountInPath) pathTail=[\(stackPreview)]")
#endif

        if source.hasPrefix("content."), depth > maxEmbeddedDepth {
#if DEBUG
//            L.og.debug("NRPost recurse capped source=\(source) depth=\(depth) maxEmbeddedDepth=\(maxEmbeddedDepth) parent=\(parentId) child=\(event.id)")
#endif
            return nil
        }

        stack.add(childId) // Thread 73: "*** -[__NSArrayM insertObject:atIndex:]: object cannot be nil"
        defer {
            stack.removeLastObject()
            if stack.count == 0 {
                threadDictionary.removeObject(forKey: recursiveDebugStackKey)
            }
        }

        return NRPost(
            event: event,
            withFooter: withFooter,
            withReplyTo: withReplyTo,
            withParents: withParents,
            withReplies: withReplies,
            plainText: plainText,
            withRepliesCount: withRepliesCount,
            isPreview: isPreview,
            cancellationId: cancellationId,
            rNRContacts: rNRContacts,
            maxEmbeddedDepth: maxEmbeddedDepth
        )
    }
    
    let createdAt: Date
    let created_at: Int64
    let ago: String
    
    let id: NRPostID
    /// SwiftUI keeps the local row when an outgoing post gets its signed event ID.
    let feedRowID: String
    let shortId: String
    let kind: Int64
    var kTag: String? // Note that this is string and Event.kTag is Int64
    
    let pubkey: String
    
    var subject: String?
    var content: String?
    var plainText: String = ""
    var contentElements: [ContentElement] = [] // NoteRow.Kind1
    var contentElementsDetail: [ContentElement] = [] // PostDetail.Kind1
    var via: String?
    var proxy: String?
    var comment: String? // treat as content for kind 9802
    
    var samples: [Int]? // kind 1222+1244 waveform data
    var duration: Int? // kind 1222+1244 audio length in seconds
    var audioUrl: URL? // kind 1222+1244 audio url from content
        
    var contact: NRContact
    
    var replyingToUsernamesMarkDown:AttributedString? {
        get { replyingToAttributes.replyingToUsernamesMarkDown }
        set {
            DispatchQueue.main.async { [weak self] in
                self?.replyingToAttributes.replyingToUsernamesMarkDown = newValue
            }
        }
    }
    
    private var _parentPosts: [NRPost] // access from BG only through .parentPosts
    
    var parentPosts: [NRPost] { // access from BG only
        get { _parentPosts }
        set {
            _parentPosts = newValue // Thread 1 - Data race in Nostur.NRPost.parentPosts.setter : Swift.Array<Nostur.NRPost> at 0x112075600
            DispatchQueue.main.async { [weak self] in
                self?.postOrThreadAttributes.parentPosts = newValue
            }
        }
    }
    
    private var _replies: [NRPost] = []

    var replies: [NRPost] {
        get { AppState.shared.nrPostQueue.sync { [weak self] in
            self?._replies ?? []
        } }
        set {
            AppState.shared.nrPostQueue.async(flags: .barrier) { [weak self] in
                self?._replies = newValue
            }
        }
    }
    
    private var suppressRepliesToRootDidSet = false
    private var _repliesToRoot: [NRPost] = [] {
        didSet {
            guard !suppressRepliesToRootDidSet else { return }
            if withGroupedReplies {
                // Always hop to main: this didSet often runs on nrPostQueue, and the
                // groupRepliesToRoot pipeline is debounced on RunLoop.main.
                DispatchQueue.main.async { [weak self] in
                    self?.groupRepliesToRoot.send([])
                }
            }
        }
    }

    var repliesToRoot: [NRPost] {
        get { AppState.shared.nrPostQueue.sync { [weak self] in
            self?._repliesToRoot ?? []
        } }
        set { AppState.shared.nrPostQueue.async(flags: .barrier) { [weak self] in
            self?._repliesToRoot = newValue
        } }
    }
    var groupedReplies = [NRPost]()
    
    let isRepost: Bool
    let isRumor: Bool // no sig and .otherId not nil means rumor. .otherId is from the outer giftwrap id
    var isPrivate: Bool {
        self.isRumor
    }

    var threadPostsCount: Int
    var isTruncated: Bool = false
    
    var replyToId: String?
    var replyToRootId: String?
    
    var zappedEventId: String?
    
    var _replyTo: NRPost?
    var _replyToRoot: NRPost?
    
    // Helpers to also render threads for reply to zap
    var isReplyToPostOrZap: Bool {
        replyToId != nil || zappedEventId != nil
    }
    
    var replyToPostOrZapId: String? {
        replyToId ?? zappedEventId
    }
    
    var firstQuoteId: String?
    
    var replyTo: NRPost? {
        get { AppState.shared.nrPostQueue.sync { [weak self] in
            self?._replyTo
        } }
        set { AppState.shared.nrPostQueue.async(flags: .barrier) { [weak self] in
            self?._replyTo = newValue
        } }
    }
    
    var replyToRoot: NRPost? {
        get { AppState.shared.nrPostQueue.sync { [weak self] in
            self?._replyToRoot
        } }
        set { AppState.shared.nrPostQueue.async(flags: .barrier) { [weak self] in
            self?._replyToRoot = newValue
        } }
    }
    
    var firstQuote: NRPost? {
        get { noteRowAttributes.firstQuote }
        set {
            DispatchQueue.main.async { [weak self] in
                self?.noteRowAttributes.firstQuote = newValue
            }
        }
    }
  
    var firstE: String? // Needed for muting
    var deletedById: String? {
        get { postRowDeletableAttributes.deletedById }
        set {
            DispatchQueue.main.async { [weak self] in
                self?.postRowDeletableAttributes.deletedById = newValue
            }
        }
    }
    
    var event: Event? // Only touch this in BG context!!!
    
    private(set) var missingInlineMentions = Set<String>()
    var missingPs: Set<String> // missing or have no contact info
    private(set) var followPackMembers: FollowPackMembers?
    var fastTags: [FastTag] = []
    var hashtags: Set<String> = [] // lowercased hashtags for fast hashtag blocking
    
    var fileMetadata: KindFileMetadata?
    
    var blocked: Bool {
        get { postRowDeletableAttributes.blocked }
        set { postRowDeletableAttributes.blocked = newValue }
    }
    
    var muted: Bool {
        get { postRowDeletableAttributes.muted }
        set { postRowDeletableAttributes.muted = newValue }
    }

    
    var linkPreviewURLs: [URL] = []
    var galleryItems: [GalleryItem] = []
    var previewWeights: PreviewWeights?
    var plainTextOnly = false
    private(set) var pendingProofPostID: UUID?
    var flags: String {
        get { ownPostAttributes.flags }
        set {
            DispatchQueue.main.async { [weak self] in
                self?.ownPostAttributes.flags = newValue
            }
        }
    }
    var dTag: String?
    var alt: String?
    var aTag: String = ""
    
    var anyName: String {
        if kind == 443 {
            let url = (fastTags.first(where: { $0.0 == "r" })?.1 ?? "Website comments")
                .replacingOccurrences(of: "https://", with: "")
            return url
        }
        else {
            return contact.anyName
        }
    }
    
    private var withFooter = true // Use false for embedded posts, where footer is not visible so we don't load/listen for likes, replies etc.
    private var withReplyTo = false
    private var withGroupedReplies = false
    private var withReplies = false // Will listen for replies from import save, and process for rendering in bg
    private var withRepliesCount = false // Will listen for replies but only for counter, no processing for rendering
    private var withParents = false
    private var maxEmbeddedDepth: Int = defaultEmbeddedDepthLimit
    
    private var groupRepliesToRoot = PassthroughSubject<[NRPost], Never>()
    
    let inWoT: Bool // This is just one of the inputs to determine spam or not, should have more inputs.
    let isSpam: Bool // Should use this in all views to hide or not
    let isRestricted: Bool // NIP-70: Protected Events
    
    // article/video stuff
    var eventId: String? // d tag
    var eventTitle: String?
    var eventSummary: String?
    var eventPublishedAt: Date?
    var eventImageUrl: URL?
    var eventUrl: URL?
    var mostRecentId: String?
    var blurhash: String?
    
    /// Kind 1311 live chat: title of the live room (from a-tag → 30311), if known
    @Published var liveChatRoomTitle: String?
    
    var isLiveChatMessage: Bool { kind == 1311 }
    
    var isNSFW: Bool = false
    var sizeEstimate: RowSizeEstimate
    
    // Zap stuff
    var sats: Double = 0.0
    var receiptPubkey: String? // Zapper (not from, or receiver)
    var fromPubkey: String? // zap sent from
    var verified = false
    var isPrivateZap = false
    
    init(event: Event, withFooter: Bool = true, withReplyTo: Bool = false, withParents: Bool = false, withReplies: Bool = false, plainText: Bool = false, withRepliesCount: Bool = false, isPreview: Bool = false, cancellationId: UUID? = nil, rNRContacts: [NRContact] = [], maxEmbeddedDepth: Int = NRPost.defaultEmbeddedDepthLimit, pendingProofPostID: UUID? = nil, feedRowID: String? = nil) {
        self.pendingProofPostID = pendingProofPostID
        self.feedRowID = feedRowID ?? event.id
        var isAwaiting = pendingProofPostID != nil // Local previews never enter the event relation queue.
        
        self.event = event // Only touch this in BG context!!!
        let bgContext = event.managedObjectContext ?? bg()
        self.postRowDeletableAttributes = PostRowDeletableAttributes(
            blocked: Self.isBlocked(pubkey: event.pubkey),
            muted: Self.isMuted(id: event.id, replyToRootId: event.replyToRootId, replyToPostOrZapId: event.replyToPostOrZapId),
            deletedById: event.deletedById
        )
        self.id = event.id
        self.shortId = String(event.id.prefix(8))
        self.pubkey = event.pubkey
        self.kind = event.kind
        self.maxEmbeddedDepth = maxEmbeddedDepth
        
        // Process tags
        for tag in event.fastTags {
            switch tag.0 {
            case "imeta":
                if VIDEO_TYPES.contains(Int(event.kind)), self.eventUrl == nil {
                    let imeta = parseVideoIMeta(tag)
                    if let url = imeta.url, let videoUrl = URL(string: url) {
                        self.eventUrl = videoUrl
                        self.duration = imeta.duration
                        self.blurhash = imeta.blurhash
                    }
                    if let poster = imeta.poster, let videoPoster = URL(string: poster) {
                        self.eventImageUrl = videoPoster
                    }
                    
                }
                else if let content = event.content, (event.kind == 1222 || event.kind == 1244) {
                    let (audioUrl, waveformSamples, duration) = parseVoiceMessageIMeta(tag)
                    if let audioUrl, content.contains(audioUrl.absoluteString) {
                        self.audioUrl = audioUrl
                    }
                    self.samples = waveformSamples
                    self.duration = duration
                }
            case "k":
                if self.kTag == nil {
                    self.kTag = tag.1
                }
            case "e":
                if self.firstE == nil {
                    self.firstE = tag.1
                }
            case "client":
                // Show if ["client", "Name", ""31990:..." ...]
                // Hide if ["client", ""31990:..." ..]
                // Don't use if kind 9735 (its taken from zap request, cached in event.cache1)
                if event.kind != 9735 && self.via == nil && tag.1.prefix(6) != "31990:" {
                    self.via = tag.1
                }
            case "proxy":
                if self.proxy == nil, let proxyValue = tag.2 {
                    self.proxy = String(format: "%@ (proxy)", proxyValue)
                }
                
            case "subject":
                if self.subject == nil {
                    self.subject = String(tag.1.prefix(255)) // 255 SPAM LIMIT
                }
                
            case "alt", "title":
                if self.alt == nil {
                    self.alt = tag.1
                }
                if self.eventTitle == nil {
                    self.eventTitle = tag.1
                }
                
            case "t":
                if !self.isNSFW {
                    if tag.1.lowercased() == "nsfw" {
                        self.isNSFW = true
                    }
                }
                
            case "content-warning": // TODO: check labels/reports
                self.isNSFW = true
                
            case "comment":
                if self.comment == nil {
                    self.comment = tag.1
                }
                
            default:
                break
            }
        }
        
        // Replace via with proxy if there is a proxy tag
        // ["proxy", "https:\/\/....", "activitypub"]
        self.via = if self.via == nil, let proxy = self.proxy {
            proxy
        }
        else {
            self.via
        }
        
        // Fallback for alt
        if ![1,6,16,1063,9802,30023,99999].contains(event.kind) {
            if self.alt == nil, let content = event.content, content.prefix(1) != "{" {
                self.alt = String(content.prefix(255))
            }
        }
        
        self.createdAt = event.date
        self.created_at = event.created_at
        self.ago = event.ago
        
        let replies = withReplies && withFooter ? event.replies.map {
            Self.buildNestedNRPost(
                event: $0,
                parentId: event.id,
                source: "replies",
                maxEmbeddedDepth: maxEmbeddedDepth
            )
        }.compactMap { $0 } : []
        self._replies = replies
        self.ownPostAttributes = OwnPostAttributes(id: event.id, isOwnPost: AccountsState.shared.bgFullAccountPubkeys.contains(pubkey), relays: event.relays, cancellationId: cancellationId, flags: event.flags)
        
        if withReplies && withFooter {
            self.footerAttributes = FooterAttributes(replyPFPs: Array(_replies.compactMap { reply in
                return followingPFP(reply.pubkey)
            }
            .uniqued(on: ({ $0 }))
            .prefix(8)), event: event, withFooter: withFooter)
        }
        else {
            self.footerAttributes = FooterAttributes(event: event, withFooter: withFooter)
        }
        
        self._repliesToRoot = []
        self.threadPostsCount = 1 + event.parentEvents.count
        self.isRepost = (event.kind == 6 || event.kind == 16) || (event.kind == 1 && event.content == "#[0]" && event.firstE() != nil)
        self.isRumor = event.otherId != nil && (event.sig == nil || event.sig == "")
        
        if restoreRepostTarget(event, context: bgContext), bgContext === bg() {
            DataProvider.shared().saveToDisk(.bgContext)
        }
        self.firstQuoteId = event.firstQuoteId

        if let firstQuoteId = event.firstQuoteId, let firstQuote = Event.fetchEvent(id: firstQuoteId, context: bgContext) {
            self.noteRowAttributes = NoteRowAttributes(
                firstQuote: Self.buildNestedNRPost(
                    event: firstQuote,
                    parentId: event.id,
                    source: "firstQuote",
                    withFooter: withFooter && (event.kind == 6 || event.kind == 16),
                    withReplies: withReplies,
                    withRepliesCount: withRepliesCount,
                    isPreview: isPreview,
                    maxEmbeddedDepth: maxEmbeddedDepth
                )
            )
        }
        else if !isAwaiting && event.firstQuoteId != nil {
            self.noteRowAttributes = NoteRowAttributes()
            EventRelationsQueue.shared.addAwaitingEvent(event, debugInfo: "NRPost.005c"); isAwaiting = true
        }
        else {
            self.noteRowAttributes = NoteRowAttributes()
        }
        
        self.fastTags = event.fastTags
        self.plainText = NRTextParser.shared.copyPasteText(fastTags: fastTags, event: event, text: event.content ?? "").text // TODO: prepend "comment" if highlight
        self.withParents = withParents
        self.withReplies = withReplies
        self.withReplyTo = withReplyTo
        self.withRepliesCount = withRepliesCount
        self.plainTextOnly = plainText
        self.inWoT = event.inWoT
        self.isSpam = event.isSpam
        if event.isSpam {
            ConnectionPool.shared.notInWoTcount += 1
        }
        self.aTag = event.aTag
        self.hashtags = Set(fastTags.filter { $0.0 == "t" }.compactMap({ fastTag in
            if (fastTag.1 == "") { return nil }
            return fastTag.1.lowercased()
        }))
        
        
        self.isRestricted = event.isRestricted
        
        let pTags = event.fastPs.map { $0.1 }
        let cachedContacts: [NRContact] = if pTags.isEmpty {
            []
        } else {
            pTags.compactMap { pTag in
                return (rNRContacts.first(where: { $0.pubkey == pTag }) ?? NRContactCache.shared.retrieveObject(at: pTag))
            }
        }
        let cachedContactPubkeys = Set(cachedContacts.map { $0.pubkey })
        let uncachedPtags = pTags.filter { !cachedContactPubkeys.contains($0)  }
        
        let contactsFromDb: [NRContact] = if uncachedPtags.isEmpty {
            []
        } else {
            Contact.fetchByPubkeys(uncachedPtags, context: bgContext).map { contact in
                return NRContact.instance(of: contact.pubkey, contact: contact)
            }
        }
        
        let referencedContacts: [NRContact] = cachedContacts + contactsFromDb
        
        // Reuse names populated by the batched p-tag lookup above.
        if let replyingToMarkdown = NRReplyingToBuilder.shared.replyingToUsernamesMarkDownString(event) {
            self.replyingToAttributes = ReplyingToAttributes(replyingToUsernamesMarkDown: try? AttributedString(markdown: replyingToMarkdown))
        }
        else {
            self.replyingToAttributes = ReplyingToAttributes()
        }

        let parentPosts = withParents ? event.parentEvents.map { NRPost(event: $0, isPreview: isPreview, rNRContacts: referencedContacts) } : []
        self.postOrThreadAttributes = PostOrThreadAttributes(parentPosts: parentPosts)
        self._parentPosts = parentPosts
        
        self.contact = if let fromPubkey = event.fromPubkey, kind == 9735 { // for zap we need contact to be the fromPubkey, not the zapper wallet service
            NRContact.instance(of: fromPubkey)
        } else {
            NRContact.instance(of: pubkey)
        }

        var missingPs = Set<String>()
        if contact.bg_metadata_created_at == 0 {
            missingPs.insert(contact.pubkey)
        }
        let eventContactPs = (referencedContacts.compactMap({ contact in
            if contact.bg_metadata_created_at != 0 {
                return contact.pubkey
            }
            return nil
        }) + [contact.pubkey])
        
        // Some clients put P in kind 6. Ignore that because the contacts are in the reposted post, not in the kind 6.
        // TODO: Should only fetch if the Ps are going to be on screen. Could be just for notifications.
        if (kind != 6 && kind != 16) {
            event.fastPs.prefix(SPAM_LIMIT_P).forEach { fastTag in
                if !eventContactPs.contains(fastTag.1) {
                    missingPs.insert(fastTag.1)
                }
            }
        }

        // Start doing kind specific stuff here (TODO)
        
        if kind >= 30000 && kind < 40000 {
            dTag = event.dTag
        }
        
        switch kind {
        case 1222,1244:
            // self.audioUrl should already be set from .init() (Process tags)
            guard self.audioUrl == nil, let urlContent = event.content, !urlContent.isEmpty, let url = URL(string: urlContent) else { break }
            // if its somehow not set (from init, which checks imeta and matching url in .content). We can try again here our original method (just .content)
            self.audioUrl = url
            // Also make text + url in content work if first imeta url matches ANY url in .content
        case 1063:
            self.fileMetadata = getKindFileMetadata(event: event)

        case 9735:
            guard let fromPubkey = event.fromPubkey else { break }
            self.sats = Double(event.amount)
            self.receiptPubkey = event.pubkey
            self.fromPubkey = fromPubkey
            self.verified = event.flags != "zpk_mismatch_event"
            self.isPrivateZap = event.isPrivateZapReceipt
            self.via = event.cache1
            
        case 9802:
            let highlightUrl = event.fastTags.first(where: { $0.0 == "r" } )?.1
            
            // take first p and prioritize author if multiple p
            let highlightAuthorPubkey: String? = event.fastPs
                .sorted(by: { $0.3 == "author" &&  $1.3 != "author" })
                .first?.1
            
            let highlightContact: NRContact? = if let highlightAuthorPubkey {
                NRContact.instance(of: highlightAuthorPubkey)
            }
            else {
                nil
            }
            
            if let highlightContact, highlightContact.bg_metadata_created_at == 0 {
                missingPs.insert(highlightContact.pubkey)
            }
            self.highlightAttributes = HighlightAttributes(contact: highlightContact, authorPubkey: highlightAuthorPubkey, url: highlightUrl)
        case 30000, 39089:
            followPackMembers = FollowPackMembers(tags: fastTags)
            eventTitle = event.eventTitle

        case 30009:
            let nBadge = event.toNEvent()
            eventTitle = nBadge.badgeName?.value ?? event.dTag
            eventSummary = nBadge.badgeDescription?.value
            eventImageUrl = badgeArtworkURL(for: nBadge, targetWidth: 128)
            
        case 32267:
            let listing = SoftwareApplication.parse(fastTags: fastTags, dTag: event.dTag)
            eventTitle = listing.name
            eventSummary = listing.summary
            eventImageUrl = listing.iconURL
            mostRecentId = event.mostRecentId

        case 30023, 30311:
            eventId = event.eventId
            eventTitle = event.eventTitle
            eventSummary = event.eventSummary
            eventPublishedAt = event.eventPublishedAt
            if let eventImageUrlString = (event.eventImage ?? event.eventThumb), let eventImageUrl = URL(string: eventImageUrlString.replacingOccurrences(of: "http://", with: "https://")) {
                self.eventImageUrl = eventImageUrl
            }
            if let eventUrlString = event.eventUrl, let eventUrl = URL(string: eventUrlString) {
                self.eventUrl = eventUrl
            }
            mostRecentId = event.mostRecentId
            
            if event.kind == 30311 {
                self.nrLiveEvent = NRLiveEvent(event: event)
            }
            
        case 21, 22, 34235, 34236:
            eventId = event.eventId
            eventTitle = event.eventTitle
            eventSummary = event.eventSummary
            eventPublishedAt = event.eventPublishedAt
            if let eventImageUrlString = (event.eventImage ?? event.eventThumb), let eventImageUrl = URL(string: eventImageUrlString.replacingOccurrences(of: "http://", with: "https://")) {
                self.eventImageUrl = eventImageUrl
            }
            if self.eventUrl == nil, let eventUrlString = event.eventUrl, let eventUrl = URL(string: eventUrlString) {
                self.eventUrl = eventUrl
            }
            if self.eventUrl == nil, let previewVideo = event.previewVideos.first {
                self.eventUrl = previewVideo.videoURL
            }
            mostRecentId = event.mostRecentId
            
            if event.kind == 30311 {
                self.nrLiveEvent = NRLiveEvent(event: event)
            }
            
        case 1311:
            // Live chat message — resolve room title from a-tag for notifications UI.
            // Leave nil when unknown so the header shows only "· chat" (no redundant "Live chat").
            if let aTag = event.otherAtag ?? event.firstA(),
               let liveEvent = Event.fetchReplacableEvent(aTag: aTag, context: bgContext) {
                let title = liveEvent.eventTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
                if let title, !title.isEmpty {
                    liveChatRoomTitle = title
                }
                else {
                    let summary = liveEvent.eventSummary?.trimmingCharacters(in: .whitespacesAndNewlines)
                    if let summary, !summary.isEmpty {
                        liveChatRoomTitle = summary
                    }
                }
            }
            
        default:
            break
        }
        
        if !plainText { // plainText is actually plainTextOnly, for rendering in muted spam stuff
            
            let input = if kind == 9802 {
                self.comment ?? ""
            }
            else {
                event.noteTextPrepared
            }
            
            let (contentElementsDetail, linkPreviewURLs, galleryItems) = (kind == 30023) ? NRContentElementBuilder.shared.buildArticleElements(event)
                : NRContentElementBuilder.shared.buildElements(
                    input: input,
                    fastTags: event.fastTags,
                    event: event,
                    primaryColor: Themes.default.theme.primary,
                    previewImages: event.previewImages,
                    previewVideos: event.previewVideos,
                    isPreviewContext: isPreview // render without nostr: or not (in preview no, to discourage)
            )
            self.linkPreviewURLs = linkPreviewURLs
            self.galleryItems = galleryItems
            
            self.contentElementsDetail = contentElementsDetail
            let (contentElements, previewWeights) = filteredForPreview(contentElementsDetail)
            self.contentElements = contentElements
            
            for index in self.contentElements.indices {
                switch self.contentElements[index] {
                case .nevent1(let identifier):
                    guard let id = identifier.eventId else { continue }
                    guard let event = Event.fetchEvent(id: id, context: bgContext) else { continue }
                    guard let nested = Self.buildNestedNRPost(
                        event: event,
                        parentId: self.id,
                        source: "content.nevent1",
                        withFooter: false,
                        isPreview: isPreview,
                        rNRContacts: referencedContacts,
                        maxEmbeddedDepth: maxEmbeddedDepth
                    ) else { continue }
                    self.contentElements[index] = ContentElement.nrPost(nested)
                case .note1(let noteId):
                    guard let id = hex(noteId) else { continue }
                    guard let event = Event.fetchEvent(id: id, context: bgContext) else { continue }
                    guard let nested = Self.buildNestedNRPost(
                            event: event,
                            parentId: self.id,
                            source: "content.note1",
                            withFooter: false,
                            isPreview: isPreview,
                            rNRContacts: referencedContacts,
                            maxEmbeddedDepth: maxEmbeddedDepth
                        ) else { continue }
                    self.contentElements[index] = ContentElement.nrPost(nested)
                case .noteHex(let id):
                    guard let event = Event.fetchEvent(id: id, context: bgContext) else { continue }
                    guard let nested = Self.buildNestedNRPost(
                            event: event,
                            parentId: self.id,
                            source: "content.noteHex",
                            withFooter: false,
                            isPreview: isPreview,
                            rNRContacts: referencedContacts,
                            maxEmbeddedDepth: maxEmbeddedDepth
                        ) else { continue }
                    self.contentElements[index] = ContentElement.nrPost(nested)
                default:
                    continue
                }
            }
            
            self.previewWeights = previewWeights
        }
        
        self.sizeEstimate = previewWeights?.sizeEstimate ?? .small
        
        self.missingPs = missingPs
        // Snapshot only mentions displayed in the row, before profile updates
        // start mutating missingPs on the import path.
        if !missingPs.isEmpty {
            for case .text(let text) in contentElements {
                missingInlineMentions.formUnion(text.pTags.filter { missingPs.contains($0) })
            }
        }
        if !isAwaiting && !self.missingPs.isEmpty {
            EventRelationsQueue.shared.addAwaitingEvent(event, debugInfo: "NRPost.002 - missingPs: \(missingPs.count)"); isAwaiting = true
        }
        
        self.replyToId = event.replyToId
        self.zappedEventId = event.zappedEventId
        if withReplyTo, let replyTo = event.replyTo {
            self.replyTo = Self.buildNestedNRPost(
                event: replyTo,
                parentId: event.id,
                source: "replyTo",
                maxEmbeddedDepth: maxEmbeddedDepth
            )
        }
        else if !isAwaiting && withReplyTo && event.replyToPostOrZapId != nil {
            EventRelationsQueue.shared.addAwaitingEvent(event, debugInfo: "NRPost.003"); isAwaiting = true
        }
        
        self.replyToRootId = event.replyToRootId
        if withReplyTo, let replyToRoot = event.replyToRoot {
            self.replyToRoot = Self.buildNestedNRPost(
                event: replyToRoot,
                parentId: event.id,
                source: "replyToRoot",
                isPreview: isPreview,
                rNRContacts: referencedContacts,
                maxEmbeddedDepth: maxEmbeddedDepth
            )
        }
        else if !isAwaiting && withReplyTo && event.replyToRootId != nil {
            EventRelationsQueue.shared.addAwaitingEvent(event, debugInfo: "NRPost.004"); isAwaiting = true
        }
        
        if kind == 9735 {
            self.content = event.zapDisplayContent
        }
        else if let content = event.content {
            self.content = content
        }
        
        setupSubscriptions()
    }
    
    private static func isBlocked(pubkey:String) -> Bool {
        return Nostur.blocks().contains(pubkey)
    }
    
    private static func isMuted(id: String, replyToRootId: String?, replyToPostOrZapId: String?) -> Bool {
        let mutedRootIds = AppState.shared.bgAppState.mutedRootIds
        return mutedRootIds.contains(id)
            || mutedRootIds.contains(replyToRootId ?? "NIL")
            || mutedRootIds.contains(replyToPostOrZapId ?? "NIL")
    }
    
    private var profileUpdatedSubscription: AnyCancellable?
    private var postDeletedSubscription: AnyCancellable?
    private var repliesSubscription: AnyCancellable?
    private var repliesCountSubscription: AnyCancellable?
    private var relationSubscription: AnyCancellable?
    private var updateNRPostSubscription: AnyCancellable?
    private var unpublishSubscription: AnyCancellable?
    private var publishSubscription: AnyCancellable?
    private var repliesToRootSubscription: AnyCancellable?
    private var groupRepliesToRootSubscription: AnyCancellable?
    
    private func setupSubscriptions() {
        // Don't listen if there is no need to listen (performance?)
        
        if !missingPs.isEmpty {
            profileUpdatedListener()
        }
        
        if deletedById == nil {
            postDeletedListener()
        }

        if withReplies {
            repliesListener()
        }
        else if withRepliesCount {
            repliesCountListener()
        }
        
        
        if isRepost || withReplyTo || (firstQuoteId != nil && firstQuote == nil) {
            relationListener()
        }
        
        updateNRPostListener()
        unpublishListener()
        
        groupRepliesToRootSubscription = groupRepliesToRoot
            .debounce(for: .seconds(0.1), scheduler: RunLoop.main)
            .sink { [weak self] nrPosts in
                guard let self = self else { return }
                // Always rebuild both presentations; the view picks which list to show.
                self._groupRepliesToRoot(nrPosts)
            }
    }
    
    
    
    private func updateNRPostListener() {
        guard updateNRPostSubscription == nil else { return }
        let id = id
        updateNRPostSubscription = ViewUpdates.shared.updateNRPost
            .filter { $0.id == id }
            .sink { [weak self] event in
                guard let self else { return }
                
                let relaysString = event.relays
                let relays = Set(relaysString.split(separator: " ").map { String($0) }).filter { $0 != "" } 
                let flags = event.flags
                let cancellationId = event.cancellationId

                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.ownPostAttributes.objectWillChange.send()
                    self.ownPostAttributes.relays = relays.union(self.ownPostAttributes.relays)
                    self.ownPostAttributes.flags = flags
                    self.ownPostAttributes.cancellationId = cancellationId
                    
                    self.footerAttributes.objectWillChange.send()
                    self.footerAttributes.relays = relays.union(self.footerAttributes.relays)
                }
            }
    }
    
    private func unpublishListener() {
        guard unpublishSubscription == nil else { return }

        // the undo can be in the replies, so don't check for own account keys yet
        unpublishSubscription = receiveNotification(.unpublishedNRPost)
            .sink { [weak self] notification in
                guard let self = self else { return }
                guard self.withGroupedReplies else { return }
                let nrPost = notification.object as! NRPost
                guard replies.contains(where: { $0.id == nrPost.id }) || repliesToRoot.contains(where: { $0.id == nrPost.id })
                else { return }
                self.loadGroupedReplies()
            }
        
        
        // Only for our accounts, handle undo of this post.
        guard AccountsState.shared.bgFullAccountPubkeys.contains(self.pubkey) else { return }
        
        publishSubscription = receiveNotification(.publishingEvent)
            .sink { [weak self] notification in
                guard let self = self else { return }
                let eventId = notification.object as! String
                guard eventId == self.id else { return }
                
                DispatchQueue.main.async { [weak self] in
                    self?.ownPostAttributes.objectWillChange.send()
                    self?.ownPostAttributes.cancellationId = nil
                }
            }
    }
    
    // For rerendering ReplyingToFragment, or setting .contact
    // Or Rebuilding content elements for mentions in text
    private func profileUpdatedListener() {
        guard profileUpdatedSubscription == nil else { return }
        // Rerender ReplyingToFragment when the new contact is saved (only if we replyToId is set)
        // Rerender content elements also for mentions in text
        profileUpdatedSubscription = ViewUpdates.shared.profileUpdates
            .filter({ [weak self] profileInfo in
                guard let self = self else { return false }
                return self.missingPs.contains(profileInfo.pubkey)
            })
            .sink { [weak self] profileInfo in
                guard let self = self else { return }
                self.missingPs.remove(profileInfo.pubkey)
                
                if (self.kind != 6 && self.kind != 16) {
                    if self.replyToPostOrZapId != nil {
                        self.rerenderReplyingToFragment()
                    }
                    // TODO: no need to rebuild if p is not in text/content/comment
                    self.rebuildContentElements()
                    
                    if self.kind == 9802 && self.highlightAttributes.authorPubkey == pubkey {
                        bg().perform {
                            let nrContact = NRContact.instance(of: self.pubkey)
                            DispatchQueue.main.async { [weak self] in
                                self?.highlightAttributes.objectWillChange.send()
                                self?.highlightAttributes.contact = nrContact
                            }
                        }
                    }
                }
                
                if self.missingPs.isEmpty {
                    profileUpdatedSubscription?.cancel()
                    profileUpdatedSubscription = nil
                }
            }
    }

    
    private func rebuildContentElements() {
        bg().perform { [weak self] in
            guard let self = self, let event = event else { return }
            
            let input = if kind == 9802 {
                self.comment ?? ""
            }
            else {
                event.noteTextPrepared
            }
            
            let (contentElementsDetail, _, _) = (kind == 30023) ? NRContentElementBuilder.shared.buildArticleElements(event)
                : NRContentElementBuilder.shared.buildElements(
                    input: input,
                    fastTags: event.fastTags,
                    event: event,
                    primaryColor: Themes.default.theme.primary,
                    previewImages: event.previewImages,
                    previewVideos: event.previewVideos,
                    isPreviewContext: false
            )
            let (contentElements, _) = filteredForPreview(contentElementsDetail)
            
            DispatchQueue.main.async { [weak self] in
                // self.objectWillChange.send() // Not needed? because this is only for things not on screen yet
                // for on screen we already use .onReceive
                // if it doesn't work we need to change let nrPost:NRPost to @ObserverdObject var nrPost:NRPost on ContentRenderer
                // and enable self.objectWillChange.send() here.
                self?.contentElementsDetail = contentElementsDetail
                self?.contentElements = contentElements
            }
        }
    }
    private func rerenderReplyingToFragment() {
#if DEBUG
        L.og.debug("🍋🍋 NRPost.rerenderReplyingToFragment() id: \(self.id) missingPs: \(self.missingPs.count)")
#endif
        bg().perform { [weak self] in
            guard let self = self, let event = event else { return }
            if let replyingToMarkdown = NRReplyingToBuilder.shared.replyingToUsernamesMarkDownString(event) {
                let md = try? AttributedString(markdown: replyingToMarkdown)
                DispatchQueue.main.async { [weak self] in
                    self?.objectWillChange.send()
                    self?.replyingToUsernamesMarkDown = md
                }
            }
        }
    }
    
    private func postDeletedListener() {
        guard postDeletedSubscription == nil else { return }
        let id = id
        postDeletedSubscription = ViewUpdates.shared.postDeleted
            .filter { $0.toDeleteId == id }
            .receive(on: RunLoop.main)
            .sink { [weak self] deletion in
                guard let self = self else { return }
                self.deletedById = deletion.deletedById
            }
    }
    
    private func relationListener() {
        guard relationSubscription == nil else { return }
        
        let id = id
        relationSubscription = ViewUpdates.shared.eventRelationUpdate
            .filter { $0.id == id }
            .sink { [weak self] relationUpdate in
                guard let self else { return }
                switch relationUpdate.relationType {
                case .replyTo:
                    let nrReplyTo = NRPost(event: relationUpdate.event, withReplyTo: true)
                    DispatchQueue.main.async { [weak self] in
                        self?.objectWillChange.send()
                        self?.replyTo = nrReplyTo
                        // self.loadReplyTo() // need this??
                    }
                case .replyToRoot:
                    let nrReplyToRoot = NRPost(event: relationUpdate.event, withReplyTo: true)
                    DispatchQueue.main.async { [weak self] in
                        self?.objectWillChange.send()
                        self?.replyToRoot = nrReplyToRoot
                        // self.loadReplyTo() // need this??
                    }
                case .firstQuote:
                    let nrFirstQuote = NRPost(event: relationUpdate.event, withReplyTo: true, withReplies: self.withReplies)
                    DispatchQueue.main.async { [weak self] in
                        self?.objectWillChange.send()
                        self?.noteRowAttributes.firstQuote = nrFirstQuote
                    }
                case .replyToRootInverse:
                    let nrReply = NRPost(event: relationUpdate.event, withReplyTo: false, withParents: false, withReplies: false, plainText: false)
                    self.repliesToRoot.append(nrReply)
                    self.groupRepliesToRoot.send(self.replies)
                }
            }
    }
    
    private func repliesListener() {
        guard repliesSubscription == nil else { return }

        let id = self.id
        repliesSubscription = ViewUpdates.shared.repliesUpdated
            .filter { $0.id == id }
            .debounce(for: .seconds(0.1), scheduler: RunLoop.main)
            .sink { [weak self] change in
                let cancellationIds:[String:UUID] = Dictionary(uniqueKeysWithValues: Unpublisher.shared.queue.map { ($0.nEvent.id, $0.cancellationId) })
                bg().perform { [weak self] in
                    guard let self else { return }
                    let nrReplies = change.replies
                            .filter { !blocks().contains($0.pubkey) }
                            .map { event in
                                let nrPost = NRPost(event: event, cancellationId: cancellationIds[event.id])
                                return nrPost
                            }
  
                    if self.withGroupedReplies {
                        DispatchQueue.main.async { [weak self] in
                            // The replies snapshot is produced while the imported event's
                            // relationships are still being updated. For grouped/nested
                            // threads, refetch the direct and root replies together so an
                            // open detail view gets the same complete tree as reopening it.
                            self?.loadGroupedReplies()
                        }
                    }
                    else {
                        let replyPFPs = nrReplies
                            .compactMap { reply in
                                return followingPFP(reply.pubkey)
                            }
                            .uniqued(on: ({ $0 }))
                            .prefix(8)
                        
                        self.event?.repliesCount = Int64(nrReplies.count) // Fix wrong count in db
                        DispatchQueue.main.async { [weak self] in
                            self?.objectWillChange.send()
                            self?.replies = nrReplies
                            
                            self?.footerAttributes.objectWillChange.send()
                            self?.footerAttributes.repliesCount = Int64(nrReplies.count)
                            self?.footerAttributes.replyPFPs = Array(replyPFPs)
                        }
                    }
                }
            }
    }
    
    // Same as repliesListener but only for counts
    // TODO: NO NEED? ALREADY PART OF ViewUpdates.shared.eventStatChanged ??
    private func repliesCountListener() {
        guard repliesSubscription == nil else { return } // Skip if we already have repliesListener, which makes repliesCountListener not needed
        guard repliesCountSubscription == nil else { return }
        guard !withReplies else { return }

        let id = self.id
        repliesCountSubscription = ViewUpdates.shared.repliesUpdated
            .filter { $0.id == id }
            .debounce(for: .seconds(0.1), scheduler: RunLoop.main)
            .sink { [weak self] change in
                self?.footerAttributes.objectWillChange.send()
                self?.footerAttributes.repliesCount = Int64(change.replies.count)
            }
    }
    
    // TODO: 103.00 ms    0.9%    0 s          closure #2 in NRPost.loadReplies()
    private func loadReplies() {
        if (!self.withReplies) {
            self.withReplies = true
            repliesListener()
        }
        let ctx = bg()
        let cancellationIds:[String:UUID] = Dictionary(uniqueKeysWithValues: Unpublisher.shared.queue.map { ($0.nEvent.id, $0.cancellationId) })
        ctx.perform { [weak self] in
            guard let self else { return }
            
            let nrReplies = self.fetchDirectReplyNRPosts(cancellationIds: cancellationIds, context: ctx)
            self.event?.repliesCount = Int64(nrReplies.count) // Fix wrong count in db
            
            if self.withGroupedReplies {
                // Deliver on main so debounce/sink on RunLoop.main always sees the event.
                DispatchQueue.main.async { [weak self] in
                    self?.groupRepliesToRoot.send(nrReplies)
                }
            }
            else {
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    
                    if self.replies.count != nrReplies.count  {
                        self.objectWillChange.send()
                        self.replies = nrReplies
                    }
                        
                    if self.footerAttributes.repliesCount != Int64(nrReplies.count) {
                        self.footerAttributes.objectWillChange.send()
                        self.footerAttributes.repliesCount = Int64(nrReplies.count)
                    }
                }
            }
        }
    }
    
    /// Direct children of this post (replyToId == self.id). Must run on a bg context.
    private func fetchDirectReplyNRPosts(cancellationIds: [String: UUID], context: NSManagedObjectContext) -> [NRPost] {
        let afterCreatedAt = self.created_at - 7200
        var replyEvents = Array(self.event?.replies ?? [])
        if replyEvents.isEmpty {
            let fr = Event.fetchRequest()
            fr.predicate = NSPredicate(
                format: "created_at > %i AND kind IN {1,1111,1244} AND replyToId == %@ AND NOT pubkey IN %@",
                afterCreatedAt, String(self.id), blocks()
            )
            replyEvents = (try? context.fetch(fr)) ?? []
        }
        return replyEvents
            .filter { !blocks().contains($0.pubkey) }
            .map { NRPost(event: $0, cancellationId: cancellationIds[$0.id]) }
    }
    
    /// All events that claim this post (or its root) as replyToRoot. Must run on a bg context.
    private func fetchRepliesToRootNRPosts(direct: [NRPost], cancellationIds: [String: UUID], context: NSManagedObjectContext) -> [NRPost] {
        let afterCreatedAt = self.created_at - 7200
        let rootIds = Set([self.replyToRootId ?? self.id, self.aTag])
            .filter { !$0.isEmpty }
        let fr = Event.fetchRequest()
        fr.predicate = NSPredicate(
            format: "created_at > %i AND replyToRootId IN %@ AND kind IN {1,1111,1244} AND NOT pubkey IN %@",
            afterCreatedAt, rootIds, blocks()
        )
        fr.sortDescriptors = [NSSortDescriptor(keyPath: \Event.created_at, ascending: true)]
        var events = (try? context.fetch(fr)) ?? []
        // A legacy child can name its immediate parent as its only e-tag.
        // It belongs in the tree before WoT partitions the visible and hidden branches.
        if replyToRootId == nil && events.count < NestedThreadMetrics.maxNodes {
            let known = Set(events.map(\.id)).union(direct.map(\.id))
            events += Self.parentOnlyReplies(under: known, after: afterCreatedAt, blocked: blocks(), context: context)
        }
        for reply in events {
            EventRelationsQueue.shared.addAwaitingEvent(reply, debugInfo: "reply in .repliesToRoot")
        }
        return events
            .filter { !AppState.shared.bgAppState.blockedPubkeys.contains($0.pubkey) }
            .map { NRPost(event: $0, withReplyTo: false, withParents: false, withReplies: false, plainText: false, cancellationId: cancellationIds[$0.id]) }
    }
    
    /// One bounded, indexed lookup on the caller's context. Never follow a
    /// conflicting explicit root or displace existing nodes in a full tree.
    static func parentOnlyReplies(under parents: Set<String>, after: Int64, blocked: Set<String>,
                                  context: NSManagedObjectContext) -> [Event] {
        let remaining = NestedThreadMetrics.maxNodes - parents.count
        guard remaining > 0, !parents.isEmpty else { return [] }
        let request = Event.fetchRequest()
        request.fetchLimit = remaining
        request.predicate = NSPredicate(
            format: "replyToId IN %@ AND (replyToRootId == nil OR replyToRootId == replyToId) AND created_at > %lld AND kind IN {1,1111,1244} AND deletedById == nil AND NOT pubkey IN %@",
            parents, after, blocked
        )
        return ((try? context.fetch(request)) ?? []).filter { !parents.contains($0.id) }
    }

    /// A cached parent must still match the reference on this post.
    var resolvedReplyTo: NRPost? {
        guard let replyTo, let reference = replyToPostOrZapId,
              Self.matchesParentReference(reference, id: replyTo.id, aTag: replyTo.aTag) else { return nil }
        return replyTo
    }

    static func matchesParentReference(_ reference: String, id: String, aTag: String) -> Bool {
        guard id.count == 64 else { return false }
        if reference.contains(":") {
            return aTag == reference || SoftwareApplication.matchesListing(reference: reference, listingATag: aTag)
        }
        return id == reference
    }

    public func loadReplyTo() {
        if (!self.withReplyTo) {
            self.withReplyTo = true
            relationListener()
        }
        let reference = self.replyToPostOrZapId
        bg().perform { [weak self] in
            guard let self = self else { return }
            guard let reference, self.resolvedReplyTo == nil else { return }
            // Resolve from the immutable reference, even if our cached Event is stale.
            let replyTo = Event.fetchThreadParent(
                reference: reference,
                preferredPubkeys: SoftwareApplication.preferredPubkeys(from: self.fastTags),
                context: bg()
            )
            if let replyTo, Self.matchesParentReference(reference, id: replyTo.id, aTag: replyTo.aTag) {
                let nrReplyTo = NRPost(event: replyTo, withReplyTo: true)
                DispatchQueue.main.async { [weak self] in
                    guard self?.replyToPostOrZapId == reference else { return }
                    self?.objectWillChange.send()
                    self?.replyTo = nrReplyTo
                }
            }
        }
    }
    
    @MainActor public func loadParents() {
        let beforeThreadPostsCount = self.threadPostsCount
        bg().perform { [weak self] in
            guard let self, let event = self.event else { return }
            guard !self.withParents else { return }
            self.withParents = true
            
            let parents = Event.getParentEvents(event)//, until:self.id)
            let parentPosts = parents.map { NRPost(event: $0) }
            let threadPostsCount = 1 + parents.count
            
            guard beforeThreadPostsCount != threadPostsCount else { return }
            
            DispatchQueue.main.async { [weak self] in
                self?.objectWillChange.send()
                self?.parentPosts = parentPosts
                self?.threadPostsCount = threadPostsCount
            }
        }
    }

    @MainActor public func loadDeeper() {
        bg().perform { [weak self] in
            guard let self, let event = self.event else { return }

            let deeper = NRPost(
                event: event,
                withFooter: false,
                withReplyTo: false,
                withParents: false,
                withReplies: false,
                plainText: self.plainTextOnly,
                withRepliesCount: false,
                isPreview: false,
                cancellationId: self.ownPostAttributes.cancellationId,
                rNRContacts: [],
                maxEmbeddedDepth: self.maxEmbeddedDepth
            )

            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.objectWillChange.send()
                self.contentElements = deeper.contentElements
                self.contentElementsDetail = deeper.contentElementsDetail
                self.linkPreviewURLs = deeper.linkPreviewURLs
                self.galleryItems = deeper.galleryItems
                self.previewWeights = deeper.previewWeights
                self.noteRowAttributes.firstQuote = deeper.noteRowAttributes.firstQuote
            }
        }
    }
    
    @MainActor public func like(_ reactionContent: String = "+", uuid: UUID) -> NEvent? {
        self.footerAttributes.objectWillChange.send()
        self.footerAttributes.ourReactions.insert(reactionContent)
        InteractionRecorder.shared.recordDirectInteraction(with: pubkey, kind: .reaction)
        sendNotification(.postAction, PostActionNotification(type: .reacted(uuid, reactionContent), eventId: self.id))
        if let accountCache = accountCache() {
            accountCache.addReaction(self.id, reactionType: reactionContent)
        }
        return EventMessageBuilder.makeReactionEvent(reactingToId: id, reactingToPubkey: pubkey, reactionContent: reactionContent)
    }
    
    @MainActor public func unlike(_ reactionContent: String = "+") {
        self.footerAttributes.objectWillChange.send()
        self.footerAttributes.ourReactions.remove(reactionContent)
        sendNotification(.postAction, PostActionNotification(type: .unreacted(reactionContent), eventId: self.id))
        if let accountCache = accountCache() {
            accountCache.removeReaction(self.id, reactionType: reactionContent)
        }
    }

    @MainActor
    func queueReactionWithProof(_ event: NEvent, account: CloudAccount, cancellationId: UUID) -> Bool {
        guard let target = PostProofOfWork.configuredTarget else { return false }
        let reactionCache = accountCache()
        Unpublisher.shared.prepareReaction(event, target: target, account: account, cancellationId: cancellationId) {
            if AccountsState.shared.activeAccountPublicKey == event.publicKey {
                self.unlike(event.content)
            } else {
                reactionCache?.removeReaction(self.id, reactionType: event.content)
            }
            sendNotification(.anyStatus, (String(localized: "Couldn’t send your reaction. Try again."), "APP_NOTICE"))
        }
        return true
    }
    
    @MainActor public func unpublish() {
        guard let cancellationId = ownPostAttributes.cancellationId else { return }
        let didCancel = Unpublisher.shared.cancel(cancellationId, eventId: id)
        self.ownPostAttributes.objectWillChange.send()
        self.ownPostAttributes.cancellationId = nil
        guard didCancel else {
            self.ownPostAttributes.flags = ""
            L.og.info("🔴🔴 Undo failed: queued event not found")
            return
        }
        let postKind = self.kind
        let postPubkey = self.pubkey
        let postReplyToId = self.replyToPostOrZapId
        bg().perform { [weak self] in
            guard let self, let event = self.event else { return }
            bg().delete(event)
            DataProvider.shared().saveToDiskNow(.bgContext)
            Task { @MainActor [weak self] in
                guard let self else { return }
                sendNotification(.unpublishedNRPost, self)
                if let accountCache = accountCache(), accountCache.pubkey == postPubkey {
                    if Set([1,1111,1244]).contains(postKind), let postReplyToId = postReplyToId {
                        accountCache.removeRepliedTo(postReplyToId)
                        sendNotification(.postAction, PostActionNotification(type: .unreplied, eventId: postReplyToId))
                    }
                }
            }
        }
    }
    
    @MainActor
    public func undelete() {
        self.objectWillChange.send()
        self.postRowDeletableAttributes.objectWillChange.send()
        self.postRowDeletableAttributes.deletedById = nil
    }
    
    @MainActor public func sendNow() {
        guard let cancellationId = ownPostAttributes.cancellationId else { return }
        let didSend = Unpublisher.shared.sendNow(cancellationId, eventId: id)
        self.ownPostAttributes.objectWillChange.send()
        self.ownPostAttributes.cancellationId = nil
        self.ownPostAttributes.flags = ""
        
        if !didSend {
            L.og.info("🔴🔴 Send now failed")
        }
    }
    @MainActor public func unblockFirstQuote() {
        guard firstQuote != nil else { return }
        self.objectWillChange.send()
        self.noteRowAttributes.objectWillChange.send()
        self.noteRowAttributes.firstQuote?.objectWillChange.send()
        self.noteRowAttributes.firstQuote?.blocked = false
        self.firstQuote!.objectWillChange.send()
        self.firstQuote!.blocked = false
    }
    
    @MainActor public func unmuteFirstQuote() {
        guard firstQuote != nil else { return }
        self.objectWillChange.send()
        self.noteRowAttributes.objectWillChange.send()
        self.noteRowAttributes.firstQuote?.objectWillChange.send()
        self.noteRowAttributes.firstQuote?.muted = false
        self.firstQuote!.objectWillChange.send()
        self.firstQuote!.muted = false
    }
    
    private var renderedReplyIds: Set<NRPostID> = []
    
    deinit {
        profileUpdatedSubscription?.cancel()
        postDeletedSubscription?.cancel()
        repliesSubscription?.cancel()
        repliesCountSubscription?.cancel()
        relationSubscription?.cancel()
        updateNRPostSubscription?.cancel()
        unpublishSubscription?.cancel()
        publishSubscription?.cancel()
        repliesToRootSubscription?.cancel()
        groupRepliesToRootSubscription?.cancel()
    }
}

extension NRPost { // Helpers for grouped replies
    
    /// Immediate parent id for nesting (NIP-10 / stored fields).
    /// Prefer tag markers over Core Data columns when they disagree with root.
    private func preferredReplyParentId(for post: NRPost) -> String? {
        if let event = post.event {
            if let fromTags = inferredReplyToId(from: event) {
                let root = post.replyToRootId ?? event.replyToRootId
                // Stored replyTo often equals root when import collapsed missing reply-to;
                // trust tags when they point at a different parent.
                if let root, fromTags != root {
                    return fromTags
                }
                if let stored = post.replyToId, let root, stored == root, fromTags != root {
                    return fromTags
                }
                if post.replyToId == nil {
                    return fromTags
                }
                // Tags and stored agree, or no root to conflict with.
                if post.replyToId == fromTags || post.replyToRootId == nil {
                    return fromTags
                }
            }
        }
        
        let replyTo = post.replyToId ?? post.replyToPostOrZapId
        let root = post.replyToRootId
        // User rule: both set and different → parent is replyTo, not root.
        if let replyTo, let root, replyTo != root {
            return replyTo
        }
        return replyTo
    }
    
    /// Top-level under this detail post only when the preferred parent is this post.
    private func isDirectNestedRootReply(_ post: NRPost) -> Bool {
        preferredReplyParentId(for: post) == self.id
    }
    
    private func recoverMissingReplyToId(for reply: NRPost, rootId: String) {
        guard let event = reply.event else { return }
        guard let inferred = inferredReplyToId(from: event) else { return }
        
        let stored = reply.replyToId
        let root = reply.replyToRootId ?? event.replyToRootId ?? rootId
        
        // Fill missing replyTo, or un-collapse when DB stored root as replyTo but tags differ.
        let needsFix = stored == nil || (stored == root && inferred != root)
        guard needsFix else { return }
        
        reply.replyToId = inferred
        if event.replyToId == nil || event.replyToId == root {
            event.replyToId = inferred
        }
        EventRelationsQueue.shared.addAwaitingEvent(event, debugInfo: "NRPost.recoverMissingReplyToId")
    }
    
    private func inferredReplyToId(from event: Event) -> String? {
        if let replyATag = event.fastTags.first(where: { $0.0 == "a" && $0.3 == "reply" })?.1 {
            return replyATag
        }
        
        let eTags = event.fastTags.filter { $0.0 == "e" && $0.1.count == 64 }
        if let replyETag = eTags.first(where: { $0.3 == "reply" })?.1 {
            return replyETag
        }
        
        // NIP-10 positional: first e = root, last e = reply when multiple unmarked.
        if eTags.count >= 2 {
            let rootMarked = eTags.first(where: { $0.3 == "root" })?.1
            let last = eTags.last!.1
            if let rootMarked, last != rootMarked {
                return last
            }
            if eTags.first!.1 != last {
                return last
            }
        }
        
        if eTags.count == 1 {
            return eTags.first?.1
        }
        
        return nil
    }
    
    // To make repliesSorted work we need repliesToRoot first (.loadRepliesToRoot())
    func sortGroupedReplies(_ nrPosts: [NRPost]) -> [NRPost] { // Read from bottom to top.
        
        let followingPubkeys = AccountsState.shared.loggedInAccount?.followingPublicKeys ?? []
        
        if SettingsStore.shared.webOfTrustLevel == SettingsStore.WebOfTrustLevel.off.rawValue {
            return nrPosts
                // 4. Everything else last, newest at bottom
                .sorted(by: { $0.created_at < $1.created_at })
                // 3. People you follow third
                .sorted(by: { followingPubkeys.contains($0.pubkey) && !followingPubkeys.contains($1.pubkey) })
                // 2. Replies replied by author second
                .sorted(by: {
                    ($0.pubkey == self.pubkey) &&
                    ($1.pubkey != self.pubkey)
                })
                // 1. Own direct replies first
                .sorted(by: {
                    ($0.pubkey == self.pubkey && $0.replyToPostOrZapId == self.id) &&
                    ($1.pubkey != self.pubkey || $1.replyToPostOrZapId != self.id)
                })
        }
        
        // With WoT enabled with add filter nr 5.
        return nrPosts
            // 5. People outside WoT last
            .filter { replyAllowedByWoT($0) }
        
            // 4. Everything else in WoT last, newest at bottom
            .sorted(by: { $0.created_at < $1.created_at })
            // 3. People you follow third
            .sorted(by: { followingPubkeys.contains($0.pubkey) && !followingPubkeys.contains($1.pubkey) })
            // 2. Replies replied by author second
            .sorted(by: {
                ($0.pubkey == self.pubkey) &&
                ($1.pubkey != self.pubkey)
            })
            // 1. Own direct replies first
            .sorted(by: {
                ($0.pubkey == self.pubkey && $0.replyToPostOrZapId == self.id) &&
                ($1.pubkey != self.pubkey || $1.replyToPostOrZapId != self.id)
            })
    }
    
    func sortGroupedRepliesNotWoT(_ nrPosts:[NRPost]) -> [NRPost] { // Read from bottom to top.
        return nrPosts
            .filter { !replyAllowedByWoT($0) }
            .sorted(by: { $0.created_at < $1.created_at })
    }
    
    /// Live WoT check so a reply created before the snapshot finished loading is not stuck visible.
    private func replyAllowedByWoT(_ post: NRPost) -> Bool {
        if AccountsState.shared.bgAccountPubkeys.contains(post.pubkey) { return true }
        if AnonReplySession.shared.bgAnonPubkeys.contains(post.pubkey) { return true }
        if post.pubkey == self.pubkey { return true }
        guard let event = post.event else { return post.inWoT }
        let path = Array(event.parentEvents.reversed()) + [event]
        return NestedReplyWoTPartition.isVisibleLeaf(
            path: path,
            isInWoT: { event in
                event.inWoT
                    || AccountsState.shared.bgAccountPubkeys.contains(event.pubkey)
                    || AnonReplySession.shared.bgAnonPubkeys.contains(event.pubkey)
                    || event.pubkey == self.pubkey
            },
            author: { $0.pubkey }
        )
    }
    
    // TODO: 79.00 ms    0.7%    0 s          closure #2 in NRPost.loadGroupedReplies()
    public func loadGroupedReplies() {
        // Enable listeners before any async fetch so late arrivals still regroup.
        if (!self.withReplies) {
            self.withReplies = true
            repliesListener()
        }
        if (!self.withGroupedReplies) {
            self.withGroupedReplies = true
            repliesToRootListener()
        }
        
        let ctx = bg()
        let cancellationIds:[String:UUID] = Dictionary(uniqueKeysWithValues: Unpublisher.shared.queue.map { ($0.nEvent.id, $0.cancellationId) })
        
        // Single coordinated load: fetch direct + thread replies together, then rebuild
        // BOTH flat and nested lists. The view chooses which array to render.
        ctx.perform { [weak self] in
            guard let self else { return }
            
            let nrDirectReplies = self.fetchDirectReplyNRPosts(cancellationIds: cancellationIds, context: ctx)
            let nrRepliesToRoot = self.fetchRepliesToRootNRPosts(direct: nrDirectReplies, cancellationIds: cancellationIds, context: ctx)
            
            AppState.shared.nrPostQueue.sync(flags: .barrier) {
                self._replies = nrDirectReplies
                self.suppressRepliesToRootDidSet = true
                self._repliesToRoot = nrRepliesToRoot
                self.suppressRepliesToRootDidSet = false
            }
            
            // Build on this bg context now (do not re-queue).
            self.rebuildFlatAndNestedReplies(directReplies: nrDirectReplies)
        }
    }
    
    private func repliesToRootListener() {
        guard repliesToRootSubscription == nil else { return }

        // Descendants of a reply still publish their inverse relation update
        // against the original thread root. Listen there so a detail view whose
        // subject is itself a reply also receives newly added grandchildren.
        let id = self.replyToRootId ?? self.id
        repliesToRootSubscription = ViewUpdates.shared.eventRelationUpdate
            .filter { $0.id == id && $0.relationType == .replyToRootInverse }
//            .debounce(for: .seconds(0.1), scheduler: RunLoop.main)
            .sink { [weak self] relation in
                let cancellationIds:[String:UUID] = Dictionary(uniqueKeysWithValues: Unpublisher.shared.queue.map { ($0.nEvent.id, $0.cancellationId) })
                guard let self else { return }
                
                let nrReply = NRPost(event: relation.event, withReplyTo: false, withParents: false, withReplies: false, plainText: false, cancellationId: cancellationIds[relation.event.id]) // Don't load replyTo/parents here, we do it in groupRepliesToRoot()
                self.repliesToRoot.append(nrReply)
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.groupRepliesToRoot.send(self.replies)
                }
            }
    }
    
    var repliesToLeaf: [NRPost] {
        // if we are not root we cannot use replyToRootId
        // we need only the replies under our leaf id
        // so we have to traverse manually:
        
        // we just start from a leaf and traverse up, if we hit our self.id its ours,
        // else it will go up to the actual root and we dont need it
        
        var ourReplies: [NRPost] = []
        for post in repliesToRoot {
            guard let event = post.event else { continue }
            if traversesUpToThisPost(event) {
                ourReplies.append(post)
            }
        }
        return ourReplies
    }
    
    private func traversesUpToThisPost(_ event: Event) -> Bool {
        var currentEvent: Event? = event
        while currentEvent != nil {
            if let replyToPostOrZapId = currentEvent?.replyToPostOrZapId, replyToPostOrZapId == self.id {
                return true
            }
            currentEvent = currentEvent?.replyTo
        }
        return false
    }
    
    /// Combine / live-update entry: hop to bg, then rebuild both presentations.
    private func _groupRepliesToRoot(_ newReplies: [NRPost]) {
        bg().perform { [weak self] in
            guard let self else { return }
            self.rebuildFlatAndNestedReplies(directReplies: newReplies)
        }
    }
    
    /// Must run on the Core Data bg context. Fills BOTH flat (`groupedReplies*`) and nested
    /// (`nestedReplies*`) arrays so the view can switch modes without a second fetch.
    private func rebuildFlatAndNestedReplies(directReplies newReplies: [NRPost]) {
        renderedReplyIds.removeAll()
        let replies = (newReplies.isEmpty ? self.replies : newReplies)
        let underThisPost = (self.replyToRootId != nil ? self.repliesToLeaf : self.repliesToRoot)
        let threadCandidates = (replies + underThisPost)
            .uniqued(on: { $0.id })
        let repliesCount = Int64(threadCandidates.count)
        let unblockedThreadCandidates = threadCandidates.filter { nrPost in
            !AppState.shared.bgAppState.blockedPubkeys.contains(nrPost.pubkey)
        }
        
        // ── Flat (classic) presentation ──────────────────────────────────
        let groupedThreads = unblockedThreadCandidates.compactMap { reply -> NRPost? in
            self.recoverMissingReplyToId(for: reply, rootId: self.id)
            guard reply.pubkey == self.pubkey || reply.replyToPostOrZapId == self.id else { return nil }
            
            if let replyEvent = reply.event {
                replyEvent.parentEvents = Event.getParentEvents(replyEvent, until: self.id)
                    .filter { $0.id != self.id }
                reply.parentPosts = replyEvent.parentEvents.map { NRPost(event: $0) }
                reply.threadPostsCount = 1 + replyEvent.parentEvents.count
            }
            return reply
        }
        
        var uniqueThreads = [NRPostID: NRPost]()
        let preferWoTEndpoint = SettingsStore.shared.webOfTrustLevel != SettingsStore.WebOfTrustLevel.off.rawValue
        
        for thread in groupedThreads {
            if let replyToPostOrZapId = thread.replyToPostOrZapId, replyToPostOrZapId == self.id {
                continue
            }
            else if let replyToRootId = thread.replyToRootId, thread.replyToPostOrZapId == nil, replyToRootId == self.id {
                continue
            }
            
            let firstId = thread.event?.parentEvents.first?.id ?? thread.id
            if let existingThread = uniqueThreads[firstId] {
                let threadAllowed = !preferWoTEndpoint || self.replyAllowedByWoT(thread)
                let existingAllowed = !preferWoTEndpoint || self.replyAllowedByWoT(existingThread)
                if (preferWoTEndpoint && threadAllowed && !existingAllowed)
                    || (threadAllowed == existingAllowed && thread.threadPostsCount > existingThread.threadPostsCount) {
                    uniqueThreads[firstId] = thread
                }
            } else {
                uniqueThreads[firstId] = thread
            }
        }
        
        renderedReplyIds = Set(uniqueThreads.keys).union(uniqueThreads.values.reduce(Set<NRPostID>(), { partialResult, nrPost in
            return partialResult.union(
                Set(
                    nrPost.event?.parentEvents.map { $0.id } ?? []
                )
            )
        }))
        
        for thread in groupedThreads {
            if let replyToPostOrZapId = thread.replyToPostOrZapId, replyToPostOrZapId == self.id, !renderedReplyIds.contains(thread.id) {
                uniqueThreads[thread.id] = thread
                renderedReplyIds.insert(thread.id)
            }
            else if let replyToRootId = thread.replyToRootId, thread.replyToPostOrZapId == nil, replyToRootId == self.id, !renderedReplyIds.contains(thread.id) {
                uniqueThreads[thread.id] = thread
                renderedReplyIds.insert(thread.id)
            }
        }
        
        let groupedReplies = Array(uniqueThreads.values)
        let groupedRepliesSorted = Array(self.sortGroupedReplies(groupedReplies).prefix(50))
        let groupedRepliesNotWoT = preferWoTEndpoint ? Array(self.sortGroupedRepliesNotWoT(groupedReplies).prefix(50)) : []
        
        // ── Nested (Reddit-style) presentation ───────────────────────────
        // Fix stored replyTo from NIP-10 tags, then expand missing parents from Core Data
        // so reply-to-reply does not fall back to looking like a direct root reply.
        for reply in unblockedThreadCandidates {
            self.recoverMissingReplyToId(for: reply, rootId: self.id)
        }
        
        var byId: [String: NRPost] = [:]
        byId.reserveCapacity(unblockedThreadCandidates.count)
        for post in unblockedThreadCandidates {
            byId[post.id] = post
        }
        
        // Pull intermediate parents into the map when a child references them.
        var pendingParentIds = Set(unblockedThreadCandidates.compactMap { post -> String? in
            guard let parentId = self.preferredReplyParentId(for: post), parentId != self.id else { return nil }
            return byId[parentId] == nil ? parentId : nil
        })
        var guardCounter = 0
        while !pendingParentIds.isEmpty, guardCounter < 25 {
            guardCounter += 1
            var nextPending = Set<String>()
            for parentId in pendingParentIds {
                guard byId[parentId] == nil else { continue }
                guard let event = Event.fetchEvent(id: parentId, context: bg()) else { continue }
                let parentNR = NRPost(event: event, withReplyTo: false, withParents: false, withReplies: false, plainText: false)
                self.recoverMissingReplyToId(for: parentNR, rootId: self.id)
                byId[parentId] = parentNR
                if let grandId = self.preferredReplyParentId(for: parentNR),
                   grandId != self.id,
                   byId[grandId] == nil {
                    nextPending.insert(grandId)
                }
            }
            pendingParentIds = nextPending
        }
        
        var childrenOf: [String: [NRPost]] = [:]
        var rootPosts: [NRPost] = []
        /// postId -> why it was placed (for debug)
        var placementById: [String: String] = [:]
        var resolvedParentById: [String: String?] = [:]
        
        // Place every known post (candidates + injected parents) using preferred parent.
        for post in byId.values {
            let parentId = self.preferredReplyParentId(for: post)
            resolvedParentById[post.id] = parentId
            
            if parentId == nil || parentId == self.id {
                rootPosts.append(post)
                placementById[post.id] = parentId == self.id ? "root-direct" : "root-no-parent"
                continue
            }
            
            if let parentId, byId[parentId] != nil {
                childrenOf[parentId, default: []].append(post)
                placementById[post.id] = "child-of-\(String(parentId.prefix(8)))"
                continue
            }
            
            // Preferred parent missing from map.
            if let parentId,
               let rootId = post.replyToRootId,
               parentId != rootId {
                if rootId == self.id {
                    rootPosts.append(post)
                    placementById[post.id] = "root-orphan-missing-parent-\(String(parentId.prefix(8)))"
                }
                else if byId[rootId] != nil {
                    childrenOf[rootId, default: []].append(post)
                    placementById[post.id] = "child-fallback-root-\(String(rootId.prefix(8)))"
                }
                else {
                    rootPosts.append(post)
                    placementById[post.id] = "root-orphan-no-parent-in-map"
                }
            }
            else {
                rootPosts.append(post)
                placementById[post.id] = "root-fallback"
            }
        }
        
        // De-dupe root list and avoid listing a post both as root and as someone's child.
        let childIds = Set(childrenOf.values.flatMap { $0.map(\.id) })
        let uniqueRoots = rootPosts
            .uniqued(on: { $0.id })
            .filter { !childIds.contains($0.id) }
        let knownPostIds = Set(byId.keys)
        
        func buildNodes(_ posts: [NRPost], depth: Int, remaining: inout Int, path: Set<String>) -> [NestedReplyNode] {
            guard remaining > 0 else { return [] }
            let sorted = self.sortNestedSiblings(posts)
            var nodes: [NestedReplyNode] = []
            for post in sorted {
                guard remaining > 0 else { break }
                guard !path.contains(post.id) else { continue }
                remaining -= 1
                let kids = (childrenOf[post.id] ?? []).uniqued(on: { $0.id })
                let childNodes = buildNodes(kids, depth: depth + 1, remaining: &remaining, path: path.union([post.id]))
                nodes.append(NestedReplyNode(
                    nrPost: post,
                    children: childNodes,
                    depth: depth,
                    resolvedParentId: resolvedParentById[post.id] ?? nil,
                    placement: placementById[post.id] ?? "?",
                    missingParentId: NestedReplyParentResolution.missingParentId(
                        preferredParentId: resolvedParentById[post.id] ?? nil,
                        detailPostId: self.id,
                        knownPostIds: knownPostIds
                    )
                ))
            }
            return nodes
        }
        
        var remaining = NestedThreadMetrics.maxNodes
        let fullTree = buildNodes(uniqueRoots, depth: 0, remaining: &remaining, path: [])
        
        // If tree ended up empty but flat has rows, mirror flat rows as depth-0 nested nodes
        // so nested mode can never be blank while classic mode has content.
        let fallbackTree: [NestedReplyNode] = fullTree.isEmpty
            ? (groupedRepliesSorted + groupedRepliesNotWoT).map {
                let parentId = self.preferredReplyParentId(for: $0)
                return NestedReplyNode(
                    nrPost: $0,
                    children: [],
                    depth: 0,
                    resolvedParentId: parentId,
                    placement: "flat-fallback",
                    missingParentId: NestedReplyParentResolution.missingParentId(
                        preferredParentId: parentId,
                        detailPostId: self.id,
                        knownPostIds: knownPostIds
                    )
                )
            }
            : fullTree
        
        let wotOn = preferWoTEndpoint
        let accountPubkeys = AccountsState.shared.bgAccountPubkeys
        let anonPubkeys = AnonReplySession.shared.bgAnonPubkeys
        let detailPubkey = self.pubkey
        
        func isInWoT(_ post: NRPost) -> Bool {
            if !wotOn { return true }
            return (post.event?.inWoT ?? post.inWoT)
                || accountPubkeys.contains(post.pubkey)
                || anonPubkeys.contains(post.pubkey)
                || post.pubkey == detailPubkey
        }
        
        // Nested mode must KEEP tree structure. Never promote children past an out-of-WoT
        // parent (that lifted da4897a1 to d0 when c2c1aa39 was notWoT and scrambled branches).
        // Recurse into each branch so a not-in-WoT direct reply to a trusted root (or to
        // any in-WoT parent) is hidden. Out-of-WoT parents of in-WoT replies stay as glue.
        let finalNestedInWoT: [NestedReplyNode]
        let finalNestedNotWoT: [NestedReplyNode]
        if !wotOn {
            finalNestedInWoT = fallbackTree
            finalNestedNotWoT = []
        }
        else {
            let partitioned = NestedReplyWoTPartition.partition(
                fallbackTree,
                isInWoT: { isInWoT($0.nrPost) },
                author: { $0.nrPost.pubkey },
                children: { $0.children },
                replacingChildren: { $0.withChildren($1) }
            )
            finalNestedInWoT = partitioned.main
            finalNestedNotWoT = partitioned.more
        }
        
        self.event?.repliesCount = repliesCount
        
        // Nested tree debug dump — use notice + .public so Console shows strings
        // (debug level is often hidden; private privacy redacts interpolations).
        func nestLog(_ message: String) {
            L.og.notice("\(message, privacy: .public)")
            print(message) // Xcode debug console always shows this
        }
        func dumpTree(_ nodes: [NestedReplyNode], prefix: String = "") {
            for (i, n) in nodes.enumerated() {
                let last = i == nodes.count - 1
                let branch = last ? "└─ " : "├─ "
                nestLog("NEST \(prefix)\(branch)\(n.debugLine)")
                dumpTree(n.children, prefix: prefix + (last ? "   " : "│  "))
            }
        }
        nestLog("NEST ===== detail=\(self.id) roots=\(finalNestedInWoT.count) candidates=\(unblockedThreadCandidates.count) byId=\(byId.count) =====")
        dumpTree(finalNestedInWoT)
        if !finalNestedNotWoT.isEmpty {
            nestLog("NEST ----- notWoT -----")
            dumpTree(finalNestedNotWoT)
        }
        
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.objectWillChange.send()
            self.replies = replies
            self.groupedRepliesSorted = groupedRepliesSorted
            self.groupedRepliesNotWoT = groupedRepliesNotWoT
            self.nestedRepliesSorted = finalNestedInWoT
            self.nestedRepliesNotWoT = finalNestedNotWoT
            self.footerAttributes.objectWillChange.send()
            self.footerAttributes.repliesCount = repliesCount
        }
    }
    
    /// Sibling order for nested mode (same priorities as flat sort, but only among siblings).
    private func sortNestedSiblings(_ nrPosts: [NRPost]) -> [NRPost] {
        let followingPubkeys = AccountsState.shared.loggedInAccount?.followingPublicKeys ?? []
        return nrPosts
            .sorted(by: { $0.created_at < $1.created_at })
            .sorted(by: { followingPubkeys.contains($0.pubkey) && !followingPubkeys.contains($1.pubkey) })
            .sorted(by: {
                ($0.pubkey == self.pubkey) && ($1.pubkey != self.pubkey)
            })
    }
}



func getKindFileMetadata(event: Event) -> KindFileMetadata {
    return KindFileMetadata(
        url: event.fastTags.first(where: { $0.0 == "url" })?.1 ?? "",
        m: event.fastTags.first(where: { $0.0 == "m" })?.1,
        hash: event.fastTags.first(where: { $0.0 == "hash" })?.1,
        dim: event.fastTags.first(where: { $0.0 == "dim" })?.1,
        blurhash: event.fastTags.first(where: { $0.0 == "blurhash" })?.1
    )
}


// Has some subclass-ObservableObjects to isolate rerendering to specific view attributes:
// PostOrThreadAttributes, PostRowDeletableAttributes, NoteRowAttributes

class PostOrThreadAttributes: ObservableObject {
    @Published var parentPosts: [NRPost] = []
    
    init(parentPosts: [NRPost] = []) {
        self.parentPosts = parentPosts
    }
}

class PostRowDeletableAttributes: ObservableObject {
    @Published var blocked = false
    @Published var muted = false
    @Published var deletedById: String? = nil

    init(blocked: Bool = false, muted: Bool = false, deletedById: String? = nil) {
        self.blocked = blocked
        self.muted = muted
        self.deletedById = deletedById
    }
}

class NoteRowAttributes: ObservableObject {
    @Published var firstQuote: NRPost? = nil
    
    init(firstQuote: NRPost? = nil) {
        self.firstQuote = firstQuote
    }
}



class HighlightAttributes: ObservableObject {
    @Published var contact: NRContact? = nil
    
    public var authorPubkey: String?
    public var anyName: String? {
        get {
            if let anyName = contact?.anyName {
                return anyName
            }
            guard let authorPubkey = authorPubkey else { return nil }
            return String(authorPubkey.suffix(11))
        }
    }
    public var url: String?
    // TODO: Add naddr support

    init(contact: NRContact? = nil, authorPubkey: String? = nil, url: String? = nil) {
        self.contact = contact
        self.authorPubkey = authorPubkey
        self.url = url
    }
}

class ReplyingToAttributes: ObservableObject {
    @Published var replyingToUsernamesMarkDown: AttributedString? = nil
    
    init(replyingToUsernamesMarkDown: AttributedString? = nil) {
        self.replyingToUsernamesMarkDown = replyingToUsernamesMarkDown
    }
}
