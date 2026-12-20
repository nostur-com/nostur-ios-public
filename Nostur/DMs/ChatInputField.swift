//
//  ChatInputField.swift
//  Nostur
//
//  Created by Fabian Lachman on 22/03/2023.
//


import SwiftUI
import UniformTypeIdentifiers
import QuickLook

struct ChatInputField: View {
    @Environment(\.theme) private var theme
    @Binding var message: String
    var attributedMessage: Binding<NSAttributedString>? = nil
    var startWithFocus: Bool = true
    var highlightMentions: Bool = false
    var replyingTo: NRChatMessage? = nil
    var quoting: NRChatMessage? = nil
    var focusRequest: Int = 0
    var onRemoveReference: (() -> Void)?
    var onSubmit: (() -> Void)?
    @State private var highlightedEditorHeight: CGFloat = 36
        
    enum FocusedField {
        case message
    }
    
    @FocusState private var focusedField: FocusedField?
    
    var body: some View {
        HStack(alignment: .center) {
            VStack(spacing: 0) {
                if let replyingTo {
                    referencePreview(replyingTo)
                        .padding(.horizontal, 10)
                        .padding(.top, 10)
                }

                self.textField
                    .textInputAutocapitalization(.sentences)
                    .padding(10)
                    .padding(.trailing, 40)
                    .background(Color.clear)
                    .focused($focusedField, equals: .message)
                    .submitLabel(.send)
                    .onSubmit {
                        if let onSubmit {
                            onSubmit()
                        }
                        if IS_CATALYST {
                            focusedField = .message
                        }
                    }

                if let quoting {
                    referencePreview(quoting)
                        .padding(.horizontal, 10)
                        .padding(.bottom, 10)
                }
            }
            .frame(maxWidth: .infinity)
                .overlay(alignment: .bottomTrailing) {
                    Button("Send", systemImage: "arrow.up") {
                        if let onSubmit {
                            onSubmit()
                        }
                        focusedField = nil
                    }
                    .buttonStyleGlassProminent()
                    .labelStyle(.iconOnly)
                    .tint(theme.accent)
                    .fontWeightBold()
                    .keyboardShortcut(.defaultAction)
                    .disabled(message.isEmpty)
                    .onSubmit {
                        if let onSubmit {
                            onSubmit()
                        }
                        if IS_CATALYST {
                            focusedField = .message
                        }
                    }
                    .opacity(message.isEmpty ? 0.5 : 1.0)
                    .padding(.trailing, 5)
                    .padding(.bottom, 5)
                }
        }
        .background(theme.listBackground)
        .containerShape(.rect(cornerRadius: 14))
        .padding(1)
        .background(theme.lineColor)
        .containerShape(.rect(cornerRadius: 14))
        .padding([.leading, .trailing], 10)
        .onAppear {
            if startWithFocus {
                focusedField = .message 
            }
        }
        .onChange(of: focusRequest) { _ in
            focusedField = .message
        }
    }

    private func referencePreview(_ message: NRChatMessage) -> some View {
        EmbeddedChatMessage(nrChatMessage: message, isSentByCurrentUser: false)
            .frame(maxWidth: .infinity, alignment: .leading)
            .clipShape(.rect(cornerRadius: 14))
            .overlay(alignment: .topTrailing) {
                Button("Remove", systemImage: "xmark.circle.fill") {
                    withAnimation {
                        onRemoveReference?()
                    }
                }
                .labelStyle(.iconOnly)
                .offset(x: -3, y: 3)
            }
    }
    
    @ViewBuilder
    private var textField: some View {
        if highlightMentions {
            ZStack(alignment: .topLeading) {
                if message.isEmpty {
                    Text(String(localized:"Type your message...", comment:"Placeholder for input field for new direct message"))
                        .foregroundStyle(.secondary)
                        .padding(.top, 8)
                        .padding(.leading, 5)
                        .allowsHitTesting(false)
                }
                MentionHighlightingTextView(
                    text: $message,
                    attributedText: attributedMessage,
                    height: $highlightedEditorHeight,
                    accentColor: UIColor(theme.accent),
                    onSubmit: onSubmit
                )
            }
            .frame(maxWidth: .infinity)
            .frame(height: min(highlightedEditorHeight, 120))
            .clipped()
        }
        else if #available(iOS 16.0, *) {
            TextField(String(localized:"Type your message...", comment:"Placeholder for input field for new direct message"), text: $message, axis: .vertical)
                .lineLimit(1...5)
        } else {
            TextField(String(localized:"Type your message...", comment:"Placeholder for input field for new direct message"), text: $message)
        }
    }
}

