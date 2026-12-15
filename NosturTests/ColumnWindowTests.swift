import Foundation
import Testing
@testable import Nostur

struct ColumnWindowTests {
    @MainActor
    @Test func openingWidthsAreIndependentAndConsumedOnce() throws {
        let first = ColumnWindow.newConfiguration(type: .hot, title: nil, width: 285.5)
        let second = ColumnWindow.newConfiguration(type: .hot, title: nil, width: 412)
        #expect(ColumnWindow.takeOpeningWidth(for: second.id) == 412)
        #expect(ColumnWindow.takeOpeningWidth(for: first.id) == 285.5)
        let restored = try JSONDecoder().decode(MacColumnConfig.self, from: JSONEncoder().encode(first))
        #expect(ColumnWindow.takeOpeningWidth(for: restored.id) == nil)
    }

    @MainActor
    @Test func openingFrameUsesCatalystScaleAndKeepsPositionAndHeight() {
        let frame = CGRect(x: -600, y: 80, width: 384, height: 672)
        #expect(ColumnWindow.openingFrame(systemFrame: frame, contentWidth: 480, targetWidth: 350)
                == CGRect(x: -600, y: 80, width: 280, height: 672))
        #expect(ColumnWindow.openingFrame(systemFrame: frame, contentWidth: 0, targetWidth: 350) == nil)
        let narrow = ColumnWindow.newConfiguration(type: .search, title: nil, width: 120)
        #expect(ColumnWindow.takeOpeningWidth(for: narrow.id) == ColumnWindow.minimumSize.width)
    }

    @Test func matchingFeedsHaveIndependentWindowIdentities() throws {
        let type = MacColumnType.hashtags(["swift", "art"], wotEnabled: true)
        let source = MacColumnConfig(type: type)
        var window = MacColumnConfig(type: source.type, title: source.title)
        #expect(Set([source, window]).count == 2)
        let data = try JSONEncoder().encode(window)
        #expect(try JSONDecoder().decode(MacColumnConfig.self, from: data) == window)

        window.type = .search
        #expect(source.type == type)
    }

    @MainActor
    @Test func presentationsStayInTheirWindow() {
        let first = AppSheetsModel()
        let second = AppSheetsModel()
        first.readOnlySheetVisible = true
        #expect(!second.readOnlySheetVisible)
        #expect(first.browser !== second.browser)
    }
}
