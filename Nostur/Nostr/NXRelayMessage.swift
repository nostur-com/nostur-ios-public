//
//  NXRelayMessage.swift
//  Nostur
//
//  Created by Fabian Lachman on 28/07/2023.
//

import Foundation
import Combine

// Count per-relay pages before duplicate suppression. Only IDs are passed on.
// The search cursor uses timestamps from validated events in the importer context.
struct ProfileHistoryResponse {
    static let prefix = "PAGE-ProfileSearch-"
    static let received = PassthroughSubject<ProfileHistoryResponse, Never>()
    let subscriptionId: String
    let relay: String
    let eventID: String? // nil for EOSE, never sent for CLOSED
}

// Messages received from relay EVENT/EOSE/NOTICE
struct NXRelayMessage {
    
    var relays: String // space separated relays
    var type: NXRelayMessageType?
    var message: String
    var subscriptionId: String?
    var event: NEvent?
    var restoredAfterPruning = false
    
    var id: String?
    var success: Bool?
    
    init(relays: String, type: NXRelayMessageType? = nil, message: String, subscriptionId: String? = nil,
         id: String? = nil, success: Bool? = nil, event: NEvent? = nil) {
        self.relays = relays
        self.type = type
        self.message = message
        self.subscriptionId = subscriptionId
        self.event = event
        
        self.id = id
        self.success = success
    }
    
    mutating func setRelays(_ relays: String) {
        self.relays = relays
    }
}

enum NXRelayMessageType: String {
    case EVENT
    case NOTICE
    case EOSE
    case OK
    case AUTH
    case CLOSED
}

enum NXRelayMessageError: Error {
    case FAILED_TO_PARSE // Failed to parse raw websocket
    case UNKNOWN_MESSAGE_TYPE // NOT EVENT, NOTICE or EOSE
    case FAILED_TO_PARSE_EVENT // Could parse raw websocket but not event
    case DUPLICATE_ID // We already received this message (in cache, not db, db check is later)
    case NOT_IN_WOT // Message not in Web of Trust, we don't want it
    case MISSING_EVENT
    case INVALID_SIGNATURE
    case DUPLICATE_ALREADY_SAVED
    case DUPLICATE_ALREADY_PARSED
    case DUPLICATE_ALREADY_RECEIVED
    case DUPLICATE_UNKNOWN
}

private let nxJSONDecoder: JSONDecoder = {
    let d = JSONDecoder()
    return d
}()

@inline(__always)
private func matchesPrefix(_ utf8: String.UTF8View, _ prefix: StaticString) -> Bool {
    prefix.withUTF8Buffer { buffer in
        if utf8.count < buffer.count { return false }

        var index = utf8.startIndex
        for b in buffer {
            if utf8[index] != b { return false }
            index = utf8.index(after: index)
        }
        return true
    }
}

