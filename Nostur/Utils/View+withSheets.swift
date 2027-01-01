//
//  View+withSheets.swift
//  Nostur
//
//  Created by Fabian Lachman on 13/03/2023.
//

import SwiftUI
import CoreData
import UIKit
import Combine
import NavigationBackport


extension View {
    func withSheets() -> some View {
        modifier(WithSheets())
    }
}

struct WithSheets: ViewModifier {
    @Environment(\.windowSheets) private var sheets

    private func windowNotification(_ name: Notification.Name) -> some Publisher<Notification, Never> {
        receiveNotification(name).filter { [sheets] _ in sheets === AppSheetsModel.shared }
    }

    @EnvironmentObject private var la: LoggedInAccount
    @Environment(\.theme) private var theme
    @Environment(\.colorScheme) private var colorScheme
    
    
    // Sheet contents (item based)
    @State private var privateNote: CloudPrivateNote? = nil
    @State private var post: Event? = nil
    @State private var contact: Contact? = nil
//    @State private var fullImage: FullScreenItem? = nil
//    @State private var fullImage17: FullScreenItem17? = nil
    @State private var reportPost: ReportPost? = nil
    @State private var reportContact: ReportContact? = nil
    @State private var addRemoveContactFromList: NRContact? = nil
    @State private var imposterDetails: ImposterDetails? = nil
    
    // Confirmation dialogs
    @State private var restoreContactSheet = false
    @State private var removed: RemovedPubkeys? = nil
    
    @State private var deletePostSheet = false
    @State private var deletePost: DeletePost? = nil
    
    // new post/quote post / new reply
    @State private var replyTo: ReplyTo? = nil
    @State private var quoteOrRepost: QuoteOrRepost? = nil
    @State private var quotePost: QuotePost? = nil
    
    // Zap sheet
    @State private var paymentInfo: PaymentInfo? = nil
    
    // New highlight sheet
    @State private var newHighlight: NewHighlight? = nil
    
    @State private var contextMenuNrPost: NRPost? = nil
    @State private var zapCustomizerSheetInfo: ZapCustomizerSheetInfo? = nil
    
    // Share post screenshot
    @State private var sharablePostImage: ShareablePostImage? = nil
    @State private var screenshotRenderer: AnyCancellable? = nil
    //    @State private var renderer:ImageRenderer<AnyView>? = nil
    @State private var shareableWeblink: ShareableWeblink? = nil
    
    @State private var miniProfileSheetInfo: MiniProfileSheetInfo? = nil
    @State private var miniProfileAnimateIn = false
    @State private var mediaPostPreview = true
    @State private var sharableImage: UIImage? = nil
    @State private var sharableGif: Data? = nil
    
