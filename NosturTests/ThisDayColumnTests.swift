import Foundation
import Testing
@testable import Nostur

struct ThisDayColumnTests {
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 3600)!
        return calendar
    }

    @Test func detailReturnsSkipFreshnessChecksUntilFeedChanges() {
        var visit = HotFeedAppearance()
        let first = visit.beginVisit()
        let afterDetail = visit.beginVisit()
        visit.leaveFeed()
        let afterTabSwitch = visit.beginVisit()
        var newDate = HotFeedAppearance()
        let afterDateChange = newDate.beginVisit()
        #expect(first)
        #expect(!afterDetail)
        #expect(afterTabSwitch)
        #expect(afterDateChange)
    }

    @Test func exactLocalDay() {
        let day = ThisDaySelection.custom(year: 2025, month: 1, day: 1).window(calendar: calendar)
        #expect(day == 1735686000..<1735772400)
        let predicate = HotViewModel.dayPredicate(day)
        for timestamp in [day.lowerBound - 1, day.lowerBound, day.upperBound - 1, day.upperBound] {
            #expect(predicate.evaluate(with: ["created_at": timestamp]) == day.contains(timestamp))
        }
    }

    @Test func relativeDateRollsOverAndHandlesLeapDay() throws {
        let leap = try #require(calendar.date(from: DateComponents(year: 2024, month: 2, day: 29, hour: 12)))
        let next = leap.addingTimeInterval(86400)
        let relative = ThisDaySelection.yearAgo
        #expect(relative.window(now: leap, calendar: calendar) == ThisDaySelection.custom(year: 2023, month: 2, day: 28).window(calendar: calendar))
        #expect(relative.window(now: next, calendar: calendar) == ThisDaySelection.custom(year: 2023, month: 3, day: 1).window(calendar: calendar))
        let fixed = ThisDaySelection.fixed(leap, calendar: calendar)
        #expect(fixed.window(now: leap, calendar: calendar) == fixed.window(now: next, calendar: calendar))
    }

    @Test func yesterdayRollsOverAtLocalMidnight() throws {
        let midnight = try #require(calendar.date(from: DateComponents(year: 2026, month: 1, day: 1)))
        let yesterday = ThisDaySelection.yesterday
        #expect(yesterday.window(now: midnight, calendar: calendar) == ThisDaySelection.custom(year: 2025, month: 12, day: 31).window(calendar: calendar))
        #expect(yesterday.window(now: midnight.addingTimeInterval(-1), calendar: calendar) == ThisDaySelection.custom(year: 2025, month: 12, day: 30).window(calendar: calendar))
    }

    @Test func shortcutsAdvanceAfterTwoDaysAway() throws {
        let now = try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: 31, hour: 21)))
        let resumed = try #require(calendar.date(byAdding: .day, value: 2, to: now))
        for (index, shortcut) in ThisDaySelection.anniversaries.enumerated() {
            let before = ThisDaySelection.custom(year: 2025 - index, month: 12, day: 31)
            let after = ThisDaySelection.custom(year: 2026 - index, month: 1, day: 2)
            #expect(shortcut.window(now: now, calendar: calendar) == before.window(calendar: calendar))
            #expect(shortcut.window(now: resumed, calendar: calendar) == after.window(calendar: calendar))
        }
        let threeDays = ThisDaySelection.daysAgo(3)
        #expect(threeDays.window(now: resumed, calendar: calendar) == ThisDaySelection.custom(year: 2026, month: 12, day: 30).window(calendar: calendar))
        #expect(ThisDaySelection.fixed(now, calendar: calendar).relativeTitle == nil)
    }

    @Test func storedSelectionRoundTrips() throws {
        let selections = ThisDaySelection.anniversaries + ThisDaySelection.recent + [.custom(year: 2023, month: 5, day: 10)]
        for selection in selections {
            #expect(ThisDaySelection(storageKey: selection.storageKey) == selection)
            let data = try JSONEncoder().encode(MacColumnType.thisDay(selection))
            #expect(try JSONDecoder().decode(MacColumnType.self, from: data) == .thisDay(selection))
        }
        #expect(ThisDaySelection(storageKey: "nope") == .yearAgo)
    }

    @Test func savedColumnsKeepIndependentDates() throws {
        let columns = [MacColumnConfig(type: .hot), MacColumnConfig(type: .thisDay(.yearAgo)),
                       MacColumnConfig(type: .thisDay(.yesterday)),
                       MacColumnConfig(type: .thisDay(.custom(year: 2023, month: 5, day: 10)))]
        let data = try JSONEncoder().encode(MacListStateSerialized(columns: columns))
        #expect(try JSONDecoder().decode(MacListStateSerialized.self, from: data).columns == columns)
    }

    @Test func quoteOpeningOnlyAppliesToTheFeaturedPost() throws {
        let now = try #require(calendar.date(from: DateComponents(year: 2026, month: 5, day: 1, hour: 12)))
        let anniversary = ThisDaySelection.yearAgo.date(now: now, calendar: calendar)
        func opening(_ date: Date, row: String?) -> String? {
            ThisDaySelection.quoteOpening(for: date, postID: "post", rowID: row, now: now, calendar: calendar)
        }
        #expect(opening(anniversary, row: nil) == nil)
        #expect(opening(anniversary, row: "other") == nil)
        #expect(opening(anniversary, row: "post") == String(localized: "One year ago today") + " #ThisDayOnNostr")
        let yesterday = ThisDaySelection.yesterday.date(now: now, calendar: calendar)
        #expect(opening(yesterday, row: "post")?.contains("#") == false)
        let custom = anniversary.addingTimeInterval(-86400)
        #expect(opening(custom, row: "post")?.contains(custom.formatted(date: .long, time: .omitted)) == true)
    }

    @Test func customAnniversaryKeepsDateAndAddsHashtag() throws {
        let now = try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: 18, hour: 12)))
        let post = try #require(calendar.date(from: DateComponents(year: 2023, month: 12, day: 18, hour: 16)))
        func opening(_ date: Date) -> String? {
            ThisDaySelection.quoteOpening(for: date, postID: "post", rowID: "post", now: now, calendar: calendar)
        }
        let formatted = post.formatted(date: .long, time: .omitted)
        #expect(opening(post) == String(localized: "From \(formatted)") + " #ThisDayOnNostr")
        #expect(opening(post.addingTimeInterval(-86400))?.contains("#") == false)
        #expect(opening(now)?.contains("#") == false)
    }

    @MainActor
    @Test func openingDoesNotReplaceOrPersistOverAnExistingDraft() {
        let original = Drafts.shared.activeDocument
        let vm = NewPostModel()
        vm.typingTextModel.loadDocument(ComposerDraft())
        vm.loadQuotingEvent(initialText: "Opening")
        #expect(vm.typingTextModel.text == "Opening\n\n")
        vm.flushDraft()
        #expect(Drafts.shared.activeDocument == original)
        vm.typingTextModel.loadDocument(ComposerDraft(text: "Already writing"))
        vm.loadQuotingEvent(initialText: "Opening")
        #expect(vm.typingTextModel.text == "Already writing")
    }
}
