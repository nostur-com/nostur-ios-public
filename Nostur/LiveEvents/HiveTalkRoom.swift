import SwiftUI
import LiveKit
import UserNotifications

private final class HiveTalkAudio: NSObject, ObservableObject, RoomDelegate {
    lazy var room = Room(delegate: self)
    @Published var subscriptionFailed = false

    func roomDidConnect(_ room: Room) {
        for participant in room.remoteParticipants.values {
            subscribe(participant)
        }
    }

    func roomDidReconnect(_ room: Room) {
        roomDidConnect(room)
    }

    func room(_ room: Room, participantDidConnect participant: RemoteParticipant) {
        subscribe(participant)
    }

    private func subscribe(_ participant: RemoteParticipant) {
        for case let track as RemoteTrackPublication in participant.audioTracks {
            subscribe(track)
        }
    }

    func room(_ room: Room, participant: RemoteParticipant, didPublishTrack publication: RemoteTrackPublication) {
        guard publication.kind == .audio else { return }
        subscribe(publication)
    }

    private func subscribe(_ publication: RemoteTrackPublication) {
        Task { @MainActor in
            do {
                try await publication.set(subscribed: true)
            } catch {
                if room.connectionState == .connected { subscriptionFailed = true }
            }
        }
    }
}

struct HiveTalkSheet: Identifiable {
    let room: HiveTalk
    var activity: HiveTalkActivity?
    var id: String { activity?.id ?? room.id }
}

struct HiveTalkRoom: View {
    let meeting: HiveTalk
    let activity: HiveTalkActivity?
    let account: CloudAccount
    @Environment(\.dismiss) private var dismiss
    @StateObject private var audio = HiveTalkAudio()
    @State private var showJoinOptions = false
    @State private var guest = true
    @State private var name = ""
    @State private var joining = false
    @State private var joined = false
    @State private var failure: String?

