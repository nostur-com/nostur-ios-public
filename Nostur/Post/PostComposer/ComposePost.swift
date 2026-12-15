//
//  ComposePost.swift
//  Nostur
//
//  Created by Fabian Lachman on 06/10/2023.
//

import SwiftUI
import NavigationBackport
import UniformTypeIdentifiers

// TODO: Should add drafts and auto-save
// TODO: Need to create better solution for typing @mentions

struct ComposePost: View {
    public var replyTo: ReplyTo? = nil
    public var quotePost: QuotePost? = nil
    public var directMention: NRContact? = nil // For initiating a post from profile view
    public var onDismiss: () -> Void
    public var kind: NEventKind = .textNote
    public var highlight: NewHighlight?
    public var initialText: String?
    public var initialImages: [PostedImageMeta] = []
    public var startsInPreview = false
    @State private var leftStartingPreview = false
    
    @State private var isAuthorSelectionShown = false
    
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @EnvironmentObject private var la: LoggedInAccount
    @Environment(\.theme) private var theme
    @Environment(\.availableWidth) private var availableWidth
    
    @StateObject private var vm = NewPostModel()
    
    @State private var gifSheetShown = false
    @State private var photoPickerShown = false
    @State private var videoPickerShown = false
    @State private var cameraSheetShown = false
    
    @State private var selectedVideoURL: URL?
    
    @Namespace private var textfield
    @State private var replyToNRPost: NRPost?
    @State private var quotingNRPost: NRPost?
    @State private var isTargeted: Bool = false
    
    @ObservedObject var settings: SettingsStore = .shared
    
    @State private var showAudioRecorder: Bool = false
    @State private var showSwitchBackButton: Bool = true
    
    // Vine (short video) states
    @State private var vineVideoSourceURL: URL? // URL from picker or camera before trimming
    @State private var vineTrimmedVideoURL: URL? // URL after trimming
    @State private var vineTrimmedDuration: Double = 0
    @State private var vinePreviewRestoreURL: URL?
    @State private var vinePreviewRestoreDuration: Double = 0
    @State private var vineShowCamera: Bool = false
    @State private var vineShowTrimmer: Bool = false
    @State private var vineVideoPickerShown: Bool = false
    @State private var vineLoadingVideo: Bool = false
    
    private var showAutoPilotPreview: Bool {
        guard !SettingsStore.shared.lowDataMode, SettingsStore.shared.enableOutboxPreview else { return false } // Don't continue with additional outbox relays on low data mode, or settings toggle
        guard SettingsStore.shared.enableOutboxRelays, vpnGuardOK() else { return false } // Check if Enhanced Relay Routing toggle is turned on
        guard ConnectionPool.shared.preferredRelays != nil else { return false }
        
        return true
    }
    
    @State private var didLoad = false

    private var startsAtReplyEditor: Bool {
        replyTo != nil && horizontalSizeClass == .compact
    }

    private static let replyContextPeekHeight: CGFloat = 24

