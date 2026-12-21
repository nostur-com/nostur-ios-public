//
//  NXFeedIndexMappingTests.swift
//  NosturTests
//

import XCTest
@testable import Nostur

final class NXFeedIndexMappingTests: XCTestCase {
    func testSingleSectionMapsRowToItemIndex() {
        let sectionCounts = [20]
        let itemCount = 20

        XCTAssertEqual(
            NXFeedIndexMapping.itemIndex(
                for: IndexPath(item: 7, section: 0),
                sectionCounts: sectionCounts,
                itemCount: itemCount
            ),
            7
        )
        XCTAssertEqual(
            NXFeedIndexMapping.indexPath(
                forItemIndex: 7,
                sectionCounts: sectionCounts,
                itemCount: itemCount
            ),
            IndexPath(item: 7, section: 0)
        )
    }

    func testSingleSectionIgnoresPaginationRow() {
        let sectionCounts = [21]
        let itemCount = 20

        XCTAssertEqual(
            NXFeedIndexMapping.itemIndex(
                for: IndexPath(item: 4, section: 0),
                sectionCounts: sectionCounts,
                itemCount: itemCount
            ),
            4
        )
        XCTAssertNil(
            NXFeedIndexMapping.itemIndex(
                for: IndexPath(item: 20, section: 0),
                sectionCounts: sectionCounts,
                itemCount: itemCount
            )
        )
    }

    func testOneItemPerSectionUsesSectionAsItemIndex() {
        let sectionCounts = Array(repeating: 1, count: 12)
        let itemCount = 12

        XCTAssertEqual(
            NXFeedIndexMapping.itemIndex(
                for: IndexPath(item: 0, section: 5),
                sectionCounts: sectionCounts,
                itemCount: itemCount
            ),
            5
        )
        XCTAssertEqual(
            NXFeedIndexMapping.indexPath(
                forItemIndex: 5,
                sectionCounts: sectionCounts,
                itemCount: itemCount
            ),
            IndexPath(item: 0, section: 5)
        )
    }

    func testContentSectionCanFollowAHeaderSection() {
        let sectionCounts = [0, 15]
        let itemCount = 15

        XCTAssertEqual(
            NXFeedIndexMapping.itemIndex(
                for: IndexPath(item: 3, section: 1),
                sectionCounts: sectionCounts,
                itemCount: itemCount
            ),
            3
        )
        XCTAssertEqual(
            NXFeedIndexMapping.indexPath(
                forItemIndex: 3,
                sectionCounts: sectionCounts,
                itemCount: itemCount
            ),
            IndexPath(item: 3, section: 1)
        )
    }

    func testWalksSectionsWithALeadingEmptySectionAndPagination() {
        let sectionCounts = [0, 16]
        let itemCount = 15

        XCTAssertEqual(
            NXFeedIndexMapping.indexPath(
                forItemIndex: 14,
                sectionCounts: sectionCounts,
                itemCount: itemCount
            ),
            IndexPath(item: 14, section: 1)
        )
        XCTAssertNil(
            NXFeedIndexMapping.itemIndex(
                for: IndexPath(item: 15, section: 1),
                sectionCounts: sectionCounts,
                itemCount: itemCount
            )
        )
    }

    func testLeadingSingletonSectionIsAHeaderNotAPost() {
        let sectionCounts = [1, 20]
        let itemCount = 20

        XCTAssertEqual(
            NXFeedIndexMapping.indexPath(
                forItemIndex: 0,
                sectionCounts: sectionCounts,
                itemCount: itemCount
            ),
            IndexPath(item: 0, section: 1)
        )
        XCTAssertEqual(
            NXFeedIndexMapping.itemIndex(
                for: IndexPath(item: 0, section: 1),
                sectionCounts: sectionCounts,
                itemCount: itemCount
            ),
            0
        )
        XCTAssertNil(
            NXFeedIndexMapping.itemIndex(
                for: IndexPath(item: 0, section: 0),
                sectionCounts: sectionCounts,
                itemCount: itemCount
            )
        )
    }

