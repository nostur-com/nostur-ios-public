//
//  SoftwareApplication.swift
//  Nostur
//
//  NIP-82 kind 32267 software application listing.
//  Comments can address a catalog key while the listing itself is signed by the developer.
//

import CoreData
import Foundation
import NostrEssentials

enum SoftwareApplication {
    static let kind: Int64 = 32267
    static let catalogRelay = "wss://relay.zapstore.dev"

    struct Listing: Equatable {
        var appId: String?
        var name: String
        var summary: String?
        var iconURL: URL?
        var zapstorePageURL: URL?
    }

    static func parse(fastTags: [FastTag], dTag: String?) -> Listing {
        let appId = firstValue("d", in: fastTags) ?? trimmed(dTag)
        let name = firstValue("name", in: fastTags)
            ?? firstValue("title", in: fastTags)
            ?? appId
            ?? String(localized: "Software application", comment: "Fallback title for a kind 32267 software application listing")
        let summary = firstValue("summary", in: fastTags)
        return Listing(
            appId: appId,
            name: name,
            summary: summary,
            iconURL: iconURL(from: fastTags),
            zapstorePageURL: zapstorePageURL(appId: appId)
        )
    }

    static func zapstorePageURL(appId: String?) -> URL? {
        guard let appId = trimmed(appId) else { return nil }
        var components = URLComponents()
        components.scheme = "https"
        components.host = "zapstore.dev"
        components.path = "/apps/\(appId)"
        return components.url
    }

    static func iconURL(from fastTags: [FastTag]) -> URL? {
        guard let raw = firstValue("icon", in: fastTags) ?? firstValue("image", in: fastTags) else { return nil }
        return URL(string: raw.replacingOccurrences(of: "http://", with: "https://"))
    }

    static func address(from reference: String) -> ATag? {
        guard reference.contains(":"), let address = try? ATag(reference), address.kind == kind else { return nil }
        return address
    }

    static func preferredPubkeys(from fastTags: [FastTag]) -> Set<String> {
        Set(fastTags.compactMap { tag in
            guard tag.0 == "p" || tag.0 == "P" else { return nil }
            let pubkey = tag.1
            return pubkey.count == 64 ? pubkey : nil
        })
    }

    /// Catalog comments may store `32267:<catalog-pubkey>:<app-id>` while the listing is signed by another key.
    static func matchesListing(reference: String, listingATag: String) -> Bool {
        guard let wanted = address(from: reference),
              let listing = try? ATag(listingATag),
              listing.kind == kind
        else { return false }
        return listing.definition == wanted.definition
    }

    static func fetchListing(definition: String, preferredPubkeys: Set<String> = [], context: NSManagedObjectContext) -> Event? {
        let request = Event.fetchRequest()
        request.predicate = NSPredicate(format: "kind == %d AND dTag == %@ AND mostRecentId == nil", kind, definition)
        request.sortDescriptors = [NSSortDescriptor(keyPath: \Event.created_at, ascending: false)]
        let events = (try? context.fetch(request)) ?? []
        if let preferred = events.first(where: { preferredPubkeys.contains($0.pubkey) }) {
            return preferred
        }
        return events.first
    }

    static func fetchParent(reference: String, preferredPubkeys: Set<String> = [], context: NSManagedObjectContext) -> Event? {
        if let exact = Event.fetchReplacableEvent(aTag: reference, context: context) {
            return exact
        }
        guard let address = address(from: reference) else { return nil }
        return fetchListing(definition: address.definition, preferredPubkeys: preferredPubkeys, context: context)
    }

    static func requestListing(address: ATag, preferredPubkeys: Set<String>, subscriptionId: String) {
        req(
            RM.getArticle(
                pubkey: address.pubkey,
                kind: Int(address.kind),
                definition: address.definition,
                subscriptionId: subscriptionId
            ),
            relayType: .SEARCH
        )

        let byId = Filters(
            kinds: [Int(kind)],
            tagFilter: TagFilter(tag: "d", values: [address.definition]),
            limit: 5
        )
        nxReq(byId, subscriptionId: subscriptionId, relayType: .SEARCH)

        if !preferredPubkeys.isEmpty {
            nxReq(
                Filters(
                    authors: preferredPubkeys,
                    kinds: [Int(kind)],
                    tagFilter: TagFilter(tag: "d", values: [address.definition]),
                    limit: 5
                ),
                subscriptionId: subscriptionId,
                relayType: .SEARCH
            )
        }

        guard vpnGuardOK() else { return }
        let catalogRequest = NostrEssentials.ClientMessage(
            type: .REQ,
            subscriptionId: subscriptionId,
            filters: [byId]
        )
        if let json = catalogRequest.json() {
            DispatchQueue.main.async {
                ConnectionPool.shared.sendEphemeralMessage(json, relay: catalogRelay)
            }
        }
    }

    private static func firstValue(_ name: String, in fastTags: [FastTag]) -> String? {
        trimmed(fastTags.first(where: { $0.0 == name })?.1)
    }

    private static func trimmed(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
