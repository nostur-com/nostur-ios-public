//
//  PostEmbeddedView.swift
//  Nostur
//
//  Created by Fabian Lachman on 15/03/2025.
//

import SwiftUI

struct PostEmbeddedLayout<Content: View>: View {
    @Environment(\.theme) private var theme
    @Environment(\.nxViewingContext) private var nxViewingContext
    @Environment(\.containerID) private var containerID
    @ObservedObject private var nrPost: NRPost
    @ObservedObject private var nrContact: NRContact
    @ObservedObject private var postRowDeletableAttributes: PostRowDeletableAttributes
    private var forceAutoload: Bool
    private var fullWidth: Bool

    private let content: Content
    private let authorAtBottom: Bool
    
    init(nrPost: NRPost, fullWidth: Bool = false, forceAutoload: Bool = false, authorAtBottom: Bool = false, @ViewBuilder _ content: () -> Content) {
        self.nrPost = nrPost
        self.nrContact = if nrPost.kind == 9735, let fromPubkey = nrPost.fromPubkey {
            NRContact.instance(of: fromPubkey)
        } else {
            nrPost.contact
        }
        self.postRowDeletableAttributes = nrPost.postRowDeletableAttributes
        self.forceAutoload = forceAutoload
        self.fullWidth = fullWidth
        self.authorAtBottom = authorAtBottom
        self.content = content()
    }
    
    var body: some View {
        VStack(alignment: .leading) {
            HStack(alignment: .top) { // name + reply + context menu
                VStack(alignment: .leading) { // Name + menu "replying to"
                    if !authorAtBottom {
                        HStack(spacing: 5) {
                            // profile image (use nrContact.pubkey — for kind 9735 this is fromPubkey, not the wallet service)
                            PFP(pubkey: nrContact.pubkey, pictureUrl: nrContact.pictureUrl, size: 20, forceFlat: nxViewingContext.contains(.screenshot))
                                .onTapGesture {
                                    guard !nxViewingContext.contains(.preview) else { return }
                                    navigateToContact(pubkey: nrContact.pubkey, nrContact: nrContact, nrPost: nrPost, context: containerID)
                                }
                            
                            Text(nrContact.anyName) // Name
                                .animation(.easeIn, value: nrContact.anyName)
                                .font(.body)
                                .foregroundColor(.primary)
                                .fontWeightBold()
                                .lineLimit(1)
                                .onTapGesture {
                                    guard !nxViewingContext.contains(.preview) else { return }
                                    navigateToContact(pubkey: nrContact.pubkey, nrContact: nrContact, nrPost: nrPost, context: containerID)
                                }
                                
                            if nrPost.isPrivate {
                                PrivateLabel()
                                    .lineLimit(1)
                                    .infoText("This is a private post. Only you or the intended recipients can see it.")
                            }
                            else if nrPost.isRestricted {
                                RestrictedLabel()
                                    .lineLimit(1)
                                    .infoText("The author has marked this post as restricted.\n\nA restricted post is intended to be sent only to specific relays and should not be rebroadcasted to other relays.")
                            }
                            
                            PossibleImposterLabelView(nrContact: nrContact)
                            
                            Group {
                                Text(verbatim: "·")
                                Ago(nrPost.createdAt)
                                    .equatable()
                                if let via = nrPost.via {
                                    Text("· via \(via)")
                                }
                            }
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                        }
                    }
                    ReplyingToFragmentView(nrPost: nrPost)
                }
                
                Spacer()
                if !authorAtBottom {
                    PostTranslationButton(eventID: nrPost.id)
                        .font(.subheadline)
                }
            }
            VStack(alignment: .leading) {
                content
            }
            if authorAtBottom {
                HStack(spacing: 5) {
                    Spacer()
                    // profile image (use nrContact.pubkey — for kind 9735 this is fromPubkey, not the wallet service)
                    PFP(pubkey: nrContact.pubkey, pictureUrl: nrContact.pictureUrl, size: 20, forceFlat: nxViewingContext.contains(.screenshot))
                        .onTapGesture {
                            guard !nxViewingContext.contains(.preview) else { return }
                            navigateToContact(pubkey: nrContact.pubkey, nrContact: nrContact, nrPost: nrPost, context: containerID)
                        }
                    
                    Text(nrContact.anyName) // Name
                        .animation(.easeIn, value: nrContact.anyName)
                        .font(.body)
                        .foregroundColor(.primary)
                        .fontWeightBold()
                        .lineLimit(1)
                        .onTapGesture {
                            guard !nxViewingContext.contains(.preview) else { return }
                            navigateToContact(pubkey: nrContact.pubkey, nrContact: nrContact, nrPost: nrPost, context: containerID)
                        }
                    
                    if nrPost.isPrivate {
                        PrivateLabel()
                            .lineLimit(1)
                            .infoText("This is a private post. Only you or the intended recipients can see it.")
                    }
                    else if nrPost.isRestricted {
                        RestrictedLabel()
                            .lineLimit(1)
                            .infoText("The author has marked this post as restricted.\n\nA restricted post is intended to be sent only to specific relays and should not be rebroadcasted to other relays.")
                    }
                        
                    PossibleImposterLabelView(nrContact: nrContact)
                    
                    Group {
                        Text(verbatim: "·")
                        Ago(nrPost.createdAt)
                            .equatable()
                        if let via = nrPost.via {
                            Text("· via \(via)")
                        }
                    }
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                }
            }
        }
        .modifier(EmbeddedPostFrame(onTap: navigateToPost))
    }

    private func navigateToPost() {
        guard !nxViewingContext.contains(.preview) else { return }
        navigateTo(nrPost, context: containerID)
    }
}


struct EmbeddedPostFrame: ViewModifier {
    @Environment(\.theme) private var theme
    var onTap: (() -> Void)? = nil

    func body(content: Content) -> some View {
        content
            .padding(.horizontal, 10)
            .padding(.top, 10)
            .padding(.bottom, 5)
            .background(
                theme.listBackground
                    .cornerRadius(8)
                    .modifier { background in
                        if let onTap { background.onTapGesture(perform: onTap) }
                        else { background }
                    }
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(theme.lineColor, lineWidth: 1)
            )
            .clipped()
    }
}
