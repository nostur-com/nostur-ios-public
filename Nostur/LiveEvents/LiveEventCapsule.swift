//
//  LiveEventCapsule.swift
//  Nostur
//
//  Created by Fabian Lachman on 10/07/2024.
//

import SwiftUI

struct LiveEventCapsule: View {
    @Environment(\.containerID) private var containerID
    @ObservedObject public var liveEvent: NRLiveEvent
    public var onRemove: (String) -> ()
    
    private var canDismiss: Bool {
        liveEvent.pubkey != AccountsState.shared.activeAccountPublicKey || liveEvent.status == "ended"
    }

    private var icon: String {
        switch liveEvent.status {
        case "planned":
            "calendar"
        default:
            "waveform"
        }
    }
    
    var body: some View {
        HStack {
            ZStack(alignment: .leading) {
                ForEach(liveEvent.participantsOrSpeakers.indices, id: \.self) { index in
                    HStack(spacing: 0) {
                        Color.clear
                            .frame(width: CGFloat(index) * 8)
                        PFP(pubkey: liveEvent.participantsOrSpeakers[index].pubkey, nrContact: liveEvent.participantsOrSpeakers[index], size: 30.0)
                    }
                    .id(liveEvent.participantsOrSpeakers[index].pubkey)
                }
            }
            .frame(height: 34.0)
            
            if liveEvent.totalParticipants > 1 {
                Label("\(liveEvent.totalParticipants.description)", systemImage: "person.fill")
                    .labelStyle(CompactLabelStyle())
                    .fontWeightBold()
            }
            
            Text((liveEvent.title ?? liveEvent.summary) ?? "Now live").lineLimit(1)
                .fontWeightBold()
            Spacer()
            Image(systemName: icon)
                .symbolEffectPulse()
        }
        .modifier(LiveCapsuleStyle())
        .modifier(LiveCapsuleGesture(canDismiss: canDismiss, onRemove: { onRemove(liveEvent.capsuleID) }, tap: tap))
        .modifier(LiveCapsuleActions(tap: tap, hide: canDismiss ? { onRemove(liveEvent.capsuleID) } : nil))
    }

    private func tap() {
        liveEvent.open(context: containerID)
    }
}


struct LiveCapsuleActions: ViewModifier {
    let tap: () -> Void
    let hide: (() -> Void)?

    func body(content: Content) -> some View {
        content
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { tap() }
            .modifier { view in
                if let hide {
                    view
                        .accessibilityAction(named: Text("Hide from live banner"), hide)
                        .contextMenu {
                            Button(action: hide) {
                                Label("Hide from live banner", systemImage: "eye.slash")
                            }
                        }
                } else {
                    view
                }
            }
    }
}

struct LiveCapsuleStyle: ViewModifier {
    @Environment(\.theme) private var theme
    @Environment(\.colorScheme) var colorScheme

    func body(content: Content) -> some View {
        content
            .padding(.leading, 2)
            .padding(.trailing, 8)
            .foregroundColor(Color.white)
            .contentShape(Rectangle())
            .modifier {
                if #available(iOS 26.0, *) {
                    $0
                        .glassEffect(colorScheme == .dark
                                   ? .clear.tint(theme.accent.opacity(0.35)).interactive()
                                   : .clear.tint(theme.accent.mix(with: .black, by: 0.1).opacity(0.6)).interactive() // .accent colors on .clear look too bright on light mode for liquid glass tint, so mix with black to make darker
                        )
                }
                else {
                    $0
                        .background(theme.accent)
                        .frame(height: 34.0)
                        .clipShape(.rect(cornerRadius: 30))
                        .frame(height: 44.0)
                }
            }
    }
}

struct LiveCapsuleGesture: ViewModifier {
    let canDismiss: Bool
    let onRemove: () -> Void
    let tap: () -> Void

    @GestureState private var legacyDragOffset: CGFloat = 0
    @State private var translation: CGSize = .zero

    private func upwardDistance(_ translation: CGSize) -> CGFloat {
        let upward = -translation.height
        return upward > abs(translation.width) ? upward : 0
    }