struct MentionHighlightingTextView: UIViewRepresentable {
    @Binding var text: String
    let attributedText: Binding<NSAttributedString>?
    @Binding var height: CGFloat
    let accentColor: UIColor
    let onSubmit: (() -> Void)?
    var submitsOnReturn: Bool = true
    /// Tests inject this. The app reads the hardware Shift and Command keys.
    var returnModifiersOverride: (() -> (shift: Bool, command: Bool))? = nil
    var onPasteMedia: ((NSItemProvider, UTType) -> Void)? = nil
    var isFocused: Binding<Bool>? = nil
    /// DM composer: a send clears the draft and scrolls. Keep the caret anyway.
    var keepsFocusOnUpdate: Bool = false

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> UITextView {
        let textView = MediaPasteTextView()
        textView.delegate = context.coordinator
        textView.pasteDelegate = PastedLinkDelegate.shared
        textView.setContentHuggingPriority(.defaultLow, for: .horizontal)
        textView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        textView.onWidthChange = { [weak coordinator = context.coordinator] textView in
            coordinator?.updateHeight(of: textView)
        }
        textView.backgroundColor = .clear
        textView.font = .nosturBody()
        textView.adjustsFontForContentSizeCategory = true
        textView.isScrollEnabled = false
        textView.alwaysBounceVertical = true
        textView.textContainerInset = UIEdgeInsets(top: 8, left: 0, bottom: 8, right: 0)
        textView.textContainer.lineFragmentPadding = 5
        textView.textContainer.widthTracksTextView = true
        textView.returnKeyType = submitsOnReturn ? .send : .default
        textView.tintColor = accentColor
        if #available(iOS 17.0, *) {
            textView.inlinePredictionType = .default
        }
        return textView
    }

    func updateUIView(_ textView: UITextView, context: Context) {
        context.coordinator.parent = self
        textView.returnKeyType = submitsOnReturn ? .send : .default
        (textView as? MediaPasteTextView)?.onPasteMedia = onPasteMedia
        context.coordinator.syncFocus(of: textView)
        context.coordinator.applyExternalTextIfNeeded(to: textView)
        context.coordinator.styleSemanticMentions(in: textView)
        context.coordinator.updateHeight(of: textView)
    }

    @available(iOS 16.0, *)
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextView, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite, width > 0 else { return nil }
        let height = context.coordinator.updateHeight(of: uiView, width: width)
        // Accept the available width, regardless of the text's intrinsic width.
        return CGSize(width: width, height: min(height, 120))
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        private var pendingHeight: CGFloat?
        var parent: MentionHighlightingTextView
        private var isUpdating = false
        private var isApplyingExternalText = false
        private var holdFocusUntil = Date.distantPast
        private var holdGeneration = 0

        init(parent: MentionHighlightingTextView) {
            self.parent = parent
        }

        private var isHoldingFocus: Bool {
            guard parent.keepsFocusOnUpdate else { return false }
            if Date() < MediaPasteTextView.requestedHoldUntil { return true }
            return holdGeneration == MediaPasteTextView.focusHoldGeneration
                && Date() < holdFocusUntil
        }

        /// Call before a send. The draft clear and the scroll both try to resign.
        func holdFocus() {
            guard parent.keepsFocusOnUpdate else { return }
            MediaPasteTextView.requestFocusHold()
            holdGeneration = MediaPasteTextView.focusHoldGeneration
            holdFocusUntil = Date().addingTimeInterval(0.8)
        }

        func textViewDidBeginEditing(_ textView: UITextView) {
            parent.isFocused?.wrappedValue = true
        }

        func textViewDidEndEditing(_ textView: UITextView) {
            if isApplyingExternalText { return }
            if MediaPasteTextView.dismissRequested {
                holdFocusUntil = .distantPast
                parent.isFocused?.wrappedValue = false
                return
            }
            // A send just cleared the draft or scrolled the thread. Stay in the field.
            if isHoldingFocus {
                scheduleFocusRestore(textView)
                return
            }
            parent.isFocused?.wrappedValue = false
        }

        func syncFocus(of textView: UITextView) {
            guard parent.isFocused != nil else { return }
            DispatchQueue.main.async { [weak self, weak textView] in
                guard let self, let textView else { return }
                guard let isFocused = self.parent.isFocused else { return }
                if self.isHoldingFocus {
                    if !isFocused.wrappedValue {
                        isFocused.wrappedValue = true
                    }
                    self.restoreCaret(in: textView)
                    return
                }
                if isFocused.wrappedValue && !textView.isFirstResponder {
                    textView.becomeFirstResponder()
                } else if !isFocused.wrappedValue && textView.isFirstResponder {
                    textView.resignFirstResponder()
                }
            }
        }

        func textViewDidChange(_ textView: UITextView) {
            guard !isUpdating else { return }
            parent.text = textView.text
            styleSemanticMentions(in: textView)
            syncAttributedText(from: textView)
            updateHeight(of: textView)
        }

        func textView(
            _ textView: UITextView,
            shouldChangeTextIn range: NSRange,
            replacementText replacement: String
        ) -> Bool {
            // Return sends. Shift+Return inserts a newline. A pasted block that
            // merely contains a newline is not a Return keypress.
            if replacement == "\n" || replacement == "\r" {
                let modifiers = returnModifiers(for: textView)
                if modifiers.shift && !modifiers.command {
                    return true
                }
                // Command+Return belongs to the Send button shortcut.
                if modifiers.command {
                    return false
                }
                if parent.submitsOnReturn {
                    // Keep the caret through the send, the draft clear, and the scroll.
                    holdFocus()
                    parent.onSubmit?()
                    return false
                }
            }

            if parent.attributedText != nil {
                invalidateSemanticMentions(in: range, textView: textView)
            }
            return true
        }

        private func returnModifiers(for textView: UITextView) -> (shift: Bool, command: Bool) {
            if let returnModifiersOverride = parent.returnModifiersOverride {
                return returnModifiersOverride()
            }
            #if targetEnvironment(macCatalyst)
            return HardwareKeyboard.flags()
            #else
            if let modifiers = (textView as? MediaPasteTextView)?.hardwareReturnModifiers {
                return modifiers
            }
            return (shift: false, command: false)
            #endif
        }

        func applyExternalTextIfNeeded(to textView: UITextView) {
            guard textView.text != parent.text else { return }
            let wantsFocus = parent.keepsFocusOnUpdate
                && (isHoldingFocus || textView.isFirstResponder || parent.isFocused?.wrappedValue == true)
            isUpdating = true
            isApplyingExternalText = true
            defer {
                isApplyingExternalText = false
                isUpdating = false
                if wantsFocus {
                    holdFocus()
                    scheduleFocusRestore(textView)
                }
            }

            let oldText = textView.text ?? ""
            let selectedRange = textView.selectedRange
            let replacement = NSMutableAttributedString(string: parent.text)
            let fullRange = NSRange(location: 0, length: replacement.length)
            replacement.addAttributes([
                .font: UIFont.nosturBody(),
                .foregroundColor: UIColor.label
            ], range: fullRange)

            if let attributedText = parent.attributedText?.wrappedValue,
               attributedText.string == parent.text {
                for run in attributedText.nosturMentionRuns()
                where NSMaxRange(run.range) <= replacement.length
                    && replacement.attributedSubstring(from: run.range).string == run.text {
                    replacement.addAttribute(
                        .nosturMentionPubkey,
                        value: run.pubkey,
                        range: run.range
                    )
                }
            }

            textView.textStorage.setAttributedString(replacement)
            textView.selectedRange = selectionAfterExternalTextChange(
                from: oldText,
                to: parent.text,
                selectedRange: selectedRange
            )
        }

        private func scheduleFocusRestore(_ textView: UITextView) {
            guard isHoldingFocus else { return }
            for delay in [0.0, 0.05, 0.6] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self, weak textView] in
                    guard let self, let textView else { return }
                    self.restoreFocus(textView)
                }
            }
        }

        private func restoreFocus(_ textView: UITextView) {
            guard isHoldingFocus, !isCoveredBySheet(textView) else { return }
            parent.isFocused?.wrappedValue = true
            restoreCaret(in: textView)
        }

        private func restoreCaret(in textView: UITextView) {
            guard let window = textView.window, window.isKeyWindow, !textView.isFirstResponder else { return }
            // Leave a field the user just moved to, such as another composer.
            if let current = UIResponder.nosturCurrentFirstResponder(),
               current !== textView,
               current is UITextInput {
                return
            }
            textView.becomeFirstResponder()
        }

        private func isCoveredBySheet(_ textView: UITextView) -> Bool {
            var responder: UIResponder? = textView
            while let next = responder?.next {
                if let controller = next as? UIViewController {
                    return controller.presentedViewController != nil
                }
                responder = next
            }
            return false
        }

        func styleSemanticMentions(in textView: UITextView) {
            // Plain drafts have no semantic runs. Avoid rewriting the entire
            // text storage on each keystroke or conversation update.
            guard parent.attributedText != nil else {
                let font = UIFont.nosturBody()
                if textView.font != font { textView.font = font }
                if textView.textColor != .label { textView.textColor = .label }
                return
            }
            let fullRange = NSRange(location: 0, length: textView.textStorage.length)
            if fullRange.length > 0 {
                textView.textStorage.addAttributes([
                    .font: UIFont.nosturBody(),
                    .foregroundColor: UIColor.label
                ], range: fullRange)
            }
            for run in textView.attributedText.nosturMentionRuns() {
                textView.textStorage.addAttributes([
                    .font: UIFont.nosturBody().bold,
                    .foregroundColor: parent.accentColor
                ], range: run.range)
            }
            setDefaultTypingAttributes(on: textView)
        }

        private func setDefaultTypingAttributes(on textView: UITextView) {
            textView.typingAttributes = [
                .font: UIFont.nosturBody(),
                .foregroundColor: UIColor.label
            ]
        }

        func syncAttributedText(from textView: UITextView) {
            guard let attributedText = parent.attributedText,
                  attributedText.wrappedValue != textView.attributedText else { return }
            attributedText.wrappedValue = NSAttributedString(
                attributedString: textView.attributedText
            )
        }

        private func invalidateSemanticMentions(in range: NSRange, textView: UITextView) {
            let storage = textView.textStorage
            let inspectionRange: NSRange
            if range.length > 0 {
                inspectionRange = range
            } else if range.location < storage.length {
                inspectionRange = NSRange(location: range.location, length: 1)
            } else {
                return
            }

            var mentionRanges: [NSRange] = []
            for location in inspectionRange.location..<NSMaxRange(inspectionRange) {
                var effectiveRange = NSRange()
                if storage.attribute(
                    .nosturMentionPubkey,
                    at: location,
                    effectiveRange: &effectiveRange
                ) != nil,
                   !mentionRanges.contains(effectiveRange) {
                    mentionRanges.append(effectiveRange)
                }
            }

            for mentionRange in mentionRanges {
                storage.removeAttribute(.nosturMentionPubkey, range: mentionRange)
                storage.addAttributes([
                    .font: UIFont.nosturBody(),
                    .foregroundColor: UIColor.label
                ], range: mentionRange)
            }
        }

        @discardableResult
        func updateHeight(of textView: UITextView, width: CGFloat? = nil) -> CGFloat {
            let width = width ?? textView.bounds.width
            guard width.isFinite, width > 0 else { return 36 }
            let fittingSize = CGSize(width: width, height: .greatestFiniteMagnitude)
            let newHeight = max(36, textView.sizeThatFits(fittingSize).height)
            let needsScrolling = newHeight > 120
            if textView.isScrollEnabled != needsScrolling {
                textView.isScrollEnabled = needsScrolling
            }

            // UIKit and SwiftUI can measure several times during one edit. Publish
            // only the final visible height, even when a long draft keeps growing.
            let visibleHeight = min(newHeight, 120)
            if pendingHeight != nil {
                pendingHeight = visibleHeight
            } else if abs(parent.height - visibleHeight) > 0.5 {
                pendingHeight = visibleHeight
                DispatchQueue.main.async { [weak self] in
                    guard let self, let height = self.pendingHeight else { return }
                    self.pendingHeight = nil
                    if abs(self.parent.height - height) > 0.5 {
                        self.parent.height = height
                    }
                }
            }
            return newHeight
        }
    }
}