    func body(content: Content) -> some View {
        content
            .onReceive(windowNotification(.editingPrivateNote)) { notification in
                let note = notification.object as! CloudPrivateNote
                self.privateNote = note
            }
            .sheet(item: $privateNote) { note in
                NBNavigationStack {
                    EditPrivateNoteSheet(privateNote: note)
                        .environmentObject(la)
                        .environment(\.theme, theme)
                }
                .nbUseNavigationStack(.never)
                .presentationBackgroundCompat(theme.listBackground)
            }
        
            .onReceive(windowNotification(.newPrivateNoteOnPost)) { notification in
                let id = notification.object as! String
                post = Event.fetchEvent(id: id, context: viewContext())
            }
            .sheet(item: $post) { post in
                NBNavigationStack {
                    NewPrivateNoteSheet(post: post)
                        .environmentObject(la)
                        .environment(\.theme, theme)
                }
                .nbUseNavigationStack(.never)
                .presentationBackgroundCompat(theme.listBackground)
            }
        
            .onReceive(windowNotification(.newPrivateNoteOnContact)) { notification in
                let pubkey = notification.object as! String
                contact = Contact.fetchByPubkey(pubkey, context: viewContext())
            }
            .sheet(item: $contact) { contact in
                NBNavigationStack {
                    NewPrivateNoteSheet(contact: contact)
                        .environmentObject(la)
                        .environment(\.theme, theme)
                }
                .nbUseNavigationStack(.never)
                .presentationBackgroundCompat(theme.listBackground)
            }
        
            .onReceive(windowNotification(.reportPost), perform: { notification in
                let post = notification.object as! NRPost
                reportPost = ReportPost(nrPost: post)
            })
            .sheet(item: $reportPost, content: { reportPost in
                NBNavigationStack {
                    ReportPostSheet(nrPost: reportPost.nrPost)
                        .environmentObject(la)
                        .environment(\.theme, theme)
                        .environmentObject(VideoPostPlaybackCoordinator())
                        .presentationBackgroundCompat(theme.listBackground)
                }
                .nbUseNavigationStack(.never)
            })
        
            .onReceive(windowNotification(.showImposterDetails), perform: { notification in
                let imposterDetails = notification.object as! ImposterDetails
                self.imposterDetails = imposterDetails
            })
            .sheet(item: $imposterDetails, content: { imposterDetails in
                NBNavigationStack {
                    PossibleImposterDetail(possibleImposterPubkey: imposterDetails.pubkey, followingPubkey: imposterDetails.similarToPubkey)
                        .environmentObject(la)
                        .environment(\.theme, theme)
                        .presentationBackgroundCompat(theme.listBackground)
                }
                .nbUseNavigationStack(.never)
            })
        
            .onReceive(windowNotification(.reportContact), perform: { notification in
                reportContact = notification.object as! ReportContact
            })
            .sheet(item: $reportContact, content: { reportContact in
                NBNavigationStack {
                    ReportContactSheet(reportContact: reportContact)
                        .environmentObject(la)
                        .environment(\.theme, theme)
                        .presentationBackgroundCompat(theme.listBackground)
                }
                .nbUseNavigationStack(.never)
            })
        
            .onReceive(windowNotification(.requestConfirmationChangedFollows)) { notification in
                let removed = notification.object as! RemovedPubkeys
                self.removed = removed
                self.restoreContactSheet = true
            }
            .confirmationDialog(removed?.reviewTitle ?? "", isPresented: $restoreContactSheet, titleVisibility: .visible,  actions: {
                Button("Accept removals", role: .destructive) {
                    guard let removed, let account = account(), account.publicKey == removed.accountPubkey else { return }
                    FollowingGuardian.shared.resolve(removed, on: account, action: .remove)
                }
                Button("Restore \(removed?.restoreCount ?? 0) contacts") {
                    guard let removed, let account = account(), account.publicKey == removed.accountPubkey else { return }
                    FollowingGuardian.shared.resolve(removed, on: account, action: .restore)
                }
                Button("Ignore", role: .cancel) {
                    guard let removed, let account = account(), account.publicKey == removed.accountPubkey else { return }
                    FollowingGuardian.shared.resolve(removed, on: account, action: .ignore)
                }
                .keyboardShortcut(.defaultAction)
            })
        
            .onReceive(windowNotification(.requestDeletePost)) { notification in
                let eventId = notification.object as! String
                self.deletePost = DeletePost(eventId: eventId)
                self.deletePostSheet = true
            }
            .confirmationDialog("It's up to relays and other apps to honor your request", isPresented: $deletePostSheet, titleVisibility: .visible,  actions: {
                Button("Request delete", role: .destructive) {
                    guard let account = account() else { return }
                    guard let deletePost = self.deletePost else { return }
                    
                    if account.isNC {
                        var deletion = EventMessageBuilder.makeDeleteEvent(eventId: deletePost.eventId)
                        deletion.publicKey = account.publicKey
                        deletion = deletion.withId()
                        
                        RemoteSignerManager.shared.requestSignature(forEvent: deletion, usingAccount: account, whenSigned: { signedEvent in
                            Unpublisher.shared.publishNow(signedEvent)
                        })
                    }
                    else {
                        guard let signedDeletion = AccountsState.shared.loggedInAccount?.deletePost(deletePost.eventId) else {
                            return
                        }
                        Unpublisher.shared.publishNow(signedDeletion)
                    }
                }
            })
        
            .onReceive(windowNotification(.createNewReply)) { notification in
                guard isFullAccount() else { showReadOnlyMessage(); return }
                replyTo = notification.object as? ReplyTo
            }
        
            .onReceive(windowNotification(.createNewQuoteOrRepost)) { notification in
                guard isFullAccount() else { showReadOnlyMessage(); return }
                quoteOrRepost = notification.object as? QuoteOrRepost
            }
        
            .sheet(item: $replyTo) { replyTo in
                NBNavigationStack {
                    ComposePostContainer(replyTo: replyTo)
                        .environmentObject(la)
                        .environment(\.theme, theme)
                        .presentationBackgroundCompat(theme.listBackground)
                }
                .composerNavigationStackCompat()
            }
        
            .sheet(item: $quoteOrRepost) { quoteOrRepost in
                NBNavigationStack {
                    QuoteOrRepostChoiceSheet(quoteOrRepost: quoteOrRepost, quotePost: $quotePost)
                        .environmentObject(la)
                        .environment(\.theme, theme)
                        .presentationDetents200()
                        .presentationDragIndicatorVisible()
                        .presentationBackgroundCompat(theme.listBackground)
                }
            }
        
            .sheet(item: $quotePost) { quotePost in
                NBNavigationStack {
                    ComposePostContainer(quotePost: quotePost)
                        .environmentObject(la)
                        .environment(\.theme, theme)
                        .presentationBackgroundCompat(theme.listBackground)
                }
                .composerNavigationStackCompat()
            }
        
            .onReceive(windowNotification(.showZapSheet)) { notification in
                let paymentInfo = notification.object as! PaymentInfo
                guard paymentInfo.zapAtag == nil else { return } // handle aTag in LiveEventDetail for now
                self.paymentInfo = paymentInfo
            }        
            .onReceive(windowNotification(.createNewQuotePost)) { notification in
                let quotePost = notification.object as! QuotePost
                self.quotePost = quotePost
            }
            .sheet(item: $paymentInfo) { paymentInfo in
                PaymentAmountSelector(paymentInfo: paymentInfo)
                    .environmentObject(la)
                    .environment(\.theme, theme)
                    .presentationBackgroundCompat(theme.listBackground)
            }
        
            .onReceive(windowNotification(.addRemoveToListsheet)) { notification in
                let contact = notification.object as! NRContact
                addRemoveContactFromList = contact
            }
            .sheet(item: $addRemoveContactFromList) { nrContact in
                NBNavigationStack {
                    AddRemoveToListsheet(nrContact: nrContact, onDismiss: { addRemoveContactFromList = nil })
                        .environmentObject(la)
                        .environment(\.theme, theme)
                        .environment(\.managedObjectContext, viewContext())
                        .presentationBackgroundCompat(theme.listBackground)
                }
                .nbUseNavigationStack(.never)
            }
        
        // New highlight
            .onReceive(windowNotification(.newHighlight)) { notification in
                let newHighlight = notification.object as! NewHighlight
                self.newHighlight = newHighlight
            }
            .sheet(item: $newHighlight) { newHighlight in
                NBNavigationStack {
                    ComposePost(onDismiss: {
                        self.newHighlight = nil
                    }, kind: .highlight, highlight: newHighlight)
                        .environmentObject(la)
                        .environment(\.theme, theme)
                        .environment(\.managedObjectContext, viewContext())
                        .presentationBackgroundCompat(theme.listBackground)
                }
                .composerNavigationStackCompat()
            }
        
        // Zap customizer sheet
            .onReceive(windowNotification(.showZapCustomizerSheet)) { notification in
                let zapCustomizerSheetInfo = notification.object as! ZapCustomizerSheetInfo
                guard zapCustomizerSheetInfo.zapAtag == nil else { return } // handled in LiveEventDetail for now
                self.zapCustomizerSheetInfo = zapCustomizerSheetInfo
            }
            .sheet(item: $zapCustomizerSheetInfo) { zapCustomizerSheetInfo in
                ZapCustomizerSheet(name: zapCustomizerSheetInfo.name, customZapId: zapCustomizerSheetInfo.customZapId, supportsZap: true, forcePrivate: zapCustomizerSheetInfo.forcePrivate)
                        .presentationDetentsLarge()
                        .environmentObject(la)
                        .environment(\.theme, theme)
                        .presentationBackgroundCompat(theme.listBackground)
            }
        
        // Share post screenshot
            .onReceive(windowNotification(.sharePostScreenshot)) { notification in
                if #available(iOS 16.0, *) {

                    let nrPost = notification.object as! NRPost
                    
                    let renderer = ImageRenderer(content:
                        VStack(spacing:0) {
                            PostRowDeletable(nrPost: nrPost, missingReplyTo: nrPost.replyToId != nil && nrPost.parentPosts.isEmpty, connect: nrPost.replyToId != nil ? .top : nil, fullWidth: true, isDetail: true, theme: theme)

                            Group {
                                if SettingsStore.shared.includeSharedFrom {
                                    Text("Shared from **Nostur**")
                                    Text("A nostr client for iOS & macOS - nostur.com")
                                        .padding(.bottom, 5)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .trailing)
                            .font(.caption)
                            .multilineTextAlignment(.trailing)
                            .foregroundColor(Color.secondary)
                        }
                        .padding(10)
                        .background(
                            RoundedRectangle(cornerRadius: 10.0)
                                .foregroundColor(theme.listBackground)
                                .shadow(color: Color("ShadowColor").opacity(0.25), radius: 5)
                        )
                        .frame(width: min(402, UIScreen.main.bounds.width))
                        .padding(.horizontal, DIMENSIONS.POST_ROW_HPADDING)
                        .padding(.vertical, 10)
                        .environment(\.availableWidth, min(402, UIScreen.main.bounds.width))
                        .environmentObject(la)
                        .environment(\.managedObjectContext, DataProvider.shared().viewContext)
                        .environment(\.colorScheme, colorScheme)
                        .environment(\.theme, theme)
                        .environment(\.nxViewingContext, [.screenshot, .postDetail]) // Will hide 'Sent to X relays' in footer + Use Text instead of NRText
                        .environmentObject(VideoPostPlaybackCoordinator())
                    )
                    
                    
                    renderer.scale = 2.0
                    
                    // First render:
                    guard renderer.uiImage != nil else { return }
                    
                    // We need another render after any async stuff is loaded (inline quotes, images...)
                    screenshotRenderer = renderer.objectWillChange
                        .debounce(for: 0.35, scheduler: RunLoop.main)
                        .sink {
                            guard let uiImage = renderer.uiImage else { return }
                            
                            // Trigger the share sheet
                            self.sharablePostImage = ShareablePostImage(image: uiImage, title: "Screenshot", subtitle: "Screenshot")
                            screenshotRenderer = nil
                        }
                }
                
            }
            .sheet(item: $sharablePostImage) { sharablePostImage in
                ActivityView(activityItems: [sharablePostImage])
            }
        
        // Share post weblink
            .onReceive(windowNotification(.shareWeblink)) { notification in
                let nrPost = notification.object as! NRPost
                
                let relays = Array(nrPost.footerAttributes.relays).map { String($0) }
                    .filter {
                        // don't inculude localhost / 127.0.x.x / ws:// (non-wss)
                        !$0.contains("/localhost") && !$0.contains("ws:/") && !$0.contains("s:/127.0") && $0 != "local" && $0 != "iCloud"
                    }
                    .map { relay in
                        // first try to put just scheme+hostname as relay. because extra parameters in url can be irrelevant
                        if let url = URL(string: relay), let scheme = url.scheme, let host = url.host {
                            return (scheme + "://" + host)
                        }
                        else {
                            return relay
                        }
                    }
                
                if nrPost.kind == 30023 {
                    guard let sharable = try? ShareableIdentifier(prefix: "naddr", kind: nrPost.kind, pubkey: nrPost.pubkey, dTag: nrPost.dTag, relays: relays) else { return }
                    let url = "https://njump.me/\(sharable.bech32string)"
                    self.shareableWeblink = ShareableWeblink(url: url)
                }
                else {
                    guard let sharable = try? ShareableIdentifier(prefix: "nevent", kind: nrPost.kind, pubkey: nrPost.pubkey, eventId: nrPost.id, relays: relays) else { return }
                    let url = "https://njump.me/\(sharable.bech32string)"
                    self.shareableWeblink = ShareableWeblink(url: url)
                }
            }
            .sheet(item: $shareableWeblink) { shareableWeblink in
                ActivityView(activityItems: [NSURL(string: shareableWeblink.url)!])
            }
    }
}

