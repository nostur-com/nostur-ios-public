//
//  PostMenu.swift
//  Nostur
//
//  Created by Fabian Lachman on 28/05/2023.
//

import SwiftUI
import NavigationBackport
import NostrEssentials

struct PostMenu: View {
    @Environment(\.theme) private var theme
    @EnvironmentObject private var la: LoggedInAccount
    public let postMenuContext: PostMenuContext
    private var nrPost: NRPost {
        postMenuContext.nrPost
    }
    private var deleteTarget: NRPost {
        postMenuContext.deleteTarget ?? nrPost
    }
    @ObservedObject private var nrContact: NRContact
    private func dismiss() {
        AppSheetsModel.shared.dismiss()
    }
    private let NEXT_SHEET_DELAY = 0.05
    @State private var followToggles = false
    @State private var blockOptions = false
    @State private var pubkeysInPost: Set<String> = []
    
    @State private var showMultiFollowSheet = false
    
    @State private var isOwnPost = false
    @State private var canDelete = false
    @State private var isBlocked = false
    @State private var isFullAccount = false
    @State private var isFollowing = false
    @State private var showPinThisPostConfirmation = false
    @Environment(\.locale) private var locale
    @State private var explanationLanguage: String?
    
    init(postMenuContext: PostMenuContext) {
        self.postMenuContext = postMenuContext
        self.nrContact = postMenuContext.nrPost.contact
    }
    
    var body: some View {
        NXForm(compact: IS_CATALYST) {
#if targetEnvironment(macCatalyst)
            if #available(macCatalyst 17.0, *) {
                OpenDetailWindowButton(detail: nrPost.kind == 30023 ? .article(nrPost.id) : .post(nrPost.id),
                                       beforeOpen: dismiss)
                    .foregroundColor(theme.accent)
                    .listRowBackground(theme.background)
            }
#endif
            
            if canDelete && self.isFullAccount {
                Section {
                    // Delete button
                    Button(role: .destructive, action: {
                        dismiss()
                        DispatchQueue.main.asyncAfter(deadline: .now() + NEXT_SHEET_DELAY) {
                            sendNotification(.requestDeletePost, deleteTarget.id)
                        }
                    }) {
                        Label(
                            deleteTarget.isRepost
                                ? String(localized: "Delete repost", comment: "Post context menu action to delete your repost")
                                : String(localized: "Delete", comment: "Post context menu action to Delete a post"),
                            systemImage: "trash"
                        )
                            .foregroundColor(theme.accent)
                    }

#if DEBUG
                    if isOwnPost && !postMenuContext.isPinnedPost {
                        Button(action: {
                            showPinThisPostConfirmation = true
                        }) {
                            Label("Pin to your profile", systemImage: "pin")
                                .foregroundColor(theme.accent)
                        }
                        .confirmationDialog(
                             Text("Pin this post"),
                             isPresented: $showPinThisPostConfirmation,
                             titleVisibility: .visible
                         ) {
                             Button("Pin") {
                                 Task {
                                     try await pinToProfile(nrPost)
                                     try await addToHighlights(nrPost)
                                     dismiss()
                                 }
                             }
                         } message: {
                             Text("This will appear at the top of your profile and replace any previously pinned post.")
                         }
                    }
                    else if isOwnPost {
                        Button(action: {
                            Task {
                                await unpinPost(nrPost)
                            }
                            dismiss()
                        }) {
                            Label("Unpin from your profile", systemImage: "pin.slash")
                                .foregroundColor(theme.accent)
                        }
                    }
              
                    Button(action: {
                        
                    }) {
                        Label("Add/remove from Highlights", systemImage: "star")
                            .foregroundColor(theme.accent)
                    }
#endif
                    
                    if isOwnPost && nrPost.isRestricted {
                        NavigationLink {
                            RepublishRestrictedPostSheet(nrPost: nrPost, rootDismiss: dismiss)
                                .environmentObject(la)
                        } label: {
                            Label(String(localized: "Republish", comment: "Button to republish a post different relay(s)"), systemImage: "dot.radiowaves.left.and.right")
                                .foregroundColor(theme.accent)
                        }
                    }
                }
                .listRowBackground(theme.background)
            }
            
            Section {
                if let translation = postMenuContext.translation, !translation.busy {
                    Button {
                        dismiss()
                        DispatchQueue.main.asyncAfter(deadline: .now() + NEXT_SHEET_DELAY) {
                            translation.toggle()
                        }
                    } label: {
                        Label {
                            if translation.source == nil { Text("Translate") } else { Text("Show original") }
                        } icon: { Image(systemName: "translate") }
                    }
                }
                if #available(iOS 26, macCatalyst 26, *), let explanationLanguage {
                    NavigationLink {
                        PostExplanationView(post: nrPost, language: explanationLanguage)
                            .environment(\.theme, theme)
                    } label: {
                        Label("Explain this post", systemImage: "sparkles")
                            .foregroundColor(theme.accent)
                    }
                }
                if !isOwnPost {
                    self.followButton
                }
                
                NavigationLink {
                    AddRemoveToListsheet(nrContact: nrContact, onDismiss: { dismiss() })
                        .environmentObject(la)
                        .environment(\.theme, theme)
                        .environment(\.managedObjectContext, viewContext())
                        .presentationBackgroundCompat(theme.listBackground)
                } label: {
                    Label("Add/remove from Lists", systemImage: "person.2.crop.square.stack")
                        .foregroundColor(theme.accent)
                }
        
                if !isOwnPost {
                    Button(action: {
                        dismiss()
                        
                        
                        if IS_DESKTOP_COLUMNS() {
                            // Create new column, or replace last column (if too many)
                            withAnimation {
                                MacColumnsVM.shared.addOrReplaceColumn(
                                    MacColumnConfig(
                                        type: .someoneElses(nrContact.pubkey),
                                        title: nrContact.anyName
                                    )
                                )
                            }
                        }
                        else {
                            sendNotification(.clearNavigation)
                            sendNotification(.showingSomeoneElsesFeed, nrPost.contact)
                        }
                    }) {
                        Label {
                            Text("Show \(nrContact.anyName)'s feed", comment: "Menu button to show someone's feed")
                                .foregroundColor(theme.accent)
                        } icon: {
                            ObservedPFP(nrContact: nrContact, size: 20)
                        }
                    }
                    
                    Button(action: {
                        navigateToOnMain(ViewPath.ProfileReactionList(pubkey: nrPost.pubkey))
                        dismiss()
                    }) {
                        Label("Show \(nrContact.anyName)'s reactions", systemImage: "heart")
                            .foregroundColor(theme.accent)
                    }
                }
            }
            .listRowBackground(theme.background)
            
            
            
