//
//  Maintenance.swift
//  Nostur
//
//  Created by Fabian Lachman on 01/02/2023.
//

import Foundation
import CoreData
import KeychainAccess
import NostrEssentials

struct Maintenance {
    
    @MainActor
    static func deleteAllEventsAndContacts(context: NSManagedObjectContext) async {
#if DEBUG
        guard IS_SIMULATOR else { return }
        await context.perform {
            
            let fr = NSFetchRequest<NSFetchRequestResult>(entityName: "Event")
            fr.predicate = NSPredicate(value: true)
            
            let frBatchDelete = NSBatchDeleteRequest(fetchRequest: fr)
            frBatchDelete.resultType = .resultTypeCount
            
            if let result = try? context.execute(frBatchDelete) as? NSBatchDeleteResult {
                if let count = result.result as? Int, count > 0 {
                    L.maintenance.info("🧹🧹 Deleted \(count) events")
                }
            }
            
            let fr2 = NSFetchRequest<NSFetchRequestResult>(entityName: "Contact")
            fr2.predicate = NSPredicate(value: true)
            
            let fr2BatchDelete = NSBatchDeleteRequest(fetchRequest: fr2)
            fr2BatchDelete.resultType = .resultTypeCount
            
            if let result2 = try? context.execute(fr2BatchDelete) as? NSBatchDeleteResult {
                if let count = result2.result as? Int, count > 0 {
                    L.maintenance.info("🧹🧹 Deleted \(count) contacts")
                }
            }
        }
#endif
    }

    @MainActor
    static func ensureBootstrapRelaysExist(context: NSManagedObjectContext) async {
        await context.perform {
            let r = CloudRelay.fetchRequest()
            if let relaysCount = try? context.fetch(r).count {
                if (relaysCount == 0) {
                    let bootstrapRelay1 = CloudRelay(context: context)
                    bootstrapRelay1.url_ = "wss://nos.lol"
                    bootstrapRelay1.read = true
                    bootstrapRelay1.write = true
                    bootstrapRelay1.search = true
                    bootstrapRelay1.auth = true
                    bootstrapRelay1.createdAt = Date.now
                    
                    let bootstrapRelay2 = CloudRelay(context: context)
                    bootstrapRelay2.url_ = "wss://relay.damus.io"
                    bootstrapRelay2.read = false
                    bootstrapRelay2.write = true
                    bootstrapRelay2.search = true
                    bootstrapRelay2.auth = true
                    bootstrapRelay2.createdAt = Date.now
                                     
                    let bootstrapRelay3 = CloudRelay(context: context)
                    bootstrapRelay3.url_ = "wss://relay.primal.net"
                    bootstrapRelay3.read = false
                    bootstrapRelay3.write = true
                    bootstrapRelay3.search = true
                    bootstrapRelay3.auth = false
                    bootstrapRelay3.createdAt = Date.now
                    
                    let bootstrapRelay4 = CloudRelay(context: context)
                    bootstrapRelay4.url_ = "wss://nostr.wine"
                    bootstrapRelay4.read = true
                    bootstrapRelay4.write = false // paid to write
                    bootstrapRelay4.search = true
                    bootstrapRelay4.auth = false
                    bootstrapRelay4.createdAt = Date.now

                    let bootstrapRelay5 = CloudRelay(context: context)
                    bootstrapRelay5.url_ = "wss://purplepag.es"
                    bootstrapRelay5.read = true
                    bootstrapRelay5.write = true
                    bootstrapRelay5.search = true
                    bootstrapRelay5.auth = false
                    bootstrapRelay5.createdAt = Date.now

                    let bootstrapRelay6 = CloudRelay(context: context)
                    bootstrapRelay6.url_ = "wss://relay.nostrcheck.me"
                    bootstrapRelay6.read = true
                    bootstrapRelay6.write = true
                    bootstrapRelay6.search = true
                    bootstrapRelay6.auth = true
                    bootstrapRelay6.createdAt = Date.now
                }
            }
            
        }
    }
    
    // Version based migrations
    // Runs on viewContext. Must finish before app can continue launch
    static func upgradeDatabase(context: NSManagedObjectContext) async {
#if DEBUG
        L.maintenance.info("🧹🧹 Starting version based maintenance")
#endif
        await context.perform {
            Self.upgradeToFullWidth(context: context)
            Self.runAddKtag(context: context)
            Self.runRestoreFooterButtons(context: context)
            Self.runDeleteEventsWithoutId(context: context)
            Self.runUseDtagForReplacableEvents(context: context)
//            Self.runSetAtagForReplacableEvents(context: context) // Removed, can't query relays for multiple aTags so nevermind. Maybe useful in the future but not now
            Self.runInsertFixedNames(context: context)
            Self.runFixArticleReplies(context: context)
            Self.runFixImposterFalsePositivesAgainAgain(context: context)
            Self.runFixZaps(context: context)
            Self.runPutRepostedPubkeyInOtherPubkey(context: context)
            Self.runPutReactionToPubkeyInOtherPubkey(context: context)
            Self.runBackfillGiftwrappedReactionGroupIds(context: context)
            Self.runClearPrivatePostReactionGroupIds(context: context)
            Self.runUpdateKeychainInfo(context: context)
            Self.runSaveFullAccountFlag(context: context)
            Self.runUpgradeDMs(context: context)
            Self.runInsertFixedPfps(context: context)
            Self.runPutReferencedAtag(context: context)
            Self.runSetCloudFeedOrder(context: context)
            Self.runRemoveZapRequests(context: context)
            Self.runTempAlways(context: context)
            do {
                if context.hasChanges {
                    try context.save()
                }
            }
            catch {
                L.maintenance.error("🧹🧹 🔴🔴 Version based maintenance could not save: \(error)")
            }
        }
    }
    
    
    // Clean up things older than X days
    // Deletes ALL KIND=0 Events (except own), because should have Contact entity.
    // Keeps bookmarks
    // Keeps own events
    // Keeps contacts/posts with private notes
    // Could run in background, maybe on app minimize
    static func dailyMaintenance(context: NSManagedObjectContext, force: Bool = false) async -> Bool {
        
        // Time based migrations
    
        let lastMaintenanceTimestamp = Date(timeIntervalSince1970: TimeInterval(SettingsStore.shared.lastMaintenanceTimestamp))
        let hoursAgo = Date(timeIntervalSinceNow: -86_400)
        guard force || (lastMaintenanceTimestamp < hoursAgo) else { // don't do maintenance more than once every 24 hours
            L.maintenance.info("🧹🧹 Skipping maintenance");
            return false
        }
        do {
            try await LiveHistoryRecorder.shared.flush()
            let accounts = try await context.perform {
                Set(try context.fetch(CloudAccount.fetchRequest()).map { $0.publicKey })
            }
            let seedContext = DataProvider.shared().newTaskContext()
            try await LiveHistoryRecorder.preserveCache(
                active: UserDefaults.standard.string(forKey: "activeAccountPublicKey") ?? "",
                accounts: accounts, context: seedContext)
            try Task.checkCancellation()
        } catch {
            L.maintenance.error("Deferring database cleanup until public history is archived: \(error.localizedDescription)")
            return false
        }
        L.maintenance.info("🧹🧹 Starting time based maintenance")
        
        return await context.perform {
            Self.audioDownloadCacheCleanUp()
            do {
                try Self.databaseCleanUp(context)
                try context.save()
                SettingsStore.shared.lastMaintenanceTimestamp = Int(Date.now.timeIntervalSince1970)
                return true
            } catch {
                L.maintenance.error("Database cleanup failed; will retry: \(error.localizedDescription)")
                return false
            }
        }
    }
    
    // SetMetadata can have a banner field now.
    func rescanForBannerFields() {
        DataProvider.shared().container.viewContext.perform {
            
            do {
                let decoder = JSONDecoder()
                
                let er = NSFetchRequest<Event>(entityName: "Event")
                er.predicate = NSPredicate(format: "kind == 0")
                er.sortDescriptors = [NSSortDescriptor(keyPath: \Event.created_at, ascending: false)]
                let metaEvents = try! er.execute()
                
                let cr = NSFetchRequest<Contact>(entityName: "Contact")
                cr.sortDescriptors = [NSSortDescriptor(keyPath: \Contact.updated_at, ascending: false)]
                let contacts = try! cr.execute()
                
                for contact in contacts {
                    // TODO: `replace with new function (updateContactFromMetaEvent)
                    if let lastEvent = metaEvents.first(where: { $0.pubkey == contact.pubkey }) {
                        guard let metaData = try? decoder.decode(NSetMetadata.self, from: (lastEvent.content?.data(using: .utf8, allowLossyConversion: false)!)!) else {
                            continue
                        }
                        if metaData.banner != nil {
                            contact.banner = metaData.banner!
                            L.maintenance.info("🧹🧹  Updated banner \(metaData.banner!) for \(contact.pubkey)")
                        }
                    }
                }
                try DataProvider.shared().container.viewContext.save()
                L.og.debug("💾💾💾💾 Saved to disk / iCloud 💾💾💾💾")
            }
            
            catch let error {
                L.maintenance.info("🧹🧹 🔴🔴 😢😢😢 XX \(error)")
            }
        }
    }
    
