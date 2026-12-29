import Foundation
import Testing
@testable import Nostur

@Suite("Relay hint last fallback")
struct RelayHintFallbackTests {
    @Test("Drops auth, local, and relays with errors, then prefers more than one received event")
    func prefersBusyRelaysWithoutErrors() {
        let chosen = relayHintLastFallback(
            writeRelays: [
                "wss://relay.damus.io",
                "wss://nos.lol",
                "wss://mastodon.cloud/api/v1/streaming",
                "wss://auth.example",
                "wss://localhost",
                "local",
                "iCloud"
            ],
            authRelays: ["wss://auth.example"],
            statsByUrl: [
                "wss://relay.damus.io": RelayHintFallbackStats(messages: 4, errors: 0),
                "wss://nos.lol": RelayHintFallbackStats(messages: 1, errors: 0),
                "wss://mastodon.cloud/api/v1/streaming": RelayHintFallbackStats(messages: 0, errors: 2)
            ]
        )

        #expect(chosen == ["wss://relay.damus.io"])
    }

    @Test("Keeps zero-error relays when none has more than one received event")
    func keepsQuietRelaysWithoutErrors() {
        let chosen = relayHintLastFallback(
            writeRelays: ["wss://nos.lol", "wss://relay.primal.net"],
            authRelays: [],
            statsByUrl: [
                "wss://nos.lol": RelayHintFallbackStats(messages: 1, errors: 0),
                "wss://relay.primal.net": RelayHintFallbackStats(messages: 0, errors: 0)
            ]
        )

        #expect(chosen == ["wss://nos.lol", "wss://relay.primal.net"])
    }

    @Test("Omits the hint when every remaining relay has errors")
    func omitsWhenEveryRelayHasErrors() {
        let chosen = relayHintLastFallback(
            writeRelays: ["wss://mastodon.cloud/api/v1/streaming"],
            authRelays: [],
            statsByUrl: [
                "wss://mastodon.cloud/api/v1/streaming": RelayHintFallbackStats(messages: 0, errors: 1)
            ]
        )

        #expect(chosen.isEmpty)
    }
}
