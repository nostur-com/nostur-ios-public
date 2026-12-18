import SwiftUI

extension EnvironmentValues {
    @Entry var thisDayQuoteID: String? = nil
}

// Save the calendar date independently of the time zone where it was picked.
enum ThisDaySelection: Codable, Equatable {
    case yearAgo
    case yesterday
    case custom(year: Int, month: Int, day: Int)

    static var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        return calendar
    }

    static func quoteOpening(for date: Date, postID: String, rowID: String?,
                             now: Date = .now, calendar: Calendar = calendar) -> String? {
        guard rowID == postID else { return nil }
        let yearsAgo = calendar.component(.year, from: now) - calendar.component(.year, from: date)
        let isAnniversary = yearsAgo > 0 && calendar.date(byAdding: .year, value: -yearsAgo, to: now)
            .map { calendar.isDate(date, inSameDayAs: $0) } == true
        let formatted = date.formatted(date: .long, time: .omitted)
        let opening = isAnniversary && yearsAgo == 1
            ? String(localized: "One year ago today")
            : String(localized: "From \(formatted)", comment: "Opening line of a quote post, followed by a calendar date")
        return isAnniversary ? opening + " #ThisDayOnNostr" : opening
    }

    static func fixed(_ date: Date, calendar: Calendar = calendar) -> Self {
        .custom(year: calendar.component(.year, from: date),
                month: calendar.component(.month, from: date),
                day: calendar.component(.day, from: date))
    }

    func date(now: Date = .now, calendar: Calendar = calendar) -> Date {
        switch self {
        case .yearAgo:
            return calendar.date(byAdding: .year, value: -1, to: now) ?? now
        case .yesterday:
            return calendar.date(byAdding: .day, value: -1, to: now) ?? now
        case let .custom(year, month, day):
            return calendar.date(from: DateComponents(year: year, month: month, day: day)) ?? now
        }
    }

    func window(now: Date = .now, calendar: Calendar = calendar) -> Range<Int> {
        let start = calendar.startOfDay(for: date(now: now, calendar: calendar))
        let end = calendar.date(byAdding: .day, value: 1, to: start)!
        return Int(start.timeIntervalSince1970)..<Int(end.timeIntervalSince1970)
    }

    /// Stable UserDefaults value for the single iPhone Home feed selection.
    var storageKey: String {
        switch self {
        case .yearAgo:
            return "yearAgo"
        case .yesterday:
            return "yesterday"
        case let .custom(year, month, day):
            return String(format: "%04d-%02d-%02d", year, month, day)
        }
    }

    init(storageKey: String) {
        let parts = storageKey.split(separator: "-")
        if parts.count == 3,
           let year = Int(parts[0]), let month = Int(parts[1]), let day = Int(parts[2]),
           (1...12).contains(month), (1...31).contains(day) {
            self = .custom(year: year, month: month, day: day)
        } else if storageKey == "yesterday" {
            self = .yesterday
        } else {
            self = .yearAgo
        }
    }
}

struct ThisDayColumn: View {
    let selection: ThisDaySelection
    let save: (ThisDaySelection) -> Void

    var body: some View {
        ThisDayBrowser(selection: selection, save: save, stylesColumnHeader: true)
    }
}

/// The iPhone Home feed. One saved selection, shared with the column's date controls.
struct ThisDayHomeFeed: View {
    @AppStorage("this_day_selection") private var storedSelection = ThisDaySelection.yearAgo.storageKey

    var body: some View {
        ThisDayBrowser(selection: ThisDaySelection(storageKey: storedSelection)) { selection in
            storedSelection = selection.storageKey
        }
    }
}

private struct ThisDayBrowser: View {
    @Environment(\.theme) private var theme
    @Environment(\.scenePhase) private var phase
    @State private var now = Date.now
    @State private var editing = false
    let selection: ThisDaySelection
    let save: (ThisDaySelection) -> Void
    var stylesColumnHeader = false

    var body: some View {
        let window = selection.window(now: now)
        let day = Date(timeIntervalSince1970: Double(window.lowerBound))
        ThisDayFeed(window: window, chooseDate: { editing = true }, showsRefreshButton: stylesColumnHeader)
            .id(window)
            .safeAreaInset(edge: .top, spacing: 0) {
                ThisDayDateBar(day: day, now: now, chooseDate: { editing = true }, save: save)
                    .background(theme.listBackground.ignoresSafeArea(.container, edges: .top))
            }
            .modifier { content in
                if stylesColumnHeader {
                    if #available(iOS 16.0, *) {
                        content.toolbarBackground(theme.listBackground, for: .navigationBar)
                            .toolbarBackground(.visible, for: .navigationBar)
                    } else {
                        content
                    }
                } else {
                    content
                }
            }
            .onAppear { now = .now }
            .onChange(of: phase) { if $0 == .active { now = .now } }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.significantTimeChangeNotification)) { _ in now = .now }
            .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in now = .now }
            .sheet(isPresented: $editing) {
                ThisDayEditor(selection: selection, save: save)
            }
    }
}