struct MiniProfileSheetInfo: Identifiable, Equatable {
    let id = UUID()
    let pubkey: String
    var contact: NRContact?
    var zapEtag: String? = nil
    let location: CGPoint
    
    static func == (lhs: MiniProfileSheetInfo, rhs: MiniProfileSheetInfo) -> Bool {
        lhs.id == rhs.id
    }
}

struct NewPostInfo: Identifiable, Hashable {
    let id = UUID()
    let kind: NEventKind
    var directMention: NRContact? = nil
    var initialText: String? = nil
    var initialImages: [PostedImageMeta] = []
    var startsInPreview = false
}

struct ReplyTo: Identifiable, Hashable {
    let id = UUID()
    let nrPost: NRPost
}

struct QuoteOrRepost: Identifiable {
    let id = UUID()
    let nrPost: NRPost
    var initialText: String? = nil
}

struct QuotePost: Identifiable {
    let id = UUID()
    let nrPost: NRPost
    var initialText: String? = nil
}

import LinkPresentation
import UniformTypeIdentifiers

final class ShareablePostImage: NSObject, UIActivityItemSource, Identifiable {
    let id = UUID()
    private let image: UIImage
    private var pngData: Data?
    private let title: String
    private let subtitle: String?
    
    init(image: UIImage, title: String, subtitle: String? = nil) {
        self.image = image
        self.pngData = image.pngData()
        self.title = title
        self.subtitle = subtitle
        
        super.init()
    }
    