    func testItemsInsertedAboveDetectsPrepend() {
        let oldIDs = ["a", "b", "c"]
        let newIDs = ["n1", "n2", "a", "b", "c"]

        XCTAssertTrue(
            NXFeedIndexMapping.itemsInsertedAbove(oldIDs: oldIDs, newIDs: newIDs, anchorID: "b")
        )
        XCTAssertFalse(
            NXFeedIndexMapping.itemsInsertedAbove(oldIDs: oldIDs, newIDs: newIDs, anchorID: "missing")
        )
        XCTAssertFalse(
            NXFeedIndexMapping.itemsInsertedAbove(oldIDs: oldIDs, newIDs: oldIDs, anchorID: "b")
        )
    }

    func testAnchorIndexShiftedDetectsInsertAndRemoveAbove() {
        let oldIDs = ["a", "b", "c"]

        XCTAssertTrue(
            NXFeedIndexMapping.anchorIndexShifted(
                oldIDs: oldIDs,
                newIDs: ["n1", "a", "b", "c"],
                anchorID: "b"
            )
        )
        XCTAssertTrue(
            NXFeedIndexMapping.anchorIndexShifted(
                oldIDs: ["n1", "a", "b", "c"],
                newIDs: oldIDs,
                anchorID: "b"
            )
        )
        XCTAssertFalse(
            NXFeedIndexMapping.anchorIndexShifted(
                oldIDs: oldIDs,
                newIDs: oldIDs,
                anchorID: "b"
            )
        )
        XCTAssertFalse(
            NXFeedIndexMapping.anchorIndexShifted(
                oldIDs: oldIDs,
                newIDs: ["a", "b"],
                anchorID: "missing"
            )
        )
    }

    func testAlreadySeenBannerInSameSectionIsNotAPost() {
        let sectionCounts = [22]
        let itemCount = 20
        let leading = 1

        XCTAssertNil(
            NXFeedIndexMapping.itemIndex(
                for: IndexPath(item: 0, section: 0),
                sectionCounts: sectionCounts,
                itemCount: itemCount,
                leadingNonPostRows: leading
            )
        )
        XCTAssertEqual(
            NXFeedIndexMapping.itemIndex(
                for: IndexPath(item: 1, section: 0),
                sectionCounts: sectionCounts,
                itemCount: itemCount,
                leadingNonPostRows: leading
            ),
            0
        )
        XCTAssertEqual(
            NXFeedIndexMapping.indexPath(
                forItemIndex: 0,
                sectionCounts: sectionCounts,
                itemCount: itemCount,
                leadingNonPostRows: leading
            ),
            IndexPath(item: 1, section: 0)
        )
        XCTAssertNil(
            NXFeedIndexMapping.itemIndex(
                for: IndexPath(item: 21, section: 0),
                sectionCounts: sectionCounts,
                itemCount: itemCount,
                leadingNonPostRows: leading
            )
        )
    }

    func testBannerAndPaginationSectionsDoNotInventAnExtraHeader() {
        for counts in [[1, 20, 2], [1, 20, 1, 1], [1, 22], [23]] {
            let firstPost = NXFeedIndexMapping.indexPath(forItemIndex: 0,
                sectionCounts: counts, itemCount: 20, leadingNonPostRows: 1, trailingNonPostRows: 2)
            let expected = counts.count == 1 ? IndexPath(item: 1, section: 0) : IndexPath(item: 0, section: 1)
            XCTAssertEqual(firstPost, expected, "Sections: \(counts)")
            for index in 0..<20 {
                let path = NXFeedIndexMapping.indexPath(forItemIndex: index,
                    sectionCounts: counts, itemCount: 20, leadingNonPostRows: 1, trailingNonPostRows: 2)!
                XCTAssertEqual(NXFeedIndexMapping.itemIndex(for: path,
                    sectionCounts: counts, itemCount: 20, leadingNonPostRows: 1, trailingNonPostRows: 2), index)
            }
            let footer = IndexPath(item: counts.last! - 1, section: counts.count - 1)
            XCTAssertNil(NXFeedIndexMapping.itemIndex(for: footer,
                sectionCounts: counts, itemCount: 20, leadingNonPostRows: 1, trailingNonPostRows: 2))
        }
    }