    private func textEntryHeight(in viewportHeight: CGFloat) -> CGFloat {
        if startsAtReplyEditor {
            // Include the bottom scroll padding when reserving the parent strip.
            let padding: CGFloat
            if #available(iOS 17.0, *) {
                padding = 30
            }
            else {
                padding = 20
            }
            return max(100, viewportHeight - padding - Self.replyContextPeekHeight)
        }
        return quotePost == nil ? max(50, viewportHeight - 90) : max(50, (viewportHeight - 90) * 0.5)
    }
    
    var body: some View {
#if DEBUG
        let _ = nxLogChanges(of: Self.self)
#endif
        Container { // Needed because else we are stuck in ProgressView() forever
            if startsInPreview && !leftStartingPreview {
                GeometryReader { geometry in
                    if let nrPost = vm.previewNRPost {
                        preview(nrPost, width: geometry.size.width, onEdit: {
                            vm.previewNRPost = nil
                            leftStartingPreview = true
                        })
                    } else {
                        ProgressView()
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(action: onDismiss) {
                            Label("Dismiss", systemImage: "xmark").labelStyle(.iconOnly)
                        }
                    }
                }
            } else if let account = vm.activeAccount {
                if showAudioRecorder {
                    // spacing 0 so only the composer top pad separates parent from composer;
                    // that pad is filled by composerThreadBridge (matches PostLayout connect .top).
                    VStack(spacing: 0) {
                        
                        if let replyToNRPost = replyToNRPost {
                            // Reply, so full-width false and connecting line to bottom
                            KindResolver(nrPost: replyToNRPost, fullWidth: false, hideFooter: true, missingReplyTo: true, isReply: false, isDetail: false, isEmbedded: false, connect: .bottom)
                                .environment(\.nxViewingContext, [.preview, .selectableText, .postParent])
                                .onTapGesture { }
                        }
                        
                        HStack(alignment: .top) {
                            InlineAccountSwitcher(activeAccount: account, onChange: { account in
                                vm.activeAccount = account
                            })
                            .equatable()
                            .background(alignment: .top) {
                                if replyToNRPost != nil {
                                    composerThreadBridge
                                }
                            }
                            
                            VStack(alignment: .leading, spacing: 3) {
                                if replyTo != nil {
                                    if let recipient = vm.replyInPrivateTo {
                                        ReplyingInPrivateTo(pubkey: recipient, recipientDMRelays: vm.recipientDMRelays, ownDMRelays: vm.ownDMRelays)
                                    }
                                    else {
                                        ReplyingToEditable(requiredP: vm.requiredP, available: vm.availableContacts, selected: $vm.typingTextModel.selectedMentions, unselected: $vm.typingTextModel.unselectedMentions)
                                            .offset(x: 5.0, y: 4.0)
                                    }
                                }
                                
                                Text("Tap mic to record a voice message")
                                    .font(.footnote)
                                    .foregroundStyle(theme.secondary)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .offset(x: 5.0, y: 4.0)
                            }
                        }
                        .padding(.top, Self.composerThreadBridgeHeight)
                        
                        Spacer()
                        
                        AudioRecorderContentView(vm: vm, replyTo: replyTo, onDismiss: { onDismiss() }, onSwitchBack: {
                            showAudioRecorder = false
                            vm.nEvent?.kind = .comment
                            vm.anonMode = false
                            vm.typingTextModel.clearAnonState()
                        } )
                            .frame(maxWidth: .infinity, alignment: .center)
                            .toolbar {
                                ToolbarItem(placement: .cancellationAction) {
                                    Button("Cancel", systemImage: "xmark", role: .cancel) { onDismiss() }
                                }
                            }
                    }
                    .padding(10)
                    .overlay(alignment: .bottom) {
                        MediaUploadProgress(uploader: vm.uploader) // @TODO: Make progress independent of Uploader type (NIP96 / Blossom)
                            .frame(height: 250)
                            .background(theme.listBackground)
                    }
                    .onAppear {
                        if vm.nEvent?.kind == .comment { // Don't init voice if we toggled voice reply to comment reply
                            return
                        }
                        
                        // Only ROOT voice message here. (reply voice message is created when .loadReplyTo() is called)
                        if replyTo == nil {
                            var voiceMessageEvent = NEvent(content: "")
                            voiceMessageEvent.kind = .shortVoiceMessage
                            vm.nEvent = voiceMessageEvent
                        }
                        else { // Voice comment to other kind??? hmm lets try
                            vm.nEvent?.kind = .shortVoiceMessageComment
                        }
                    }
                }
                else {
                    GeometryReader { geo in
                        ScrollViewReader { proxy in
                            ScrollView {
                                switch kind {
                                case .highlight:
                                    VStack {
                                        HStack(alignment: .top) {
                                            InlineAccountSwitcher(activeAccount: account, onChange: { account in
                                                vm.activeAccount = account
                                            }).equatable()
                                            
                                            textEntry
                                                .frame(height: max(50, ((geo.size.height - 90) * 0.5 )))
                                                .id(textfield)
                                        }
                                        .padding(.top, 10)
                                        
                                        if let highlight {
                                            VStack {
                                                Text(highlight.selectedText)
                                                    .italic()
                                                    .padding(20)
                                                    .overlay(alignment:.topLeading) {
                                                        Image(systemName: "quote.opening")
                                                            .foregroundColor(Color.secondary)
                                                    }
                                                    .overlay(alignment:.bottomTrailing) {
                                                        Image(systemName: "quote.closing")
                                                            .foregroundColor(Color.secondary)
                                                    }
                                                
                                                if let selectedAuthor = vm.selectedAuthor {
                                                    HStack {
                                                        Spacer()
                                                        PFP(pubkey: selectedAuthor.pubkey, contact: selectedAuthor, size: 20)
                                                        Text(selectedAuthor.authorName)
                                                    }
                                                    .padding(.trailing, 40)
                                                }
                                                HStack {
                                                    Spacer()
                                                    if let md = try? AttributedString(markdown:"[\(highlight.url)](\(highlight.url))") {
                                                        Text(md)
                                                            .lineLimit(1)
                                                            .font(.caption)
                                                    }
                                                }
                                                .padding(.trailing, 40)
                                            }
                                            .padding(10)
                                            .overlay(
                                                RoundedRectangle(cornerRadius: 15)
                                                    .stroke(.regularMaterial, lineWidth: 1)
                                            )
                                            .navigationTitle(String(localized:"Share highlight", comment:"Navigation title for screen to Share a Highlighted Text"))
                                            .sheet(isPresented: $isAuthorSelectionShown) {
                                                NBNavigationStack {
                                                    ContactsSearch(followingPubkeys: follows(),
                                                                   prompt: "Search", onSelectContact: { selectedContact in
                                                        vm.selectedAuthor = selectedContact
                                                        isAuthorSelectionShown = false
                                                    })
                                                    .equatable()
                                                    .environment(\.theme, theme)
                                                    .environmentObject(la)
                                                    .navigationTitle(String(localized:"Find author", comment:"Navigation title of Find author screen"))
                                                    .navigationBarTitleDisplayMode(.inline)
                                                    .toolbar {
                                                        ToolbarItem(placement: .cancellationAction) {
                                                            Button("Cancel", systemImage: "xmark", role: .cancel) {
                                                                isAuthorSelectionShown = false
                                                            }
                                                        }
                                                    }
                                                }
                                                .nbUseNavigationStack(.never)
                                                .presentationBackgroundCompat(theme.listBackground)
                                            }
                                        }
                                    }
                                    .padding(10)
                                    .onAppear {
                                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                                            withAnimation {
                                                proxy.scrollTo(textfield)
                                            }
                                        }
                                    }
                                case .picture:
                                    VStack(alignment: .leading) {
                                        HStack(alignment: .top) {
                                            InlineAccountSwitcher(activeAccount: account, onChange: { account in
                                                vm.activeAccount = account
                                            }).equatable()
                                            
                                            VStack(alignment: .leading, spacing: 0) {
                                                PostHeaderView(pubkey: account.publicKey, name: account.anyName, via: NIP89_APP_NAME, createdAt: Date.now, displayUserAgentEnabled: settings.displayUserAgentEnabled, singleLine: false)
                                            }
                                        }
                                        .padding(.top, 10)
                                        .zIndex(200)
                                        
                                        textEntry
                                            .id(textfield)
                                            .onReceive(receiveNotification(.newPostFirstImageAppeared), perform: { _ in
                                                guard kind == .picture else { return }
                                                withAnimation {
                                                    proxy.scrollTo(textfield, anchor: .bottom)
                                                }
                                            })
                                        
                                        if let singleRelay = Drafts.shared.lockToThisRelay {
                                            Toggle(isOn: $vm.lockToSingleRelay) {
                                                Text("Lock post to \(singleRelay.url)")
                                            }
                                            .padding(10)
                                        }
                                    }
                                    .padding(10)
                                    .onAppear {
                                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                                            withAnimation {
                                                proxy.scrollTo(textfield, anchor: .bottom)
                                            }
                                        }
                                    }
                                
                                case .shortVideos:
                                    VStack(alignment: .leading) {
                                        if let vineTrimmedVideoURL {
                                            VineVideoPreview(
                                                videoURL: vineTrimmedVideoURL,
                                                duration: vineTrimmedDuration,
                                                account: account,
                                                typingTextModel: vm.typingTextModel,
                                                onRemove: {
                                                    try? FileManager.default.removeItem(at: vineTrimmedVideoURL)
                                                    self.vineTrimmedVideoURL = nil
                                                    self.vineTrimmedDuration = 0
                                                    self.vinePreviewRestoreURL = nil
                                                    self.vinePreviewRestoreDuration = 0
                                                    vm.typingTextModel.pastedVideos = []
                                                }
                                            )
                                            .padding(.vertical, 8)
                                            
                                            textEntry
                                                .id(textfield)
                                        } else {
                                            // No video yet - show source selection or loading
                                            VStack(spacing: 20) {
                                                Spacer()
                                                
                                                if let error = vm.typingTextModel.videoImportError {
                                                    Text(error).font(.caption).foregroundStyle(.red)
                                                }
                                                if vineLoadingVideo {
                                                    ProgressView()
                                                        .scaleEffect(1.5)
                                                    Text("Preparing video...")
                                                        .font(.subheadline)
                                                        .foregroundStyle(.secondary)
                                                } else {
                                                    Text("Create a short video")
                                                        .font(.headline)
                                                        .foregroundStyle(.secondary)
                                                    
                                                    HStack(alignment: .top) {
                                                        Spacer()
                                                        
                                                        Button {
                                                            vineShowCamera = true
                                                        } label: {
                                                            Image(systemName: "video.fill")
                                                                .frame(height: 50.0)
                                                        }
                                                        .accessibilityHint(Text("Record a video"))
                                                        .buttonStyle(NRButtonStyle(style: .borderedProminent))
                                                        
                                                        .padding()
                                                        
                                                        Button {
                                                            vineVideoPickerShown = true
                                                        } label: {
                                                            Image(systemName: "photo.on.rectangle")
                                                                .frame(height: 50.0)
                                                        }
                                                        .accessibilityHint(Text("Choose from library"))
                                                        .buttonStyle(NRButtonStyle(style: .borderedProminent))
                                                        .padding()
                                                        
                                                        Spacer()
                                                    }
                                                    .font(.largeTitle)
                                                    
                                                    Text("Max 6 seconds")
                                                        .font(.caption)
                                                        .foregroundStyle(.secondary)
                                                }
                                                
                                                Spacer()
                                            }
                                            .frame(maxWidth: .infinity)
                                        }
                                    }
                                    .padding(10)
                                    .sheet(isPresented: $vineShowCamera) {
                                        VideoCameraView(
                                            onRecorded: { url in
                                                vineShowCamera = false
                                                // Camera already limits to 6s, so go straight to ready
                                                vineVideoSourceURL = url
                                                // Duration check happens in onChange(of: vineVideoSourceURL)
                                            },
                                            onCancel: {
                                                vineShowCamera = false
                                            }
                                        )
                                    }
                                    .sheet(isPresented: $vineVideoPickerShown) {
                                        VineVideoPicker(selectedVideoURL: $vineVideoSourceURL, isLoading: $vineLoadingVideo, importError: $vm.typingTextModel.videoImportError)
                                    }
                                    .onChange(of: vineVideoSourceURL) { url in
                                        if url != nil && !vineShowTrimmer && vinePreviewRestoreURL == nil {
                                            vineShowTrimmer = true
                                        }
                                    }
                                    .sheet(isPresented: $vineShowTrimmer) {
                                        if let sourceURL = vineVideoSourceURL {
                                            NBNavigationStack {
                                                VideoTrimmerView(
                                                    sourceURL: sourceURL,
                                                    onTrimmed: { prepared, duration in
                                                        let trimmedURL = prepared.url
                                                        vineShowTrimmer = false
                                                        if let previousURL = vinePreviewRestoreURL, previousURL != trimmedURL {
                                                            try? FileManager.default.removeItem(at: previousURL)
                                                        }
                                                        if let previousURL = vineTrimmedVideoURL, previousURL != trimmedURL {
                                                            try? FileManager.default.removeItem(at: previousURL)
                                                        }
                                                        vinePreviewRestoreURL = nil
                                                        vinePreviewRestoreDuration = 0
                                                        vineTrimmedVideoURL = trimmedURL
                                                        vineTrimmedDuration = duration
                                                        // Add to pastedVideos for upload pipeline
                                                        vm.typingTextModel.pastedVideos = [
                                                            PostedVideoMeta(index: 0, videoURL: trimmedURL, preparedVideo: prepared)
                                                        ]
                                                        vm.typingTextModel.vineVideoDuration = duration
                                                    },
                                                    onCancel: {
                                                        vineShowTrimmer = false
                                                        if let restoreURL = vinePreviewRestoreURL {
                                                            vineTrimmedVideoURL = restoreURL
                                                            vineTrimmedDuration = vinePreviewRestoreDuration
                                                            vm.typingTextModel.pastedVideos = [
                                                                PostedVideoMeta(index: 0, videoURL: restoreURL)
                                                            ]
                                                            vm.typingTextModel.vineVideoDuration = vinePreviewRestoreDuration
                                                            vinePreviewRestoreURL = nil
                                                            vinePreviewRestoreDuration = 0
                                                        }
                                                        else if vineTrimmedVideoURL == nil {
                                                            vineVideoSourceURL = nil
                                                        }
                                                    }
                                                )
                                                .navigationTitle("Trim Video")
                                                .navigationBarTitleDisplayMode(.inline)
                                            }
                                            .nbUseNavigationStack(.never)
                                            .presentationBackgroundCompat(theme.listBackground)
                                        }
                                    }
                                    
                                default: // (.textNote)
                                    // spacing 0 so only the composer top pad separates parent from composer;
                                    // that pad is filled by composerThreadBridge (matches PostLayout connect .top).
                                    VStack(spacing: 0) {
                                        if let replyToNRPost = replyToNRPost {
                                            // Reply, so full-width false and connecting line to bottom
                                            KindResolver(nrPost: replyToNRPost, fullWidth: false, hideFooter: true, missingReplyTo: true, isReply: false, isDetail: false, isEmbedded: false, connect: .bottom)
                                                .environment(\.availableWidth, geo.size.width - (SettingsStore.shared.fullWidthImages ? 20 : DIMENSIONS.ROW_PFP_SPACE+20))
                                                .environment(\.nxViewingContext, [.preview, .selectableText, .postParent])
                                                .onTapGesture { }
                                        }

                                        HStack(alignment: .top) {
                                            InlineAccountSwitcher(
                                                activeAccount: account,
                                                onChange: { account in vm.activeAccount = account },
                                                showAnonOption: (replyTo != nil && !vm.isPrivateReplyLocked),
                                                isAnonSelected: vm.anonMode,
                                                onSelectAnon: { vm.requestAnonMode() }
                                            )
                                            .equatable()
                                            .background(alignment: .top) {
                                                if replyToNRPost != nil {
                                                    composerThreadBridge
                                                }
                                            }
                                            
                                            textEntry
                                                .frame(height: textEntryHeight(in: geo.size.height), alignment: .top)
                                                .id(textfield)
                                        }
                                        .padding(.top, replyToNRPost != nil ? Self.composerThreadBridgeHeight : 10)
                                        
                                        
                                        if let quotingNRPost = quotePost?.nrPost {
                                            KindResolver(nrPost: quotingNRPost, fullWidth: SettingsStore.shared.fullWidthImages, hideFooter: true, isEmbedded: true)
                                                .environment(\.nxViewingContext, [.preview, .selectableText, .postEmbedded])
                                                .fixedSize(horizontal: false, vertical: true)
                                                .onTapGesture { }
                                                .environment(\.availableWidth, geo.size.width - (SettingsStore.shared.fullWidthImages ? 20 : DIMENSIONS.ROW_PFP_SPACE+20))
                                                .padding(.leading, SettingsStore.shared.fullWidthImages ? 0 : DIMENSIONS.ROW_PFP_SPACE)
                                        }
                                        
                                        if let singleRelay = Drafts.shared.lockToThisRelay {
                                            Toggle(isOn: $vm.lockToSingleRelay) {
                                                Text("Lock post to \(singleRelay.url)")
                                            }
                                            .padding(10)
                                        }
                                    }
                                    .padding(10)
                                    .onAppear {
                                        if #available(iOS 17.0, *), startsAtReplyEditor {
                                            return
                                        }
                                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                                            if startsAtReplyEditor {
                                                proxy.scrollTo(textfield, anchor: .bottom)
                                            }
                                            else {
                                                withAnimation {
                                                    proxy.scrollTo(textfield)
                                                }
                                            }
                                        }
                                    }
                                    .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidShowNotification)) { _ in
                                        guard startsAtReplyEditor else { return }
                                        if #available(iOS 17.0, *) {
                                            return
                                        }
                                        // Re-align after the keyboard has reduced the viewport.
                                        proxy.scrollTo(textfield, anchor: .bottom)
                                    }
                                }
                            }
                            .modifier(ReplyComposerScrollAnchor(enabled: startsAtReplyEditor))
                        }
                        .overlay(alignment: .bottom) {
                            MediaUploadProgress(uploader: vm.uploader) // @TODO: Make progress independent of Uploader type (NIP96 / Blossom)
                                .frame(height: geo.size.height * 0.60)
                                .background(theme.listBackground)
                        }
                        .safeAreaInset(edge: .bottom, spacing: 0) {
                            if vm.showMentioning || vm.showCustomEmojiPicker {
                                Group {
                                    if vm.showMentioning {
                                        MentionChoices(vm: vm)
                                    } else {
                                        CustomEmojiChoices(vm: vm)
                                    }
                                }
                                .frame(height: min(220, geo.size.height * 0.40))
                                .background(theme.listBackground)
                            }
                        }
                        .nbNavigationDestination(item: $vm.previewNRPost, destination: { nrPost in
                            preview(nrPost, width: geo.size.width)
                                .onAppear {
                                    UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder),
                                                                        to: nil, from: nil, for: nil)
                                }
                                .onDisappear {
                                    vm.previewNRPost = nil
                                }
                        })
                        .sheet(isPresented: $videoPickerShown) {
                            VideoPickerView(selectedVideoURL: $selectedVideoURL, isLoading: $vm.typingTextModel.isImportingSelectedVideo, importError: $vm.typingTextModel.videoImportError)
                        }
                        .onChange(of: selectedVideoURL, perform: { newValue in
                            guard kind != .picture else { return }
                            if let video = newValue {
                                vm.typingTextModel.pastedVideos.append(PostedVideoMeta(index: vm.typingTextModel.pastedVideos.count, videoURL: video))
                                selectedVideoURL = nil
                            }
                        })
                    }
                    .overlay {
                        ZStack {
                            AnyStatus(filter: "NewPost")
                            
                            if isTargeted {
                                ZStack {
                                    Color.black.opacity(0.7)
                                    VStack(spacing: 8) {
                                        Image(systemName: "plus.circle.fill")
                                            .font(.system(size: 60))
                                        Text("Drop image...")
                                    }
                                    .font(.largeTitle)
                                    .fontWeightBold()
                                    .foregroundColor(.white)
                                    .frame(maxWidth: 250)
                                    .multilineTextAlignment(.center)
                                }
                                .animation(.default, value: isTargeted)
                            }
                            
                            if #available(iOS 16, *) {
                                PhotosPicker16(vm: vm, kind: kind, photoPickerShown: $photoPickerShown)
                            }
                        }
                    }
                    .onDrop(of: [.image], isTargeted: $isTargeted) { providers in
                        guard !vm.anonMode else { return false }
                        guard let provider = providers.first else { return false }
                        _ = provider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { data, error in
                            if error == nil, let data {
                                // Check if the data is a GIF
                                let isGif = data.starts(with: [0x47, 0x49, 0x46]) // GIF magic number
                                DispatchQueue.main.async {
                                    let imageType: PostedImageMeta.ImageType = isGif ? .gif : .jpeg
                                    if kind == .picture { // Only 1 main picture for kind:20
                                        self.vm.typingTextModel.pastedImages = [
                                            PostedImageMeta(
                                                index: 0,
                                                data: data,
                                                type: imageType,
                                                uniqueId: UUID().uuidString
                                            )
                                        ]
                                    }
                                    else { // multiple images possible for others
                                        self.vm.typingTextModel.pastedImages.append(
                                            PostedImageMeta(
                                                index: self.vm.typingTextModel.pastedImages.count,
                                                data: data,
                                                type: imageType,
                                                uniqueId: UUID().uuidString
                                            )
                                        )
                                    }
                                }
                            }
                        }
                        return true
                    }
                    .toolbar {
                        ToolbarItem(placement: .primaryAction) {
                            if kind == .shortVideos && vineTrimmedVideoURL != nil {
                                Button("Trim", systemImage: "scissors") {
                                    vinePreviewRestoreURL = vineTrimmedVideoURL
                                    vinePreviewRestoreDuration = vineTrimmedDuration
                                    vineTrimmedVideoURL = nil
                                    vineTrimmedDuration = 0
                                    vm.typingTextModel.pastedVideos = []
                                    vineShowTrimmer = true
                                }
                            }
                        }
                    }
                    // TODO: Add drag n drop for video
                }
                
            }
            else {
                ProgressView()
            }
        }
        .interactiveDismissDisabled()
        .onAppear {
            Importer.shared.delayProcessing()
            guard !didLoad else { return }
            didLoad = true
            let activeAccount = account()
            vm.prepareDocument(initialText: initialText, directMention: directMention, accountPubkey: activeAccount?.publicKey,
                               restoreProofDraft: kind == .textNote && replyTo == nil && quotePost == nil)
            vm.activeAccount = activeAccount
            if #available(iOS 16.0, *), kind == .shortVoiceMessage {
                var voiceMessageNEvent = NEvent(content: "")
                voiceMessageNEvent.kind = .shortVoiceMessage
                vm.nEvent = voiceMessageNEvent
                showAudioRecorder = true
            }
            else if #available(iOS 16.0, *), kind == .picture {
                var pictureEvent = NEvent(content: "")
                pictureEvent.kind = .picture
                vm.nEvent = pictureEvent
            }
            else if kind == .shortVideos {
                var vineEvent = NEvent(content: "")
                vineEvent.kind = .shortVideos
                vm.nEvent = vineEvent
            }
            else if kind == .highlight, let highlight {
                var highlightEvent = NEvent(content: highlight.selectedText)
                highlightEvent.kind = .highlight
                highlightEvent.tags.append(NostrTag(["r", highlight.url]))
                vm.nEvent = highlightEvent
            }
            else if let replyTo {
                vm.loadReplyTo(replyTo)
                self.replyToNRPost = replyTo.nrPost
                if replyTo.nrPost.kind == 1222 || replyTo.nrPost.kind == 1244 {
                    showAudioRecorder = true
                }
            }
            else if let quotePost {
                vm.loadQuotingEvent(initialText: quotePost.initialText)
                self.quotingNRPost = quotePost.nrPost
            }
            else {
                vm.nEvent = NEvent(content: "")
            }
            if !initialImages.isEmpty {
                vm.typingTextModel.pastedImages = initialImages
            }
            if startsInPreview {
                vm.showPreview(quotePost: quotePost, replyTo: replyTo)
            }
            ConnectionPool.shared.connectAllWrite()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
            vm.flushDraft()
        }
        .onDisappear { vm.flushDraft() }
        .alert("Reply anonymously", isPresented: $vm.showAnonExplainer) {
            Button("Continue anonymously") {
                UserDefaults.standard.set(true, forKey: "anonReplyExplainerAccepted")
                vm.enterAnonMode()
            }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("This reply posts from a new one-time identity that isn't linked to any of your accounts. It's a throwaway — you can't edit, delete, undo it, or reply again as this identity. Relays can still see your IP address, and your writing style may identify you.")
        }
        .background(theme.listBackground)
        .environmentObject(VideoPostPlaybackCoordinator())
    }
    
    private func preview(_ nrPost: NRPost, width: CGFloat, onEdit: (() -> Void)? = nil) -> some View {
        VStack(alignment: .leading) {
            PostPreview(nrPost: nrPost, kind: kind, replyTo: replyTo, quotePost: quotePost, vm: vm, onDismiss: onDismiss, onEdit: onEdit)
                .environment(\.theme, theme)
                .environment(\.availableWidth, width)
                .environmentObject(la)
            if let nEvent = vm.previewNEvent, showAutoPilotPreview {
                AutoPilotSendPreview(nEvent: nEvent)
            }
        }
    }

    /// Gap between parent post and composer PFP; bridge line height must match.
    private static let composerThreadBridgeHeight: CGFloat = 10
    
    /// Short vertical segment above the composer PFP so `connect: .bottom` on the
    /// parent post meets this row (same geometry as `PostLayout` connect `.top`).
    private var composerThreadBridge: some View {
        theme.lineColor
            .frame(width: 1, height: Self.composerThreadBridgeHeight)
            // Center of default 50pt account-switcher PFP (`background(alignment: .top)`).
            .offset(x: -0.5, y: -Self.composerThreadBridgeHeight)
    }
    
    @ViewBuilder
    var textEntry: some View {
        Entry(vm: vm, photoPickerShown: $photoPickerShown, videoPickerShown: $videoPickerShown, gifSheetShown: $gifSheetShown, cameraSheetShown: $cameraSheetShown, replyTo: replyTo, quotePost: quotePost, onDismiss: { onDismiss() }, replyToKind: replyToNRPost?.kind, kind: kind, showAudioRecorder: $showAudioRecorder)
    }
}

