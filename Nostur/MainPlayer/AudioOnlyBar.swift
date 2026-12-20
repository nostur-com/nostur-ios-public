//
//  AudioOnlyBar.swift
//  Nostur
//
//  Created by Fabian Lachman on 29/04/2025.
//

import SwiftUI

@available(iOS 26, *)
struct AudioOnlyTabAccessory: ViewModifier {
    @State private var visible = false

    func body(content: Content) -> some View {
        if #available(iOS 26.1, *) {
            // Keep the tab hierarchy stable and only invalidate it when visibility changes.
            let player = AnyPlayerModel.shared
            content
                .tabViewBottomAccessory(isEnabled: visible) {
                    AudioOnlyAccessoryContent()
                }
                .onReceive(player.$viewMode.combineLatest(player.$isShown, player.$isNativePictureInPictureActive)
                    .map { mode, shown, pip in mode == .audioOnlyBar && shown && !pip }
                    .removeDuplicates()) { visible = $0 }
        } else {
            content
        }
    }
}

@available(iOS 26, *)
private struct AudioOnlyAccessoryContent: View {
    @Environment(\.tabViewBottomAccessoryPlacement) private var placement

    var body: some View {
        AudioOnlyControls(compact: placement == .inline)
    }
}

struct AudioOnlyBar: View {
    static var usesTabAccessory: Bool {
        if #available(iOS 26.1, *) {
            return !IS_CATALYST && !IS_DESKTOP_COLUMNS()
        }
        return false
    }

    var body: some View {
        Group {
            if #available(iOS 26, *) {
                AudioOnlyControls()
                    .glassEffect(.regular, in: .capsule)
            } else {
                AudioOnlyControls()
                    .background(.regularMaterial, in: Capsule())
            }
        }
        .padding(.horizontal, 12)
    }
}

private struct AudioOnlyControls: View {
    @Environment(\.theme) private var theme
    @ObservedObject private var vm = AnyPlayerModel.shared
    var compact = false

    private var title: String {
        if let title = vm.nrLiveEvent?.title, !title.isEmpty { return title }
        if let name = vm.nrPost?.anyName, !name.isEmpty { return name }
        if let names = vm.nrLiveEvent?.participantsOrSpeakers.map({ $0.anyName }).joined(separator: ", "), !names.isEmpty {
            return names
        }
        return String(localized: "Untitled")
    }

    var body: some View {
        HStack(spacing: 4) {
            Button {
                withAnimation { vm.toggleViewMode() }
            } label: {
                HStack(spacing: compact ? 6 : 10) {
                    artwork
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                        if !compact, let event = vm.nrLiveEvent {
                            AudioOnlyBarLiveEventDescription(liveEvent: event, title: title)
                        }
                    }
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .accessibilityHint("Expand player")

            Button {
                if vm.didFinishPlaying {
                    vm.replay()
                } else if vm.isPlaying {
                    vm.pauseVideo()
                } else {
                    vm.playVideo()
                }
            } label: {
                Image(systemName: vm.didFinishPlaying ? "arrow.counterclockwise" : vm.isPlaying ? "pause.fill" : "play.fill")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(theme.accent)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(vm.didFinishPlaying ? Text("Replay") : vm.isPlaying ? Text("Pause") : Text("Play"))
        }
        .buttonStyle(.plain)
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .padding(.leading, compact ? 4 : 8)
        .padding(.trailing, compact ? 0 : 4)
    }

    @ViewBuilder private var artwork: some View {
        let size: CGFloat = compact ? 28 : 36
        if let event = vm.nrLiveEvent {
            if !compact, event.participantsOrSpeakers.count > 1 {
                HStack(spacing: -16) {
                    ForEach(event.participantsOrSpeakers.prefix(2), id: \.pubkey) { contact in
                        PFP(pubkey: contact.pubkey, nrContact: contact, size: 30)
                    }
                }
            } else {
                let contact = event.participantsOrSpeakers.first
                PFP(pubkey: contact?.pubkey ?? event.pubkey, nrContact: contact, size: size)
            }
        } else if let post = vm.nrPost {
            PFP(pubkey: post.pubkey, nrContact: post.contact, size: size)
        } else {
            Image(systemName: "waveform")
                .foregroundStyle(theme.accent)
                .frame(width: size, height: size)
        }
    }
}

private struct AudioOnlyBarLiveEventDescription: View {
    @ObservedObject var liveEvent: NRLiveEvent
    let title: String

    var body: some View {
        HStack(spacing: 6) {
            if liveEvent.totalParticipants >= 0 {
                Label("\(liveEvent.totalParticipants.description)", systemImage: "person.fill")
                    .labelStyle(CompactLabelStyle())
                    .monospacedDigit()
                    .fixedSize()
            }
            if let summary = liveEvent.summary, !summary.isEmpty, summary != title {
                Text(summary)
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }
}

#Preview {
    PreviewContainer({ pe in
        pe.loadContacts()
        pe.loadContactLists()
        pe.loadFollows()
        pe.parseMessages([
            ###"["EVENT","sub",{"kind":30311,"id":"7f0ddf8fb370af54a5e2a3c009bc437808a7cc69a4fdc7104d4f0ea2f6dd7f3f","pubkey":"cf45a6ba1363ad7ed213a078e710d24115ae721c9b47bd1ebf4458eaefb4c2a5","created_at":1745898657,"tags":[["d","537a365c-f1ec-44ac-af10-22d14a7319fb"],["title","NoGood Radio"],["summary","NoGood Radio is a 24/7 pirate radio station running on scrap parts and broadcasting from a basement somewhere."],["image","https://blossom.nogood.studio/6d5bb489e87c2f2db2a0fa61fd2bfca9f6d4f50e05b7caf1784644886c0e4ff6"],["status","live"],["p","55f04590674f3648f4cdc9dc8ce32da2a282074cd0b020596ee033d12d385185","wss://relay.zap.stream","host"],["relays","wss://relay.snort.social","wss://nos.lol","wss://relay.damus.io","wss://relay.nostr.band","wss://nostr.land","wss://nostr-pub.wellorder.net","wss://nostr.wine","wss://relay.nostr.bg","wss://nostr.oxtr.dev","wss://relay.fountain.fm"],["starts","1739464332"],["service","https://api.zap.stream/api/nostr"],["streaming","https://data.zap.stream/stream/537a365c-f1ec-44ac-af10-22d14a7319fb.m3u8"],["current_participants","1"],["t","Radio"],["t","24/7"],["t","internal:music"]],"content":"","sig":"ca3fabdf33d0a07f884e4f4f0c63ceae4d3fc31f99c5a370f19b43780cc6aaaf47cd99e5d0bc27219626fae12f3f201b5e8369452e19b1e03818c01c9fe947c2"}]"###
        ])
    }) {
        if let nrPost = PreviewFetcher.fetchNRPost("7f0ddf8fb370af54a5e2a3c009bc437808a7cc69a4fdc7104d4f0ea2f6dd7f3f") {
//            let _ = AnyPlayerModel.shared.nrPost = nrPost
            let _ = AnyPlayerModel.shared.nrLiveEvent = nrPost.nrLiveEvent
            AudioOnlyBar()
        }
    }
}


struct AudioOnlyBarSpace: View {
    @ObservedObject private var apm: AnyPlayerModel = .shared
    
    var body: some View {
        if !AudioOnlyBar.usesTabAccessory, apm.isShown, apm.viewMode == .audioOnlyBar, !apm.isNativePictureInPictureActive {
            // Spacer for OverlayVideo here
            Color.clear
                .frame(height: AUDIOONLYPILL_HEIGHT)
        }
    }
}
