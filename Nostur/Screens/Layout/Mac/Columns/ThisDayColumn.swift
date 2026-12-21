import SwiftUI

extension EnvironmentValues {
    @Entry var thisDayQuoteID: String? = nil
}

// Save the calendar date independently of the time zone where it was picked.
enum ThisDaySelection: Codable, Equatable {
    case yearAgo
    case yesterday
    case yearsAgo(Int)
    case daysAgo(Int)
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

    // Keep the original one-year and yesterday cases for saved column layouts.
    static let anniversaries: [Self] = [.yearAgo] + (2...5).map(Self.yearsAgo)
    static let recent: [Self] = [.yesterday, .daysAgo(2), .daysAgo(3)]

    private var offset: DateComponents? {
        switch self {
        case .yearAgo: return DateComponents(year: -1)
        case .yearsAgo(let count): return DateComponents(year: -count)
        case .yesterday: return DateComponents(day: -1)
        case .daysAgo(let count): return DateComponents(day: -count)
        case .custom: return nil
        }
    }

    var relativeTitle: String? {
        guard let offset else { return nil }
        if self == .yesterday { return String(localized: "Yesterday") }
        let formatter = RelativeDateTimeFormatter()
        formatter.formattingContext = .standalone
        return formatter.localizedString(from: offset)
    }

    func date(now: Date = .now, calendar: Calendar = calendar) -> Date {
        if case let .custom(year, month, day) = self {
            return calendar.date(from: DateComponents(year: year, month: month, day: day)) ?? now
        }
        return calendar.date(byAdding: offset ?? DateComponents(), to: now) ?? now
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
        case .yearsAgo(let count):
            return "yearsAgo-\(count)"
        case .daysAgo(let count):
            return "daysAgo-\(count)"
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
        } else {
            self = (Self.anniversaries + Self.recent).first { $0.storageKey == storageKey } ?? .yearAgo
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
                ThisDayDateBar(selection: selection, day: day, now: now, chooseDate: { editing = true }, save: save)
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
                ThisDayEditor(selection: selection, now: now, save: save)
            }
    }
}

private struct ThisDayDateBar: View {
    @Environment(\.theme) private var theme
    let selection: ThisDaySelection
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
                        if let title = selection.relativeTitle {
                            Text(title)
                            Text("·").foregroundStyle(.secondary)
                        } else {
                            Image(systemName: "pin.fill").accessibilityLabel("Custom date")
                        }
                        Text(day, format: .dateTime.month(.abbreviated).day().year())
                    }
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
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
    @State private var choosingCustomDate = false
    @State private var date: Date
    let selection: ThisDaySelection
    let now: Date
    let save: (ThisDaySelection) -> Void

    init(selection: ThisDaySelection, now: Date, save: @escaping (ThisDaySelection) -> Void) {
        self.selection = selection
        self.now = now
        _date = State(initialValue: selection.date(now: now))
        self.save = save
    }

    private func choose(_ value: ThisDaySelection) {
        save(value)
        dismiss()
    }

    private func shortcuts(_ values: [ThisDaySelection]) -> some View {
        ForEach(values, id: \.storageKey) { value in
            Button { choose(value) } label: {
                HStack(spacing: 10) {
                    Image(systemName: "checkmark")
                        .font(.body.bold())
                        .foregroundStyle(theme.accent)
                        .opacity(selection == value ? 1 : 0)
                        .accessibilityHidden(true)
                    Text(value.relativeTitle ?? "")
                    Spacer()
                    Text(value.date(now: now), format: .dateTime.month(.abbreviated).day().year())
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .frame(minHeight: 46)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(selection == value ? .isSelected : [])
        }
    }

    var body: some View {
        NavigationView {
            ScrollView {
                VStack(spacing: 0) {
                    if choosingCustomDate {
                        DatePicker("Date", selection: $date, in: ...Date.now, displayedComponents: .date)
                            .datePickerStyle(.graphical)
                    } else {
                        shortcuts(ThisDaySelection.anniversaries)
                        Divider().padding(.vertical, 6)
                        shortcuts(ThisDaySelection.recent)
                        Divider().padding(.vertical, 6)
                        Button { choosingCustomDate = true } label: {
                            HStack {
                                Label("Custom date", systemImage: "calendar")
                                Spacer()
                                Image(systemName: "chevron.right").font(.footnote.bold())
                            }
                            .frame(minHeight: 46)
                            .contentShape(Rectangle())
                        }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 8)
            }
            .background(theme.listBackground)
            .navigationTitle(choosingCustomDate ? Text("Custom date") : Text("This day on nostr"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if choosingCustomDate {
                        Button { choosingCustomDate = false } label: { Image(systemName: "chevron.backward") }
                            .accessibilityLabel("Back")
                    } else {
                        Button { dismiss() } label: { Image(systemName: "xmark") }
                            .accessibilityLabel("Dismiss")
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if choosingCustomDate {
                        Button { choose(.fixed(date)) } label: { Image(systemName: "checkmark") }
                            .accessibilityLabel("Save")
                    }
                }
            }
        }
        .navigationViewStyle(.stack)
        .tint(theme.accent)
        .modifier {
            if #available(iOS 16.0, *) {
                $0.presentationDetents([.height(540), .large])
            } else {
                $0
            }
        }
    }
}