    func deleteAllContacts() {
        //        if (1 == 1) { return }
        //        DataProvider.shared().container.viewContext.perform {
        //            do {
        //                let r = NSFetchRequest<Contact>()
        //                r.entity = Contact.entity()
        //                r.sortDescriptors = [NSSortDescriptor(keyPath: \Contact.updated_at, ascending: false)]
        //
        //                guard let allContacts = try? r.execute() else {
        //                    L.maintenance.info("😢 XX")
        //                    return
        //                }
        //
        //                for contact in allContacts {
        //                    DataProvider.shared().container.viewContext.delete(contact)
        //                }
        //
        //                try DataProvider.shared().container.viewContext.save()
        //            } catch let error  {
        //                L.maintenance.info("😢😢😢 XX \(error)")
        //            }
        //        }
    }
    
    @MainActor
    static func cleanUpInactiveWoTFiles() async {
        do {
            let accounts = try viewContext().fetch(CloudAccount.fetchRequest())
            let pubkeys = Set(accounts.map { $0.publicKey })
            await Task.detached(priority: .utility) {
                do {
                    let removed = try WebOfTrustSnapshotStore().removeInactiveSnapshots(activeAccountPubkeys: pubkeys)
                    if removed > 0 {
                        L.maintenance.info("Removed \(removed) inactive account WoT files")
                    }
                } catch {
                    L.maintenance.error("Could not clean up inactive WoT files: \(error.localizedDescription)")
                }
            }.value
        } catch {
            L.maintenance.error("Could not fetch accounts for WoT file cleanup: \(error.localizedDescription)")
        }
    }

    static func audioDownloadCacheCleanUp() {
        TemporaryMediaFiles.shared.cleanUpAbandonedFiles()
    }

    // NIP-40: delete DM events (NIP-04 kind 4, NIP-17 kind 14/15) whose expiration timestamp has passed.
    // Disappearing messages is opt-in per conversation: only conversations whose CloudDMState has it
    // enabled are purged (any local account opting in counts). Deletion is permanent: turning the
    // toggle off later does not restore already-deleted messages.
    // Intentionally ignores the own-account / bookmark exclusions used elsewhere: an expiring message
    // should disappear even if it's our own or bookmarked.
    static func deleteExpiredDMs(_ context: NSManagedObjectContext) {
        let dmStatesFr = CloudDMState.fetchRequest()
        let dmStates: [CloudDMState] = (try? context.fetch(dmStatesFr)) ?? []
        let enabledConversationIds = Set(dmStates.filter { $0.disappearingMessagesSetting.enabled }.map { $0.conversationId })
        guard !enabledConversationIds.isEmpty else { return } // nothing opted in, skip the Event scan

        let now = Int64(Date.now.timeIntervalSince1970)
        let fr = NSFetchRequest<Event>(entityName: "Event")
        fr.predicate = NSPredicate(format: "kind IN {4,14,15} AND groupId IN %@ AND tagsSerialized CONTAINS %@", Array(enabledConversationIds), "expiration")
        guard let candidates = try? context.fetch(fr) else { return }
        let expiredIds: [String] = candidates.compactMap { event in
            guard let expString = event.fastTags.first(where: { $0.0 == "expiration" })?.1,
                  let exp = Int64(expString), exp <= now
            else { return nil }
            return event.id
        }
        guard !expiredIds.isEmpty else { return }

        let del = NSFetchRequest<NSFetchRequestResult>(entityName: "Event")
        del.predicate = NSPredicate(format: "id IN %@", expiredIds)
        let batchDelete = NSBatchDeleteRequest(fetchRequest: del)
        batchDelete.resultType = .resultTypeCount
        do {
            let result = try context.execute(batchDelete) as! NSBatchDeleteResult
            if let count = result.result as? Int, count > 0 {
                L.maintenance.info("🧹🧹 Deleted \(count) expired DM events (NIP-40)")
            }
        } catch {
            L.maintenance.info("🧹🧹 🔴🔴 Failed to delete expired DM events (NIP-40)")
        }
    }

    // Run the expired-DM purge promptly (e.g. on returning from background), outside the 24h maintenance throttle.
    static func purgeExpiredDMsNow() async {
        let context = bg()
        await context.perform {
            Self.deleteExpiredDMs(context)
        }
    }

