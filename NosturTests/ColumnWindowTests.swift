import Foundation
import Testing
@testable import Nostur

struct ColumnWindowTests {
    @MainActor
    @Test func detailOpeningWidthsApplyOnlyOnce() throws {
        let post = ColumnWindow.newConfiguration(detail: .post("post"))
        let article = ColumnWindow.newConfiguration(detail: .article("article"))
        let profile = ColumnWindow.newConfiguration(detail: .profile("profile"))
        let width = try #require(ColumnWindow.takeOpeningWidth(for: post.id))
        #expect(width == 420)
        #expect(DIMENSIONS.availablePostDetailRowImageWidth(width) == 360)
        let frame = CGRect(x: 0, y: 0, width: 384, height: 672)
        #expect(ColumnWindow.openingFrame(systemFrame: frame, contentWidth: 480, targetWidth: width)?.width == 336)
        #expect(ColumnWindow.takeOpeningWidth(for: post.id) == nil)
        #expect(ColumnWindow.takeOpeningWidth(for: article.id) == 420)
        #expect(ColumnWindow.takeOpeningWidth(for: profile.id) == nil)
        let restored = try JSONDecoder().decode(MacColumnConfig.self, from: JSONEncoder().encode(article))
        #expect(ColumnWindow.takeOpeningWidth(for: restored.id) == nil)
    }

    @Test func detailWindowsRestoreTheirDestinationIndependently() throws {
        for detail in [MacWindowDetail.post("event"), .article("article"), .profile("pubkey")] {
            let first = MacColumnConfig(detail: detail)
            let second = MacColumnConfig(detail: detail)
            #expect(first.id != second.id)
            let data = try JSONEncoder().encode(first)
            let restored = try JSONDecoder().decode(MacColumnConfig.self, from: data)
            #expect(restored.id == first.id)
            #expect(restored.detail == detail)
        }
    }

    @Test func columnSavedBeforeDetailWindowsStillDecodes() throws {
        let json = #"{"id":"BA2A6E5B-CF90-4A4E-8ABF-1AB5A47FE981","type":{"hot":{}}}"#
        let restored = try JSONDecoder().decode(MacColumnConfig.self, from: Data(json.utf8))
        #expect(restored.type == .hot)
        #expect(restored.detail == nil)
    }

    @Test func savedFramesSurviveRelaunchAndDiscardingAColumn() throws {
        let suite = "ColumnWindowTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let main = MacWindowFrame(columnSession: nil, defaults: defaults)
        let column = MacWindowFrame(columnSession: "first", defaults: defaults)
        let original = CGRect(x: 80, y: 120, width: 1300, height: 900)
        let moved = original.offsetBy(dx: -1500, dy: -75)
        let detached = CGRect(x: 32, y: 45, width: 370, height: 625)
        main.save(original, isFullScreen: false)
        main.save(moved, isFullScreen: false)
        column.save(detached, isFullScreen: false)

        let reopened = try #require(UserDefaults(suiteName: suite))
        #expect(MacWindowFrame(columnSession: nil, defaults: reopened).saved == moved)
        #expect(MacWindowFrame(columnSession: "first", defaults: reopened).saved == detached)
        #expect(MacWindowFrame(columnSession: "second", defaults: reopened).saved == nil)
        column.discardColumn()
        #expect(column.saved == nil)
        #expect(main.saved == moved)
    }

    @Test func transientFramesDoNotReplaceLastWindowedSize() throws {
        let suite = "ColumnWindowTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let main = MacWindowFrame(columnSession: nil, defaults: defaults)
        let frame = CGRect(x: 70, y: 25, width: 1024, height: 768)
        main.save(frame, isFullScreen: false)
        main.save(CGRect(x: 0, y: 0, width: 1920, height: 1080), isFullScreen: true)
        for invalid in [CGRect.null, .zero, .infinite, CGRect(x: CGFloat.nan, y: 0, width: 800, height: 600)] {
            main.save(invalid, isFullScreen: false)
        }
        #expect(main.saved == frame)
    }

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