    private func capsuleOffset(_ translation: CGSize) -> CGFloat {
        canDismiss ? -min(upwardDistance(translation), 44) : 0
    }

    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content
                .offset(y: capsuleOffset(translation))
                .gesture(
                    SimultaneousGesture(
                        onChangedWithTranslation: { value in
                            translation = value.translation
                        },
                        onEnded: {
                            let movement = translation
                            resetTranslation()
                            if canDismiss && upwardDistance(movement) > 22 {
                                onRemove()
                            }
                            else if abs(movement.width) < 6 && abs(movement.height) < 6 {
                                tap()
                            }
                        },
                        onCancelled: resetTranslation
                    )
                )
        }
        else {
            content
                .offset(y: legacyDragOffset)
                .simultaneousGesture(
                    TapGesture()
                        .onEnded { tap() }
                        // The capsule moves during the drag. Measure in a coordinate space that stays put.
                        .simultaneously(with: DragGesture(coordinateSpace: .global)
                            .updating($legacyDragOffset) { value, offset, _ in
                                offset = capsuleOffset(value.translation)
                            }
                            .onEnded { value in
                                if canDismiss && upwardDistance(value.translation) > 50 {
                                    onRemove()
                                }
                            }
                        )
                )
        }
    }

    private func resetTranslation() {
        withAnimation(.easeOut(duration: 0.18)) {
            translation = .zero
        }
    }
}

#Preview {
    PreviewContainer({ pe in
        pe.loadContacts()
        pe.loadContactLists()
        pe.loadFollows()
        pe.parseMessages([
            ###"["EVENT","LIVE",{"content":"","created_at":1718076971,"id":"1460f66179e5c33e0d15b580b73773e2965f0548448efe7e22ecc98355e13bb2","kind":30311,"pubkey":"8a0969377e9abfe215e99f02e1789437892526b1d1e0b1ca4ed7cbf88b1cc421","sig":"2eb76ceda6c1345465998fe14cf53da308880fd1cf2f70e6c0d6e248d1a903105301f99f04c8e230272aaf0c8ee5a35c7c2b03cc63e64e62e88b7b55111f3920","tags":[["d","1718063831277"],["title","Corny Chat News"],["summary","Weekly news roundup providing a summary of the weeks headlines and topical discussion regarding Nostr, Lightning, Bitcoin, Geopolitics and Clown World, Humor and more."],["image","https://image.nostr.build/ea30115d83b1d3c303095a0a3349514ca2a88e12b9c5dd7fd92e984502be55f0.jpg"],["service","https://cornychat.com/cornychatnews"],["streaming","https://cornychat.com/cornychatnews"],["starts","1718063831"],["ends","1718080571"],["status","live"],["current_participants","7"],["t","talk"],["t","talk show"],["L","com.cornychat"],["l","cornychat.com","com.cornychat"],["l","audiospace","com.cornychat"],["r","https://cornychat.com/cornychatnews"],["p","50809a53fef95904513a840d4082a92b45cd5f1b9e436d9d2b92a89ce091f164","","Participant"],["p","7cc328a08ddb2afdf9f9be77beff4c83489ff979721827d628a542f32a247c0e","","Participant"],["p","21b419102da8fc0ba90484aec934bf55b7abcf75eedb39124e8d75e491f41a5e","","Room Owner"],["p","52387c6b99cc42aac51916b08b7b51d2baddfc19f2ba08d82a48432849dbdfb2","","Participant"],["p","50de492cfe5472450df1a0176fdf6d915e97cb5d9f8d3eccef7d25ff0a8871de","","Speaker"],["p","9322bd922f20c6fcd9e913454727b3bbc2d096be4811971055a826dda3d4cb0b","","Participant"],["p","cc76679480a4504b963a3809cba60b458ebf068c62713621dda94b527860447d","","Participant"]]}]"###
        ])
    }) {
        if let liveEvent = PreviewFetcher.fetchEvent("1460f66179e5c33e0d15b580b73773e2965f0548448efe7e22ecc98355e13bb2") {
            let nrLiveEvent = NRLiveEvent(event: liveEvent)
            LiveEventCapsule(liveEvent: nrLiveEvent, onRemove: { _ in })
        }
    }
}



struct CompactLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 1) { // Tighten spacing between icon and text
            configuration.icon
                .imageScale(.small)
            configuration.title
                .scaleEffect(0.9)
        }
    }
}
