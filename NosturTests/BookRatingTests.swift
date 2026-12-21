import Foundation
import Testing
@testable import Nostur

struct BookRatingTests {
    private let pubkey = "3d03c53608415b1d718c7786ee10bdb4e67bced32207e32880ee9e44301a19ec"
    private let book = "30040:3d03c53608415b1d718c7786ee10bdb4e67bced32207e32880ee9e44301a19ec:la-bibbia-cei-2008"

    @Test func alexandriaReviewUsesStarsAndBookLink() throws {
        let rating = BookRating.parse(
            content: "  prova prova sasa how this works I dont know\n",
            tags: [
                .init(name: "rating", value: "1.000", extra: nil),
                .init(name: "s", value: "5", extra: nil),
                .init(name: "m", value: "book", extra: nil),
                .init(name: "a", value: book, extra: "wss://nostr.data.haus/"),
                .init(name: "A", value: "30023:\(pubkey):other", extra: nil)
            ]
        )

        #expect(rating.comment == "prova prova sasa how this works I dont know")
        #expect(rating.starScore == 5)
        let subject = try #require(rating.subject)
        #expect(subject.kind == 30040)
        #expect(subject.definition == "la-bibbia-cei-2008")
        #expect(subject.relay == "wss://nostr.data.haus/")
    }

    @Test func nip89WebTemplateFillsThePublicationNaddr() throws {
        let naddr = try ShareableIdentifier(
            prefix: "naddr",
            kind: 30040,
            pubkey: pubkey,
            dTag: "la-bibbia-cei-2008",
            relays: ["wss://nostr.data.haus/"]
        ).bech32string
        let url = try #require(NIP89WebLink.url(
            template: "https://alexandria.gitcitadel.eu/events?id=<bech32>",
            identifier: naddr
        ))
        #expect(url.host == "alexandria.gitcitadel.eu")
        #expect(url.path == "/events")
        #expect(url.query?.contains("id=\(naddr)") == true)
        let decoded = try ShareableIdentifier(naddr)
        #expect(decoded.kind == 30040)
        #expect(decoded.pubkey == pubkey)
        #expect(decoded.eventId == "la-bibbia-cei-2008")
        #expect(decoded.relays == ["wss://nostr.data.haus/"])
        #expect(NIP89WebLink.url(template: "https://alexandria.gitcitadel.eu/publication/naddr/fixed", identifier: naddr) == nil)
    }

    @Test func normalizedRatingScalesToStarsWhenStarTagIsMissing() {
        let rating = BookRating.parse(
            content: nil,
            tags: [.init(name: "rating", value: "0.5", extra: nil)]
        )
        #expect(rating.starScore == 2.5)
        #expect(rating.comment == nil)
        #expect(rating.subject == nil)
    }

    @Test func definitionKeepsColonsAndIgnoresANonRelayHint() throws {
        let rating = BookRating.parse(
            content: "note",
            tags: [.init(name: "a", value: "30023:\(pubkey):chapter:one", extra: "not-a-relay")]
        )
        let subject = try #require(rating.subject)
        #expect(subject.definition == "chapter:one")
        #expect(subject.relay == nil)
    }

    @Test func mentionedRatingNaddrDecodes() throws {
        let naddr = "naddr1qpvnxvpsxscr5vmyxqekxdfnxccrsdp3x43rzephxyuxxdeh8qmx2ef3xp3xgc35v5mrwcnrv4jrxv3jxqmk2vej8qurqet989jngdpnxqckzvfev43n5mrp943xjcnzd9sj6cm9dyknyvps8qq3vamnwvaz7tmwdaehgu3wv3shgcfwdpsh2ue0qgsr6q79xcyyzkcawxx80phwzz7mfenmemfjyplr9zqwa8jyxqdpnmqrqsqqppwnt79mec"
        let identifier = try ShareableIdentifier(naddr)
        #expect(identifier.kind == 34259)
        #expect(identifier.pubkey == pubkey)
        #expect(identifier.eventId == book)
        #expect(identifier.relays == ["wss://nostr.data.haus/"])
    }
}