    func activityViewControllerPlaceholderItem(_ activityViewController: UIActivityViewController) -> Any {
        return title
    }
    
    func activityViewController(_ activityViewController: UIActivityViewController, itemForActivityType activityType: UIActivity.ActivityType?) -> Any? {
        if pngData != nil {
            return pngData
        }
        return image
    }
    
    func activityViewController(_ activityViewController: UIActivityViewController, dataTypeIdentifierForActivityType activityType: UIActivity.ActivityType?) -> String {
        if pngData != nil {
            return UTType.png.identifier
        }
        return UTType.jpeg.identifier
    }
    
    func activityViewControllerLinkMetadata(_ activityViewController: UIActivityViewController) -> LPLinkMetadata? {
        let metadata = LPLinkMetadata()
        
        metadata.iconProvider = NSItemProvider(object: self.image)
        metadata.title = title
        if let subtitle = subtitle {
            metadata.originalURL = URL(fileURLWithPath: subtitle)
        }
        
        return metadata
    }
}

struct ShareableWeblink: Identifiable {
    let id = UUID()
    let url:String
}

struct RemovedPubkeys: Identifiable {
    #if DEBUG
    var startup: CloudFollowingStorage.StartupReview? = nil
    #endif
    let accountPubkey: String
    let pubkeys:Set<String>
    let id = UUID()
    var namesString: String?
    var earlierRemovals: Set<String> = []
    var restoreCount: Int { pubkeys.union(earlierRemovals).count }
    var reviewTitle: String {
        if !earlierRemovals.isEmpty {
            return String(localized: "\(restoreCount) people were removed from Following in the last 24 hours. Restore them all?")
        }
        if let namesString, !namesString.isEmpty {
            return String(localized: "Removed from Following — \(namesString)")
        }
        return String(localized: "\(pubkeys.count) people were removed from Following. Restore them?")
    }
}

