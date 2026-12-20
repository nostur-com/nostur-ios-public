//
//  NRReplyingToBuilder.swift
//  Nostur
//
//  Created by Fabian Lachman on 12/05/2023.
//

import CoreData

class NRReplyingToBuilder {
    
    static let shared = NRReplyingToBuilder()

    // TODO: Add replyTo pfpUrl or pubkey or nrContact here also, and return, but only if missingReplyTo
    func replyingToUsernamesMarkDownString(_ event: Event) -> String? {
        if event.kind == 9735 {
            return zapReplyingToUsernamesMarkDownString(event)
        }
        
        guard event.replyToPostOrZapId != nil else { return nil }
        let replyTo = event.replyTo
        
        if let replyTo, replyTo.kind == 30023 {
            guard let articleTitle = replyTo.eventTitle else {
                return "Replying to article"
            }
            return String(localized:"Replying to: \(articleTitle)", comment: "Shown when replying to an article (Replying to: (article title)")
        }
        
        if let replyTo, replyTo.kind == 443 {
            guard let url = replyTo.fastTags.first(where: { $0.0 == "r" })?.1 else {
                return "Commenting on website"
            }
            return String(localized:"Commenting on \(url)", comment: "Shown when adding a comment to a website")
        }
        
        let tags = event.fastTags
        guard tags.count < 50 else { return String(localized:"Replying to \(tags.count) people", comment: "Shown in a post, Replying to (X) people ") }

        let pTags = Set(tags.filter { $0.0 == "p" }.map { $0.1 })
        if (pTags.count > 6) {
            let pTagsAsStrings = pTags.prefix(4).map { pubkey in
                let username = contactUsername(fromPubkey: pubkey, event: event)
                    .escapeMD()
                return "[@\(username)](nostur:p:\(pubkey))"
            }
            return String(localized:"Replying to: \(pTagsAsStrings.joined(separator: ", ")) and \(pTags.count-4) others", comment: "Shown in a post, Replying: (names) and (x) others")
        }
        else if (!pTags.isEmpty) {
            let pTagsAsStrings = pTags.map { pubkey in
                let username = contactUsername(fromPubkey: pubkey, event: event)
                    .escapeMD()
                return "[@\(username)](nostur:p:\(pubkey))"
            }
            return String(localized:"Replying to: \(pTagsAsStrings.formatted(.list(type: .and)))", comment:"Shown in a post, Replying to (names)")
        }
        else {
            return String(localized:"Replying to...", comment:"Shown in a post when replying but the name is missing")
        }
    }
    
    /// "Sent X sats to @name on post" / "Sent X sats to @name" / "Sent X sats on post"
    private func zapReplyingToUsernamesMarkDownString(_ event: Event) -> String? {
        let satsFormatted = event.naiveSats.satsFormatted
        let recipientPubkey = event.otherPubkey ?? event.firstP()
        var recipientMD: String? = nil
        if let recipientPubkey {
            let username = contactUsername(fromPubkey: recipientPubkey, event: event)
                .escapeMD()
            recipientMD = "[@\(username)](nostur:p:\(recipientPubkey))"
        }
        
        if let zappedEventId = event.zappedEventId, let recipientMD {
            return String(localized: "Sent \(satsFormatted) sats to \(recipientMD) on [post](nostur:e:\(zappedEventId))", comment: "Sent X sats to <name> on <post> (Replying to text)")
        }
        if let zappedEventId = event.zappedEventId {
            return String(localized: "Sent \(satsFormatted) sats on [post](nostur:e:\(zappedEventId))", comment: "Sent X sats on <post> (Replying to text)")
        }
        if let recipientMD {
            return String(localized: "Sent \(satsFormatted) sats to \(recipientMD)", comment: "Sent X sats to <name> (Replying to text)")
        }
        return String(localized: "Sent \(satsFormatted) sats", comment: "Sent X sats (Replying to text)")
    }

}

func contactUsername(fromPubkey pubkey: String, event: Event? = nil) -> String {
    let cached = PubkeyUsernameCache.shared.retrieveObject(at: pubkey)
    if let cached, isResolvedUsername(cached, for: pubkey) {
        return cached
    }

    let live = NRContactCache.shared.retrieveObject(at: pubkey)?.anyName
    if let live, isResolvedUsername(live, for: pubkey) {
        PubkeyUsernameCache.shared.setObject(for: pubkey, value: live)
        return live
    }

    let following = AccountsState.shared.loggedInAccount?.followingCache[pubkey]?.anyName
    if let following, isResolvedUsername(following, for: pubkey) {
        return following
    }

    // Keep negative hits cheap. A loaded profile replaces the placeholder.
    if let fallback = cached ?? live ?? following {
        return fallback
    }

    // Event.contact and replyTo.contact also call fetchByPubkey. Look up only
    // the requested key, once, on a cache miss.
    if let event {
        if let context = event.managedObjectContext {
#if DEBUG
            L.og.debug("🔴🔴 Expensive Contact.fetchByPubkey event.managedObjectContext \(pubkey) -[LOG]-")
#endif
            if let contact = Contact.fetchByPubkey(pubkey, context: context) {
#if DEBUG
                L.og.debug("🔴🔴 Expensive Contact.fetchByPubkey \(pubkey) - \(contact.anyName) -[LOG]-")
#endif
                PubkeyUsernameCache.shared.setObject(for: pubkey, value: contact.anyName)
                return contact.anyName
            }
        }
    }
    else if !Thread.isMainThread {
#if DEBUG
        L.og.debug("🔴🔴 Expensive Contact.fetchByPubkey !Thread.isMainThread \(pubkey) -[LOG]-")
#endif
        if let contact = Contact.fetchByPubkey(pubkey, context: bg()) {
#if DEBUG
            L.og.debug("🔴🔴 Expensive Contact.fetchByPubkey \(pubkey) - \(contact.anyName) -[LOG]-")
#endif
            PubkeyUsernameCache.shared.setObject(for: pubkey, value: contact.anyName)
            return contact.anyName
        }
    }
    
    // Save the cache miss so we don't try again for no reason
    PubkeyUsernameCache.shared.setObject(for: pubkey, value: "...")
    return "..."
}

func isResolvedUsername(_ name: String, for pubkey: String) -> Bool {
    !name.isEmpty && name != "..." && name != pubkey.suffix(11)
}
