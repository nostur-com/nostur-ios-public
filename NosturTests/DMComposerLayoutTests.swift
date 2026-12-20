import SwiftUI
import Testing
import UIKit
@testable import Nostur

@MainActor
struct DMComposerLayoutTests {
    #if !targetEnvironment(macCatalyst)
    @Test(arguments: [false, true])
    func softwareReturnInsertsNewline(liveChat: Bool) async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        var submitCount = 0
        let submit = { submitCount += 1 }
        let host = UIHostingController(rootView: Group {
            if liveChat {
                ChatInputField(message: .constant("Hi"), startWithFocus: false,
                               highlightMentions: true, onSubmit: submit)
            } else {
                EditorLayoutProbe(onSubmit: submit)
            }
        })
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 600)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        try await Task.sleep(nanoseconds: 50_000_000)
        host.view.layoutIfNeeded()
        let editor = try #require(findEditor(in: host.view))
        #expect(editor.returnKeyType == .default)
        editor.selectedRange = NSRange(location: 2, length: 0)
        editor.insertText("\n")
        #expect(editor.text == "Hi\n")
        #expect(submitCount == 0)
    }
    #endif

    @Test func hardwareReturnSends() {
        var submitCount = 0
        let editor = MentionHighlightingTextView(
            text: .constant("Hi"),
            attributedText: nil,
            height: .constant(36),
            accentColor: .systemBlue,
            onSubmit: { submitCount += 1 },
            returnModifiersOverride: { (shift: false, command: false) }
        )
        let acceptsNewline = editor.makeCoordinator().textView(
            UITextView(),
            shouldChangeTextIn: NSRange(location: 2, length: 0),
            replacementText: "\n"
        )
        #expect(!acceptsNewline)
        #expect(submitCount == 1)
    }

    @Test func shiftReturnInsertsNewlineWithoutSending() {
        var submitCount = 0
        let editor = MentionHighlightingTextView(
            text: .constant("Hi"),
            attributedText: nil,
            height: .constant(36),
            accentColor: .systemBlue,
            onSubmit: { submitCount += 1 },
            returnModifiersOverride: { (shift: true, command: false) }
        )
        let acceptsNewline = editor.makeCoordinator().textView(
            UITextView(),
            shouldChangeTextIn: NSRange(location: 2, length: 0),
            replacementText: "\n"
        )
        #expect(acceptsNewline)
        #expect(submitCount == 0)
    }

    @Test func pastedNewlineStaysInTheMessage() {
        var submitCount = 0
        let editor = MentionHighlightingTextView(
            text: .constant("Hi"),
            attributedText: nil,
            height: .constant(36),
            accentColor: .systemBlue,
            onSubmit: { submitCount += 1 }
        )
        let acceptsNewline = editor.makeCoordinator().textView(
            UITextView(),
            shouldChangeTextIn: NSRange(location: 2, length: 0),
            replacementText: "one\ntwo"
        )
        #expect(acceptsNewline)
        #expect(submitCount == 0)
    }

    @Test func sendKeepsComposerFocusUntilTheUserDismissesIt() {
        defer {
            MediaPasteTextView.requestedHoldUntil = .distantPast
            MediaPasteTextView.dismissRequested = false
        }
        var focused = true
        let focus = Binding(get: { focused }, set: { focused = $0 })
        var draft = "Hi"
        let text = Binding(get: { draft }, set: { draft = $0 })
        let editor = MentionHighlightingTextView(
            text: text,
            attributedText: nil,
            height: .constant(36),
            accentColor: .systemBlue,
            onSubmit: nil,
            isFocused: focus,
            keepsFocusOnUpdate: true
        )
        let coordinator = editor.makeCoordinator()
        let textView = MediaPasteTextView()
        textView.delegate = coordinator
        textView.text = "Hi"

        coordinator.holdFocus()
        coordinator.textViewDidEndEditing(textView)
        #expect(focused)

        draft = ""
        coordinator.applyExternalTextIfNeeded(to: textView)
        #expect(textView.text == "")
        #expect(focused)

        let plain = MentionHighlightingTextView(
            text: .constant("Hi"),
            attributedText: nil,
            height: .constant(36),
            accentColor: .systemBlue,
            onSubmit: nil,
            isFocused: focus
        )
        focused = true
        plain.makeCoordinator().textViewDidEndEditing(UITextView())
        #expect(!focused)

        focused = true
        coordinator.holdFocus()
        MediaPasteTextView.dismissComposerFocus()
        coordinator.textViewDidEndEditing(textView)
        #expect(!focused)
    }

    @Test func commandReturnDoesNotSendFromTheTextView() {
        var submitCount = 0
        let editor = MentionHighlightingTextView(
            text: .constant("Hi"),
            attributedText: nil,
            height: .constant(36),
            accentColor: .systemBlue,
            onSubmit: { submitCount += 1 },
            returnModifiersOverride: { (shift: false, command: true) }
        )
        let acceptsNewline = editor.makeCoordinator().textView(
            UITextView(),
            shouldChangeTextIn: NSRange(location: 2, length: 0),
            replacementText: "\n"
        )
        #expect(acceptsNewline == false)
        #expect(submitCount == 0)
    }

    @Test func typingLongMessagesKeepsEditorWithinAvailableWidth() async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        for width: CGFloat in [320, 440, 768] {
            let host = UIHostingController(rootView: EditorLayoutProbe())
            let window = UIWindow(windowScene: scene)
            window.frame = CGRect(x: 0, y: 0, width: width, height: 600)
            window.rootViewController = host
            window.makeKeyAndVisible()
            defer { window.isHidden = true }
            try await Task.sleep(nanoseconds: 50_000_000)
            host.view.layoutIfNeeded()
            let editor = try #require(findEditor(in: host.view))
            let initialWidth = editor.bounds.width
            #expect(initialWidth > 0)
            let initialFrame = editor.convert(editor.bounds, to: host.view)
            #expect(abs(initialFrame.midX - host.view.bounds.midX) < 1)
            #expect(abs(initialFrame.midY - host.view.safeAreaLayoutGuide.layoutFrame.midY) < 1)

            // Exercise typing into the UIKit view and its SwiftUI binding, rather
            // than just measuring a standalone text view at a manually fixed size.
            for text in [String(repeating: "This is a longer DM sentence. ", count: 12), String(repeating: "a", count: 500)] {
                editor.insertText(text)
                try await Task.sleep(nanoseconds: 50_000_000)
                host.view.layoutIfNeeded()
                #expect(abs(editor.bounds.width - initialWidth) < 1)
                let frame = editor.convert(editor.bounds, to: host.view)
                #expect(frame.minX >= 0)
                #expect(frame.maxX <= width + 1)
                #expect(host.sizeThatFits(in: CGSize(width: width, height: 600)).width <= width + 1)
                #expect(editor.sizeThatFits(CGSize(width: initialWidth, height: .greatestFiniteMagnitude)).height > 120)
                #expect(editor.bounds.height <= 120)
                #expect(editor.isScrollEnabled)
            }

            editor.selectedRange = NSRange(location: 0, length: editor.textStorage.length)
            editor.insertText("Hi")
            try await Task.sleep(nanoseconds: 50_000_000)
            host.view.layoutIfNeeded()
            #expect(!editor.isScrollEnabled)
            #expect(abs(editor.bounds.height - initialFrame.height) < 1)
        }
    }

    private func findEditor(in view: UIView) -> UITextView? {
        if let editor = view as? UITextView { return editor }
        for child in view.subviews {
            if let editor = findEditor(in: child) { return editor }
        }
        return nil
    }
}

private struct EditorLayoutProbe: View {
    var onSubmit: (() -> Void)? = nil
    @State private var text = "Hi"
    @State private var height: CGFloat = 36

    var body: some View {
        DMComposerRow(
            showsAttachments: true, canSend: !text.isEmpty,
            onPickPhotos: nil, onPickFiles: nil, send: { onSubmit?() }
        ) {
            MentionHighlightingTextView(
                text: $text,
                attributedText: nil,
                height: $height,
                accentColor: .systemBlue,
                onSubmit: onSubmit
            )
            .frame(maxWidth: .infinity)
            .frame(height: min(height, 120))
        }
        .padding(.horizontal, 10)
    }
}
