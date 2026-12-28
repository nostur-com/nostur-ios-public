//
//  Kind32267.swift
//  Nostur
//
//  NIP-82 software application listing, rendered as a normal thread row.
//

import SwiftUI
import Nuke
import NukeUI

struct Kind32267: View {
    @Environment(\.nxViewingContext) private var nxViewingContext
    @Environment(\.theme) private var theme
    @Environment(\.containerID) private var containerID
    @Environment(\.availableWidth) private var availableWidth
    @Environment(\.openURL) private var openURL

    private let nrPost: NRPost
    private let hideFooter: Bool
    private let missingReplyTo: Bool
    private var connect: ThreadConnectDirection? = nil
    private let isReply: Bool
    private let isDetail: Bool
    private let isEmbedded: Bool
    private let fullWidth: Bool
    private let forceAutoload: Bool

    private var listing: SoftwareApplication.Listing {
        SoftwareApplication.parse(fastTags: nrPost.fastTags, dTag: nrPost.dTag)
    }

    init(
        nrPost: NRPost,
        hideFooter: Bool = true,
        missingReplyTo: Bool = false,
        connect: ThreadConnectDirection? = nil,
        isReply: Bool = false,
        isDetail: Bool = false,
        isEmbedded: Bool = false,
        fullWidth: Bool,
        forceAutoload: Bool = false
    ) {
        self.nrPost = nrPost
        self.hideFooter = hideFooter
        self.missingReplyTo = missingReplyTo
        self.connect = connect
        self.isReply = isReply
        self.isDetail = isDetail
        self.isEmbedded = isEmbedded
        self.fullWidth = fullWidth
        self.forceAutoload = forceAutoload
    }

    var body: some View {
        if isEmbedded {
            PostEmbeddedLayout(nrPost: nrPost) {
                listingBody
            }
        }
        else {
            PostLayout(
                nrPost: nrPost,
                hideFooter: hideFooter,
                missingReplyTo: missingReplyTo,
                connect: connect,
                isReply: isReply,
                isDetail: isDetail,
                fullWidth: fullWidth,
                forceAutoload: forceAutoload,
                nxViewingContext: nxViewingContext,
                containerID: containerID,
                theme: theme,
                availableWidth: availableWidth
            ) {
                listingBody
            }
        }
    }

    @ViewBuilder
    private var listingBody: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .top, spacing: 10) {
                appIcon(size: 44)
                VStack(alignment: .leading, spacing: 3) {
                    Text(listing.name)
                        .fontWeightBold()
                        .lineLimit(2)
                    Text(String(localized: "App listing", comment: "Label identifying a kind 32267 software application card"))
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                    if let summary = listing.summary {
                        Text(summary)
                            .lineLimit(isDetail ? nil : 3)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }

            if let zapstorePageURL = listing.zapstorePageURL {
                Button {
                    guard !nxViewingContext.contains(.preview) else { return }
                    openURL(zapstorePageURL)
                } label: {
                    Text(String(localized: "View on Zapstore", comment: "Link from an app listing card to the Zapstore web page for that app"))
                        .font(.subheadline)
                        .foregroundColor(theme.accent)
                }
                .buttonStyle(.plain)
                .disabled(nxViewingContext.contains(.preview))
                .padding(.top, 2)
                .accessibilityLabel(String(localized: "View on Zapstore", comment: "Link from an app listing card to the Zapstore web page for that app"))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(accessibilityLabel)
    }

    private var accessibilityLabel: String {
        var parts = [
            listing.name,
            String(localized: "App listing", comment: "Label identifying a kind 32267 software application card")
        ]
        if let summary = listing.summary {
            parts.append(summary)
        }
        parts.append(nrPost.contact.anyName)
        return parts.joined(separator: ", ")
    }

    @ViewBuilder
    private func appIcon(size: CGFloat) -> some View {
        Group {
            if let url = listing.iconURL {
                LazyImage(
                    request: ImageRequest(
                        url: url,
                        processors: [.resize(width: size)],
                        options: SettingsStore.shared.lowDataMode ? [.returnCacheDataDontLoad] : [],
                        userInfo: [.scaleKey: UIScreen.main.scale]
                    )
                ) { state in
                    if let image = state.image {
                        image.resizable().aspectRatio(contentMode: .fill)
                    }
                    else if state.isLoading {
                        ProgressView()
                    }
                    else {
                        placeholderIcon
                    }
                }
                .pipeline(ImageProcessing.shared.content)
            }
            else {
                placeholderIcon
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .accessibilityHidden(true)
    }

    private var placeholderIcon: some View {
        Image(systemName: "app.fill")
            .resizable()
            .aspectRatio(contentMode: .fit)
            .foregroundStyle(.secondary)
            .padding(8)
            .background(theme.secondaryBackground)
    }
}