    // TODO: NEED TO INVERT, DELETE ALL EXCEPT.. (instead of now: delete only *these*)
    static func databaseCleanUp(_ context: NSManagedObjectContext) throws {
        let frA = CloudAccount.fetchRequest()
        let allAccounts = Array(try context.fetch(frA))
        let ownAccountPubkeys = allAccounts.reduce([String]()) { partialResult, account in
            var newResult = Array(partialResult)
            if (account.isFullAccount) || (account.privateKey != nil) { // only if it is really our account. .privateKey could return nil if device is restarted, not unlocked yet, so keychain access not available. so we also track full account by "full_account" flag in db.
                newResult.append(account.publicKey)
            }
            return newResult
        }
        
        let regex = ".*(" + ownAccountPubkeys.map {
            NSRegularExpression.escapedPattern(for: serializedP($0))
        }.joined(separator: "|") + ").*"
        
        let ownAccountBookmarkIds:Set<String> = Set(try context.fetch(Bookmark.fetchRequest()).compactMap { $0.eventId })
        
        let ownAccountPrivateNoteEventIds:Set<String> = Set(try context.fetch(CloudPrivateNote.fetchRequest()).compactMap({ pn in
            guard let type = pn.type,
                  type == CloudPrivateNote.PrivateNoteType.post.rawValue,
                  let eventId = pn.eventId
            else { return nil }
            return eventId
        }))
        
        let pfr = NSFetchRequest<NSFetchRequestResult>(entityName: "PersistentNotification")
        let fiveDaysAgo = Date.now.addingTimeInterval(-432_000)
        let monthsAgo = Date.now.addingTimeInterval(-5_356_800) // 2 months
        pfr.predicate = NSPredicate(format: "createdAt < %@ AND NOT readAt = nil AND type_ != %@", fiveDaysAgo as NSDate, PNType.relayConfigNotOptimal.rawValue)

        let pfrBatchDelete = NSBatchDeleteRequest(fetchRequest: pfr)
        pfrBatchDelete.resultType = .resultTypeCount

        do {
            let result = try context.execute(pfrBatchDelete) as! NSBatchDeleteResult
            if let count = result.result as? Int, count > 0 {
                L.maintenance.info("🧹🧹 Deleted \(count) old notifications")
            }
        } catch {
            L.maintenance.info("🧹🧹 🔴🔴 Failed to delete old notifications")
        }

        let xDaysAgo = IS_CATALYST ? Date.now.addingTimeInterval(-2_678_400) : Date.now.addingTimeInterval(-345_600) // 4 days on phone, 31 days on Desktop
        
        
        
        // CLEAN UP EVENTS WITHOUT SIG (BUG FROM PostPreview)
        let frNoSig = NSFetchRequest<NSFetchRequestResult>(entityName: "Event")
        frNoSig.predicate = NSPredicate(format: "(sig == nil OR sig == \"\") AND flags != \"nsecbunker_unsigned\" AND otherId == nil")
        
        let frNoSigbatchDelete = NSBatchDeleteRequest(fetchRequest: frNoSig)
        frNoSigbatchDelete.resultType = .resultTypeCount
        
        do {
            let result = try context.execute(frNoSigbatchDelete) as! NSBatchDeleteResult
            if let count = result.result as? Int, count > 0 {
                L.maintenance.info("🧹🧹 Deleted \(count) events without signature")
            }
        } catch {
            L.maintenance.info("🧹🧹 🔴🔴 Failed to delete events without signature")
        }
        
        
        
        
        // KIND 1,1111,1222,1244,4,14,5,6,20,9802,30023,34235,34236
        // OLDER THAN X DAYS
        // IS NOT BOOKMARKED
        // IS NOT OWN EVENT
        // DOES NOT HAVE OUR PUBKEY IN p (Notifications)
        // DONT DELETE MUTED BLOCKED, SO OUR BLOCK LIST STILL FUNCTIONS....
        // DONT DELETE POSTS THAT SHOULD BE SAVED FOR LOCAL FEED STATE RESTORE (LocalFeedState.onScreenIds/.parentIds) ONLY PINNED TABS (CLOUDFEED)
        // TODO: DONT EXPORT MUTED / BLOCKED. KEEP HERE SO WE DONT HAVE TO KEEP ..REPARSING
        
        let feedStateIdsToKeep: Set<String> = Set(LocalFeedStateManager.shared.getFeedStates()
            .flatMap { $0.onScreenIds + Array($0.parentIds) }) // All on screen ids and parent ids from all feed states in 1 set.
        
        // Ids to keep: own bookmarks, privatenotes
        let mergedIds = Set(ownAccountBookmarkIds).union(Set(ownAccountPrivateNoteEventIds)).union(feedStateIdsToKeep)
        
        let fr16 = NSFetchRequest<NSFetchRequestResult>(entityName: "Event")
        fr16.predicate = NSPredicate(format: "created_at < %i AND kind IN {1,1111,1222,1244,4,14,5,6,16,20,1068,9802,30311,30023,34235,34236} AND NOT id IN %@ AND NOT (pubkey IN %@ OR tagsSerialized MATCHES %@)", Int64(xDaysAgo.timeIntervalSince1970), mergedIds, ownAccountPubkeys, regex)
        
        let fr16batchDelete = NSBatchDeleteRequest(fetchRequest: fr16)
        fr16batchDelete.resultType = .resultTypeCount
        
        do {
            let result = try context.execute(fr16batchDelete) as! NSBatchDeleteResult
            if let count = result.result as? Int, count > 0 {
                L.maintenance.info("🧹🧹 Deleted \(count) kind {1,1111,1222,1244,4,14,5,6,16,20,1068,9802,30311,30023,34235} events - keeping \(mergedIds.count) ids")
            }
        } catch {
            L.maintenance.info("🧹🧹 🔴🔴 Failed to delete {1,1111,1222,1244,4,14,5,6,16,20,1068,9802,30311,30023,34235,34236} data")
        }

        // NIP-40: delete expired DM messages (NIP-04 / NIP-17)
        Self.deleteExpiredDMs(context)


        // KIND 7,8
        // OLDER THAN X DAYS
        // PUBKEY NOT IN OWN ACCOUNTS
        // OR PUBKEY OF OWN ACCOUNTS NOT IN SERIALIZED TAGS
        let fr78 = NSFetchRequest<NSFetchRequestResult>(entityName: "Event")
        
        fr78.predicate = NSPredicate(format: "created_at < %i AND kind IN {8,7} AND groupId == nil AND NOT (pubkey IN %@ OR tagsSerialized MATCHES %@)", Int64(xDaysAgo.timeIntervalSince1970), ownAccountPubkeys, regex)
        
        let fr78batchDelete = NSBatchDeleteRequest(fetchRequest: fr78)
        fr78batchDelete.resultType = .resultTypeCount
        
        do {
            let result = try context.execute(fr78batchDelete) as! NSBatchDeleteResult
            if let count = result.result as? Int, count > 0 {
                L.maintenance.info("🧹🧹 Deleted \(count) kind {8,7} events")
            }
        } catch {
            L.maintenance.info("🧹🧹 🔴🔴 Failed to delete 8,7 data")
        }
        
        // KIND 9735
        // OLDER THAN X DAYS
        // otherPubkey NOT IN OWN ACCOUNTS
        let fr9735 = Event.fetchRequest()
        fr9735.predicate = NSPredicate(format: "created_at < %i AND kind == 9735 AND (otherPubkey == nil OR NOT otherPubkey IN %@)", Int64(xDaysAgo.timeIntervalSince1970), ownAccountPubkeys)
        
        var deleted9735 = 0
        if let zaps = try? context.fetch(fr9735) {
            for zap in zaps {
                context.delete(zap)
                deleted9735 += 1
            }
        }
        L.maintenance.info("🧹🧹 Deleted \(deleted9735) zaps")
        
        // KIND 0
        // REMOVE ALL BECAUSE EVERY KIND 0 HAS A CONTACT
        // DONT REMOVE OWN KIND 0
        let fr0 = NSFetchRequest<NSFetchRequestResult>(entityName: "Event")
        fr0.predicate = NSPredicate(format: "(kind == 0) AND NOT pubkey IN %@", ownAccountPubkeys)
        
        let fr0batchDelete = NSBatchDeleteRequest(fetchRequest: fr0)
        fr0batchDelete.resultType = .resultTypeCount
        
        do {
            let result = try context.execute(fr0batchDelete) as! NSBatchDeleteResult
            if let count = result.result as? Int, count > 0 {
                L.maintenance.info("🧹🧹 Deleted \(count) kind=0 events")
            }
        } catch {
            L.maintenance.info("🧹🧹 🔴🔴 Failed to delete kind=0 data")
        }

        
        // DELETE OLDER KIND 3 + 10002 + 10050 EVENTS
        // BUT NOT OUR OWN OR THOSE WE ARE FOLLOWING (FOR WoT follows-follows)
        // AND NOT OUR PUBKEY IN p (is following us, for following notifications)
        
        var followingPubkeys = Set(ownAccountPubkeys)
        for account in allAccounts {
            if account.privateKey != nil {
                followingPubkeys = followingPubkeys.union(account.followingPubkeys)
            }
        }
        
        let r = NSFetchRequest<Event>(entityName: "Event")
        r.predicate = NSPredicate(format: "kind IN {3,10002,10050} AND NOT (pubkey IN %@ OR tagsSerialized MATCHES %@)", followingPubkeys, regex)
        r.sortDescriptors = [NSSortDescriptor(keyPath: \Event.created_at, ascending: false)]
        let kind3or10002 = try context.fetch(r)
        
        var noDuplicates:Dictionary<String, Event> = [:]
        var forDeletion:[Event] = []
        
        for event in kind3or10002 {
            if noDuplicates[event.pubkey + String(event.kind)] != nil {
                forDeletion.append(event)
            }
            else {
                noDuplicates[event.pubkey + String(event.kind)] = event
            }
        }
        for toDelete in forDeletion {
            context.delete(toDelete)
        }
        
        var olderKind3DeletedCount = 0
        for remaining in noDuplicates.values {
            if remaining.created_at < Int64(xDaysAgo.timeIntervalSince1970) {
                context.delete(remaining)
                olderKind3DeletedCount = olderKind3DeletedCount + 1
            }
        }
        
        if !forDeletion.isEmpty {
            L.maintenance.info("🧹🧹 Deleted \(forDeletion.count) duplicate kind 3,10002,10050 events")
        }
        if olderKind3DeletedCount > 0 {
            L.maintenance.info("🧹🧹 Deleted \(olderKind3DeletedCount) older kind 3,10002,10050 events")
        }
        
        // DELETE ALL REPLACEABLE EVENTS THAT ARE NOT THE MOST RECENT
        let frReplaceableDelete = NSFetchRequest<NSFetchRequestResult>(entityName: "Event")
        
        frReplaceableDelete.predicate = NSPredicate(format: "kind >= 30000 AND kind < 40000 AND NOT mostRecentId = nil")
        
        let frReplaceableBatchDelete = NSBatchDeleteRequest(fetchRequest: frReplaceableDelete)
        frReplaceableBatchDelete.resultType = .resultTypeCount
        
        do {
            let result = try context.execute(frReplaceableBatchDelete) as! NSBatchDeleteResult
            if let count = result.result as? Int, count > 0 {
                L.maintenance.info("🧹🧹 Deleted \(count) replaceable events")
            }
        } catch {
            L.maintenance.info("🧹🧹 🔴🔴 Failed to delete replaceable events")
        }
        
        // ALL OTHER UNKNOWN KINDS
        // OLDER THAN X DAYS
        // PUBKEY NOT IN OWN ACCOUNTS
        // OR PUBKEY OF OWN ACCOUNTS NOT IN SERIALIZED TAGS
        let frOther = NSFetchRequest<NSFetchRequestResult>(entityName: "Event")
        
        frOther.predicate = NSPredicate(format: "created_at < %i AND NOT kind IN {0,1,1111,1222,1244,3,4,14,5,6,16,7,8,20,1068,9734,9735,9802,10002,10050,30030,30311,30023,34235,34236} AND NOT (pubkey IN %@ OR tagsSerialized MATCHES %@)", Int64(xDaysAgo.timeIntervalSince1970), ownAccountPubkeys, regex)
        
        let frOtherbatchDelete = NSBatchDeleteRequest(fetchRequest: frOther)
        frOtherbatchDelete.resultType = .resultTypeCount
        
        do {
            let result = try context.execute(frOtherbatchDelete) as! NSBatchDeleteResult
            if let count = result.result as? Int, count > 0 {
                L.maintenance.info("🧹🧹 Deleted \(count) unknown kind events")
            }
        } catch {
            L.maintenance.info("🧹🧹 🔴🔴 Failed to delete unknown kind data")
        }
        
        
        // Posts, Reactions, Zaps where our account is mentioned in tag
        // OLDER THAN 2 MONTHS
        // PUBKEY NOT IN OWN ACCOUNTS
        let frTagsSerialized = NSFetchRequest<NSFetchRequestResult>(entityName: "Event")
        
        frTagsSerialized.predicate = NSPredicate(format: "(created_at < %i AND kind IN {1,1111,1222,1244,7,9734,9735} AND NOT pubkey IN %@) AND tagsSerialized MATCHES %@", Int64(monthsAgo.timeIntervalSince1970), ownAccountPubkeys, regex)
        
        let frTagsSerializedbatchDelete = NSBatchDeleteRequest(fetchRequest: frTagsSerialized)
        frTagsSerializedbatchDelete.resultType = .resultTypeCount
        
        do {
            let result = try context.execute(frTagsSerializedbatchDelete) as! NSBatchDeleteResult
            if let count = result.result as? Int, count > 0 {
                L.maintenance.info("🧹🧹 Deleted \(count) replies/reactions/zaps to our accounts")
            }
        } catch {
            L.maintenance.info("🧹🧹 🔴🔴 Failed to delete replies/reactions/zaps to our accounts")
        }
                
        // Keep imposter cache
        // Keep zapper pubkey cache
        // Without metadata (kind 0 missing)
        // not our own accounts + following (followingPubkeys = own + following)
        let frContacts = NSFetchRequest<NSFetchRequestResult>(entityName: "Contact")
        frContacts.predicate = NSPredicate(format: "couldBeImposter == -1 AND zapperPubkey == nil AND metadata_created_at == 0 AND NOT pubkey IN %@", followingPubkeys)
        
        let frContactsbatchDelete = NSBatchDeleteRequest(fetchRequest: frContacts)
        frContactsbatchDelete.resultType = .resultTypeCount
        
        do {
            let result = try context.execute(frContactsbatchDelete) as! NSBatchDeleteResult
            if let count = result.result as? Int, count > 0 {
                L.maintenance.info("🧹🧹 Deleted \(count) contacts without metadata")
            }
        } catch {
            L.maintenance.info("🧹🧹 🔴🔴 Failed to delete contacts without metadata")
        }
        
        
        // All contacts not in WoT
        // only if contacts > 15000
        // only if WoT size > 7000
        // only older than 2 months (updated_at)
        // not our own accounts + following (followingPubkeys = own + following)
        
        guard WebOfTrust.shared.allowedKeysCount > 7000 else { return }
        
        // Keep imposter cache
        let frContactsWoT = Contact.fetchRequest()
        frContactsWoT.predicate = NSPredicate(format: "updated_at < %i AND couldBeImposter == -1 AND NOT pubkey IN %@", Int64(monthsAgo.timeIntervalSince1970), followingPubkeys)
        
        // to keep that have private note
        let privateNotePubkeys = Set(CloudPrivateNote.fetchAll(context: context).filter { $0.pubkey != nil }.map { $0.pubkey })
        
        var deletedContacts = 0
        if let contacts = try? context.fetch(frContactsWoT) {
            for contact in contacts {
                if !WebOfTrust.shared.isAllowed(contact.pubkey) && !privateNotePubkeys.contains(contact.pubkey) && contact.couldBeImposter == -1 {
                    context.delete(contact)
                    deletedContacts += 1
                }
            }
        }
        L.maintenance.info("🧹🧹 Deleted \(deletedContacts) old contacts not in Web of Trust")
    }
    
    
    // Check if a migration has already been executed
    static func didRun(migrationCode:migrationCode, context:NSManagedObjectContext) -> Bool {
        let fr = Migration.fetchRequest()
        fr.predicate = NSPredicate(format: "migrationCode == %@", migrationCode.rawValue)
        fr.fetchLimit = 1
        fr.resultType = .countResultType
        return ((try? context.count(for: fr)) ?? 0) > 0
    }
    