    private func meetingDetails(_ activity: HiveTalkActivity) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 16) {
                Text(verbatim: activity.title)
                    .font(.title2.bold())
                    .fixedSize(horizontal: false, vertical: true)
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 12) {
                        PFP(pubkey: activity.owner, size: 28)
                        ContactName(pubkey: activity.owner)
                    }
                    if case .scheduled(let start) = activity.state {
                        HStack(spacing: 12) {
                            Image(systemName: "calendar").frame(width: 28)
                            Text(start, format: .dateTime.weekday(.abbreviated).month().day().hour().minute().timeZone())
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .font(.subheadline.weight(.medium))
                if let summary = activity.summary?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !summary.isEmpty, summary != activity.title {
                    Text(verbatim: summary)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .listRowInsets(EdgeInsets(top: 20, leading: 20, bottom: 20, trailing: 20))
        }
    }

    @ViewBuilder private var joinOptions: some View {
        Section {
            if account.isFullAccount {
                Toggle("Join as guest", isOn: $guest)
            }
            if guest {
                TextField("Guest name", text: $name)
            } else {
                Text(account.anyName)
            }
        } header: {
            Text(meeting.id)
        } footer: {
            Text("Audio only. Your microphone starts muted.")
        }
        if let failure { Text(failure).foregroundColor(.red) }
        Button {
            joining = true
        } label: {
            if joining { ProgressView() }
            else { Label("Join HiveTalk", systemImage: "headphones") }
        }
    }

    var body: some View {
        NavigationView {
            Group {
                if joined {
                    VStack {
                        if audio.subscriptionFailed {
                            Text("Some audio could not be connected. Leave and rejoin to retry.")
                                .foregroundColor(.red)
                                .padding()
                        }
                        HiveTalkParticipants(room: audio.room)
                    }
                } else {
                    Form {
                        if let activity {
                            meetingDetails(activity)
                        }
                        if let activity, case .scheduled(let start) = activity.state {
                            Section {
                                VStack(spacing: 0) {
                                    HiveTalkReminderButton(activity: activity, start: start)
                                    Button {
                                        withAnimation { showJoinOptions.toggle() }
                                    } label: {
                                        HStack(spacing: 12) {
                                            Image(systemName: "headphones").frame(width: 28)
                                            Text("Join options")
                                            Spacer()
                                            Image(systemName: "chevron.down")
                                                .font(.footnote.weight(.semibold))
                                                .foregroundStyle(.secondary)
                                                .rotationEffect(.degrees(showJoinOptions ? 180 : 0))
                                        }
                                        .frame(minHeight: 52)
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityValue(showJoinOptions ? Text("Expanded") : Text("Collapsed"))
                                }
                                .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 0, trailing: 20))
                            }
                            if showJoinOptions { joinOptions }
                        } else {
                            joinOptions
                        }
                    }
                    .disabled(joining)
                }
            }
            .navigationTitle(joined ? meeting.id : "HiveTalk")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: {
                        Image(systemName: joined ? "phone.down.fill" : "xmark")
                            .foregroundColor(joined ? .red : .primary)
                    }
                    .accessibilityLabel(joined ? Text("Leave room") : Text("Cancel"))
                }
            }
        }
        .navigationViewStyle(.stack)
        .task(id: joining) {
            guard joining else { return }
            defer { joining = false }
            failure = nil
            do {
                guard LiveKitVoiceSession.shared.room.connectionState == .disconnected else {
                    throw HiveTalk.JoinError(message: String(localized: "Leave your current audio room first."))
                }
                let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
                let participant = guest ? (trimmed.isEmpty ? "Guest_\(Int.random(in: 1000...9999))" : trimmed) : account.anyName
                let credentials = try await meeting.credentials(name: participant, account: guest ? nil : account)
                try Task.checkCancellation()
                try await audio.room.connect(url: credentials.url, token: credentials.token,
                                             connectOptions: ConnectOptions(autoSubscribe: false))
                try Task.checkCancellation()
                joined = true
            } catch {
                await audio.room.disconnect()
                if !Task.isCancelled { failure = error.localizedDescription }
            }
        }
        .onDisappear {
            let room = audio.room
            Task { await room.disconnect() }
        }
    }
}

private struct HiveTalkParticipants: View {
    @ObservedObject var room: Room
    @State private var changingMic = false
    @State private var micError: String?