struct ReportPost: Identifiable {
    let id = UUID()
    let nrPost:NRPost
}

struct ReportContact: Identifiable {
    let id = UUID()
    let nrContact: NRContact
}

struct ImposterDetails: Identifiable {
    var id: String { pubkey }
    public let pubkey: String
    public var similarToPubkey: String?
}



struct DeletePost: Identifiable {
    let id = UUID()
    let eventId:String
}

struct NewHighlight: Identifiable {
    let id = UUID()
    let url:String
    let selectedText:String
    var title:String? = nil
}

struct Previews_View_withSheets_Previews: PreviewProvider {
    static var previews: some View {
        PreviewContainer({ pe in
            pe.loadPosts()
        }) {
            VStack {
                Button("Test") {
                    sendNotification(
                        .requestConfirmationChangedFollows,
                        Set(["dede","dededed"])
                    )
                }
                Color.clear.withSheets()
            }
        }
    }
}


struct ActivityView: UIViewControllerRepresentable {
    let activityItems: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: activityItems, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

/// A stable, branded canvas for content shared outside Nostur. Feature-specific
/// cards provide only their content, so the export framing can be reused.
struct ShareCardCanvas<Content: View>: View {
    @Environment(\.theme) private var theme

    private let content: Content
    private let showsBranding: Bool

