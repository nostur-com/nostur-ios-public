import SwiftUI

// Save the calendar date independently of the time zone where it was picked.
enum ThisDaySelection: Codable, Equatable {
    case yearAgo
    case custom(year: Int, month: Int, day: Int)

    static var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        return calendar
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
        case let .custom(year, month, day):
            return calendar.date(from: DateComponents(year: year, month: month, day: day)) ?? now
        }
    }

    func window(now: Date = .now, calendar: Calendar = calendar) -> Range<Int> {
        let start = calendar.startOfDay(for: date(now: now, calendar: calendar))
        let end = calendar.date(byAdding: .day, value: 1, to: start)!
        return Int(start.timeIntervalSince1970)..<Int(end.timeIntervalSince1970)
    }
}

struct ThisDayColumn: View {
    @Environment(\.theme) private var theme
    @Environment(\.scenePhase) private var phase
    @State private var now = Date.now
    @State private var editing = false
    let selection: ThisDaySelection
    let save: (ThisDaySelection) -> Void

    var body: some View {
        let window = selection.window(now: now)
        let day = Date(timeIntervalSince1970: Double(window.lowerBound))
        ThisDayFeed(window: window, chooseDate: { editing = true })
            .id(window)
            .safeAreaInset(edge: .top, spacing: 0) {
                dateBar(day)
                    .background(theme.listBackground.ignoresSafeArea(.container, edges: .top))
            }
            .modifier {
                if #available(iOS 16.0, *) {
                    $0.toolbarBackground(theme.listBackground, for: .navigationBar)
                        .toolbarBackground(.visible, for: .navigationBar)
                } else {
                    $0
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

    private func dateBar(_ day: Date) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                stepButton(day, by: -1)
                Spacer(minLength: 0)
                Button { editing = true } label: {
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
                stepButton(day, by: 1)
                    .disabled(ThisDaySelection.calendar.isDateInToday(day) || day > now)
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 8)
            Divider()
        }
    }

    private func stepButton(_ day: Date, by offset: Int) -> some View {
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

    init(window: Range<Int>, chooseDate: @escaping () -> Void) {
        _vm = StateObject(wrappedValue: HotViewModel(day: window))
        self.chooseDate = chooseDate
    }

    var body: some View {
        Hot(chooseDate: chooseDate)
            .environmentObject(vm)
            .modifier {
                if #available(iOS 26.0, *) {
                    $0.toolbar { refreshButton.sharedBackgroundVisibility(.hidden) }
                } else {
                    $0.toolbar { refreshButton }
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
    @State private var relative: Bool
    @State private var date: Date
    let save: (ThisDaySelection) -> Void

    init(selection: ThisDaySelection, save: @escaping (ThisDaySelection) -> Void) {
        _relative = State(initialValue: selection == .yearAgo)
        _date = State(initialValue: selection.date())
        self.save = save
    }

    var body: some View {
        NavigationView {
            ScrollView {
                VStack(spacing: 20) {
                    Picker("Date", selection: $relative) {
                        Text("1 year ago today").tag(true)
                        Text("Custom date").tag(false)
                    }
                    .pickerStyle(.segmented)
                    if relative {
                        VStack(spacing: 8) {
                            Image(systemName: "clock.arrow.circlepath")
                                .font(.largeTitle).foregroundStyle(theme.accent)
                            Text(ThisDaySelection.yearAgo.date(), format: .dateTime.month(.wide).day().year())
                                .font(.title2.bold())
                            Text("Updates every day at midnight.")
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 24)
                    } else {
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
                        save(relative ? .yearAgo : .fixed(date))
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
                $0.presentationDetents([.height(relative ? 320 : 520), .large])
            } else {
                $0
            }
        }
    }
}