func nxParseRelayMessage(text: String, relay: String) throws -> NXRelayMessage {
    // cheap validate: messages should start with '['
    let utf8 = text.utf8
    guard let first = utf8.first, first == UInt8(ascii: "[") else {
        throw NXRelayMessageError.FAILED_TO_PARSE
    }
    
    guard let dataFromString = text.data(using: .utf8, allowLossyConversion: false) else {
        throw NXRelayMessageError.FAILED_TO_PARSE
    }

    let d = nxJSONDecoder

    if matchesPrefix(utf8, "[\"EOSE\"") {
        guard let eose = try? d.decode(NMessage.self, from: dataFromString) else {
            throw NXRelayMessageError.FAILED_TO_PARSE
        }
        if eose.subscription.hasPrefix(ProfileHistoryResponse.prefix) {
            ProfileHistoryResponse.received.send(.init(subscriptionId: eose.subscription, relay: relay, eventID: nil))
        }
        return NXRelayMessage(relays: relay, type: .EOSE, message: text, subscriptionId: eose.subscription)
    }

    if matchesPrefix(utf8, "[\"AUTH\"") {
        return NXRelayMessage(relays: relay, type: .AUTH, message: text)
    }

    if matchesPrefix(utf8, "[\"NOTICE\"") {
        guard let notice = try? d.decode(NMessage.self, from: dataFromString) else {
            throw NXRelayMessageError.FAILED_TO_PARSE
        }
        // same format as eose, but the subscription field contains the notice text per your comment
        return NXRelayMessage(relays: relay, type: .NOTICE, message: notice.subscription)
    }

    if matchesPrefix(utf8, "[\"OK\"") {
        guard let result = try? d.decode(CommandResult.self, from: dataFromString) else {
            throw NXRelayMessageError.FAILED_TO_PARSE
        }
        if result.success {
            
            let messageId = if MessageParser.shared.pendingOkWrapToRumorIdMap.keys.contains(result.id) {
                MessageParser.shared.pendingOkWrapToRumorIdMap[result.id]!
            } else {
                result.id
            }
            
            ViewUpdates.shared.eventStatChanged.send(EventStatChange(
                id: messageId,
                detectedRelay: relay
            ))
        }
        return NXRelayMessage(relays: relay, type: .OK, message: result.message ?? "", id: result.id, success: result.success)
    }

    if matchesPrefix(utf8, "[\"CLOSED\"") {
        guard let result = try? d.decode(ClosedMessage.self, from: dataFromString) else {
            throw NXRelayMessageError.FAILED_TO_PARSE
        }
        return NXRelayMessage(relays: relay, type: .CLOSED, message: result.message ?? "", subscriptionId: result.id, id: result.id)
    }

    guard matchesPrefix(utf8, "[\"EVENT\"") else {
        throw NXRelayMessageError.UNKNOWN_MESSAGE_TYPE
    }

    // Try the cheap minimal decode first (duplicate detection)
    if let mMessage = try? d.decode(MinimalMessage.self, from: dataFromString) {
        // These subscriptions: "Following-", "CATCHUP-", "RESUME-", "PAGE-"
        // also can include hashtags, if WoT spam filter is enabled we filter these messages out
        if WOT_FILTER_ENABLED() && subCanHaveHashtags(mMessage.subscriptionId) {
            if !(WebOfTrust.shared.isAllowed(mMessage.pubkey)) {
                throw NXRelayMessageError.NOT_IN_WOT
            }
        }

        if mMessage.subscriptionId.hasPrefix(ProfileHistoryResponse.prefix) {
            ProfileHistoryResponse.received.send(.init(subscriptionId: mMessage.subscriptionId, relay: relay, eventID: mMessage.id))
        }
        updateConnectionStats(receivedPubkey: mMessage.pubkey, fromRelay: relay)
#if DEBUG
        FeedFetchDebug.recordEvent(subscriptionId: mMessage.subscriptionId, relay: relay)
#endif
        
        let messageId = if MessageParser.shared.pendingOkWrapToRumorIdMap.keys.contains(mMessage.id) {
            MessageParser.shared.pendingOkWrapToRumorIdMap[mMessage.id]!
        } else {
            mMessage.id
        }
        
        if let eventState = Importer.shared.existingIds[messageId] {

            if eventState.status == .SAVED {
                let bgContext = bg()
                let savedEvent = Event.fetchEvent(
                    id: mMessage.id,
                    isWrapId: mMessage.kind == 1059,
                    context: bgContext
                ) ?? Event.fetchEvent(id: messageId, isWrapId: false, context: bgContext)

                // Batch cleanup can remove a row without clearing the saved-ID cache.
                // Re-decode it so the importer can restore it instead of discarding it.
                if savedEvent == nil, mMessage.kind == 7 {
                    Importer.shared.existingIds[messageId] = nil
                    updateEventCache(messageId, status: .RECEIVED, relays: relay)
                    var restored = try decodeRelayEvent(data: dataFromString, text: text, relay: relay)
                    restored.restoredAfterPruning = true
                    return restored
                }

                // Relay feeds filter against Event.relays. Merge the relay before
                // notifying priority subscribers so their first DB read cannot
                // reject an existing event and only find it after Retry.
                let knownRelays = Set((savedEvent?.relays ?? eventState.relays ?? "")
                    .split(separator: " ")
                    .map(String.init))
                if !knownRelays.contains(relay) {
                    let updatedRelays = knownRelays.union([relay]).joined(separator: " ")
                    savedEvent?.relays = updatedRelays
                    updateEventCache(messageId, status: .SAVED, relays: updatedRelays)
                }

                if mMessage.subscriptionId.hasPrefix("prio-") {
                    if let savedEvent {
                        Importer.shared.importedPrioMessagesFromSubscriptionId.send(
                            ImportedPrioNotification(subscriptionId: mMessage.subscriptionId, event: savedEvent)
                        )
                    }
                }

                let (success, _) = Importer.shared.callbackSubscriptionIds.insert(mMessage.subscriptionId)
                if success {
                    Importer.shared.sendReceivedNotification.send()
                }

            }

            let waitsForImport = eventState.status == .PARSED
                && MessageParser.shared.mergeRelaysForParsedDuplicate(eventId: messageId, relay: relay)

            // We should always notify if we received a contact list this session, to enable Follow button
            // But not before the import, because then our follows do not have that list yet. The importer notifies too.
            if !waitsForImport && mMessage.pubkey == AccountsState.shared.activeAccountPublicKey && mMessage.kind == 3 {
                // The first copy was not saved, for example because we could not read it. Let the importer check this copy.
                guard eventState.status == .SAVED else {
                    return try decodeRelayEvent(data: dataFromString, text: text, relay: relay)
                }
                DispatchQueue.main.async {
                    FollowingGuardian.shared.didReceiveContactListThisSession = true
    #if DEBUG
                    L.og.info("🙂🙂 FollowingGuardian.didReceiveContactListThisSession")
    #endif
                }
            }

            if eventState.status == .SAVED  {
                throw NXRelayMessageError.DUPLICATE_ALREADY_SAVED
            } else if eventState.status == .PARSED {
                throw NXRelayMessageError.DUPLICATE_ALREADY_PARSED
            } else if eventState.status == .RECEIVED && mMessage.kind != 24133 {
                throw NXRelayMessageError.DUPLICATE_ALREADY_RECEIVED
            }
            throw NXRelayMessageError.DUPLICATE_UNKNOWN
        } else {
            updateEventCache(messageId, status: .RECEIVED, relays: relay)
        }
    }
    
    return try decodeRelayEvent(data: dataFromString, text: text, relay: relay)
}

