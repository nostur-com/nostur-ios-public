#if targetEnvironment(macCatalyst)
import SwiftUI

struct StreamWindowID: Codable, Hashable {
    let sessionID: UUID
    /// SwiftUI will not open a `WindowGroup(for:)` value again after that window is closed.
    let windowID: UUID

    init(sessionID: UUID, windowID: UUID = UUID()) {
        self.sessionID = sessionID
        self.windowID = windowID
    }

    private enum CodingKeys: String, CodingKey {
        case sessionID
        case windowID
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        sessionID = try container.decode(UUID.self, forKey: .sessionID)
        windowID = try container.decodeIfPresent(UUID.self, forKey: .windowID) ?? UUID()
    }
}

@available(macCatalyst 17.0, *)
struct OpenStreamWindowButton: View {
    @Environment(\.openWindow) private var openWindow
    let sessionID: UUID

    var body: some View {
        Button {
            // A closed WindowGroup value cannot be opened again. Every click needs a new token.
            openWindow(value: StreamWindowID(sessionID: sessionID))
        } label: {
            Label("Open stream in new window", systemImage: "macwindow.badge.plus")
        }
        .help("Open stream in new window")
    }
}

@available(macCatalyst 17.0, *)
struct StreamWindow: View {
    @Environment(\.dismissWindow) private var dismissWindow
    @ObservedObject private var player = AnyPlayerModel.shared
    let id: StreamWindowID?
    /// Session captured when this window took the player. Close uses this, not a later session.
    @State private var ownedSession: UUID?

    var body: some View {
        Group {
            if let ownedSession {
                AppView(streamSessionID: ownedSession)
            } else {
                Color.clear
            }
        }
        .onAppear {
            guard ownedSession == nil else { return }
            guard let id, id.sessionID == player.mediaSessionID else {
                dismissWindow()
                return
            }
            ownedSession = player.beginStreamWindow()
            if ownedSession == nil {
                dismissWindow()
            }
        }
        .onChange(of: player.detachedStreamID) { current in
            guard let ownedSession, current != ownedSession else { return }
            dismissWindow()
        }
        .onDisappear {
            guard let ownedSession else { return }
            player.closeDetachedStream(session: ownedSession)
        }
    }
}
#endif