private struct ThisDayDateBar: View {
    @Environment(\.theme) private var theme
    let day: Date
    let now: Date
    let chooseDate: () -> Void
    let save: (ThisDaySelection) -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                stepButton(by: -1)
                Spacer(minLength: 0)
                Button(action: chooseDate) {
                    HStack(spacing: 6) {
                        Image(systemName: "calendar")
                        Text(day, format: .dateTime.month(.abbreviated).day().year())
                            .lineLimit(1)
                    }
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(theme.accent)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .accessibilityHint("Choose a date")
                Spacer(minLength: 0)
                stepButton(by: 1)
                    .disabled(ThisDaySelection.calendar.isDateInToday(day) || day > now)
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 8)
            Divider()
        }
    }

    private func stepButton(by offset: Int) -> some View {
        Button {
            let calendar = ThisDaySelection.calendar
            if let next = calendar.date(byAdding: .day, value: offset, to: day) {
                save(.fixed(next))
            }
        } label: {
            Image(systemName: offset < 0 ? "chevron.left" : "chevron.right")
                .font(.body.weight(.semibold))
                .foregroundStyle(theme.accent)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(offset < 0 ? Text("Previous day") : Text("Next day"))
    }
}

private struct ThisDayFeed: View {
    @StateObject private var vm: HotViewModel
    let chooseDate: () -> Void
    let showsRefreshButton: Bool

    init(window: Range<Int>, chooseDate: @escaping () -> Void, showsRefreshButton: Bool) {
        _vm = StateObject(wrappedValue: HotViewModel(day: window))
        self.chooseDate = chooseDate
        self.showsRefreshButton = showsRefreshButton
    }

    var body: some View {
        Hot(isColumn: showsRefreshButton, chooseDate: chooseDate)
            .environmentObject(vm)
            .modifier { content in
                if showsRefreshButton {
                    if #available(iOS 26.0, *) {
                        content.toolbar { refreshButton.sharedBackgroundVisibility(.hidden) }
                    } else {
                        content.toolbar { refreshButton }
                    }
                } else {
                    content
                }
            }
    }

    private var refreshButton: some ToolbarContent {
        ToolbarItem(placement: .navigationBarTrailing) {
            if vm.state == .ready || vm.state == .timeout {
                Button(String(localized: "Refresh"), systemImage: "arrow.clockwise") {
                    vm.reload()
                }
            }
        }
    }
}

private struct ThisDayEditor: View {
    @Environment(\.theme) private var theme
    @Environment(\.dismiss) private var dismiss
    @State private var relative: ThisDaySelection?
    @State private var date: Date
    let save: (ThisDaySelection) -> Void

    init(selection: ThisDaySelection, save: @escaping (ThisDaySelection) -> Void) {
        if case .custom = selection {
            _relative = State(initialValue: nil)
        } else {
            _relative = State(initialValue: selection)
        }
        _date = State(initialValue: selection.date())
        self.save = save
    }

    private func option(_ title: LocalizedStringKey, _ value: ThisDaySelection?) -> some View {
        Button {
            relative = value
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "checkmark")
                    .font(.body.bold())
                    .foregroundStyle(theme.accent)
                    .opacity(relative == value ? 1 : 0)
                    .accessibilityHidden(true)
                Text(title)
                Spacer()
                if let value {
                    Text(value.date(), format: .dateTime.month(.abbreviated).day().year())
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(minHeight: 48)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(relative == value ? .isSelected : [])
    }

    var body: some View {
        NavigationView {
            ScrollView {
                VStack(spacing: 0) {
                    option("1 year ago today", .yearAgo)
                    Divider()
                    option("Yesterday", .yesterday)
                    Divider()
                    option("Custom date", nil)
                    if relative == nil {
                        DatePicker("Date", selection: $date, in: ...Date.now, displayedComponents: .date)
                            .datePickerStyle(.graphical)
                    }
                }
                .padding(20)
            }
            .background(theme.listBackground)
            .navigationTitle("This day on nostr")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }
                        .accessibilityLabel("Cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        save(relative ?? .fixed(date))
                        dismiss()
                    } label: { Image(systemName: "checkmark") }
                    .accessibilityLabel("Save")
                }
            }
        }
        .navigationViewStyle(.stack)
        .tint(theme.accent)
        .modifier {
            if #available(iOS 16.0, *) {
                $0.presentationDetents([.height(relative == nil ? 620 : 270), .large])
            } else {
                $0
            }
        }
    }
}