private func decodeRelayEvent(data: Data, text: String, relay: String) throws -> NXRelayMessage {
    guard var relayMessage = try? nxJSONDecoder.decode(NMessage.self, from: data) else {
        throw NXRelayMessageError.FAILED_TO_PARSE
    }

    guard let nEvent = relayMessage.event else {
        throw NXRelayMessageError.MISSING_EVENT
    }

    return NXRelayMessage(relays: relay, type: .EVENT, message: text, subscriptionId: relayMessage.subscription, event: nEvent)
}

struct MinimalMessage: Decodable {
    var container: UnkeyedDecodingContainer
    
    let subscriptionId: String
    let id: String
    let kind: Int
    let pubkey: String
    var relays: String = ""

    init(from decoder: Decoder) throws {
        container = try decoder.unkeyedContainer()
        _ = try container.decode(String.self) // Discard "EVENT"
        subscriptionId = try container.decode(String.self) // for handling callbacks
        let minimalevent = try container.decode(MinimalEvent.self)
        id = minimalevent.id
        kind = minimalevent.kind
        pubkey = minimalevent.pubkey
    }
}

// Instead of full NEvent, this is a minimal one to reduce parsing of duplicate events
// We need:
// - id to check duplicates
// - kind + pubkey to know if we received our contact list this session
struct MinimalEvent: Decodable {
    let id: String
    let kind: Int
    let pubkey: String
}

// Hashtag subscriptions are filtered by WoT at ingress. Following is author-only;
// keep its prefix out of this path so followed events are not treated as hashtag traffic.
func subCanHaveHashtags(_ subscriptionId: String) -> Bool {
    if subscriptionId.hasPrefix("CATCHUP-") { return true }
    if subscriptionId.hasPrefix("RESUME-Following-") { return false }
    if subscriptionId.hasPrefix(ProfileHistoryResponse.prefix) { return false }
    if subscriptionId.hasPrefix("PAGE-Following-") { return false }
    if subscriptionId.hasPrefix("RESUME-") { return true }
    if subscriptionId.hasPrefix("PAGE-") { return true }
    return false
}
