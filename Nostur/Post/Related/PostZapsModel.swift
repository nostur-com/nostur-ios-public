//
//  PostZapsModel.swift
//  Nostur
//
//  Created by Fabian Lachman on 26/05/2024.
//

import SwiftUI
import Combine

// The detail footer needs only the sender, amount and first three messages.
// Constructing an NRPost per receipt also builds attributed text, contacts
// and subscriptions for the entire list on every relay update.
struct TopZap: Identifiable, Equatable, Sendable {
    let id: String
    let pubkey: String
    let sats: Double
    let content: String?

    // Called inside the receipts' managed object context, after spam filtering.
    static func summaries(_ receipts: [Event]) -> [TopZap] {
        receipts.filter { $0.flags != "zpk_mismatch_event" && $0.fromPubkey != nil }
            .sorted { $0.amount > $1.amount }
            .enumerated().compactMap { index, receipt in
                guard let pubkey = receipt.fromPubkey else { return nil }
                return TopZap(id: receipt.id, pubkey: pubkey, sats: Double(receipt.amount),
                              content: index < 3 ? receipt.zapDisplayContent : nil)
            }
    }
}

class PostZapsModel: ObservableObject {
    private let summaryOnly: Bool
    @Published private(set) var topZaps: [TopZap] = []
    @Published public var verifiedZaps: [NRPost] = []
    @Published public var unverifiedZaps: [NRPost] = []
    
    @Published public var foundSpam: Bool = false
    @Published public var includeSpam: Bool = false

    private var eventId: String?
    
    // bg
    public var mostRecentZapCreatedAt: Int64 {
        allZapEvents.sorted(by: { $0.created_at > $1.created_at }).first?.created_at ?? 0
    }
    private var allZapEvents: [Event] = []
    private var subscriptions: Set<AnyCancellable> = []
    
    public init(summaryOnly: Bool = false) {
        self.summaryOnly = summaryOnly
        ViewUpdates.shared.relatedUpdates
            .filter { $0.type == .Zaps && $0.eventId == self.eventId }
            .debounce(for: .seconds(0.5), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                withAnimation {
                    self.load(limit: 500, includeSpam: self.includeSpam)
                }
            }
            .store(in: &subscriptions)
    }
    
    public func setup(eventId: String) {
        self.eventId = eventId
    }
    
    public func load(limit: Int?, includeSpam: Bool = false, completion: ((Int64) -> Void)? = nil) {
        guard let eventId else { return }
        let bgContext = bg()
        bgContext.perform { [weak self] in
            guard let self else { return }
            let r1 = Event.fetchRequest()
            r1.predicate = NSPredicate(
                format: "zappedEventId == %@ AND kind == 9735 AND NOT pubkey IN %@",
                eventId,
                AppState.shared.bgAppState.blockedPubkeys
            )
            r1.sortDescriptors = [NSSortDescriptor(keyPath:\Event.created_at, ascending: true)]
            if let limit {
                r1.fetchLimit = limit
            }
            
            self.allZapEvents = ((try? bgContext.fetch(r1)) ?? [])
                .sorted(by: { !$0.isSpam && $1.isSpam })
            
            let receipts = self.allZapEvents.filter { (includeSpam || !$0.isSpam) && $0.fromPubkey != nil }
            let foundSpam = self.allZapEvents.count > receipts.count
            let summaries = self.summaryOnly ? TopZap.summaries(receipts) : []
            // NRPost normally prepares the sender here. Keep cache misses off
            // the main thread when ObservedPFP mounts the whole row of pills.
            for pubkey in Set(summaries.map(\.pubkey)) {
                _ = NRContact.instance(of: pubkey)
            }
            let zaps: [NRPost] = self.summaryOnly ? [] : receipts.map { NRPost(event: $0) }
                .sorted { $0.sats > $1.sats }
            let verifiedZaps = zaps.filter { $0.verified }
            let unverifiedZaps = zaps.filter { !$0.verified }

            let mostRecentZapCreatedAt = self.mostRecentZapCreatedAt
            
            DispatchQueue.main.async {
                if self.summaryOnly {
                    if self.topZaps != summaries { self.topZaps = summaries }
                } else {
                    self.verifiedZaps = verifiedZaps
                    self.unverifiedZaps = unverifiedZaps
                    self.foundSpam = foundSpam
                }
                if let completion {
                    completion(mostRecentZapCreatedAt)
                }
            }
            
            // Use this fetch, not the previous array still awaiting publication on main.
            let amounts = self.summaryOnly ? summaries.map(\.sats) : verifiedZaps.map(\.sats)
            self.fixTally(amounts: amounts)
        }
    }
    
    public func showMore() {
        // TODO: Implement solution for gap reactions 60d ago and 223d ago caused by: We have reactions until 60d, we fetch until 60d with limit 500, we receive from 250d ago and newer but because of limit result is cut off at 223d because relays don't support ASC/DESC.
        guard let eventId else { return }
        bg().perform { [weak self] in
            guard let self else { return }
            if let until = allZapEvents.last?.created_at {
                req(
                    RM.getEventReferences(
                        ids: [eventId],
                        limit: 500,
                        kinds: [9735],
                        since: NTimestamp(timestamp: Int(until))
                    )
                )
            }
            else {
                req(
                    RM.getEventReferences(
                        ids: [eventId],
                        limit: 500,
                        kinds: [9735]
                    )
                )
            }
            self.load(limit: 500)
        }
    }
    
    private func fixTally(amounts: [Double]) {
        guard let eventId else { return }
        let count = Int64(amounts.count)
        let tally = amounts.reduce(Int64(0)) { $0 + Int64($1) }

        if let event = Event.fetchEvent(id: eventId, context: bg()) {
            if event.zapsCount != count {
                event.zapsCount = count
                event.zapTally = tally
                ViewUpdates.shared.eventStatChanged.send(EventStatChange(id: event.id, zaps: count, zapTally: tally))
            }
        }
            
        var missing: [Event] = []
        for zap in allZapEvents {
            if let zapFromPubkey = zap.fromPubkey {
                if let contact = Contact.fetchByPubkey(zapFromPubkey, context: bg()), contact.metadata_created_at == 0 {
                    missing.append(zap)
                    EventRelationsQueue.shared.addAwaitingContact(contact, debugInfo: "PostZapsModel.001")
                }
            }
        }
            
        QueuedFetcher.shared.enqueue(pTags: missing.compactMap { $0.fromPubkey })
    }
}