            Section {
                // TODO: Add unblock { .onAppear.. show time remaining etc blocked() }
                if !isOwnPost {
                    if !isBlocked {
                        NavigationLink {
                            PostMenuBlockOptions(nrContact: nrPost.contact, rootDismiss: dismiss)
                                .environment(\.theme, theme)
                        } label: {
                            Label("Block \(nrContact.anyName)", systemImage: "circle.slash")
                                .foregroundColor(theme.accent)
                        }
                    }
                    else {
                        Button(action: {
                            dismiss()
                            L.og.debug("Unblock")
                            unblock(pubkey: nrContact.pubkey)
                        }) {
                            Label("Unblock", systemImage: "circle.slash")
                                .foregroundColor(theme.accent)
                        }
                    }
                }
                
                Button(action: {
                    dismiss()
                    L.og.debug("Mute conversation")
                    mute(eventId: nrPost.id, replyToRootId: nrPost.replyToRootId, replyToId: nrPost.replyToId)
                }) {
                    Label("Mute conversation", systemImage: "bell.slash")
                        .foregroundColor(theme.accent)
                }
                
                Button {
                    dismiss()
                    DispatchQueue.main.asyncAfter(deadline: .now() + NEXT_SHEET_DELAY) {
                        sendNotification(.reportPost, nrPost)
                    }
                } label: {
                    Label(String(localized:"Report.verb", comment:"Post context menu action to Report a post or user"), systemImage: "flag")
                        .foregroundColor(theme.accent)
                }
            }
            .listRowBackground(theme.background)
            
            
#if NOSTUR_RECORD
            if nrPost.kind == 1 && !nrPost.isPrivate && !nrPost.isRestricted {
                Button {
                    SnapshotLibrary.shared.recordOpening(nrPost, dismiss: dismiss)
                } label: { Label("Record opening this post", systemImage: "record.circle") }
                .listRowBackground(theme.background)
            }
#endif
            NavigationLink {
                PostMenuShareSheet(nrPost: nrPost, rootDismiss: dismiss)
            } label: {
                Label("Share", systemImage: "square.and.arrow.up")
                    .foregroundColor(theme.accent)
            }
            .listRowBackground(theme.background)
            