private extension UIResponder {
    static weak var nosturCurrent: UIResponder?

    static func nosturCurrentFirstResponder() -> UIResponder? {
        nosturCurrent = nil
        UIApplication.shared.sendAction(#selector(nosturCaptureFirstResponder), to: nil, from: nil, for: nil)
        return nosturCurrent
    }

    @objc func nosturCaptureFirstResponder() {
        UIResponder.nosturCurrent = self
    }
}

// Mac Catalyst reports Shift and Command through AppKit while the key is still down.
private enum HardwareKeyboard {
    static func flags() -> (shift: Bool, command: Bool) {
        guard let raw = catalystModifierFlags() else { return (shift: false, command: false) }
        return (shift: raw & (1 << 17) != 0, command: raw & (1 << 20) != 0)
    }

    private static func catalystModifierFlags() -> UInt? {
        #if targetEnvironment(macCatalyst)
        guard let eventClass: AnyClass = NSClassFromString("NSEvent") else { return nil }
        let selector = NSSelectorFromString("modifierFlags")
        guard let method = class_getClassMethod(eventClass, selector) else { return nil }
        typealias FlagsMethod = @convention(c) (AnyClass, Selector) -> UInt
        let implementation = unsafeBitCast(method_getImplementation(method), to: FlagsMethod.self)
        return implementation(eventClass, selector)
        #else
        return nil
        #endif
    }
}

// Intercept only media; UIKit keeps its normal text paste and selection behavior.
final class MediaPasteTextView: UITextView {
    var onPasteMedia: ((NSItemProvider, UTType) -> Void)?
    var onWidthChange: ((UITextView) -> Void)?
    /// Set only while a hardware Return key is being delivered to the text system.
    var hardwareReturnModifiers: (shift: Bool, command: Bool)?
    /// Bumped when the user taps away, so a send cannot pull the caret back.
    static var focusHoldGeneration = 0
    static var dismissRequested = false
    /// Set from the Send button, which resigns before its action runs.
    static var requestedHoldUntil = Date.distantPast
    private var lastLayoutWidth: CGFloat = 0