private struct ReplyComposerScrollAnchor: ViewModifier {
    let enabled: Bool

    func body(content: Content) -> some View {
        if #available(iOS 17.0, *) {
            content.defaultScrollAnchor(enabled ? .bottom : nil)
        }
        else {
            content
        }
    }
}

#Preview("New Post") {
    PreviewContainer({ pe in
        pe.loadAccounts()
        pe.loadPosts()
        pe.loadContacts()
    }) {
        VStack {
            Button("New Post") { }
                .sheet(isPresented: .constant(true)) {
                    NBNavigationStack {
                        ComposePost(onDismiss: { })
                    }
                    .nbUseNavigationStack(.never)
                }
        }
    }
}

#Preview("New Picture Post") {
    PreviewContainer({ pe in
        pe.loadAccounts()
        pe.loadPosts()
        pe.loadContacts()
    }) {
        VStack {
            Button("New Post") { }
                .sheet(isPresented: .constant(true)) {
                    NBNavigationStack {
                        ComposePost(onDismiss: { }, kind: .picture)
                    }
                    .nbUseNavigationStack(.never)
                }
        }
    }
}

#Preview("New Short Voice Message") {
    PreviewContainer({ pe in
        pe.loadAccounts()
        pe.loadPosts()
        pe.loadContacts()
    }) {
        VStack {
            Button("New Post") { }
                .sheet(isPresented: .constant(true)) {
                    NBNavigationStack {
                        ComposePost(onDismiss: { }, kind: .shortVoiceMessage)
                    }
                    .nbUseNavigationStack(.never)
                }
        }
    }
}

