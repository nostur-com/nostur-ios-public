//
//  Kind34259.swift
//  Nostur
//
//  Addressable rating. The comment and stars render here. A publication
//  subject links to a kind-31990 app that advertises a web handler.
//

import SwiftUI

struct Kind34259: View {
    @Environment(\.nxViewingContext) private var nxViewingContext
    @Environment(\.theme) private var theme: Theme
    @Environment(\.availableWidth) private var availableWidth
    @Environment(\.containerID) private var containerID

    private let nrPost: NRPost
    private let hideFooter: Bool
    private let missingReplyTo: Bool
    private var connect: ThreadConnectDirection? = nil
    private let isReply: Bool
    private let isDetail: Bool
    private let isEmbedded: Bool
    private let fullWidth: Bool

    init(nrPost: NRPost, hideFooter: Bool = true, missingReplyTo: Bool = false, connect: ThreadConnectDirection? = nil, isReply: Bool = false, isDetail: Bool = false, isEmbedded: Bool = false, fullWidth: Bool, forceAutoload: Bool = false) {
        self.nrPost = nrPost
        self.hideFooter = hideFooter
        self.missingReplyTo = missingReplyTo
        self.connect = connect
        self.isReply = isReply
        self.isDetail = isDetail
        self.isEmbedded = isEmbedded
        self.fullWidth = fullWidth
    }

    private var rating: BookRating {
        BookRating.parse(content: nrPost.content, fastTags: nrPost.fastTags)
    }

    var body: some View {
        if isEmbedded {
            PostEmbeddedLayout(nrPost: nrPost) {
                ratingBody
            }
        }
        else {
            PostLayout(nrPost: nrPost, hideFooter: hideFooter, missingReplyTo: missingReplyTo, connect: connect, isReply: isReply, isDetail: isDetail, fullWidth: fullWidth, forceAutoload: true, nxViewingContext: nxViewingContext, containerID: containerID, theme: theme, availableWidth: availableWidth) {
                ratingBody
            }
        }
    }