    static func requestFocusHold() {
        requestedHoldUntil = Date().addingTimeInterval(0.8)
    }

    static func dismissComposerFocus() {
        focusHoldGeneration += 1
        requestedHoldUntil = .distantPast
        dismissRequested = true
        UIApplication.shared.sendAction(
            #selector(UIResponder.resignFirstResponder),
            to: nil,
            from: nil,
            for: nil
        )
        dismissRequested = false
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let returnKey = presses.lazy.compactMap(\.key).first { $0.keyCode == .keyboardReturnOrEnter }
        if let returnKey {
            hardwareReturnModifiers = (
                shift: returnKey.modifierFlags.contains(.shift),
                command: returnKey.modifierFlags.contains(.command)
            )
        }
        super.pressesBegan(presses, with: event)
        if returnKey != nil {
            hardwareReturnModifiers = nil
        }
    }

    override var intrinsicContentSize: CGSize {
        // A non-scrolling UITextView otherwise asks SwiftUI for a single line's
        // full width, which can expand the entire conversation off screen.
        CGSize(width: UIView.noIntrinsicMetric, height: super.intrinsicContentSize.height)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if bounds.width != lastLayoutWidth {
            lastLayoutWidth = bounds.width
            onWidthChange?(self)
        }
    }

    static func mediaType(for provider: NSItemProvider) -> UTType? {
        let types = provider.registeredTypeIdentifiers.compactMap { UTType($0) }.filter {
            $0.conforms(to: .image) || $0.conforms(to: .movie) || $0.conforms(to: .audio)
        }
        return types.first(where: { $0.preferredMIMEType != nil }) ?? types.first
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(paste(_:)), onPasteMedia != nil,
           UIPasteboard.general.types.compactMap({ UTType($0) }).contains(where: {
               $0.conforms(to: .image) || $0.conforms(to: .movie) || $0.conforms(to: .audio)
           }) {
            return true
        }
        return super.canPerformAction(action, withSender: sender)
    }

