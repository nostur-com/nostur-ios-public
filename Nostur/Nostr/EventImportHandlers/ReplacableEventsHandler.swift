//
//  ReplacableEventHandler.swift
//  Nostur
//
//  Created by Fabian Lachman on 30/11/2025.
//

import Foundation
import CoreData

func handleReplacableEvent(nEvent: NEvent, context: NSManagedObjectContext) {
    guard (nEvent.kind.id >= 10000 && nEvent.kind.id < 20000) || nEvent.kind == .setMetadata || nEvent.kind == .contactList else { return }
    
    // delete older events
    let predicate = NSPredicate(format: "kind == %d AND pubkey == %@ AND created_at < %d", nEvent.kind.id, nEvent.publicKey, nEvent.createdAt.timestamp)
    let stores = context.persistentStoreCoordinator?.persistentStores ?? []

    // Batch deletes are SQLite-only. Canvas previews use isolated in-memory
    // stores, so delete their small fixture result sets through the context.
    if stores.isEmpty || stores.contains(where: { $0.type != NSSQLiteStoreType }) {
        let fetchRequest = Event.fetchRequest()
        fetchRequest.predicate = predicate
        fetchRequest.includesPropertyValues = false

        do {
            for event in try context.fetch(fetchRequest) {
                context.delete(event)
            }
        } catch {
            L.og.error("🔴🔴 Failed to delete older replaceable events for \(nEvent.id)")
        }
        return
    }

    let r = NSFetchRequest<NSFetchRequestResult>(entityName: "Event")
    r.predicate = predicate
    let batchDelete = NSBatchDeleteRequest(fetchRequest: r)
    batchDelete.resultType = .resultTypeCount
    
    do {
        _ = try context.execute(batchDelete) as! NSBatchDeleteResult
    } catch {
        L.og.error("🔴🔴 Failed to delete older replaceable events for \(nEvent.id)")
    }
}

// Handle replacable event (NIP-33)
func handleAddressableReplacableEvent(nEvent: NEvent, savedEvent: Event, context: NSManagedObjectContext) {
    guard (nEvent.kind.id >= 30000 && nEvent.kind.id < 40000) else { return }
         
    savedEvent.dTag = nEvent.tags.first(where: { $0.type == "d" })?.value ?? ""
    // update older events:
    // 1. set pointer to most recent (this one)
    // 2. set "is_update" flag on this one so it doesn't show up as new in feed
    let r = Event.fetchRequest()
    r.predicate = NSPredicate(format: "dTag == %@ AND kind == %d AND pubkey == %@", savedEvent.dTag, savedEvent.kind, nEvent.publicKey)

    var existingEventIds = Set<String>() // need to repoint all replies to older articles to the newest id
    
    // Set pointer on older events to the latest event id
    if let existingEvents = try? context.fetch(r) {
        
        // existingEvents will already include the savedEvent event also (can also be older one, if from relay that doesn't have latest
        let newestFirst = existingEvents.sorted { $0.created_at > $1.created_at }
        
        // most recent event (.created_at)
        if let first = newestFirst.first {
            // .mostRecentId should be nil
            first.mostRecentId = nil
            
            // if we already had this article, mark this one as "is_update" so it doesn't reappear in feed
            if existingEvents.count > 1 && first.id == savedEvent.id {
                savedEvent.flags = "is_update" // is supdate, don't reappear in feed
            }
            
            // older events
            for existingEvent in newestFirst.dropFirst() {
                existingEvent.mostRecentId = first.id
                existingEventIds.insert(existingEvent.id)
            }
            
            
            
            // Find existing replies referencing this event (can only be replyToRootId = "3XXXX:pubkey:dTag", or replyToRootId = "<older article ids>")
            // also do for replyToId
            if Set([Int64(30023), 32267, 34235, 34236]).contains(savedEvent.kind) { // Only do this for PRE kinds we thread against
                existingEventIds.insert(savedEvent.aTag)
                let fr = Event.fetchRequest()
                fr.predicate = NSPredicate(format: "kind IN {1,1111,1244} AND replyToRootId IN %@", existingEventIds)
                if let existingReplies = try? context.fetch(fr) {
                    for existingReply in existingReplies {
                        existingReply.replyToRootId = first.id
                        ViewUpdates.shared.eventRelationUpdate.send(
                            EventRelationUpdate(relationType: .replyToRoot, id: existingReply.id, event: first)
                        )
                        ViewUpdates.shared.eventRelationUpdate.send(
                            EventRelationUpdate(relationType: .replyToRootInverse, id: first.id, event: existingReply)
                        )
                    }
                }
                
                let fr2 = Event.fetchRequest()
                fr2.predicate = NSPredicate(format: "kind IN {1,1111,1244} AND replyToId IN %@", existingEventIds)
                if let existingReplies = try? context.fetch(fr2) {
                    for existingReply in existingReplies {
                        existingReply.replyToId = first.id
                        ViewUpdates.shared.eventRelationUpdate.send(
                            EventRelationUpdate(relationType: .replyTo, id: existingReply.id, event: first)
                        )
                    }
                }
            }
        }
    }

    if Set([30311,34235,34236]).contains(savedEvent.kind) { // Only update views for kinds that need it (so far: 30311)
        ViewUpdates.shared.replacableEventUpdate.send(savedEvent)
    }
}
