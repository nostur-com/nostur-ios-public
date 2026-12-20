//
//  NIP17Compatibility.swift
//  Nostur
//
//  Receive-side rumor repair and the gift-wrap fetch window.
//  Seal checks stay the same as NostrEssentials.unwrapGift: kind 1059, exact recipient
//  p tag, NIP-44 version 2, kind 13, and seal.pubkey == rumor.pubkey.
//

import Foundation
import NostrEssentials

/// Others sorted, our key last. 0xchat and YakiHonne file the sender's own copy by the first p tag.
func dmRumorParticipantOrder(participants: Set<String>, ourPubkey: String) -> [String] {
    var others = participants
    let includesUs = others.remove(ourPubkey) != nil
    let sortedOthers = others.sorted()
    return includesUs ? sortedOthers + [ourPubkey] : sortedOthers
}

enum NIP17GiftWrapFetch {
    /// Previous 6-day cap plus NIP-59's 2-day randomization of gift-wrap created_at.
    static let lookback: TimeInterval = 8 * 24 * 60 * 60

    /// Always this far back. A newer chat must not move the cursor forward.
    static func since(at now: Date = Date()) -> Int {
        Int(now.addingTimeInterval(-lookback).timeIntervalSince1970)
    }
}

/// Decrypt a gift wrap the way `unwrapGift` does, then keep a rumor whose id or signature
/// would otherwise be dropped. The stored id is the hash of the decrypted payload, and the
/// stored signature is empty. A claimed id is never kept when it differs from that hash.
func unwrapInboundDM(_ giftWrap: NostrEssentials.Event, ourKeys: NostrEssentials.Keys) throws -> NostrEssentials.Event {
    guard giftWrap.kind == 1059 else { throw GiftWrapError.NotKind1059Event }
    guard giftWrap.tags.contains(where: { $0.type == "p" && $0.pubkey == ourKeys.publicKeyHex }) else {
        throw GiftWrapError.WrongRecipient
    }

    guard let sealJson = Keys.decryptDirectMessageContent44(
        withPrivateKey: ourKeys.privateKeyHex,
        pubkey: giftWrap.pubkey,
        content: giftWrap.content
    ) else { throw GiftWrapError.DecryptSealError }

    guard let seal = NostrEssentials.Event.fromJson(sealJson) else { throw GiftWrapError.DecodeSealError }
    guard seal.kind == 13 else { throw GiftWrapError.InvalidSealError }

    guard let rumorJson = Keys.decryptDirectMessageContent44(
        withPrivateKey: ourKeys.privateKeyHex,
        pubkey: seal.pubkey,
        content: seal.content
    ) else { throw GiftWrapError.DecryptRumorError }

    guard var rumor = decodeInboundRumor(rumorJson) else { throw GiftWrapError.DecodeRumorError }
    guard seal.pubkey == rumor.pubkey else { throw GiftWrapError.PossibleImpersonationError }

    rumor.sig = ""
    rumor.id = nil
    let computedId = rumor.fallbackId()
    guard !computedId.isEmpty else { throw GiftWrapError.InvalidRumorError }
    rumor.id = computedId
    guard rumor.isRumor() else { throw GiftWrapError.InvalidRumorError }
    return rumor
}

/// Decode one rumor object. Missing `tags` becomes an empty array. Non-string scalar tag
/// values are stringified. A tag that contains null, an object, or an array is skipped.
/// Pubkey, kind, created_at, and content stay strict. This is not used for public events.
func decodeInboundRumor(_ jsonString: String) -> NostrEssentials.Event? {
    guard let data = jsonString.data(using: .utf8),
          let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        return nil
    }
    guard let pubkey = object["pubkey"] as? String,
          let kind = jsonInteger(object["kind"]),
          let createdAt = jsonInteger(object["created_at"]),
          let content = object["content"] as? String else {
        return nil
    }
    let tags: [[String]]
    if object["tags"] == nil || object["tags"] is NSNull {
        tags = []
    } else if let rawTags = object["tags"] as? [Any] {
        tags = rawTags.compactMap(coerceRumorTag)
    } else {
        return nil
    }

    return NostrEssentials.Event(
        pubkey: pubkey,
        content: content,
        kind: kind,
        created_at: createdAt,
        tags: tags.map { NostrEssentials.Tag($0) }
    )
}

private func coerceRumorTag(_ value: Any) -> [String]? {
    guard let elements = value as? [Any], !elements.isEmpty else { return nil }
    var strings: [String] = []
    for element in elements {
        if let string = element as? String {
            strings.append(string)
            continue
        }
        guard let number = element as? NSNumber else { return nil }
        if isJSONBoolean(number) {
            strings.append(number.boolValue ? "true" : "false")
        } else {
            strings.append(tagNumberString(number))
        }
    }
    return strings
}

private func jsonInteger(_ value: Any?) -> Int? {
    guard let number = value as? NSNumber, !isJSONBoolean(number) else { return nil }
    let asDouble = number.doubleValue
    guard asDouble.rounded() == asDouble, asDouble <= Double(Int.max), asDouble >= Double(Int.min) else {
        return nil
    }
    return number.intValue
}

private func isJSONBoolean(_ number: NSNumber) -> Bool {
    CFGetTypeID(number) == CFBooleanGetTypeID()
}

private func tagNumberString(_ number: NSNumber) -> String {
    let asDouble = number.doubleValue
    if asDouble.rounded() == asDouble, asDouble <= Double(Int64.max), asDouble >= Double(Int64.min) {
        return String(number.int64Value)
    }
    return number.stringValue
}