#Preview("New Highlight") {
    PreviewContainer({ pe in
        pe.loadAccounts()
        pe.loadPosts()
        pe.loadContacts()
    }) {
        VStack {
            Button("New Highlight") { }
                .sheet(isPresented: .constant(true)) {
                    NBNavigationStack {
                        
                        let example = NewHighlight(url: "https://nostur.com", selectedText: "This is amazing, this is some text that is being highlighted by Nostur highlightur", title:"Nostur - a nostr client for iOS/macOS")

                        ComposePost(onDismiss: { }, kind: .highlight, highlight: example)
                    }
                    .nbUseNavigationStack(.never)
                }
        }
    }
}

#Preview("New Reply") {
    PreviewContainer({ pe in
        pe.loadAccounts()
        pe.loadPosts()
        pe.loadContacts()
    }) {
        VStack {
            Button("New Post") { }
                .sheet(isPresented: .constant(true)) {
                    NBNavigationStack {
                        if let nrReplyTo = PreviewFetcher.fetchNRPost("da3f7863d634b2020f84f38bd3dac5980794715702e85c3f164e49ebe5dc98cc") {
                            ComposePost(replyTo: ReplyTo(nrPost: nrReplyTo), onDismiss: { })
                        }
                    }
                }
        }
    }
}