    // Run once to add kTag
    static func runAddKtag(context: NSManagedObjectContext) {
        guard !Self.didRun(migrationCode: migrationCode.addKtag, context: context) else { return }
        
        // 1. For each kind:1 add k-tag to (backwards compatible other kind)
        let fr = Event.fetchRequest()
        fr.predicate = NSPredicate(format: "kind == 1")
        
        guard let kind1s = try? context.fetch(fr) else {
            L.maintenance.error("🧹🧹 🔴🔴 runAddKtag: Could not fetch (runAddKtag)")
            return
        }
        
        L.maintenance.info("🧹🧹 runAddKtag: Found \(kind1s.count) events")
        
        var countKtags = 0
        for event in kind1s {
            if let kTag = event.fastTags.first(where: { $0.0 == "k" })?.1, let kTagInt = Int64(kTag) {
                event.kTag = kTagInt
                countKtags += 1
            }
        }
        
        if countKtags > 0 {
            L.maintenance.info("🧹🧹 runAddKtag: kTag updated for \(countKtags) events")
        }
        
        let migration = Migration(context: context)
        migration.migrationCode = migrationCode.addKtag.rawValue
    }
    
    // Run once to apply full width on iOS 26 (remove toggle)
    static func upgradeToFullWidth(context: NSManagedObjectContext) {
        if #available(iOS 26.0, *) {
            guard !Self.didRun(migrationCode: migrationCode.upgradeToFullWidth, context: context) else { return }
            
            SettingsStore.shared.fullWidthImages = true
            
            let migration = Migration(context: context)
            migration.migrationCode = migrationCode.upgradeToFullWidth.rawValue
        }
    }
    
    // Run once to fill dTag and delete old replacable events
    static func runUseDtagForReplacableEvents(context: NSManagedObjectContext) {
        guard !Self.didRun(migrationCode: migrationCode.useDtagForReplacableEvents, context: context) else { return }
        
        // 1. For each replacable event, save the dtag
        let fr = Event.fetchRequest()
        fr.predicate = NSPredicate(format: "kind >= 30000 AND kind < 40000")
        
        guard let replacableEvents = try? context.fetch(fr) else {
            L.maintenance.error("🧹🧹 🔴🔴 runUseDtagForReplacableEvents: Could not fetch replacable events")
            return
        }
        
        L.maintenance.info("🧹🧹 runUseDtagForReplacableEvents: Found \(replacableEvents.count) replacable events")
        
        for event in replacableEvents {
            event.dTag = event.fastTags.first(where: { $0.0 == "d" })?.1 ?? ""
            if event.dTag != "" {
                L.maintenance.info("🧹🧹 runUseDtagForReplacableEvents: dTag set to: \(event.dTag) for \(event.id)")
            }
        }
        
        // 2. For each replacable event, find same author + dtag, keep most recent, delete older
        for event in replacableEvents {
            let matches = replacableEvents.filter { $0.pubkey == event.pubkey && $0.dTag == event.dTag }
            if matches.count <= 1 { continue } // if we have just 1 match, no need to delete older
            
            // only keep the most recent
            guard let keep = matches.sorted(by: { $0.created_at > $1.created_at }).first else { continue }
            for match in matches {
                if match != keep {
                    match.mostRecentId = keep.id
                }
            }
        }
        
        let migration = Migration(context: context)
        migration.migrationCode = migrationCode.useDtagForReplacableEvents.rawValue
    }
    
    // Run once to delete events without id (old bug)
    static func runDeleteEventsWithoutId(context: NSManagedObjectContext) {
        guard !Self.didRun(migrationCode: migrationCode.deleteEventsWithoutId, context: context) else { return }
        
        let fr = Event.fetchRequest()
        fr.predicate = NSPredicate(format: "id == \"\"")
        
        guard let eventsWithoutId = try? context.fetch(fr) else {
            L.maintenance.error("🧹🧹 🔴🔴 runDeleteEventsWithoutId: Could not fetch eventsWithoutId")
            return
        }
        
        L.maintenance.info("🧹🧹 eventsWithoutId: Found \(eventsWithoutId.count) eventsWithoutId")
        
        for event in eventsWithoutId {
            context.delete(event)
        }
        
        let migration = Migration(context: context)
        migration.migrationCode = migrationCode.deleteEventsWithoutId.rawValue
    }
    
    // Run once to delete all zap requests
    static func runRemoveZapRequests(context: NSManagedObjectContext) {
        guard !Self.didRun(migrationCode: migrationCode.removeZapRequests, context: context) else { return }
        
        let fr = NSFetchRequest<NSFetchRequestResult>(entityName: "Event")
        fr.predicate = NSPredicate(format: "kind == 9734")
        
        let frBatchDelete = NSBatchDeleteRequest(fetchRequest: fr)
        frBatchDelete.resultType = .resultTypeCount
        
        do {
            let result = try context.execute(frBatchDelete) as! NSBatchDeleteResult
            if let count = result.result as? Int, count > 0 {
                L.maintenance.info("🧹🧹 Deleted \(count) zap requests")
            }
        } catch {
            L.maintenance.info("🧹🧹 🔴🔴 Failed to delete zap requests")
        }
        
        
        let migration = Migration(context: context)
        migration.migrationCode = migrationCode.removeZapRequests.rawValue
    }
    
    // Run once to put .anyName in fixedName
    static func runInsertFixedNames(context: NSManagedObjectContext) {
        guard !Self.didRun(migrationCode: migrationCode.insertFixedNames, context: context) else { return }
        
        let fr = Contact.fetchRequest()
        fr.predicate = NSPredicate(format: "fixedName == nil")
        
        guard let contacts = try? context.fetch(fr) else {
            L.maintenance.error("🧹🧹 🔴🔴 runInsertFixedNames: Could not fetch")
            return
        }
        
        L.maintenance.info("🧹🧹 runInsertFixedNames: Found \(contacts.count) contacts")
        
        for contact in contacts {
            if contact.anyName != contact.authorKey {
                contact.fixedName = contact.anyName
            }
        }
        
        let migration = Migration(context: context)
        migration.migrationCode = migrationCode.insertFixedNames.rawValue
    }
    
    // Run once to put .picture in fixedPfp
    static func runInsertFixedPfps(context: NSManagedObjectContext) {
        guard !Self.didRun(migrationCode: migrationCode.insertFixedPfps, context: context) else { return }
        
        let fr = Contact.fetchRequest()
        fr.predicate = NSPredicate(format: "fixedPfp == nil")
        
        guard let contacts = try? context.fetch(fr) else {
            L.maintenance.error("🧹🧹 🔴🔴 runInsertFixedPfps: Could not fetch")
            return
        }
        
        L.maintenance.info("🧹🧹 runInsertFixedPfps: Found \(contacts.count) contacts")
        
        for contact in contacts {
            contact.fixedPfp = contact.picture
        }
        
        let migration = Migration(context: context)
        migration.migrationCode = migrationCode.insertFixedPfps.rawValue
    }
    
    // Run once to fix replies to existing replacable events
    static func runFixArticleReplies(context: NSManagedObjectContext) {
        guard !Self.didRun(migrationCode: migrationCode.fixArticleReplies, context: context) else { return }
        
        // Find all posts referencing an article
        let fr = Event.fetchRequest()
        fr.predicate = NSPredicate(format: "kind == 1 AND tagsSerialized CONTAINS %@", "[\"a\",\"30023:")
        
        if let articleReplies = try? context.fetch(fr) {
            L.maintenance.info("🧹🧹 runFixArticleReplies: Found \(articleReplies.count) article replies")
            for reply in articleReplies {
                let event = reply.toNEvent()
                
                // The following code is similar as in .saveEvent()
                if let replyToAtag = event.replyToAtag() { // Comment on article
                    if let dbArticle = Event.fetchReplacableEvent(aTag: replyToAtag.value, context: context) {
                        reply.replyToId = dbArticle.id
                        L.maintenance.info("🧹🧹 runFixArticleReplies: Fixing reply (\(reply.id)) -> \(replyToAtag.value) (article already in DB)")
                    }
                    else {
                        // we don't have the article yet, store aTag in replyToId
                        reply.replyToId = replyToAtag.value
                        L.maintenance.info("🧹🧹 runFixArticleReplies: Fixing reply (\(reply.id)) -> \(replyToAtag.value) (article not in DB)")
                    }
                }
                else if let replyToRootAtag = event.replyToRootAtag() {
                    // Comment has article as root, but replying to other comment, not to article.
                    if let dbArticle = Event.fetchReplacableEvent(aTag: replyToRootAtag.value, context: context) {
                        reply.replyToRootId = dbArticle.id
                        L.maintenance.info("🧹🧹 runFixArticleReplies: Fixing replyToRoot (\(reply.id)) -> \(replyToRootAtag.value) (article already in DB)")
                    }
                    else {
                        // we don't have the article yet, store aTag in replyToRootId
                        reply.replyToRootId = replyToRootAtag.value
                        L.maintenance.info("🧹🧹 runFixArticleReplies: Fixing replyToRoot (\(reply.id)) -> \(replyToRootAtag.value) (article not in DB)")
                    }
                }
                
                if reply.replyToId == nil && reply.replyToRootId != nil { // If there is a replyToRoot but not a reply, set replyToRoot as replyTo
                    reply.replyToId = reply.replyToRootId
                }
            }
        }
                
        let migration = Migration(context: context)
        migration.migrationCode = migrationCode.fixArticleReplies.rawValue
    }
    
    // Run once to fix false positives from imposter checking
    // In older versions right after switching accounts it would put the label
    // and then cache the result
    static func runFixImposterFalsePositives(context: NSManagedObjectContext) {
        // removed. no need to run anymore, only run the last one below
    }
    
    // Need to run it again... false positives still
    // And again - found another bug during new account onboarding
    static func runFixImposterFalsePositivesAgainAgain(context: NSManagedObjectContext) {
        guard !Self.didRun(migrationCode: migrationCode.fixImposterFalsePositivesAgainAgain, context: context) else { return }
        
        let frA = CloudAccount.fetchRequest()
        let allAccounts: [CloudAccount]
        do {
            allAccounts = try context.fetch(frA)
        } catch {
            L.maintenance.error("Deferring imposter-cache migration: \(error.localizedDescription)")
            return
        }
        
        var imposterCacheFixedCount = 0
        var imposterCacheFollowCount = 0
        for account in allAccounts {
//            guard account.privateKey != nil else { continue }
            for contact in account.follows { // We are following so can't be imposter
                if contact.couldBeImposter == 1 {
                    contact.couldBeImposter = 0
                    contact.similarToPubkey = nil
                    imposterCacheFixedCount += 1
                }
                else if contact.couldBeImposter == -1 { // We are following so can't be imposter
                    contact.couldBeImposter = 0
                    contact.similarToPubkey = nil
                    imposterCacheFollowCount += 1
                }
            }
        }
        
        L.maintenance.info("🧹🧹 fixImposterFalsePositivesAgain: Fixed \(imposterCacheFixedCount) false positives, preset-to-0 \(imposterCacheFollowCount) contacts")
                
        let migration = Migration(context: context)
        migration.migrationCode = migrationCode.fixImposterFalsePositivesAgainAgain.rawValue
    }
    
    static func runTempAlways(context: NSManagedObjectContext) {
        
    }
    
    
    // Run once to fix .otherPubkey (receiver) .fromPubkey (sender) .amount and .content (take from zap request)
    static func runFixZaps(context: NSManagedObjectContext) {
        guard !Self.didRun(migrationCode: migrationCode.fixZaps, context: context) else { return }
        
        // Find all zaps 9735
        // Set .otherPubkey (receiver) .fromPubkey (sender) .amount, .content, and .via (client tag) (take from zap request)
        let fr = Event.fetchRequest()
        fr.predicate = NSPredicate(format: "kind == 9735")
        
        var fixed = 0
        if let zaps = try? context.fetch(fr) {
            for zap in zaps {
                guard let nZapRequest = Event.extractZapRequest(tags: zap.tags()) else { continue }
                if let firstP = zap.firstP() {
                    zap.otherPubkey = firstP
                }
                zap.fromPubkey = nZapRequest.publicKey
                
                zap.amount = Int64(zap.naiveSats)
                zap.content = nZapRequest.content
                
                if let clientTag = nZapRequest.tags.first(where: { $0.type == "client" && $0.value.prefix(6) != "31990:" }) {
                    zap.cache1 = clientTag.value
                }
                
                fixed += 1
            }
            L.maintenance.info("🧹🧹 runFixZaps: Fixed \(fixed) zaps")
        }
                
        let migration = Migration(context: context)
        migration.migrationCode = migrationCode.fixZaps.rawValue
    }
    
    // Run once to put .firstQuote.pubkey in .otherPubkey, for fast reposts notification querying
    static func runPutRepostedPubkeyInOtherPubkey(context: NSManagedObjectContext) {
        guard !Self.didRun(migrationCode: migrationCode.runPutRepostedPubkeyInOtherPubkey, context: context) else { return }
        
        // Find all reposts
        // if otherPubkey is nil:
        // get it from firstP
        let fr = Event.fetchRequest()
        fr.predicate = NSPredicate(format: "kind IN {6,16} AND otherPubkey == nil")
        
        var fixed = 0
        if let reposts = try? context.fetch(fr) {
            L.maintenance.info("🧹🧹 runPutRepostedPubkeyInOtherPubkey: Found \(reposts.count) reposts without otherPubkey")
            for repost in reposts {
                if let firstP = repost.firstP() {
                    repost.otherPubkey = firstP
                    fixed += 1
                }
            }
            L.maintenance.info("🧹🧹 runPutRepostedPubkeyInOtherPubkey: Fixed \(fixed) otherPubkey in reposts")
        }
                
        let migration = Migration(context: context)
        migration.migrationCode = migrationCode.runPutRepostedPubkeyInOtherPubkey.rawValue
    }
    
    // Run once to put .reactionTo.pubkey in .otherPubkey, for fast reaction notification querying
    static func runPutReactionToPubkeyInOtherPubkey(context: NSManagedObjectContext) {
        guard !Self.didRun(migrationCode: migrationCode.runPutReactionToPubkeyInOtherPubkey, context: context) else { return }
        
        // Find all reactions
        // if otherPubkey is nil:
        // if we don't have firstQuote, get it from lastP
        let fr = Event.fetchRequest()
        fr.predicate = NSPredicate(format: "kind == 7 AND otherPubkey == nil")
        
        var fixed = 0
        if let reactions = try? context.fetch(fr) {
            L.maintenance.info("🧹🧹 runPutReactionToPubkeyInOtherPubkey: Found \(reactions.count) reactions without otherPubkey")
            for reaction in reactions {
                
                // Similar as in saveEvent()
                if let lastP = reaction.lastP() {
                    reaction.otherPubkey = lastP
                    fixed += 1
                }
            }
            L.maintenance.info("🧹🧹 runPutReactionToPubkeyInOtherPubkey: Fixed \(fixed) otherPubkey in reactions")
        }
                
        let migration = Migration(context: context)
        migration.migrationCode = migrationCode.runPutReactionToPubkeyInOtherPubkey.rawValue
    }

    // Run once to backfill missing groupId on legacy giftwrapped DM reactions.
    static func runBackfillGiftwrappedReactionGroupIds(context: NSManagedObjectContext) {
        guard !Self.didRun(migrationCode: migrationCode.backfillGiftwrappedReactionGroupIds, context: context) else { return }

        let fr = Event.fetchRequest()
        fr.predicate = NSPredicate(format: "kind == 7 AND otherId != nil AND kTag IN {4,14,15} AND groupId == nil")

        var fixed = 0
        if let reactions = try? context.fetch(fr) {
            L.maintenance.info("🧹🧹 runBackfillGiftwrappedReactionGroupIds: Found \(reactions.count) giftwrapped reactions without groupId")

            for reaction in reactions {
                // Preferred: use reacted-to event's groupId when available.
                if let reactionToId = reaction.reactionToId,
                   let targetEvent = Event.fetchEvent(id: reactionToId, context: context),
                   let targetGroupId = targetEvent.groupId {
                    reaction.groupId = targetGroupId
                    fixed += 1
                    continue
                }

                // Fallback: derive from participants encoded in p-tags + author pubkey.
                let participants = allDMparticipants(reaction)
                if participants.count >= 2 {
                    reaction.groupId = CloudDMState.getConversationId(for: participants)
                    fixed += 1
                }
            }

            L.maintenance.info("🧹🧹 runBackfillGiftwrappedReactionGroupIds: Fixed \(fixed) groupId values")
        }

        let migration = Migration(context: context)
        migration.migrationCode = migrationCode.backfillGiftwrappedReactionGroupIds.rawValue
    }

    // Repair private post reactions that were mistaken for DM reactions solely
    // because they arrived inside a gift wrap. Candidate set is small (giftwrapped
    // kind-7 with groupId and non-DM k); resolve target only for those rows so
    // legitimate no-k DM reactions keep their groupId when the target is a DM.
    static func runClearPrivatePostReactionGroupIds(context: NSManagedObjectContext) {
        guard !Self.didRun(migrationCode: migrationCode.clearPrivatePostReactionGroupIds, context: context) else { return }

        let fr = Event.fetchRequest()
        fr.predicate = NSPredicate(format: "kind == 7 AND otherId != nil AND NOT kTag IN {4,14,15} AND groupId != nil")

        var fixed = 0
        var keptAsDM = 0
        if let reactions = try? context.fetch(fr) {
            L.maintenance.info("🧹🧹 runClearPrivatePostReactionGroupIds: Found \(reactions.count) candidates")
            for reaction in reactions {
                let targetId = reaction.reactionToId ?? reaction.lastE()
                if let targetId,
                   let target = Event.fetchEvent(id: targetId, context: context),
                   target.groupId != nil || DM_REACTION_TARGET_KINDS.contains(target.kind) {
                    // Legitimate DM reaction missing k — keep groupId, backfill k
                    if reaction.kTag == 0 {
                        reaction.kTag = target.kind
                    }
                    keptAsDM += 1
                    continue
                }
                reaction.groupId = nil
                fixed += 1
            }
            L.maintenance.info("🧹🧹 runClearPrivatePostReactionGroupIds: Cleared \(fixed) post reactions, kept \(keptAsDM) as DM")
        }

        let migration = Migration(context: context)
        migration.migrationCode = migrationCode.clearPrivatePostReactionGroupIds.rawValue
    }
    
    // Run once to put first A tag in .otherAtag, for fast reaction notification querying
    static func runPutReferencedAtag(context: NSManagedObjectContext) {
        guard !Self.didRun(migrationCode: migrationCode.putReferencedAtag, context: context) else { return }
        
        
        // Only need to live chats now (chat messages and zaps)
        let fr = Event.fetchRequest()
        fr.predicate = NSPredicate(format: "kind IN {1311,9735} AND otherAtag == nil")
        
        var fixed = 0
        if let items = try? context.fetch(fr) {
            L.maintenance.info("🧹🧹 runPutReferencedAtag: Found \(items.count) items with possible a tag")
            for item in items {
                if let firstA = item.firstA() {
                    item.otherAtag = firstA
                    fixed += 1
                }
            }
            L.maintenance.info("🧹🧹 runPutReferencedAtag: Fixed \(fixed) otherAtag in items")
        }
                
        let migration = Migration(context: context)
        migration.migrationCode = migrationCode.putReferencedAtag.rawValue
    }
    
    // Fix private follows
    static func runFixPrivateFollows(context: NSManagedObjectContext) {
        guard !Self.didRun(migrationCode: migrationCode.fixPrivateFollows, context: context) else { return }
        
        // find all Accounts, migrate to CloudAccount
        // set same attributes and convert follows to followingPubkeys
        let fr = CloudAccount.fetchRequest()
        fr.predicate = NSPredicate(value: true)
        
        var fixed:Int = 0
        if let accounts = try? context.fetch(fr) {
            L.maintenance.info("🧹🧹 fixPrivateFollows: Found \(accounts.count) accounts")
            for account in accounts {
                let privateFollows = Set(account.follows.filter { $0.privateFollow }.map { $0.pubkey })
                account.privateFollowingPubkeys = privateFollows
                fixed += 1
            }
            L.maintenance.info("🧹🧹 fixPrivateFollows: Fixed \(fixed) accounts")
        }
                
        let migration = Migration(context: context)
        migration.migrationCode = migrationCode.fixPrivateFollows.rawValue
    }
    
    // Add "full_account" flag to accounts for which we have private key
    static func runSaveFullAccountFlag(context: NSManagedObjectContext) {
        guard !Self.didRun(migrationCode: migrationCode.saveFullAccountFlag, context: context) else { return }
        
        let accounts = CloudAccount.fetchAccounts(context: context)
        
        for account in accounts {
            if account.privateKey != nil {
                account.flagsSet.insert("full_account")
            }
        }
                
        let migration = Migration(context: context)
        migration.migrationCode = migrationCode.saveFullAccountFlag.rawValue
    }
    
    // Upgrade to new DM format
    static func runUpgradeDMs(force: Bool = false, context: NSManagedObjectContext, onlyForAccount: String? = nil) {
        guard force || !Self.didRun(migrationCode: migrationCode.upgradeDMformatV2, context: context) else { return }
        
        // First set participantPubkeys_ for all DM states, or delete essential data is missing
        L.maintenance.info("🧹🧹 runUpgradeDMs: Making sure participantPubkeys/accountPubkey is set")

        let fr2 = CloudDMState.fetchRequest()
        fr2.predicate = NSPredicate(value: true)
        let dmStates = (try? context.fetch(fr2)) ?? []
        
        var deletedDMSates = 0
        
        for dmState in dmStates {
            // set participants (.pubkey + P tags)
            if let contactPubkey = dmState.contactPubkey_, contactPubkey.count == 64, let accountPubkey = dmState.accountPubkey_ {
                dmState.participantPubkeys = [contactPubkey, accountPubkey]
            }
            else if (dmState.contactPubkey_ == nil && dmState.participantPubkeys_ == nil) || dmState.accountPubkey_ == nil {
                context.delete(dmState)
                deletedDMSates += 1
            }
        }
        
        L.maintenance.info("🧹🧹 runUpgradeDMs: deleted \(deletedDMSates) DM states with missing data")

        
        // track timestamps and initiatorPubkey, newestId to make blurb, ourNewest to set markedReadAt
        // key = accountPubkey + . + groupId
        var preparedDMStates: [String: (accountPubkey: String, contactPubkey: String?, participantPubkeys: Set<String>, earliest: Int64, initiatorPubkey: String?, newest: Int64, newestId: String, didSend: Bool, ourNewest: Int64?)] = [:]
        
        // get all kind 4 + 14
        let fr = Event.fetchRequest()
        fr.sortDescriptors = [NSSortDescriptor(keyPath: \Event.created_at, ascending: false)]
        fr.predicate = NSPredicate(format: "kind IN %@", [4,14])
        
        let allDMs = if let accountPubkey = onlyForAccount {
            ((try? context.fetch(fr)) ?? []) // only if account is .pubkey or in p tags
                .filter {
                    $0.pubkey == accountPubkey || $0.pTags().contains(accountPubkey)
                }
        } else { // or all
            (try? context.fetch(fr)) ?? []
        }
        
        
        // Our full account pubkeys
        let accounts = CloudAccount.fetchAccounts(context: context)
        let accountPubkeys = if let accountPubkey = onlyForAccount {
            Set([accountPubkey])
        } else { // or all
            Set(accounts.map { $0.publicKey })
        }
        
        
        // set .groupId on all kind 4, 14
        // track earliest and newest message for
        // 1) initiator pubkey (for WoT)
        // 2) newest for last received message and blurb
        // also track did we send (to auto .accept = true) and set markReadAt to at least .created_at of our own messagfe
        // also track for every accountPubkey so we can create missing
        for dmEvent in allDMs {
            
            guard let receiverPubkey = dmEvent.firstP() else { continue } // if we have no p, something is wrong
            let sender = dmEvent.pubkey
            let participants = if dmEvent.kind == 14 {
                allDMparticipants(dmEvent) // including sender (.pubkey)
            } else { // .legacyDirectMessage
                Set([sender,receiverPubkey]) // just 1 sender and 1 receveiver
            }
            
            let groupId = if dmEvent.kind == 14 {
                dmConversationId(event: dmEvent) // based on all participants
            } else { // .legacyDirectMessage
                CloudDMState.getConversationId(for: [sender,receiverPubkey]) // just 1 sender and 1 receveiver
            }
            dmEvent.groupId = groupId
            
            for accountPubkey in accountPubkeys {
                if !participants.contains(accountPubkey) { continue }
                
                let contactPubkey = participants.subtracting([accountPubkey]).first
                
                // use "<accountPubkey>.<groupId>" as identifier
                let accountPubkeyAndGroupId = accountPubkey + "." + groupId
                
                // track earliest timestamp and initiatorPubkey, and newest timestamp for last message received blurb
                if let timestamps = preparedDMStates[accountPubkeyAndGroupId] {
                    // did we send from our account?
                    let didSend = accountPubkeys.contains(dmEvent.pubkey) || timestamps.didSend
                    
                    // update newest for last message timestamp
                    let newest = dmEvent.created_at > timestamps.newest ? dmEvent.created_at : timestamps.newest
                    
                    // update newest id for blurb
                    let newestId = dmEvent.created_at > timestamps.newest ? dmEvent.id : timestamps.newestId
                    
                    // update our newest for markedReadAt
                    let ourNewest: Int64? = accountPubkeys.contains(dmEvent.pubkey) && (dmEvent.created_at > timestamps.ourNewest ?? 0) ? dmEvent.created_at : timestamps.ourNewest
                    
                    // update earliest for iniatorPubkey
                    let earliest = dmEvent.created_at < timestamps.earliest ? dmEvent.created_at : timestamps.earliest
                    
                    // update earliest initiatorPubkey
                    let initiatorPubkey = dmEvent.created_at < timestamps.earliest ? dmEvent.pubkey : timestamps.initiatorPubkey
                    
                    // store results as tuple in dict
                    preparedDMStates[accountPubkeyAndGroupId] = (accountPubkey: accountPubkey, contactPubkey: contactPubkey, participantPubkeys: participants, earliest: earliest, initiatorPubkey: initiatorPubkey, newest: newest, newestId: newestId, didSend: didSend, ourNewest: ourNewest)
                }
                
                // insert new if there wasn't any match before
                if preparedDMStates[accountPubkeyAndGroupId] == nil {
                    let didSend = accountPubkeys.contains(dmEvent.pubkey)
                    let ourNewest: Int64? = didSend ? dmEvent.created_at : nil
                    preparedDMStates[accountPubkeyAndGroupId] = (accountPubkey: accountPubkey, contactPubkey: contactPubkey, participantPubkeys: participants, earliest: dmEvent.created_at, initiatorPubkey: dmEvent.pubkey, newest: dmEvent.created_at, newestId: dmEvent.id, didSend: didSend, ourNewest: ourNewest)
                }
            }
        }
        
        var updatedExisting = 0
        var createdNew = 0
        
        // Create or update actual DM states from prepared states
        for (_, preparedState) in preparedDMStates {
            
            // Update existing
            if let dmState = CloudDMState.fetchByParticipants(participants: preparedState.participantPubkeys,
                                                              andAccountPubkey: preparedState.accountPubkey,
                                                              context: context) {
                updatedExisting += 1
                dmState.lastMessageTimestamp_ = Date(timeIntervalSince1970: TimeInterval(preparedState.newest))
                dmState.initiatorPubkey_ = preparedState.initiatorPubkey
                
                if let ourNewest = preparedState.ourNewest {
                    let ourNewestDate = Date(timeIntervalSince1970: TimeInterval(ourNewest))
                    if let existingMarkedReadAt = dmState.markedReadAt_ { // if we have existing
                        if ourNewestDate > existingMarkedReadAt { // only set if newer
                            dmState.markedReadAt_ = ourNewestDate
                        }
                    }
                    else { // always set if there is no existing
                        dmState.markedReadAt_ = ourNewestDate
                    }
                }
                
                // update blurb
                if let mostRecent = allDMs.first(where: { $0.id == preparedState.newestId }) {
                    updateBlurb(dmState, event: mostRecent, context: context)
                }
                
                dmState.accepted = preparedState.didSend || dmState.accepted
            }
            else { // Create New
                createdNew += 1
                let dmState = CloudDMState(context: context)
                dmState.accountPubkey_ = preparedState.accountPubkey
                dmState.contactPubkey_ = preparedState.participantPubkeys.subtracting([preparedState.accountPubkey]).first
                dmState.participantPubkeys = preparedState.participantPubkeys
                dmState.accepted = preparedState.didSend
                dmState.initiatorPubkey_ = preparedState.initiatorPubkey
                dmState.lastMessageTimestamp_ = Date(timeIntervalSince1970: TimeInterval(preparedState.newest))
                dmState.disappearingMessagesSetting = .undecided
                if let ourNewest = preparedState.ourNewest {
                    dmState.markedReadAt_ = Date(timeIntervalSince1970: TimeInterval(ourNewest))
                }
                // update blurb
                if let mostRecent = allDMs.first(where: { $0.id == preparedState.newestId }) {
                    updateBlurb(dmState, event: mostRecent, context: context)
                }
            }
        }

        L.maintenance.info("🧹🧹 runUpgradeDMs: Updating \(updatedExisting) existing DM states. Creating \(createdNew) new DM states.")
        
        let dmStatesToKeep: Set<String> = Set(preparedDMStates.keys) // "<accountPubkey>.<groupId>"
       
        let fr3 = CloudDMState.fetchRequest()
        fr3.predicate = if let accountPubkey = onlyForAccount {
            NSPredicate(format: "accountPubkey_ = %@ AND NOT accountPubkey_ = nil", accountPubkey)
        } else {
            NSPredicate(value: true)
        }
        let dmStatesAgain = (try? context.fetch(fr3)) ?? []
        
        var deleted = 0
        for dmState in dmStatesAgain {
            let id: String = (dmState.accountPubkey_ ?? "?") + "." + (dmState.conversationId) // "<accountPubkey>.<groupId>"
            if !dmStatesToKeep.contains(id) {
                context.delete(dmState)
                deleted += 1
            }
        }
        
        L.maintenance.info("🧹🧹 runUpgradeDMs: Deleted \(deleted) no longer needed DM states")
       
        if !force {
            let migration = Migration(context: context)
            migration.migrationCode = migrationCode.upgradeDMformatV2.rawValue
        }
    }
    
    // Update Keychain info. Change from .whenUnlocked to .afterFirstUnlock and store name
    static func runUpdateKeychainInfo(context: NSManagedObjectContext) {
        guard !Self.didRun(migrationCode: migrationCode.updateKeychainInfo, context: context) else { return }
        
        // change to .afterFirstUnlock
        
        // store .anyName so recovery on other device is user friendly (show list of accounts found to recover)
        
        let accounts = CloudAccount.fetchAccounts(context: context)
        
        let keychain = Keychain(service: "nostur.com.Nostur")
            .synchronizable(true)
        let items = keychain.allItems()
        for item in items {
            let pubkey = item["key"] as! String
            let nameOrNpub = accounts.first(where: { $0.publicKey == pubkey })?.anyName ?? npub(pubkey)
            guard let pk = try? keychain.get(pubkey) else { continue }
            do {
                try keychain
                    .label(nameOrNpub)
                    .accessibility(.afterFirstUnlock)
                    .set(pk, key: pubkey)
                
                L.maintenance.info("🧹🧹 updateKeychainInfo: updated \(nameOrNpub)")
            } catch {
                L.og.error("🧹🧹 🔴🔴 Could not update keychain")
            }
        }
        
        let migration = Migration(context: context)
        migration.migrationCode = migrationCode.updateKeychainInfo.rawValue
    }
    
    // Run once to restore footer buttons
    static func runRestoreFooterButtons(context: NSManagedObjectContext) {
        guard !Self.didRun(migrationCode: migrationCode.restoreFooterButtons, context: context) else { return }
        defer {
            let migration = Migration(context: context)
            migration.migrationCode = migrationCode.restoreFooterButtons.rawValue
        }
        
        var footerButtons = SettingsStore.shared.footerButtons
        
        if footerButtons.contains("⚡️") { return }
        if footerButtons.contains("⚡") { return }
        if footerButtons.count >= 7 { return }
        
        if let likeIndex = footerButtons.firstIndex(of: "+") {
            footerButtons.insert("⚡️", at: footerButtons.index(after: likeIndex))
        } else if !footerButtons.isEmpty {
            let lastIndex = footerButtons.index(before: footerButtons.endIndex)
            footerButtons.insert("⚡️", at: lastIndex)
        }
        
        SettingsStore.shared.footerButtons = footerButtons
    }
    
    // Run once to fill aTag
    // Removed, can't query relays for multiple aTags so nevermind. Maybe useful in the future but not now
