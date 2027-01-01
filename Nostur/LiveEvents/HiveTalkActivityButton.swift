import SwiftUI

struct HiveTalkActivityButton: View {
    @Environment(\.theme) private var theme
    let activity: HiveTalkActivity
    let compact: Bool
    var onHide: (() -> Void)?

    var body: some View {
        if compact {
            HStack(spacing: 6) {
                PFP(pubkey: activity.owner, size: 30)
                    .frame(height: 34)
                Text(verbatim: activity.title)
                    .fontWeightBold()
                    .lineLimit(1)
                    .frame(maxWidth: 150, alignment: .leading)
                switch activity.state {
                case .live(let count):
                    Label(String(count), systemImage: "person.fill")
                        .labelStyle(CompactLabelStyle())
                        .font(.subheadline)
                    Image(systemName: "waveform").symbolEffectPulse().accessibilityLabel("Live")
                case .scheduled(let date):
                    Text(date, format: Calendar.current.isDateInToday(date)
                         ? .dateTime.hour().minute() : .dateTime.month(.abbreviated).day())
                        .font(.subheadline)
                        .fixedSize()
                    Image(systemName: "calendar").accessibilityLabel("Scheduled")
                }
            }
            .fixedSize(horizontal: true, vertical: false)
            .modifier(LiveCapsuleStyle())
            .modifier(LiveCapsuleGesture(canDismiss: true, onRemove: { onHide?() }, tap: open))
            .accessibilityElement(children: .combine)
            .modifier(LiveCapsuleActions(tap: open, hide: onHide))
        } else {
            HStack(spacing: 0) {
                Button(action: open) {
                    HStack(spacing: 12) {
                        PFP(pubkey: activity.owner, size: 46)
                        VStack(alignment: .leading, spacing: 5) {
                            Text(verbatim: activity.title).font(.headline)
                            HStack {
                                Text("HiveTalk")
                                status
                            }
                            .foregroundColor(theme.accent)
                            if let summary = activity.summary, !summary.isEmpty {
                                Text(verbatim: summary).foregroundColor(.secondary).lineLimit(3)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.leading, 12)
                    .padding(.vertical, 12)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                LiveRowOptionsMenu(capsule: LiveCapsule(id: activity.capsuleID), webURL: hiveTalkLink, pubkey: activity.owner)
                    .padding(.trailing, 4)
            }
        }
    }

    private func open() {
        AppSheetsModel.shared.hiveTalk = HiveTalkSheet(room: activity.room, activity: activity)
    }

    private var hiveTalkLink: String {
        let name = activity.room.id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? activity.room.id
        return "https://honey.hivetalk.org/meet/\(name)"
    }

    @ViewBuilder private var status: some View {
        switch activity.state {
        case .live(let count):
            Image(systemName: "waveform").accessibilityLabel("Live")
            Label(String(count), systemImage: "person.fill")
        case .scheduled(let date):
            Image(systemName: "calendar").accessibilityLabel("Scheduled")
            Text(date, format: .dateTime.month(.abbreviated).day().hour().minute())
        }
    }
}