    init(showsBranding: Bool = false, @ViewBuilder content: () -> Content) {
        self.showsBranding = showsBranding
        self.content = content()
    }

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [theme.accent.opacity(0.18), theme.listBackground, theme.listBackground],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )

            VStack(spacing: 16) {
                content
                    .padding(20)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(theme.background.opacity(0.88))
                    .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                    .shadow(color: Color.black.opacity(0.08), radius: 14, y: 6)

                if showsBranding {
                    HStack(spacing: 7) {
                        Image("NosturLogoCreature")
                            .resizable()
                            .renderingMode(.template)
                            .aspectRatio(contentMode: .fit)
                            .foregroundStyle(theme.accent)
                            .frame(width: 18, height: 22)
                        Text(verbatim: "Nostur · nostur.com")
                            .font(.caption.weight(.semibold))
                    }
                    .foregroundStyle(theme.secondary)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                }
            }
            .padding(22)
        }
        .frame(width: 390)
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// Renders any SwiftUI share card at export quality. The short settling window
/// lets cached or asynchronously loaded artwork update before the final frame.
@available(iOS 16.0, *)
@MainActor
enum ShareCardRenderer {
    static func render<Content: View>(
        _ content: Content,
        scale: CGFloat = 3,
        maximumPixelDimension: CGFloat? = nil
    ) async -> UIImage? {
        let renderer = ImageRenderer(content: content.fixedSize(horizontal: false, vertical: true))

        func snapshot() -> UIImage? {
            var outputScale = scale
            if let maximumPixelDimension {
                // Read the laid-out size before allocating an export bitmap.
                renderer.render { size, _ in
                    let longestSide = max(size.width, size.height)
                    if longestSide > 0 {
                        outputScale = min(scale, maximumPixelDimension / longestSide)
                    }
                }
            }
            renderer.scale = outputScale
            return renderer.uiImage
        }

        _ = snapshot()

        do {
            try await Task.sleep(nanoseconds: 650_000_000)
        } catch {
            return nil
        }
        return snapshot()
    }
}

func shareCardComposerImage(_ image: UIImage, altText: String) -> PostedImageMeta? {
    guard let data = image.pngData() else { return nil }
    return PostedImageMeta(
        index: 0,
        data: data,
        type: .png,
        uniqueId: UUID().uuidString,
        altText: altText
    )
}