    func testUncommittedPostsCannotResolveToPaginationRows() {
        XCTAssertNil(NXFeedIndexMapping.indexPath(forItemIndex: 19,
            sectionCounts: [1, 19, 2], itemCount: 20, leadingNonPostRows: 1, trailingNonPostRows: 2))
        XCTAssertNil(NXFeedIndexMapping.itemIndex(for: IndexPath(item: 0, section: 2),
            sectionCounts: [1, 19, 2], itemCount: 20, leadingNonPostRows: 1, trailingNonPostRows: 2))
    }

    func testRealHeaderAndBannerStillMapPastBothWithPagination() {
        for counts in [[1, 1, 20, 2], [1, 21, 2]] {
            let expected = counts.count == 4 ? IndexPath(item: 0, section: 2) : IndexPath(item: 1, section: 1)
            XCTAssertEqual(NXFeedIndexMapping.indexPath(forItemIndex: 0,
                sectionCounts: counts, itemCount: 20, leadingNonPostRows: 1, trailingNonPostRows: 2), expected)
        }
    }

    func testAlreadySeenBannerAsOwnSectionThenPosts() {
        let sectionCounts = [1, 20]
        let itemCount = 20
        let leading = 1

        XCTAssertNil(
            NXFeedIndexMapping.itemIndex(
                for: IndexPath(item: 0, section: 0),
                sectionCounts: sectionCounts,
                itemCount: itemCount,
                leadingNonPostRows: leading
            )
        )
        XCTAssertEqual(
            NXFeedIndexMapping.itemIndex(
                for: IndexPath(item: 0, section: 1),
                sectionCounts: sectionCounts,
                itemCount: itemCount,
                leadingNonPostRows: leading
            ),
            0
        )
        XCTAssertEqual(
            NXFeedIndexMapping.indexPath(
                forItemIndex: 0,
                sectionCounts: sectionCounts,
                itemCount: itemCount,
                leadingNonPostRows: leading
            ),
            IndexPath(item: 0, section: 1)
        )
    }

    func testOneItemPerSectionSkipsAlreadySeenBanner() {
        let sectionCounts = Array(repeating: 1, count: 14)
        let itemCount = 12
        let leading = 1

        XCTAssertNil(
            NXFeedIndexMapping.itemIndex(
                for: IndexPath(item: 0, section: 0),
                sectionCounts: sectionCounts,
                itemCount: itemCount,
                leadingNonPostRows: leading
            )
        )
        XCTAssertEqual(
            NXFeedIndexMapping.itemIndex(
                for: IndexPath(item: 0, section: 1),
                sectionCounts: sectionCounts,
                itemCount: itemCount,
                leadingNonPostRows: leading
            ),
            0
        )
        XCTAssertEqual(
            NXFeedIndexMapping.indexPath(
                forItemIndex: 11,
                sectionCounts: sectionCounts,
                itemCount: itemCount,
                leadingNonPostRows: leading
            ),
            IndexPath(item: 0, section: 12)
        )
        XCTAssertNil(
            NXFeedIndexMapping.itemIndex(
                for: IndexPath(item: 0, section: 13),
                sectionCounts: sectionCounts,
                itemCount: itemCount,
                leadingNonPostRows: leading
            )
        )
    }

    func testOffsetFromVisibleTopIsIndependentOfTopInset() {
        let atTopWithoutBanner = NXFeedViewport.offsetFromVisibleTop(
            itemMinY: 0,
            contentOffsetY: -59,
            insetTop: 59
        )
        let atTopWithBanner = NXFeedViewport.offsetFromVisibleTop(
            itemMinY: 0,
            contentOffsetY: -109,
            insetTop: 109
        )

        XCTAssertEqual(atTopWithoutBanner, 0)
        XCTAssertEqual(atTopWithBanner, 0)
    }