    override func paste(_ sender: Any?) {
        if onPasteMedia != nil, pasteMedia(from: UIPasteboard.general.itemProviders) { return }
        super.paste(sender)
    }

    override func paste(itemProviders: [NSItemProvider]) {
        if pasteMedia(from: itemProviders) { return }
        super.paste(itemProviders: itemProviders)
    }

    private func pasteMedia(from providers: [NSItemProvider]) -> Bool {
        guard let onPasteMedia else { return false }
        // DMs currently support one pending attachment per message.
        for provider in providers {
            if let type = Self.mediaType(for: provider) {
                onPasteMedia(provider, type)
                return true
            }
        }
        return false
    }
}

func selectionAfterExternalTextChange(
    from oldText: String,
    to newText: String,
    selectedRange: NSRange
) -> NSRange {
    let oldText = oldText as NSString
    let newText = newText as NSString
    let comparableLength = min(oldText.length, newText.length)

    var commonPrefixLength = 0
    while commonPrefixLength < comparableLength,
          oldText.character(at: commonPrefixLength) == newText.character(at: commonPrefixLength) {
        commonPrefixLength += 1
    }

    var commonSuffixLength = 0
    while commonSuffixLength < oldText.length - commonPrefixLength,
          commonSuffixLength < newText.length - commonPrefixLength,
          oldText.character(at: oldText.length - commonSuffixLength - 1)
            == newText.character(at: newText.length - commonSuffixLength - 1) {
        commonSuffixLength += 1
    }

    let oldChangedEnd = oldText.length - commonSuffixLength
    let newChangedEnd = newText.length - commonSuffixLength
    let newLocation: Int
    if selectedRange.location < commonPrefixLength
        || (selectedRange.location == commonPrefixLength && oldChangedEnd > commonPrefixLength) {
        newLocation = selectedRange.location
    } else if selectedRange.location >= oldChangedEnd {
        newLocation = selectedRange.location + (newChangedEnd - oldChangedEnd)
    } else {
        newLocation = newChangedEnd
    }

    return NSRange(
        location: min(max(0, newLocation), newText.length),
        length: 0
    )
}

struct DMComposerRow<Editor: View>: View {
    @Environment(\.theme) private var theme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let showsAttachments: Bool
    let canSend: Bool
    let onPickPhotos: (() -> Void)?
    let onPickFiles: (() -> Void)?
    let send: () -> Void
    @ViewBuilder let editor: () -> Editor

