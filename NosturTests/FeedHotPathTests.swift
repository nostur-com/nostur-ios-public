import UIKit
import XCTest
@testable import Nostur

/// Local CPU benchmarks. These exclude UIKit layout, network time and image decoding.
final class FeedHotPathTests: XCTestCase {
    private func benchmark(_ block: @escaping () -> Void) {
        let options = XCTMeasureOptions()
        options.iterationCount = 5
        measure(metrics: [XCTClockMetric()], options: options, block: block)
    }

    func testSingleSectionScrolling() {
        benchmarkScrolling(sectionCounts: [243])
    }

    func testSectionPerRowScrolling() {
        benchmarkScrolling(sectionCounts: Array(repeating: 1, count: 243))
    }

    private func benchmarkScrolling(sectionCounts: [Int]) {
        let paths = [124, 120, 122, 119, 123, 121].map {
            sectionCounts.count == 1 ? IndexPath(item: $0, section: 0) : IndexPath(item: 0, section: $0)
        }
        let frames = Dictionary(uniqueKeysWithValues: paths.map { path in
            (path, CGRect(x: 0, y: (path.section + path.item) * 120, width: 390, height: 120))
        })
        benchmark {
            var checksum = 0
            for sample in 0..<240 {
                let top = CGFloat(119 * 120 + sample)
                let mapping = NXFeedIndexMapping(
                    sectionCounts: sectionCounts, itemCount: 240,
                    leadingNonPostRows: 1, trailingNonPostRows: 2
                )
                if let anchor = mapping.topEdgePost(in: paths, visibleTopY: top, frame: { frames[$0] }) {
                    checksum += anchor.index
                }
            }
            XCTAssertEqual(checksum, 120 * (118 + 119))
        }
    }

    func testMixedPostParsing() {
        let note = "nostr:note1" + String(repeating: "q", count: 58)
        let posts = [
            "https://example.com/ride/17",
            "https://example.com/ride.png",
            "https://example.com/ride.mp4",
            (1...4).map { "https://example.com/\($0).jpg" }.joined(separator: "\n"),
            note, "cashuAfixture", "```let distance = 42```"
        ]
        let builder = NRContentElementBuilder.shared
        benchmark {
            var count = 0
            for _ in 0..<32 {
                for post in posts {
                    count += builder.buildElements(input: post, fastTags: []).0.count
                }
            }
            XCTAssertEqual(count, 10 * 32)
        }
    }
}

extension FeedHotPathTests {
    private static let captions = [
        "The wind changed just before the bridge. 🌤️",
        "Almost home.\n\nWe followed the canal past the old railway station and stopped for coffee.",
        "こんにちは世界！  🚲  Привет мир!  مرحبًا",
        "Early start today. We left the bikes at the lighthouse and walked the last stretch along the beach."
    ]
    private static let formatted = [
        "A *quiet* ride with **coffee** and ~~rain~~.",
        "See the [route](https://example.com/ride?x=5&y=6) for the next stop.",
        "Try `hello()` and \\*escaped\\* text.\n\nSecond paragraph.",
        "Trip report #cycling\n• 42 km before lunch\n• Three ferry crossings"
    ]

    func testPlainCaptionParsing() { benchmarkText(Self.captions) }
    func testFormattedCaptionParsing() { benchmarkText(Self.formatted) }

    private func benchmarkText(_ samples: [String]) {
        let parser = NRTextParser.shared
        benchmark {
            var count = 0
            for _ in 0..<32 {
                for sample in samples {
                    let result = parser.parseText(fastTags: [], text: sample)
                    if result.nxOutput != nil && result.output != nil { count += 1 }
                }
            }
            XCTAssertEqual(count, samples.count * 32)
        }
    }

    func testMentionsAfterUnicodeAndInsideCode() throws {
        let id = String(repeating: "a", count: 64)
        let tag: FastTag = ("e", id, nil, nil, nil, nil, nil, nil, nil, nil)
        let parser = NRTextParser.shared
        let prefix = "🚲 café "
        let note = try XCTUnwrap(note1(id))
        let expanded = parser.copyPasteText(fastTags: [tag], text: prefix + "#[0]")
        XCTAssertEqual(expanded.text, prefix + "@" + note.prefix(11))
        let literal = prefix + "`#[0] nostr:" + npub(id) + "`"
        let protected = parser.copyPasteText(fastTags: [tag], text: literal)
        XCTAssertEqual(protected.text, literal)
        XCTAssertTrue(protected.pTags.isEmpty)
    }

    func testSelectableAndSwiftUITextPreserveMarkdown() throws {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        let samples = Self.captions + Self.formatted + [
            "e\u{301}", "hello  \nworld", "hello\n\nworld", "hello\n\n", "   spaces  ",
            "www.example.com", "WWW.EXAMPLE.COM", "coffee@example.com", "example.com/path",
            "A... B -- C --- D", "“quotes” and 'apostrophes'", "🔥👍🏼😃",
            "e\u{301} &amp; café", "a\tb\r\nc", "hello\n", "A <b>tag</b>",
            "[linked](nostur:t:cycling)", "👨‍👩‍👧‍👦 **bold** *em* `inline`", "https://example.com"
        ]
        for sample in samples {
            let result = NRTextParser.shared.parseText(fastTags: [], text: sample)
            let trimmed = sample.hasSuffix("\n") ? String(sample.dropLast()) : sample
            let markdown = NRTextParser.replaceHashtagsWithMarkdownLinks(in: trimmed) + " "
            let swift = try AttributedString(markdown: markdown, options: options)
            let selectable = try NSAttributedString(markdown: markdown, options: options)
            XCTAssertEqual(result.nxOutput, swift, sample)
            let actual = NSMutableAttributedString(attributedString: try XCTUnwrap(result.output))
            let range = NSRange(location: 0, length: actual.length)
            for key: NSAttributedString.Key in [.font, .foregroundColor, .paragraphStyle] {
                XCTAssertNotNil(actual.attribute(key, at: 0, effectiveRange: nil))
                actual.removeAttribute(key, range: range)
            }
            XCTAssertEqual(actual, selectable, sample)
        }
    }
}