    func testPreservingVisibleContentWhenLiveBannerAppears() {
        // At top: offset == -inset. Banner adds 50pt. Stay at the new top.
        XCTAssertEqual(
            NXFeedViewport.contentOffset(
                preservingVisibleContent: -59,
                oldInsetTop: 59,
                newInsetTop: 109
            ),
            -109
        )

        // Mid-feed: keep the same content under the visible top.
        XCTAssertEqual(
            NXFeedViewport.contentOffset(
                preservingVisibleContent: 500,
                oldInsetTop: 59,
                newInsetTop: 109
            ),
            450
        )
    }
}

extension NXFeedIndexMappingTests {
    func testBatchLookupRoundTripsAcrossHeadersEmptySectionsAndPartialUpdates() {
        for counts in [[0], [8], [0, 1, 0, 6, 2], [1, 2, 0, 5], [1, 0, 1, 1, 1, 1, 1]] {
            for itemCount in 0...10 {
                for leading in 0...1 {
                    for trailing in [0, 2] {
                        let mapping = NXFeedIndexMapping(sectionCounts: counts, itemCount: itemCount,
                                                         leadingNonPostRows: leading, trailingNonPostRows: trailing)
                        let expected = Dictionary(uniqueKeysWithValues: (0..<itemCount).compactMap { index in
                            NXFeedIndexMapping.indexPath(forItemIndex: index, sectionCounts: counts,
                                                        itemCount: itemCount, leadingNonPostRows: leading,
                                                        trailingNonPostRows: trailing).map { ($0, index) }
                        })
                        for section in counts.indices {
                            for item in 0...counts[section] {
                                let path = IndexPath(item: item, section: section)
                                XCTAssertEqual(mapping.itemIndex(for: path), expected[path])
                            }
                        }
                        XCTAssertNil(mapping.itemIndex(for: IndexPath(item: 0, section: counts.count)))
                    }
                }
            }
        }
    }

    func testTopEdgeSkipsChromeAndMissingFramesAndKeepsFirstTie() {
        let mapping = NXFeedIndexMapping(sectionCounts: [1, 6, 2], itemCount: 5,
                                         leadingNonPostRows: 1, trailingNonPostRows: 2)
        let paths = [IndexPath(item: 0, section: 0), IndexPath(item: 1, section: 2)] +
            [0, 3, 5, 1, 4, 2].map { IndexPath(item: $0, section: 1) }
        let frames: [Int: CGFloat] = [1: 0, 2: 90, 3: 150, 4: 90]
        func anchor(_ top: CGFloat) -> Int? {
            mapping.topEdgePost(in: paths, visibleTopY: top) { path in
                XCTAssertEqual(path.section, 1)
                XCTAssertGreaterThan(path.item, 0)
                return frames[path.item].map { CGRect(x: 0, y: $0, width: 390, height: 100) }
            }?.index
        }
        XCTAssertEqual(anchor(95), 3)
        XCTAssertEqual(anchor(-50), 0)
        XCTAssertEqual(anchor(149.5), 2)
        XCTAssertNil(anchor(250))
    }
}

final class ProfileFetchBatcherTests: XCTestCase {
    func testGroupsDuplicatesAndSkipsCancelledAndReceivedProfiles() {
        let sent = expectation(description: "profile batch")
        let batcher = ProfileFetchBatcher { keys in
            XCTAssertEqual(keys, ["needed"])
            sent.fulfill()
        }
        batcher.received("cached")
        batcher.enqueue(["cached", "needed", "cancelled", "arrived"])
        batcher.enqueue(["needed"])
        batcher.cancel(["cancelled"])
        batcher.received("arrived")
        wait(for: [sent], timeout: 2)
    }

    func testContinuousEnqueuesDoNotPostponeFirstBatch() {
        let sent = expectation(description: "first batch while scrolling")
        let batcher = ProfileFetchBatcher { keys in
            if keys.contains("first") { sent.fulfill() }
        }
        let scrolling = DispatchSource.makeTimerSource(queue: .global())
        scrolling.schedule(deadline: .now(), repeating: .milliseconds(10))
        scrolling.setEventHandler { batcher.enqueue(["next"]) }
        scrolling.resume()
        defer { scrolling.cancel() }
        batcher.enqueue(["first"])
        wait(for: [sent], timeout: 1)
    }
}