#Preview("New Voice Reply") {
    PreviewContainer({ pe in
        pe.parseEventJSON([###"{"content":"https://npub1cgcwm56v5hyrrzl5ty4vq4kdud63n5u4czgycdl2r3jshzk55ufqe52ndy.blossom.band/a8218854acc7785f8d5d2000bf95a480ec7ef81ed34ff1dc47c4630d457b83a6.mp4","sig":"40b81ce263c429c06d88de6c3a33fa548578eb52c882051c9b254560c7397c1947a7c2e125d782864dbe2eed07e81f378ac84e24c73be11ee9e11baf5f860b43","tags":[["imeta","url https://npub1cgcwm56v5hyrrzl5ty4vq4kdud63n5u4czgycdl2r3jshzk55ufqe52ndy.blossom.band/a8218854acc7785f8d5d2000bf95a480ec7ef81ed34ff1dc47c4630d457b83a6.mp4","duration 51","waveform 0.004201829437995552 0.1142103350430057 0.43174654727233186 0.5229314294197938 0.22569140008715555 0.09033115518699292 0.01114486257703379 0.19737698956074196 0.37434808042017376 0.27857154055066596 0.2218687310839273 0.2955642206981163 0.25441732695684854 0.000032908529798580295 0.18291360154973546 0.0013525079821871233 0 0 0 0.0039864314885253 0.2941087787653154 0.4064170888166966 0.34966808423353063 0.33292546613934215 0.2835916501853135 0.28782210814401454 0.2366818006710173 0.16079851586851754 0.032515611962715844 0.004588162264495497 0 0.38998164514033273 0.2382420438480493 0.22954782313546251 0.28334960071989357 0.24979438011774774 0.17414680177442102 0.37924803832637916 0.07394749645688055 0.0001329989366899501 0.28938743804200506 0.5395710889950673 0.3804477135290114 0.22625714375036632 0.35535009767379877 0.22741313549757497 0.23497218415788504 0.2762070197639018 0.19636850273456075 0.20290360747672803 0.05496752364349224 0.48481011225347803 0.33057541168174065 0.13496673872917467 0.5527362047645379 0.29108917468254847 0.16955781280193924 0.19810807450578308 0.24205374942718033 0.1582141257896855 0.4902229339651341 0.2310274273904644 0.3001810061785608 0.003698714219486976 0.5653072929945436 0.4192506063698652 0.21833678610413854 0.3855482052759224 0.29801634869746885 0.19863830178977776 0.21971105836831 0.22677287527101533 0.21357531122109952 0.1818311185112476 0.013571013494789038 0.1690159390881684 0.04426054269752572 0 0.20823331012177831 0.3851604826893852 0.2633158295196734 0.5202343058038011 0.36049045305817873 0.4019926456689473 0.3638399417895293 0.05879440985299944 0.09939506282636562 0.0020920428019922696 0.4635555085582592 0.40576531822620265 0.44135523423865053 0.00025527147073964887 0.24865015989276124 0.2621184951267706 0.3940824018014514 0.20158430161177668 0.06890933334487073 0.25973563542509115 0.36016571451355484 0.004624447456050344"]],"pubkey":"c230edd34ca5c8318bf4592ac056cde37519d395c0904c37ea1c650b8ad4a712","kind":1222,"id":"44983b6fe368b39e5c1fe90b2e53b34273ee41968c1bf13d17dd7e60324ac4ad","created_at":1758414549}"###])
    }) {
        VStack {
            Button("New Voice Reply") { }
                .sheet(isPresented: .constant(true)) {
                    NBNavigationStack {
                        if let nrReplyTo = PreviewFetcher.fetchNRPost("44983b6fe368b39e5c1fe90b2e53b34273ee41968c1bf13d17dd7e60324ac4ad") {
                            ComposePost(replyTo: ReplyTo(nrPost: nrReplyTo), onDismiss: { })
                        }
                    }
                }
        }
    }
}


@available(iOS 16.0, *)
struct PhotosPicker16: View {
    @ObservedObject public var vm: NewPostModel
    public var kind: NEventKind
    @Binding public var photoPickerShown: Bool
    @StateObject private var ipm = MultipleImagePickerModel()
    
    var body: some View {
        Color.clear
            .photosPicker(isPresented: $photoPickerShown, selection: $ipm.imageSelection,
                      maxSelectionCount: 12,
                      matching: .images, photoLibrary: .shared())
        
            .onChange(of: ipm.isLoadingSelectedImages) { isLoading in
                if isLoading {
                    vm.typingTextModel.isImportingSelectedImages = true
                    vm.typingTextModel.importingSelectedImageCount = ipm.selectedImageCount
                }
                else if ipm.newImages.isEmpty {
                    vm.typingTextModel.isImportingSelectedImages = false
                    vm.typingTextModel.importingSelectedImageCount = 0
                }
            }
            .onChange(of: ipm.selectedImageCount) { count in
                vm.typingTextModel.importingSelectedImageCount = ipm.isLoadingSelectedImages ? count : 0
            }
            .onChange(of: ipm.newImages) { newImages in
                let currentImageCount = vm.typingTextModel.pastedImages.count
                for (index, newImage) in newImages.enumerated() {
                    let imageData: Data
                    let imageType: PostedImageMeta.ImageType
                    
                    if isAnimatedGIF(newImage.rawData) {
                        imageData = newImage.rawData
                        imageType = .gif
                    }
                    else {
                        guard let data = newImage.uiImage.pngData() else { return }
                        imageData = data
                        imageType = .png
                    }
                    
                    vm.typingTextModel.pastedImages.append(
                        PostedImageMeta(
                            index: currentImageCount + index,
                            data: imageData,
                            type: imageType,
                            uniqueId: UUID().uuidString
                        )
                    )
                }
                ipm.newImages = []
                vm.typingTextModel.isImportingSelectedImages = false
                vm.typingTextModel.importingSelectedImageCount = 0
            }
    }
}