            Button {
                dismiss()
                if let pn = Event.fetchEvent(id: nrPost.id, context: viewContext())?.privateNote {
                    DispatchQueue.main.asyncAfter(deadline: .now() + NEXT_SHEET_DELAY) {
                        sendNotification(.editingPrivateNote, pn)
                    }
                }
                else {
                    DispatchQueue.main.asyncAfter(deadline: .now() + NEXT_SHEET_DELAY) {
                        sendNotification(.newPrivateNoteOnPost, nrPost.id)
                    }
                }
            } label: {
                Label(String(localized:"Add private note to post", comment: "Post context menu button"), systemImage: "note.text")
                    .foregroundColor(theme.accent)
            }
            .listRowBackground(theme.background)

            NavigationLink {
                PostSnapshotSheet(id: nrPost.id, account: la.pubkey,
                                  restricted: nrPost.isRestricted,
                                  canCapture: !nrPost.isPrivate && PostSnapshot.kinds.contains(Int(nrPost.kind)),
                                  rootDismiss: dismiss)
            } label: {
                Label("Snapshot", systemImage: "camera")
                    .foregroundColor(theme.accent)
            }
            .listRowBackground(theme.background)

            NavigationLink {
                PostDetailsMenuSheet(nrPost: nrPost, rootDismiss: dismiss)
                    .environmentObject(la)
            } label: {
                Label("Post details", systemImage: "info.circle")
                    .foregroundColor(theme.accent)
                
            }
            .listRowBackground(theme.background)
            
        }
        .contentMarginsTopCompat(0)
        .task(id: nrPost.id) {
            guard #available(iOS 26, macCatalyst 26, *),
                  PostModelSelection.current().canExplain(nrPost) else { return }
            let preference = UserDefaults.standard.string(forKey: PostLanguages.targetKey) ?? ""
            let language = await OnDevicePostModel.shared.explanationLanguage(preference: preference, fallback: locale.identifier)
            if !Task.isCancelled { explanationLanguage = language }
        }

//        .scrollContentBackgroundHidden()
//        .background(theme.listBackground)
//        
        .onAppear {
            isOwnPost = nrPost.pubkey == la.pubkey
            canDelete = deleteTarget.pubkey == la.pubkey
            isBlocked = blocks().contains(nrPost.pubkey)
            self.isFullAccount = la.account.isFullAccount
        }
        
        .nbNavigationDestination(isPresented: $showMultiFollowSheet) {
            MultiFollowSheet(pubkey: nrPost.pubkey, name: nrPost.anyName, onDismiss: { dismiss() })
                .frame(maxWidth: .infinity, maxHeight: .infinity) // Ensure full screen usage (for bg)
                .background(theme.listBackground)
                .environment(\.theme, theme)
        }
        
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Close", systemImage: "xmark") {
                    dismiss()
                }
            }
        }
        
    }
    
    @ViewBuilder
    private var followButton: some View {
        Button(action: {
            guard Nostur.isFullAccount() else {
                dismiss()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05)  {
                    showReadOnlyMessage()
                }
                return
            }
            // Not in the closure: it can run later, and dismiss() closes every open sheet
            dismiss()
            FollowingGuardian.shared.changeFollows(of: la.account) {
                if isFollowing {
                    la.unfollow(nrPost.pubkey)
                    isFollowing = false
                }
                else {
                    la.follow(nrPost.pubkey)
                }
            }
        }) {
            if isFollowing {
                Label(String(localized:"Unfollow \(nrPost.anyName)", comment: "Post context menu button to Unfollow (name)"), systemImage: "person.badge.minus")
                    .foregroundColor(theme.accent)
                    .frame(maxWidth: .infinity, alignment: .leading) // Needed do List row tap area doesn't cover long tap
                    .contentShape(Rectangle())
            }
            else {
                Label(String(localized:"Follow \(nrPost.anyName)", comment: "Post context menu button to Follow (name)"), systemImage: "person.badge.plus")
                    .foregroundColor(theme.accent)
                    .frame(maxWidth: .infinity, alignment: .leading) // Needed do List row tap area doesn't cover long tap
                    .contentShape(Rectangle())
            }
        }
        .simultaneousGesture(
            LongPressGesture(minimumDuration: 0.5)
                .onEnded { _ in
                    showMultiFollowSheet = true
                }
        )
        .onAppear {
            isFollowing = Nostur.isFollowing(nrPost.pubkey)
        }
    }
}

let NEXT_SHEET_DELAY = 0.05

struct PostTranslationButton: View {
    @Environment(\.postTranslation) private var translation
    @Environment(\.theme) private var theme
    let eventID: String