    @ViewBuilder
    private var ratingBody: some View {
        VStack(alignment: .leading, spacing: 8) {
            if rating.starScore != nil || rating.comment != nil {
                VStack(alignment: .leading, spacing: 4) {
                    if let score = rating.starScore {
                        stars(score)
                    }
                    if let comment = rating.comment {
                        Text(comment)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .fixedSize(horizontal: false, vertical: true)
                            .lineLimit(isDetail ? nil : 8)
                    }
                }
            }
            if let subject = rating.subject {
                PublicationSubjectRow(subject: subject, ratingEventId: nrPost.id, preferredReaderName: nrPost.via)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func stars(_ score: Double) -> some View {
        HStack(spacing: 4) {
            ForEach(0..<5, id: \.self) { index in
                RatingStarMark(fill: min(1, max(0, score - Double(index))), accent: theme.accent, empty: theme.secondary)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(starAccessibilityLabel(score))
    }

    private func starAccessibilityLabel(_ score: Double) -> String {
        if score.rounded() == score {
            return "\(Int(score)) out of 5"
        }
        return String(format: "%.1f out of 5", score)
    }
}

/// Five-point star drawn to the edges of its frame, so the row lines up with the comment.
private struct RatingStarMark: View {
    var fill: Double
    var accent: Color
    var empty: Color

    private let side: CGFloat = 22

    var body: some View {
        ZStack {
            RatingStar()
                .fill(fill >= 1 ? accent : empty.opacity(0.35))
            if fill > 0, fill < 1 {
                RatingStar()
                    .fill(accent)
                    .mask {
                        HStack(spacing: 0) {
                            Rectangle().frame(width: side * fill)
                            Spacer(minLength: 0)
                        }
                    }
            }
        }
        .frame(width: side, height: side)
    }
}

private struct RatingStar: Shape {
    func path(in rect: CGRect) -> Path {
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let outer = min(rect.width, rect.height) / 2
        let inner = outer * 0.5
        var path = Path()
        for index in 0..<10 {
            let radius = index.isMultiple(of: 2) ? outer : inner
            let angle = (Double(index) * 36 - 90) * .pi / 180
            let point = CGPoint(
                x: center.x + CGFloat(cos(angle)) * radius,
                y: center.y + CGFloat(sin(angle)) * radius
            )
            if index == 0 {
                path.move(to: point)
            }
            else {
                path.addLine(to: point)
            }
        }
        path.closeSubpath()
        return path
    }
}

private struct PublicationSubjectRow: View {
    @Environment(\.theme) private var theme
    @Environment(\.openURL) private var openURL
    @ObservedObject private var settings: SettingsStore = .shared

    let subject: BookRating.Subject
    let ratingEventId: String
    var preferredReaderName: String?

    @StateObject private var vm = FetchVM<PublicationSummary>(timeout: 1.5, debounceTime: 0.05, backlogDebugName: "BookRating")
    @StateObject private var readers = UnknownKindModel()

    private var title: String {
        if case .ready(let summary) = vm.state { return summary.title }
        return "Publication"
    }

    private var author: String? {
        if case .ready(let summary) = vm.state { return summary.author }
        return nil
    }

    private var showPlaceholder: Bool {
        switch vm.state {
        case .initializing, .loading, .altLoading:
            return true
        default:
            return false
        }
    }

    private let iconColumn: CGFloat = 22
    private let iconGap: CGFloat = 8

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .center, spacing: iconGap) {
                    cardIcon("book.closed", theme.secondary)
                    Text(title)
                        .font(.subheadline)
                        .fontWeight(.semibold)
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .modifier {
                            if showPlaceholder {
                                $0.redacted(reason: .placeholder)
                            }
                            else {
                                $0
                            }
                        }
                }
                if let author {
                    Text(author)
                        .font(.caption)
                        .foregroundStyle(theme.secondary)
                        .lineLimit(2)
                        .padding(.leading, iconColumn + iconGap)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            ForEach(readerApps) { app in
                Button {
                    openURL(app.openUrl)
                } label: {
                    HStack(alignment: .center, spacing: iconGap) {
                        cardIcon("arrow.up.forward.app", theme.accent)
                        Text(readLabel(app.name))
                            .font(.subheadline)
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .buttonStyle(.plain)
                .foregroundStyle(theme.accent)
                .accessibilityLabel("\(readLabel(app.name)), \(title)")
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(theme.secondaryBackground)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .onAppear {
            load()
            loadReaders()
        }
    }

    private var readerApps: [SuggestedApp] {
        guard case .ready((let apps, _)) = readers.state else { return [] }
        guard let preferred = preferredReaderName?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !preferred.isEmpty,
              let index = apps.firstIndex(where: { $0.name.lowercased() == preferred }) else { return apps }
        var ordered = apps
        ordered.insert(ordered.remove(at: index), at: 0)
        return ordered
    }

    private func cardIcon(_ name: String, _ color: Color) -> some View {
        Image(systemName: name)
            .font(.system(size: 16))
            .foregroundStyle(color)
            .frame(width: iconColumn, height: 20)
            .accessibilityHidden(true)
    }

    private func readLabel(_ name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Read" : "Read in \(trimmed)"
    }

    private func loadReaders() {
        guard case .loading = readers.state else { return }
        readers.load(
            unknownKind: subject.kind,
            eventId: "",
            pubkey: subject.pubkey,
            dTag: subject.definition,
            alt: nil,
            relays: subject.relay.map { [$0] } ?? []
        )
    }

    private func load() {
        switch vm.state {
        case .ready, .loading, .altLoading:
            return
        default:
            break
        }
        let kind = subject.kind
        let pubkey = subject.pubkey
        let definition = subject.definition
        let address = subject.aTag
        let hintedRelay = subject.relay
        let ratingEventId = ratingEventId

        let fetchParams: FetchVM.FetchParams = (
            prio: true,
            req: { [weak vm] taskId in
                bg().perform { [weak vm] in
                    guard let vm else { return }
                    if let event = Event.fetchReplacableEvent(kind, pubkey: pubkey, definition: definition, context: bg()) {
                        vm.ready(PublicationSummary(event: event))
                    }
                    else {
                        req(RM.getArticle(pubkey: pubkey, kind: Int(kind), definition: definition, subscriptionId: taskId))
                    }
                }
            },
            onComplete: { [weak vm] _, event in
                guard let vm else { return }
                if case .ready(_) = vm.state { return }
                if let event, event.aTag == address {
                    vm.ready(PublicationSummary(event: event))
                }
                else if let event = Event.fetchReplacableEvent(kind, pubkey: pubkey, definition: definition, context: bg()) {
                    vm.ready(PublicationSummary(event: event))
                }
                else if (settings.followRelayHints && vpnGuardOK()) && [.initializing, .loading].contains(vm.state) {
                    vm.altFetch()
                }
                else {
                    vm.timeout()
                }
            },
            altReq: { taskId in
                let message = RM.getArticle(pubkey: pubkey, kind: Int(kind), definition: definition, subscriptionId: taskId)
                req(message, relayType: .SEARCH)
                guard settings.followRelayHints, vpnGuardOK() else { return }
                bg().perform {
                    var hints = Set(hintedRelay.map { [$0] } ?? [])
                    if let rating = Event.fetchEvents([ratingEventId], context: bg()).first {
                        hints.formUnion(rating.relays_)
                    }
                    let relays = Array(hints.prefix(3)).filter { $0.hasPrefix("ws") }
                    DispatchQueue.main.async {
                        for relay in relays {
                            ConnectionPool.shared.sendEphemeralMessage(message, relay: relay)
                        }
                    }
                }
            }
        )
        vm.setFetchParams(fetchParams)
        vm.fetch()
    }
}

private extension BookRating.Subject {
    var aTag: String {
        ATag(kind: kind, pubkey: pubkey, definition: definition).aTag
    }
}