    var body: some View {
        VStack {
            if room.isRecording { Label("Recording", systemImage: "record.circle").foregroundColor(.red) }
            if room.connectionState == .disconnected {
                Text("Disconnected")
            } else {
                if room.connectionState != .connected { Text("Reconnecting…") }
                List {
                    HiveTalkParticipant(participant: room.localParticipant)
                    ForEach(room.remoteParticipants.values.sorted { ($0.name ?? "") < ($1.name ?? "") }, id: \.identity) {
                        HiveTalkParticipant(participant: $0)
                    }
                }
                if let micError { Text(micError).foregroundColor(.red) }
                if room.localParticipant.permissions.canPublish {
                    Button {
                        changingMic = true
                        micError = nil
                        Task {
                            defer { changingMic = false }
                            do {
                                try await room.localParticipant.setMicrophone(enabled: !room.localParticipant.isMicrophoneEnabled())
                            } catch { micError = error.localizedDescription }
                        }
                    } label: {
                        if room.localParticipant.isMicrophoneEnabled() {
                            Label("Mute", systemImage: "mic.slash.fill")
                        } else {
                            Label("Unmute", systemImage: "mic.fill")
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(changingMic || room.connectionState != .connected)
                    .padding()
                } else {
                    Text("Listen only")
                }
            }
        }
    }
}

private struct HiveTalkParticipant: View {
    @ObservedObject var participant: Participant

    var body: some View {
        HStack {
            Text(participant.name ?? participant.attributes["petname"] ?? "Guest")
            if participant is LocalParticipant { Text("(You)").foregroundColor(.secondary) }
            Spacer()
            Image(systemName: participant.isSpeaking ? "waveform" : participant.isMicrophoneEnabled() ? "mic" : "mic.slash")
                .foregroundColor(participant.isSpeaking ? .green : .secondary)
        }
    }
}

struct HiveTalkReminder {
    let activity: HiveTalkActivity
    let start: Date

    var id: String { "hivetalk.\(activity.id)" }

    func request(now: Date) -> UNNotificationRequest? {
        guard start > now, let path = activity.room.id.addingPercentEncoding(withAllowedCharacters: .alphanumerics) else { return nil }
        let early = start.addingTimeInterval(-300)
        let fire = early > now ? early : start
        let content = UNMutableNotificationContent()
        content.title = activity.title
        content.body = early > now ? String(localized: "HiveTalk starts in 5 minutes") : String(localized: "HiveTalk starts now")
        content.sound = .default
        content.userInfo = ["tapDestination": "HiveTalk", "room": "https://honey.hivetalk.org/meet/\(path)",
                            "starts": start.timeIntervalSince1970]
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let components = calendar.dateComponents([.timeZone, .year, .month, .day, .hour, .minute, .second], from: fire)
        let trigger = UNCalendarNotificationTrigger(dateMatching: components, repeats: false)
        return UNNotificationRequest(identifier: id, content: content, trigger: trigger)
    }
}

private struct HiveTalkReminderButton: View {
    let activity: HiveTalkActivity
    let start: Date
    @Environment(\.scenePhase) private var phase
    @State private var pendingStart: Double?
    @State private var pendingFire: Date?
    @State private var busy = true
    @State private var errorText: String?

    private var reminder: HiveTalkReminder { HiveTalkReminder(activity: activity, start: start) }
    private var center: UNUserNotificationCenter { .current() }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { context in
            if start > context.date {
                let scheduled = pendingStart == start.timeIntervalSince1970
                VStack(alignment: .leading, spacing: 0) {
                    Toggle(isOn: Binding(get: { scheduled }, set: { enabled in
                        errorText = nil
                        if enabled {
                            busy = true
                            Task { await schedule() }
                        } else {
                            center.removePendingNotificationRequests(withIdentifiers: [reminder.id])
                            pendingStart = nil
                            pendingFire = nil
                        }
                    })) {
                        HStack(spacing: 12) {
                            Image(systemName: scheduled ? "bell.fill" : "bell")
                                .frame(width: 28)
                            if pendingStart != nil && !scheduled {
                                Text("Update reminder")
                            } else if scheduled ? (pendingFire ?? start) < start : start.timeIntervalSince(context.date) > 300 {
                                Text("Remind me 5 min before")
                            } else {
                                Text("Remind me at start")
                            }
                        }
                    }
                    .toggleStyle(.switch)
                    .disabled(busy)
                    .frame(minHeight: 52)
                    if let errorText {
                        Text(errorText).font(.footnote).foregroundStyle(.red)
                            .padding(.bottom, 12)
                    }
                    Divider()
                }
            }
        }
        .task(id: phase) {
            guard phase == .active else { return }
            let requests = await center.pendingNotificationRequests()
            guard !Task.isCancelled else { return }
            let pending = requests.first { $0.identifier == reminder.id }
            pendingStart = pending?.content.userInfo["starts"] as? Double
            pendingFire = (pending?.trigger as? UNCalendarNotificationTrigger)?.nextTriggerDate()
            busy = false
        }
    }

    @MainActor private func schedule() async {
        defer { busy = false }
        errorText = nil
        do {
            guard try await center.requestAuthorization(options: [.alert, .sound]) else {
                errorText = String(localized: "Allow notifications for Nostur in Settings to set a reminder.")
                return
            }
            guard let request = reminder.request(now: .now) else { return }
            try await center.add(request)
            pendingStart = start.timeIntervalSince1970
            pendingFire = (request.trigger as? UNCalendarNotificationTrigger)?.nextTriggerDate()
        } catch {
            errorText = error.localizedDescription
        }
    }
}
