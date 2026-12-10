import Testing
import UIKit
@testable import Nostur

@MainActor
struct PastedLinkCleanerTests {
    @Test func cleansLinksWithinPastedText() {
        let input = "🎬 (https://youtu.be/abcd?si=share-token&t=42), then https://example.com/?q=a%2bb&utm_source=mail&q=c+d#part."
        let expected = "🎬 (https://youtu.be/abcd?t=42), then https://example.com/?q=a%2bb&q=c+d#part."
        #expect(PastedLinkCleaner.clean(NSAttributedString(string: input)).string == expected)
    }

    @Test func keepsUsefulAndUnknownParameters() {
        let input = "https://www.youtube.com/watch?v=abcd&%73i=token&list=PLabc&t=42#chapter"
        let expected = "https://www.youtube.com/watch?v=abcd&list=PLabc&t=42#chapter"
        #expect(PastedLinkCleaner.clean(NSAttributedString(string: input)).string == expected)

        let otherHost = "https://youtube.com.example.org/?si=required&ref=required&FBCLID=token"
        #expect(PastedLinkCleaner.clean(NSAttributedString(string: otherHost)).string
                == "https://youtube.com.example.org/?si=required&ref=required")
    }

    @Test func preservesSignedLinksAndNonWebContent() {
        let input = "https://example.com/file?utm_source=email&X-Amz-Signature=abc\nnostr:note1abc?utm_source=x\nPlain text?utm_source=x"
        #expect(PastedLinkCleaner.clean(NSAttributedString(string: input)).string == input)
    }

    @Test func cleansLinkedTextWhileKeepingItsLabel() throws {
        let url = try #require(URL(string: "https://example.com/story?utm_medium=email"))
        let linked = NSAttributedString(string: "Read the story", attributes: [.link: url])
        let result = PastedLinkCleaner.clean(linked)
        #expect(result.string == linked.string)
        #expect((result.attribute(.link, at: 0, effectiveRange: nil) as? URL)?.absoluteString
                == "https://example.com/story")
    }

    @Test func nativePasteCleansTextAndURLItemsUsingCurrentSetting() async throws {
        let suiteName = "PastedLinkCleanerTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let pasteDelegate = PastedLinkDelegate(defaults: defaults)
        let textView = NosturTextView()
        textView.pasteDelegate = pasteDelegate
        let original = "https://youtu.be/abcd?si=token&t=42"

        textView.paste(itemProviders: [NSItemProvider(object: original as NSString)])
        await waitForPaste(in: textView)
        #expect(textView.text == "https://youtu.be/abcd?t=42")

        textView.text = ""
        let url = try #require(URL(string: original))
        textView.paste(itemProviders: [NSItemProvider(object: url as NSURL)])
        await waitForPaste(in: textView)
        #expect(textView.text == "https://youtu.be/abcd?t=42")

        textView.text = ""
        defaults.set(false, forKey: PastedLinkCleaner.settingKey)
        textView.paste(itemProviders: [NSItemProvider(object: original as NSString)])
        await waitForPaste(in: textView)
        #expect(textView.text == original)
    }

    private func waitForPaste(in textView: UITextView) async {
        for _ in 0..<50 where textView.text.isEmpty {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }
}
