#if targetEnvironment(macCatalyst)
import SwiftUI

struct StreamWindowID: Codable, Hashable {
    let sessionID: UUID
}

@available(macCatalyst 17.0, *)
struct OpenStreamWindowButton: View {
    @Environment(\.openWindow) private var openWindow
    let sessionID: UUID

    var body: some View {
        Button {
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

    var body: some View {
        Group {
            if let id {
                AppView(streamSessionID: id.sessionID)
            } else {
                Color.clear
            }
        }
        .onAppear {
            // Wait until the scene exists before removing the main player's surface.
            // Restored windows cannot resume a previous process's playback session.
            guard let id, player.attachStreamWindow(id.sessionID) else {
                dismissWindow()
                return
            }
        }
        .onChange(of: player.detachedStreamID) { current in
            if current != id?.sessionID { dismissWindow() }
        }
        .onDisappear {
            if let id { player.releaseStreamWindow(id.sessionID) }
        }
    }
}
#endif