    var body: some View {
        if let translation, translation.event == eventID, translation.visible {
            Button(action: translation.toggle) {
                ZStack {
                    Image(systemName: "translate")
                        .foregroundColor(translation.source == nil ? theme.footerButtons : theme.accent)
                        .opacity(translation.busy ? 0 : 1)
                    if translation.busy { ProgressView().controlSize(.small) }
                }
                .padding(.leading, 10)
                .padding(.trailing, 5)
                .padding(.vertical, 12)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(translation.busy)
            .accessibilityLabel(translation.source == nil ? Text("Translate") : Text("Show original"))
            .accessibilityValue(translation.source.map { Text("Translated from \($0)") } ?? Text(""))
            .contextMenu {
                if let source = translation.source {
                    Text("Translated from \(source)")
                }
                if let language = translation.language {
                    Button(action: translation.toggle) {
                        if translation.source == nil { Text("Translate") } else { Text("Show original") }
                    }
                    if #available(iOS 26, macCatalyst 26, *) {
                        Button(action: translation.changeAutomatic) {
                            if translation.automatic {
                                Text("Stop automatically translating \(language)")
                            } else {
                                Text("Always translate \(language)")
                            }
                        }
                    }
                    Button(action: translation.never) { Text("Never translate \(language)") }
                }
            }
            .padding(.vertical, -12)
        }
    }
}

struct FeedThreadSummaryTarget {
    let id: String
    let language: String
}

extension EnvironmentValues {
    @Entry var feedThreadSummary: FeedThreadSummaryTarget? = nil
}

struct PostMenuButton: View {
    @Environment(\.feedThreadSummary) private var summary
    @Environment(\.postTranslation) private var translation
    @Environment(\.pinnedPostId) var pinnedPostId
    @Environment(\.repostMenuTarget) private var repostMenuTarget
    public let nrPost: NRPost
    public let theme: Theme
    
    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            if #available(iOS 26, macCatalyst 26, *), let summary, summary.id == nrPost.id,
               nrPost.replyToId != nil || nrPost.replyToRootId != nil {
                FeedThreadSummaryButton(post: nrPost, parents: nrPost.postOrThreadAttributes.parentPosts, language: summary.language)
            }
            PostTranslationButton(eventID: nrPost.id)
            menuButton
        }
    }

    private var menuButton: some View {
        Image(systemName: "ellipsis")
            .fontWeightBold()
            .foregroundColor(theme.footerButtons)
            .padding(.leading, 15)
            .padding(.bottom, 14)
            .padding(.top, 10)
            .padding(.trailing, 10)
            .contentShape(Rectangle())
            .padding(.top, -10)
            .padding(.trailing, -10)
            .highPriorityGesture(
                TapGesture()
                    .onEnded { _ in
                        AppSheetsModel.shared.postMenuContext = PostMenuContext(
                            nrPost: nrPost,
                            deleteTarget: repostMenuTarget,
                            isPinnedPost: nrPost.id == pinnedPostId,
                            translation: translation?.event == nrPost.id ? translation : nil
                        )
                    }
            )
    }
}

struct PostMenuContext: Identifiable {
    let id = UUID()
    let nrPost: NRPost
    var deleteTarget: NRPost? = nil
    var isPinnedPost: Bool = false
    var translation: PostTranslation? = nil
}

private struct RepostMenuTargetKey: EnvironmentKey {
    static let defaultValue: NRPost? = nil
}

extension EnvironmentValues {
    var repostMenuTarget: NRPost? {
        get { self[RepostMenuTargetKey.self] }
        set { self[RepostMenuTargetKey.self] = newValue }
    }
}

func unpinPost(_ pinnedPost: NRPost) async {
    // find pin id(s) (only 1 should exist at a time so can request delete all we find)
    let pinEventIds: [String] = await withBgContext { bgContext in
        Event.fetchReplacableEvents(10601, pubkeys: [pinnedPost.pubkey], context: bgContext).map { $0.id }
    }
    
    // Create delete event
    var deleteRequestNEvent = NEvent(content: "")
    deleteRequestNEvent.kind = .delete
    deleteRequestNEvent.tags = pinEventIds.map { eventId in
        NostrTag(["e", eventId])
    }
    
    // sign delete event
    guard let signedDeleteRequestNEvent = try? await Nostur.sign(nEvent: deleteRequestNEvent, accountPubkey: pinnedPost.pubkey)
    else {
#if DEBUG
        L.og.error("Failed to sign unpin event")
#endif
        return
    }
        
    // publish signed delete event
    Unpublisher.shared.publishNow(signedDeleteRequestNEvent)
    
    // Handle in own DB
    _ = await withBgContext { bgContext in
        Event.saveEvent(event: signedDeleteRequestNEvent, context: bgContext)
    }
    
}

#Preview("Post Menu") {
    PreviewContainer {
        NBNavigationStack {
            PostMenu(postMenuContext: PostMenuContext(nrPost: testNRPost()))
                .environment(\.theme, Themes.GREEN)
        }
    }
}
