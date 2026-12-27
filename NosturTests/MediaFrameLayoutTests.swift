import XCTest
import SwiftUI
import MarkdownUI
@testable import Nostur

final class MediaFrameLayoutTests: XCTestCase {
    func testLongArticleSplitsWithoutChangingMarkdown() {
        let source = String(repeating: "## Heading\n\nSome **bold** text and a [link](https://example.com).\n\n", count: 100)
        XCTAssertNil(ArticleMarkdown.sectionSource("Short\n\narticle"))
        XCTAssertNotNil(ArticleMarkdown.sectionSource(source))
        let original = MarkdownContent(source)
        let sections = ArticleMarkdown.sections(source: source, original: original)
        XCTAssertGreaterThan(sections.count, 1)
        let rebuilt = MarkdownContent {
            for section in sections { section }
        }
        XCTAssertEqual(rebuilt, original)
    }

    func testArticleDoesNotSplitAcrossCodeOrLinkDefinitions() {
        let paragraph = String(repeating: "word ", count: 440)
        for source in ["```swift\n\(paragraph)\n\nlet value = 2\n```",
                       "[see][id] \(paragraph)\n\n[id]: https://example.com"] {
            let original = MarkdownContent(source)
            XCTAssertEqual(ArticleMarkdown.sections(source: source, original: original), [original])
        }
    }

    func testArticleBodyReservesBothMarginsBeforeSizingEmbeddedPosts() {
        XCTAssertEqual(ArticleDetailLayout.bodyWidth(for: 440), 400)
        XCTAssertEqual(ArticleDetailLayout.bodyWidth(for: 360), 320)
        XCTAssertEqual(ArticleDetailLayout.bodyWidth(for: 0), 0)
    }

    func testArticleDetailUsesDecodedAspectWhileFeedKeepsPlaceholder() {
        for aspect: CGFloat in [4 / 3, 3 / 2, 3] {
            let detail = MediaFrameLayout(availableWidth: 440, aspect: aspect, placeholderAspect: 2, maxHeight: 4000, contentMode: .fit)
            let feed = MediaFrameLayout(availableWidth: 440, aspect: aspect, placeholderAspect: 2, maxHeight: 4000, contentMode: .fill)
            XCTAssertEqual(detail.height, 440 / aspect)
            XCTAssertEqual(detail.contentMode, .fit)
            XCTAssertEqual(feed.height, 220)
            XCTAssertEqual(feed.contentMode, .fill)
        }
    }

    func testMissingDimensionsFitsInsideUnchangedPlaceholderHeight() {
        let placeholderAspects: [CGFloat?] = [nil, 4 / 3, 1]
        let maxHeights: [CGFloat] = [200, 1200]
        let sourceAspects: [CGFloat] = [4 / 3, 1 / 4, 4]
        for placeholderAspect in placeholderAspects {
            for maxHeight in maxHeights {
                for sourceAspect in sourceAspects {
                    let frame = MediaFrameLayout(availableWidth: 400, aspect: sourceAspect, placeholderAspect: placeholderAspect, maxHeight: maxHeight, contentMode: .fit, keepsPlaceholderHeight: true)
                    XCTAssertEqual(frame.height, min(maxHeight, 400 / (placeholderAspect ?? 4 / 3)))
                    XCTAssertEqual(frame.contentMode, .fit)
                }
            }
        }
    }

    func testCrossingHeightLimitDoesNotCollapseToPlaceholderHeight() {
        let before = layout(aspect: 1000.0 / 2999.0)
        let after = layout(aspect: 433.0 / 1300.0)
        XCTAssertEqual(before.height, 1199.6, accuracy: 0.001)
        XCTAssertEqual(after.height, 1200)
        XCTAssertEqual(after.contentMode, .fill)
        XCTAssertLessThan(abs(before.height - after.height), 1)
    }

    func testTallMediaReservesCappedHeightBeforeLoading() {
        let frame = layout(aspect: 1 / 4)
        XCTAssertEqual(frame.height, 1200)
        XCTAssertEqual(frame.contentMode, .fill)
    }

    func testExplicitFillKeepsFixedGridHeight() {
        let frame = MediaFrameLayout(availableWidth: 200, aspect: 1 / 4, placeholderAspect: 1, maxHeight: 1200, contentMode: .fill)
        XCTAssertEqual(frame.height, 200)
        XCTAssertEqual(frame.contentMode, .fill)
    }

    func testFullscreenDoesNotForceCropping() {
        let frame = MediaFrameLayout(availableWidth: 400, aspect: 1 / 4, placeholderAspect: 4 / 3, maxHeight: 1200, contentMode: .fit, fullScreen: true)
        XCTAssertEqual(frame.height, 1200)
        XCTAssertEqual(frame.contentMode, .fit)
    }

    func testInvalidMetadataFallsBackToFiniteLayout() {
        for size in [CGSize.zero, CGSize(width: -1, height: 20), CGSize(width: CGFloat.infinity, height: 20)] {
            XCTAssertNil(MediaFrameLayout.aspect(for: size))
        }
        XCTAssertEqual(layout(aspect: .nan).height, 300)
    }

    private func layout(aspect: CGFloat) -> MediaFrameLayout {
        MediaFrameLayout(availableWidth: 400, aspect: aspect, placeholderAspect: 4 / 3, maxHeight: 1200, contentMode: .fit)
    }
}
