import XCTest
import SwiftUI
@testable import Nostur

final class FollowPackSelectionTests: XCTestCase {
    private func tag(_ key: String, kind: String = "p") -> FastTag {
        (kind, key, nil, nil, nil, nil, nil, nil, nil, nil)
    }

    private func key(_ n: Int) -> String { String(format: "%064x", n) }

    func testPreviewPrioritizesLateFollowsAndCountsUniqueValidKeys() {
        let keys = (0..<800).map(key)
        let tags = keys.map { tag($0) } + [tag(key(798)), tag("invalid"), tag(key(800), kind: "e")]
        let members = FollowPackMembers(tags: tags)
        let preview = members.visibleKeys(following: [key(799), key(798)], expanded: false)
        XCTAssertEqual(preview, [key(798), key(799)] + Array(keys.prefix(8)))
        XCTAssertEqual(members.keys.count, 800)
    }

    func testPreviewKeepsCountingAfterTenFollowsAndDetailUsesSameOrder() {
        let keys = (0..<2010).map(key)
        let tags = keys.map { tag($0) }
        let following = Set(keys.suffix(20))
        let members = FollowPackMembers(tags: tags)
        let preview = members.visibleKeys(following: following, expanded: false)
        let detail = members.visibleKeys(following: following, expanded: true)
        XCTAssertEqual(members.keys.count, keys.count)
        XCTAssertEqual(preview, Array(keys.suffix(20).prefix(10)))
        XCTAssertEqual(detail.count, 2000)
        XCTAssertEqual(detail, Array(keys.suffix(20)) + Array(keys.prefix(1980)))
    }

    func testSmallPackRemovesDuplicatesAndIgnoresInvalidKeys() {
        let tags = [tag(key(1)), tag(key(1)), tag(String(repeating: "g", count: 64))]
        let members = FollowPackMembers(tags: tags)
        let preview = members.visibleKeys(following: [], expanded: false)
        XCTAssertEqual(members.keys.count, 1)
        XCTAssertEqual(preview, [key(1)])
    }

    @MainActor
    func testTenAvatarsRenderAcrossTheEntireStrip() throws {
        guard #available(iOS 16, *) else { throw XCTSkip("ImageRenderer requires iOS 16") }
        let contacts = (0..<10).map { index in
            let contact = NRContact.instance(of: key(10000 + index))
            contact.randomColor = index.isMultiple(of: 2) ? .red : .blue
            return contact
        }
        let names = ListNamesTextRenderer(nrContacts: Array(contacts.prefix(3)), total: 800)
        for width: CGFloat in [275, 420] {
            let strip = FollowPackRowPreview(contacts: contacts, names: names.text)
                .environment(\.availableWidth, 0)
                .frame(width: width)
                .foregroundColor(.white)
                .background(Color.black)
            let image = try XCTUnwrap(ImageRenderer(content: strip).cgImage)
            let context = try XCTUnwrap(CGContext(data: nil, width: image.width, height: image.height,
                bitsPerComponent: 8, bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            let pixels = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
            XCTAssertGreaterThan(image.height, 55)
            // Core Graphics bitmap rows start at the top of the rendered preview.
            let nameStart = 51 * image.width * 4
            XCTAssertTrue((nameStart..<(image.height * image.width * 4)).contains {
                $0 % 4 == 0 && pixels[$0] > 160 && pixels[$0 + 1] > 160 && pixels[$0 + 2] > 160
            })
            let step = width == 275 ? 25 : 30
            for index in 0..<10 {
                let x = index * step + 12
                let offset = (25 * image.width + x) * 4
                XCTAssertGreaterThan(pixels[offset + (index.isMultiple(of: 2) ? 0 : 2)], 180, "Avatar \(index) at width \(width)")
            }
        }
    }
}