    var body: some View {
        HStack(alignment: .bottom, spacing: 0) {
            if showsAttachments {
                Menu {
                    Button("Photos", systemImage: "photo") { onPickPhotos?() }
                    Button("Files", systemImage: "doc") { onPickFiles?() }
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(theme.accent)
                        .frame(width: 30, height: 30)
                        .background(theme.accent.opacity(0.13), in: Circle())
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .accessibilityLabel(Text("Photos & media"))
                .fixedSize()
            }

            editor()
                .frame(maxWidth: .infinity, minHeight: 44)
                .padding(.leading, showsAttachments ? 0 : 10)

            Button(action: send) {
                Image(systemName: "arrow.up")
                    .font(.system(size: 17, weight: .bold))
                    .foregroundStyle(canSend ? Color.white : Color.secondary)
                    .frame(width: 30, height: 30)
                    .background(canSend ? theme.accent : Color.secondary.opacity(0.14), in: Circle())
                    .scaleEffect(canSend || reduceMotion ? 1 : 0.94)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: canSend)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(Text("Send"))
            .buttonStyle(.plain)
            .keyboardShortcut(.return, modifiers: .command)
            .disabled(!canSend)
        }
    }
}

struct DMChatInputField: View {
    @Environment(\.theme) private var theme
    @Binding var message: String
    @ObservedObject var vm: ConversionVM
    var startWithFocus: Bool = true
    var isLoadingMedia: Bool = false
    var onSubmit: (() -> Void)?
    var onPickPhotos: (() -> Void)?
    var onPickFiles: (() -> Void)?
    var onPasteMedia: ((NSItemProvider, UTType) -> Void)?
    @State private var editorHeight: CGFloat = 36
    @State private var attachmentPreviewURL: URL? = nil

    enum FocusedField {
        case message
    }
    
    @FocusState private var focusedField: FocusedField?
    
    private var showAttachmentButton: Bool {
        vm.conversationVersion == 17 && SettingsStore.shared.defaultMediaUploadService.name == BLOSSOM_LABEL
    }
    
    private var canSend: Bool {
        !isLoadingMedia && (!message.isEmpty || vm.pendingFileAttachment != nil)
    }

