import CoreData
import Foundation
import Testing
@testable import Nostur

struct SoftwareApplicationTests {
    private let catalogPubkey = "44dc0ab0606436c14454d7ecf3581b7b4f1b48857fd9851896a07dcf2b72b2bb"
    private let gigiPubkey = "6e468422dfb74a5738702a8823b9b28168abab8655faacb6853cd0ee15deee93"
    private let listingId = String(repeating: "c", count: 64)
    private let catalogReference = "32267:44dc0ab0606436c14454d7ecf3581b7b4f1b48857fd9851896a07dcf2b72b2bb:org.dergigi.feather"
    private let gigiAddress = "32267:6e468422dfb74a5738702a8823b9b28168abab8655faacb6853cd0ee15deee93:org.dergigi.feather"

    @Test func listingReadsNameIconAndSummary() {
        let listing = SoftwareApplication.parse(
            fastTags: [
                tag("d", "org.dergigi.feather"),
                tag("name", "Feather"),
                tag("summary", "Nostr with nothing in the way."),
                tag("icon", "https://cdn.zapstore.dev/feather.png")
            ],
            dTag: "org.dergigi.feather"
        )

        #expect(listing.name == "Feather")
        #expect(listing.summary == "Nostr with nothing in the way.")
        #expect(listing.iconURL?.absoluteString == "https://cdn.zapstore.dev/feather.png")
        #expect(listing.appId == "org.dergigi.feather")
        #expect(listing.zapstorePageURL?.absoluteString == "https://zapstore.dev/apps/org.dergigi.feather")
    }

    @Test func zapstorePageUsesTheListingAppId() {
        #expect(SoftwareApplication.zapstorePageURL(appId: "org.dergigi.feather")?.absoluteString == "https://zapstore.dev/apps/org.dergigi.feather")
        #expect(SoftwareApplication.zapstorePageURL(appId: "  ") == nil)
    }

    @Test func catalogCommentParentMatchesDeveloperListing() {
        #expect(NRPost.matchesParentReference(catalogReference, id: listingId, aTag: gigiAddress))
        #expect(SoftwareApplication.matchesListing(reference: catalogReference, listingATag: gigiAddress))
        #expect(!SoftwareApplication.matchesListing(reference: catalogReference, listingATag: "32267:\(gigiPubkey):org.other.app"))
        #expect(!NRPost.matchesParentReference(catalogReference, id: "", aTag: gigiAddress))
    }

    @Test func preferredCommentPubkeysIncludeRootAuthor() {
        let pubkeys = SoftwareApplication.preferredPubkeys(from: [
            tag("A", catalogReference),
            tag("P", gigiPubkey),
            tag("p", gigiPubkey),
            tag("K", "32267")
        ])
        #expect(pubkeys == [gigiPubkey])
        #expect(!pubkeys.contains(catalogPubkey))
    }

    @Test func localLookupFindsDeveloperListingForCatalogAddress() async {
        let context = bg()
        await context.perform {
            let listing = Event(context: context)
            listing.id = String(repeating: "c", count: 64)
            listing.pubkey = gigiPubkey
            listing.kind = SoftwareApplication.kind
            listing.dTag = "org.dergigi.feather"
            listing.created_at = 1
            listing.mostRecentId = nil
            listing.tagsSerialized = "[]"
            listing.flags = ""
            listing.relays = ""
            defer { context.delete(listing) }

            let found = SoftwareApplication.fetchParent(
                reference: catalogReference,
                preferredPubkeys: [gigiPubkey],
                context: context
            )
            #expect(found?.id == listing.id)
            #expect(found?.pubkey == gigiPubkey)
        }
    }

    private func tag(_ name: String, _ value: String) -> FastTag {
        (name, value, nil, nil, nil, nil, nil, nil, nil, nil)
    }
}
