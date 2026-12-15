//
//  RepostButton.swift
//  Nostur
//
//  Created by Fabian Lachman on 11/09/2023.
//

import SwiftUI

struct RepostButton: View {
    @Environment(\.thisDayQuoteID) private var thisDayQuoteID
    private let nrPost: NRPost
    @ObservedObject private var footerAttributes: FooterAttributes
    private var isFirst: Bool
    private var isLast: Bool
    private var isItem: Bool
    private var theme: Theme
    
    init(nrPost: NRPost, isFirst: Bool = false, isLast: Bool = false, isItem: Bool = false, theme: Theme) {
        self.nrPost = nrPost
        self.footerAttributes = nrPost.footerAttributes
        self.isFirst = isFirst
        self.isLast = isLast
        self.isItem = isItem // Only quote post, not repost
        self.theme = theme // Only quote post, not repost
    }
    
    var body: some View {
        Image(systemName: "arrow.2.squarepath")
            .foregroundColor(nrPost.isPrivate ? theme.footerButtons.opacity(0.3) : (footerAttributes.reposted ? .green : theme.footerButtons))
            .overlay(alignment: .leading) {
                AnimatedNumber(number: footerAttributes.repostsAndMentionsCount)
                    .opacity(footerAttributes.repostsAndMentionsCount == 0 ? 0 : 1.0)
                    .frame(width: 28)
                    .offset(x: 20)
            }
            .padding(.trailing, 27)
            .padding(.vertical, 5)
            .contentShape(Rectangle())
            .onTapGesture {
                showRepostOptions(nrPost, quoteOnly: isItem, thisDayQuoteID: thisDayQuoteID)
            }
    }
}

struct VideoRepostButton: View {
    @Environment(\.thisDayQuoteID) private var thisDayQuoteID
    private let nrPost: NRPost
    @ObservedObject private var footerAttributes: FooterAttributes
    private var isFirst: Bool
    private var isLast: Bool
    private var isItem: Bool
    private var theme: Theme
    
    init(nrPost: NRPost, isFirst: Bool = false, isLast: Bool = false, isItem: Bool = false, theme: Theme) {
        self.nrPost = nrPost
        self.footerAttributes = nrPost.footerAttributes
        self.isFirst = isFirst
        self.isLast = isLast
        self.isItem = isItem // Only quote post, not repost
        self.theme = theme // Only quote post, not repost
    }
    
    var body: some View {
        VStack {
            Image(systemName: "arrow.2.squarepath")
                .foregroundColor(footerAttributes.reposted ? .green : Color.white)
            AnimatedNumber(number: footerAttributes.repostsAndMentionsCount)
                .foregroundStyle(Color.white)
                .font(.system(size: 20))
                .lineLimit(1)
                .opacity(footerAttributes.repostsAndMentionsCount == 0 ? 0 : 1.0)
        }
        .contentShape(Rectangle())
        .opacity(nrPost.isPrivate ? 0.3 : 1.0)
        .onTapGesture {
            showRepostOptions(nrPost, quoteOnly: isItem, thisDayQuoteID: thisDayQuoteID)
        }
    }
}

private func showRepostOptions(_ post: NRPost, quoteOnly: Bool, thisDayQuoteID: String?) {
    guard !post.isPrivate else { return }
    let opening = ThisDaySelection.quoteOpening(for: post.createdAt, postID: post.id, rowID: thisDayQuoteID)
    if quoteOnly {
        sendNotification(.createNewQuotePost, QuotePost(nrPost: post, initialText: opening))
    } else {
        sendNotification(.createNewQuoteOrRepost, QuoteOrRepost(nrPost: post, initialText: opening))
    }
}