    // NIP-40 composer chip, shown while this conversation has disappearing messages enabled.
    @ViewBuilder
    private var expiryChip: some View {
        if let duration = vm.expiryDuration {
            HStack(spacing: 5) {
                Image(systemName: "clock")
                Text("Disappears in ~\(DMExpiry.presetLabel(forDuration: duration))")
            }
            .font(.footnote)
            .foregroundStyle(theme.accent)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(theme.accent.opacity(0.16), in: Capsule())
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10)
            .padding(.top, 8)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            expiryChip

            if let replyingNow = vm.replyingNow {
                EmbeddedChatMessage(nrChatMessage: replyingNow, isSentByCurrentUser: false)
                    .clipShape(.rect(cornerRadius: 14))
                    .overlay(alignment: .topTrailing) {
                        Button("Remove", systemImage: "xmark.circle.fill") {
                            withAnimation {
                                vm.replyingNow = nil
                            }
                        }
                        .labelStyle(.iconOnly)
                        .offset(x: -3, y: 3)
                    }
                    .padding(.horizontal, 10)
                    .padding(.top, 10)
            }

            if isLoadingMedia {
                ProgressView()
                    .padding(.top, 10)
            }

            // File attachment preview
            if let pending = vm.pendingFileAttachment {
                filePreview(pending)
                    .padding(.horizontal, 10)
                    .padding(.top, 10)
            }

            DMComposerRow(
                showsAttachments: showAttachmentButton && vm.pendingFileAttachment == nil,
                canSend: canSend,
                onPickPhotos: onPickPhotos,
                onPickFiles: onPickFiles,
                send: {
                    MediaPasteTextView.requestFocusHold()
                    onSubmit?()
                    focusedField = .message
                }
            ) {
                textField
                    .textInputAutocapitalization(.sentences)
                    .focused($focusedField, equals: .message)
            }

            if let quotingNow = vm.quotingNow {
                EmbeddedChatMessage(nrChatMessage: quotingNow, isSentByCurrentUser: false)
                    .clipShape(.rect(cornerRadius: 14))
                    .overlay(alignment: .topTrailing) {
                        Button("Remove", systemImage: "xmark.circle.fill") {
                            withAnimation {
                                vm.quotingNow = nil
                                focusedField = .message
                            }
                        }
                        .labelStyle(.iconOnly)
                        .offset(x: -3, y: 3)
                    }
                    .padding(.horizontal, 10)
                    .padding(.bottom, 10)
            }
        }
        .background(theme.listBackground, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .strokeBorder(focusedField == .message ? theme.accent.opacity(0.55) : theme.lineColor)
                .allowsHitTesting(false)
        }
        .padding(.horizontal, 10)
        .quickLookPreview($attachmentPreviewURL)
        .onAppear {
            if startWithFocus {
                focusedField = .message
            }
        }
        .onValueChange(vm.replyingNow) { oldValue, newValue in
            if oldValue == nil && newValue != nil { // auto focus after adding reply
                focusedField = .message
            }
        }
        .onValueChange(vm.quotingNow) { oldValue, newValue in
            if oldValue == nil && newValue != nil { // auto focus after adding quote
                focusedField = .message
            }
        }
    }
    
    @ViewBuilder
    private func filePreview(_ pending: PendingFileAttachment) -> some View {
        HStack(spacing: 8) {
            if pending.isImage, let thumb = pending.thumbnailImage {
                Button {
                    MediaPasteTextView.dismissComposerFocus()
                    focusedField = nil
                    attachmentPreviewURL = pending.fileURL
                } label: {
                    Image(uiImage: thumb)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 60, height: 60)
                        .clipShape(.rect(cornerRadius: 8))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("Preview image", comment: "Opens a larger preview of the image attached to a direct message."))
            } else {
                Image(systemName: iconForMimeType(pending.mimeType))
                    .font(.title)
                    .frame(width: 44, height: 44)
                    .foregroundStyle(theme.accent)
            }
            
            VStack(alignment: .leading, spacing: 2) {
                Text(pending.fileName ?? pending.fileExtension)
                    .font(.footnote.bold())
                    .lineLimit(1)
                Text(pending.formattedFileSize)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            
            Spacer(minLength: 0)
        }
        .padding(6)
        .background(theme.background.opacity(0.5))
        .clipShape(.rect(cornerRadius: 10))
        .overlay(alignment: .topTrailing) {
            Button("Remove", systemImage: "xmark.circle.fill") {
                withAnimation {
                    vm.pendingFileAttachment = nil
                }
            }
            .labelStyle(.iconOnly)
            .offset(x: 5, y: -5)
        }
    }
    
