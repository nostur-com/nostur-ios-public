import Foundation
import Testing
@testable import Nostur

@Suite("Relay delivery confirmation")
struct DeliveryConfirmationTests {

    @Test("OK frames parse into an event id and a verdict")
    func parsesOK() {
        let accepted = Nostur.RelayConnection.parseOK("[\"OK\",\"abc123\",true,\"\"]")
        #expect(accepted?.eventId == "abc123")
        #expect(accepted?.accepted == true)

        let rejected = Nostur.RelayConnection.parseOK(
            "[\"OK\",\"abc123\",false,\"blocked: rate limited\"]"
        )
        #expect(rejected?.eventId == "abc123")
        #expect(rejected?.accepted == false)

        #expect(Nostur.RelayConnection.parseOK("[\"NOTICE\",\"hi\"]") == nil)
        #expect(Nostur.RelayConnection.parseOK("[\"EVENT\",\"sub\",{}]") == nil)
        #expect(Nostur.RelayConnection.parseOK("not json") == nil)
    }

    @Test("EVENT frames expose the event id, other frames do not")
    func parsesEventId() {
        let event = "[\"EVENT\",{\"id\":\"deadbeef\",\"kind\":1059,\"content\":\"x\"}]"
        #expect(Nostur.RelayConnection.eventId(fromEventMessage: event) == "deadbeef")

        #expect(Nostur.RelayConnection.eventId(fromEventMessage: "[\"REQ\",\"sub\",{}]") == nil)
        #expect(Nostur.RelayConnection.eventId(fromEventMessage: "[\"EVENT\",{\"kind\":1059}]") == nil)
        #expect(Nostur.RelayConnection.eventId(fromEventMessage: "[\"EVENT\"]") == nil)
    }
}
