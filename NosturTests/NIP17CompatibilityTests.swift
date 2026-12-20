//
//  NIP17CompatibilityTests.swift
//  NosturTests
//

import Foundation
import Testing
import NostrEssentials
@testable import Nostur

struct NIP17CompatibilityTests {

    @Test func participantOrderSortsOthersAndPutsUsLast() {
        #expect(dmRumorParticipantOrder(participants: ["self", "b", "a"], ourPubkey: "self") == ["a", "b", "self"])
        #expect(dmRumorParticipantOrder(participants: ["b", "a"], ourPubkey: "self") == ["a", "b"])
        #expect(dmRumorParticipantOrder(participants: ["self"], ourPubkey: "self") == ["self"])
    }

    @Test func giftWrapSinceIsEightDays() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        #expect(NIP17GiftWrapFetch.lookback == 8 * 24 * 60 * 60)
        #expect(NIP17GiftWrapFetch.since(at: now) == 1_700_000_000 - 8 * 24 * 60 * 60)
    }

    @Test func publicEventDecoderStaysStrictWhenTagsAreMissing() {
        let json = #"{"pubkey":"ab","created_at":1,"kind":14,"content":"hi"}"#
        #expect(NostrEssentials.Event.fromJson(json) == nil)
        let rumor = decodeInboundRumor(json)
        #expect(rumor?.content == "hi")
        #expect(rumor?.tags.isEmpty == true)
    }

    @Test func rumorDecoderStringifiesScalarsAndSkipsStructuredTags() throws {
        let json = #"{"pubkey":"ab","created_at":1,"kind":14,"content":"hi","tags":[["p","cd"],["k",14],["n",1.5],["flag",true],["e",{"id":"x"}],"nope",[]]}"#
        let rumor = try #require(decodeInboundRumor(json))
        #expect(rumor.tags.map(\.tag) == [["p", "cd"], ["k", "14"], ["n", "1.5"], ["flag", "true"]])
    }

    @Test func rumorDecoderRejectsLooseIdentityFields() {
        #expect(decodeInboundRumor(#"{"pubkey":"ab","created_at":1,"kind":"14","content":"hi"}"#) == nil)
        #expect(decodeInboundRumor(#"{"pubkey":"ab","created_at":1,"kind":14}"#) == nil)
        #expect(decodeInboundRumor(#"{"pubkey":"ab","created_at":1,"kind":14,"content":"hi","tags":"p"}"#) == nil)
        #expect(decodeInboundRumor(#"{"pubkey":1,"created_at":1,"kind":14,"content":"hi"}"#) == nil)
    }

    @Test func inboundRumorReplacesEmptyOrForgedIdAndClearsSignature() throws {
        let sender = try Keys.newKeys()
        let recipient = try Keys.newKeys()
        let createdAt = 1_700_000_000
        let expected = createRumor(NostrEssentials.Event(
            pubkey: sender.publicKeyHex,
            content: "hola",
            kind: 14,
            created_at: createdAt,
            tags: [Tag(["p", recipient.publicKeyHex])]
        ))
        let forgedId = String(repeating: "ab", count: 32)

        for payload in [
            rumorJSON(sender: sender, recipient: recipient, createdAt: createdAt, content: "hola", id: "", sig: "deadbeef"),
            rumorJSON(sender: sender, recipient: recipient, createdAt: createdAt, content: "hola", id: forgedId, sig: "not-a-sig")
        ] {
            let opened = try unwrapInboundDM(try wrap(payload, from: sender, to: recipient), ourKeys: recipient)
            #expect(opened.id == expected.id)
            #expect(opened.id != forgedId)
            #expect(opened.id != "")
            #expect(opened.sig == "")
            #expect(opened.isRumor())
            #expect(opened.content == "hola")
        }
    }

    @Test func inboundRumorKeepsAMessageWithMissingTags() throws {
        let sender = try Keys.newKeys()
        let recipient = try Keys.newKeys()
        let createdAt = 1_700_000_000
        let json = """
        {"pubkey":"\(sender.publicKeyHex)","created_at":\(createdAt),"kind":14,"content":"hola","sig":"abc"}
        """
        let expected = createRumor(NostrEssentials.Event(
            pubkey: sender.publicKeyHex,
            content: "hola",
            kind: 14,
            created_at: createdAt,
            tags: []
        ))
        let opened = try unwrapInboundDM(try wrap(json, from: sender, to: recipient), ourKeys: recipient)
        #expect(opened.tags.isEmpty)
        #expect(opened.id == expected.id)
        #expect(opened.isRumor())
    }

    @Test func inboundRumorStringifiesTagValuesInsideTheSeal() throws {
        let sender = try Keys.newKeys()
        let recipient = try Keys.newKeys()
        let createdAt = 1_700_000_000
        let json = """
        {"pubkey":"\(sender.publicKeyHex)","created_at":\(createdAt),"kind":14,"content":"hola","tags":[["p","\(recipient.publicKeyHex)"],["k",14],["e",{"id":"x"}]]}
        """
        let expected = createRumor(NostrEssentials.Event(
            pubkey: sender.publicKeyHex,
            content: "hola",
            kind: 14,
            created_at: createdAt,
            tags: [Tag(["p", recipient.publicKeyHex]), Tag(["k", "14"])]
        ))
        let opened = try unwrapInboundDM(try wrap(json, from: sender, to: recipient), ourKeys: recipient)
        #expect(opened.tags.map(\.tag) == [["p", recipient.publicKeyHex], ["k", "14"]])
        #expect(opened.id == expected.id)
    }

    @Test func normalGiftWrapStillOpensAsTheSameRumor() throws {
        let sender = try Keys.newKeys()
        let recipient = try Keys.newKeys()
        let rumor = createRumor(NostrEssentials.Event(
            pubkey: sender.publicKeyHex,
            content: "secret",
            kind: 14,
            created_at: 1_700_000_000,
            tags: [Tag(["p", recipient.publicKeyHex])]
        ))
        let gift = try createGiftWrap(rumor, receiverPubkey: recipient.publicKeyHex, keys: sender)
        let opened = try unwrapInboundDM(gift, ourKeys: recipient)
        #expect(opened.id == rumor.id)
        #expect(opened.content == "secret")
        #expect(opened.pubkey == sender.publicKeyHex)
        #expect(opened.sig == "")
    }

    @Test func sealPubkeyMustMatchTheRumor() throws {
        let sender = try Keys.newKeys()
        let recipient = try Keys.newKeys()
        let other = try Keys.newKeys()
        let json = rumorJSON(sender: sender, recipient: recipient, createdAt: 1_700_000_000, content: "fake", id: "", sig: "")
        let gift = try wrap(json, from: other, to: recipient)
        #expect(giftWrapError(try unwrapInboundDM(gift, ourKeys: recipient)) == .possibleImpersonation)
    }

    @Test func giftWrapPTagMustMatchOurKeyExactly() throws {
        let sender = try Keys.newKeys()
        let recipient = try Keys.newKeys()
        let rumor = createRumor(NostrEssentials.Event(
            pubkey: sender.publicKeyHex,
            content: "secret",
            kind: 14,
            tags: [Tag(["p", recipient.publicKeyHex])]
        ))
        var gift = try createGiftWrap(rumor, receiverPubkey: recipient.publicKeyHex, keys: sender)
        gift.tags = [Tag(["p", recipient.publicKeyHex.uppercased()])]
        #expect(giftWrapError(try unwrapInboundDM(gift, ourKeys: recipient)) == .wrongRecipient)
    }

    private func rumorJSON(sender: Keys, recipient: Keys, createdAt: Int, content: String, id: String, sig: String) -> String {
        """
        {"pubkey":"\(sender.publicKeyHex)","created_at":\(createdAt),"kind":14,"tags":[["p","\(recipient.publicKeyHex)"]],"content":"\(content)","id":"\(id)","sig":"\(sig)"}
        """
    }

    private func wrap(_ rumorJSON: String, from sender: Keys, to recipient: Keys) throws -> NostrEssentials.Event {
        guard let encrypted = Keys.encryptDirectMessageContent44(
            withPrivatekey: sender.privateKeyHex,
            pubkey: recipient.publicKeyHex,
            content: rumorJSON
        ) else { throw GiftWrapError.EncryptRumorError }
        var seal = NostrEssentials.Event(
            pubkey: sender.publicKeyHex,
            content: encrypted,
            kind: 13,
            created_at: 1_700_000_100,
            tags: []
        )
        seal = try seal.sign(sender)
        let ephemeral = try Keys.newKeys()
        guard let sealJSON = seal.json(),
              let wrapped = Keys.encryptDirectMessageContent44(
                withPrivatekey: ephemeral.privateKeyHex,
                pubkey: recipient.publicKeyHex,
                content: sealJSON
              ) else { throw GiftWrapError.EncryptSealError }
        var gift = NostrEssentials.Event(
            pubkey: ephemeral.publicKeyHex,
            content: wrapped,
            kind: 1059,
            created_at: 1_700_000_200,
            tags: [Tag(["p", recipient.publicKeyHex])]
        )
        return try gift.sign(ephemeral)
    }

    private enum SeenGiftWrapError: Equatable {
        case possibleImpersonation
        case wrongRecipient
        case other
    }

    private func giftWrapError<T>(_ body: @autoclosure () throws -> T) -> SeenGiftWrapError {
        do {
            _ = try body()
            return .other
        } catch GiftWrapError.PossibleImpersonationError {
            return .possibleImpersonation
        } catch GiftWrapError.WrongRecipient {
            return .wrongRecipient
        } catch {
            return .other
        }
    }
}