    private func iconForMimeType(_ mimeType: String) -> String {
        switch mimeType {
        case let t where t.contains("pdf"):
            return "doc.richtext"
        case let t where t.contains("spreadsheet") || t.contains("excel") || t.contains("csv"):
            return "tablecells"
        case let t where t.contains("word") || t.contains("document"):
            return "doc.text"
        case let t where t.contains("zip") || t.contains("archive") || t.contains("compressed"):
            return "doc.zipper"
        case let t where t.contains("text"):
            return "doc.plaintext"
        case let t where t.contains("audio"):
            return "waveform"
        case let t where t.contains("video"):
            return "film"
        default:
            return "doc"
        }
    }
    
    private var textField: some View {
        ZStack(alignment: .topLeading) {
            if message.isEmpty {
                Text(String(localized: "Type your message...", comment: "Placeholder for input field for new direct message"))
                    .font(.nosturBody())
                    .lineLimit(1)
                    .foregroundStyle(.secondary)
                    .padding(.top, 8)
                    .padding(.leading, 5)
                    .allowsHitTesting(false)
            }
            MentionHighlightingTextView(
                text: $message,
                attributedText: nil,
                height: $editorHeight,
                accentColor: UIColor(theme.accent),
                onSubmit: onSubmit,
                onPasteMedia: showAttachmentButton && vm.pendingFileAttachment == nil ? onPasteMedia : nil,
                isFocused: Binding(
                    get: { focusedField == .message },
                    set: { focusedField = $0 ? .message : nil }
                ),
                keepsFocusOnUpdate: true
            )
        }
        .frame(maxWidth: .infinity)
        .frame(height: min(editorHeight, 120))
        .clipped()
    }
}

@available(iOS 17.0, *)
#Preview {
    @Previewable @State var text = ""
    VStack {
        Spacer()
        ChatInputField(message: $text)
            .padding(5)
    }
    .environment(\.theme, Themes.DEFAULT)
}

@available(iOS 17.0, *)
#Preview("DM input") {
    @Previewable @State var text = ""
    
    @Previewable @StateObject var vmQuotingNow = ConversionVM(
        participants: ["9be0be0e64d38a29a9cec9a5c8ef5d873c2bfa5362a4b558da5ff69bc3cbb81e",
                       "9be0be0fc079548233231614e4e1efc9f28b0db398011efeecf05fe570e5dd33"],
        ourAccountPubkey: "9be0be0fc079548233231614e4e1efc9f28b0db398011efeecf05fe570e5dd33",
        parentDMsVM: DMsVM.shared
    )
    
    @Previewable @StateObject var vmReplyingNow = ConversionVM(
        participants: ["9be0be0e64d38a29a9cec9a5c8ef5d873c2bfa5362a4b558da5ff69bc3cbb81e",
                       "9be0be0fc079548233231614e4e1efc9f28b0db398011efeecf05fe570e5dd33"],
        ourAccountPubkey: "9be0be0fc079548233231614e4e1efc9f28b0db398011efeecf05fe570e5dd33",
        parentDMsVM: DMsVM.shared
    )
    
    VStack {
        DMChatInputField(message: $text, vm: vmQuotingNow)
            .padding(5)
        
        DMChatInputField(message: $text, vm: vmReplyingNow)
            .padding(5)
        
        Spacer()
    }
    .environment(\.theme, Themes.DEFAULT)
    .onAppear {
        vmQuotingNow.quotingNow = NRChatMessage(
            nEvent: NEvent(
                id: "173f85cb559d5d8866e7c3ffef536c67323ef44fe2d08d4bef42d82d9f868879",
                publicKey: "9be0be0fc079548233231614e4e1efc9f28b0db398011efeecf05fe570e5dd33",
                createdAt: NTimestamp.init(date: Date()),
                content: "Hello there! A bit longer. This message is a few lines long. So here is a newline.\nAnd I'm starting another sentence here. What's up!",
                kind: .directMessage,
                tags: [],
                signature: ""
            )
        )
        
        vmReplyingNow.replyingNow = NRChatMessage(
            nEvent: NEvent(
                id: "173f85cb559d5d8866e7c3ffef536c67323ef44fe2d08d4bef42d82d9f868879",
                publicKey: "9be0be0fc079548233231614e4e1efc9f28b0db398011efeecf05fe570e5dd33",
                createdAt: NTimestamp.init(date: Date()),
                content: "Hello again!",
                kind: .directMessage,
                tags: [],
                signature: ""
            )
        )
    }
}