//    static func runSetAtagForReplacableEvents(context: NSManagedObjectContext) {
//        guard !Self.didRun(migrationCode: migrationCode.runSetAtagForReplacableEvents, context: context) else { return }
//        
//        // 1. For each replacable event, save the atag
//        let fr = Event.fetchRequest()
//        fr.predicate = NSPredicate(format: "kind >= 30000 AND kind < 40000")
//        
//        guard let replacableEvents = try? context.fetch(fr) else {
//            L.maintenance.error("runSetAtagForReplacableEvents: Could not fetch replacable events")
//            return
//        }
//        
//        L.maintenance.info("runSetAtagForReplacableEvents: Found \(replacableEvents.count) replacable events")
//        
//        for event in replacableEvents {
//            event.aTag = (String(event.kind) + ":" + event.pubkey  + ":" + event.dTag)
//            if event.aTag != "" {
//                L.maintenance.info("runSetAtagForReplacableEvents: aTag set to: \(event.aTag) for \(event.id)")
//            }
//        }
//    
//        let migration = Migration(context: context)
//        migration.migrationCode = migrationCode.runSetAtagForReplacableEvents.rawValue
//    }
    
    // Run once to set current feed order
    static func runSetCloudFeedOrder(context: NSManagedObjectContext) {
        guard !Self.didRun(migrationCode: migrationCode.setCloudFeedOrder, context: context) else { return }
        
        let fr = CloudFeed.fetchRequest()
        fr.predicate = NSPredicate(value: true)
        
        guard let feeds = try? context.fetch(fr).reversed() else {
            L.maintenance.error("🧹🧹 🔴🔴 runSetCloudFeedOrder: Could not fetch")
            return
        }
        
        L.maintenance.info("🧹🧹 runSetCloudFeedOrder: Setting order for \(feeds.count) feeds")
        
        var index = 0
        for feed in feeds {
            feed.order = Int16(index)
            index += 1
        }
        
        let migration = Migration(context: context)
        migration.migrationCode = migrationCode.setCloudFeedOrder.rawValue
    }
    
    // All available migrations
    enum migrationCode: String {
        
        // Run once to delete events without id (old bug)
        case deleteEventsWithoutId = "deleteEventsWithoutId"
        
        // Run once to delete all zap requests
        case removeZapRequests = "removeZapRequests"
        
        // Run once to add k tag
        case addKtag = "addKtag2" // Needed to run again because forgot to add kTag in .saveEvent()
        
        // Run once to upgrade to full width on iOS 26
        case upgradeToFullWidth = "upgradeToFullWidth"
        
        // Run once to fill dTag and delete old replacable events
        case useDtagForReplacableEvents = "useDtagForReplacableEvents"
        
        // Run once to put .anyName in fixedName
        case insertFixedNames = "insertFixedNames"
        
        // Run once to put .picture in fixedPfp
        case insertFixedPfps = "insertFixedPfps"
        
        // Run once to fix replies to existing replacable events
        case fixArticleReplies = "fixArticleReplies"
        
        // Run once to fix false positive results incorrectly cached
        case fixImposterFalsePositives = "fixImposterFalsePositives"
        
        // Need to run it again... false positives still
        // And again - found another bug during new account onboarding
        case fixImposterFalsePositivesAgainAgain = "fixImposterFalsePositivesAgainAgain"
        
        // fix .otherPubkey (receiver) .fromPubkey (sender) .amount and .content (take part from zap request)
        case fixZaps = "fixZaps3"
        
        // Cache .firstQuote.pubkey in .otherPubkey
        case runPutRepostedPubkeyInOtherPubkey = "runPutRepostedPubkeyInOtherPubkey"
        
        // Cache .reactionTo.pubkey in .otherPubkey
        case runPutReactionToPubkeyInOtherPubkey = "runPutReactionToPubkeyInOtherPubkey"

        // Backfill legacy missing groupId values on giftwrapped reactions.
        case backfillGiftwrappedReactionGroupIds = "backfillGiftwrappedReactionGroupIds"

        // Undo groupIds incorrectly assigned to giftwrapped private post reactions.
        case clearPrivatePostReactionGroupIds = "clearPrivatePostReactionGroupIds"
        
        // Migrate Private Notes to iCloud
        case migratePrivateNotes = "migratePrivateNotes"
        
        // Fix private follows
        case fixPrivateFollows = "fixPrivateFollows"
        
        // Update keychain info
        case updateKeychainInfo = "updateKeychainInfo"
        
        // Add "full_account" flag
        case saveFullAccountFlag = "saveFullAccountFlag4"        

        // Fix missing DM States
        case fixMissingDMStates = "fixMissingDMStates"
        
        // Fix missing DM States (again)
        case fixMissingDMStatesAgain = "fixMissingDMStatesAgain"
        
        // Upgrade to new DM format
        case upgradeDMformatV2 = "upgradeDMformatV2"
        
        // Clean up mess from before
        case dmStateCleanUp = "dmStateCleanUp"
        
        // Put first A tag in .otherAtag
        case putReferencedAtag = "putReferencedAtag"
        
        // Set cloud feed manual order
        case setCloudFeedOrder = "setCloudFeedOrder"
        
        // Restore broken footer buttons
        case restoreFooterButtons = "restoreFooterButtons"
        
        // make aTag field for easy lookups
        // Removed, can't query relays for multiple aTags so nevermind. Maybe useful in the future but not now
//        case runSetAtagForReplacableEvents = "runSetAtagForReplacableEvents"
    }
}
