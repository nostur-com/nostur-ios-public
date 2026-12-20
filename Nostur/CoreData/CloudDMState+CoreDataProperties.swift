//
//  CloudDMState+CoreDataProperties.swift
//  Nostur
//
//  Created by Fabian Lachman on 15/11/2023.
//
//

import Foundation
import CoreData


extension CloudDMState {

    @nonobjc public class func fetchRequest() -> NSFetchRequest<CloudDMState> {
        return NSFetchRequest<CloudDMState>(entityName: "CloudDMState")
    }

    @NSManaged public var accepted: Bool
    @NSManaged public var accountPubkey_: String? // Who is viewing this conversation
    
    // old dms: contactPubkey_: single key (length 64)
    // new dms: participantPubkeys_: concat(pubkey,pubkey,pubkey,...) including sender!
    @NSManaged public var contactPubkey_: String? // old: just receiver pubkey
    @NSManaged public var participantPubkeys_: String? // NEW: Who is part of this conversation  (.pubkey + p tags) (NIP-17 chat room)
    @NSManaged public var initiatorPubkey_: String? // sender of first received message,e for WoT filtering
    @NSManaged public var blurb_: String? // cache last message text for preview
    @NSManaged public var markedReadAt_: Date?
    @NSManaged public var lastMessageTimestamp_: Date?
    @NSManaged public var isPinned: Bool
    @NSManaged public var isHidden: Bool
    @NSManaged public var version: Int

    // Disappearing messages (NIP-40 expiration) duration for this conversation.
    // Raw storage for disappearingMessagesSetting; only use directly in NSPredicates
    // (which can't see computed properties). -1 means undecided, 0 means off (keep messages),
    // other values are days.
    @NSManaged public var disappearingMessages: Int16

    public enum DisappearingMessagesSetting: Int16 {
        case undecided = -1 // only show request notification if -1
        case off = 0 // keep mesages
        case sevenDays = 7
        case thirtyDays = 30
        case oneYear = 365

        var enabled: Bool {
            switch self {
            case .sevenDays, .thirtyDays, .oneYear:
                return true
            case .undecided, .off:
                return false
            }
        }

        var durationSeconds: Int {
            Int(rawValue) * 24 * 3600
        }
    }

    public var disappearingMessagesSetting: DisappearingMessagesSetting {
        get {
            if disappearingMessages == 1 {
                return .sevenDays
            }
            return DisappearingMessagesSetting(rawValue: disappearingMessages) ?? .undecided
        }
        set { disappearingMessages = newValue.rawValue }
    }


    public var conversationId: String {
        return Self.getConversationId(for: self.participantPubkeys)
    }
    
    static public func getConversationId(for participants: Set<String>) -> String {
        return participants.sorted().joined(separator: "")
    }
    
    // Should include sender pubkey, not just receivers
    var participantPubkeys: Set<String> {
        get {
            if let participantPubkeys = participantPubkeys_, participantPubkeys.count % 64 == 0 {
                // split every 64 characters
                var result = Set<String>()
                var start = participantPubkeys.startIndex

                while start < participantPubkeys.endIndex {
                    let end = participantPubkeys.index(start, offsetBy: 64)
                    let chunk = String(participantPubkeys[start..<end])
                    if isValidPubkey(chunk) {
                        result.insert(chunk)
                    }
                    start = end
                }

                return result
            }
            else if let contactPubkey = contactPubkey_, isValidPubkey(contactPubkey) {
                return Set([accountPubkey_,contactPubkey].compactMap { $0 })
            }
            return []
        }
        set {
            participantPubkeys_ = newValue.sorted().joined(separator: "")
        }
    }
    
    var senderPubkey: String {
        accountPubkey_ ?? ""
    }
    
    var receiverPubkeys: Set<String> {
        participantPubkeys.subtracting([senderPubkey])
    }
    
    var blurb: String {
        get {
            blurb_ ?? ""
        }
        set {
            blurb_ = newValue
        }
    }
}

extension CloudDMState: Identifiable {
    static func fetchByAccount(_ accountPubkey: String, context: NSManagedObjectContext) -> [CloudDMState] {
        let fr = CloudDMState.fetchRequest()
        fr.predicate = NSPredicate(format: "accountPubkey_ = %@ AND NOT contactPubkey_ = nil AND NOT contactPubkey_ = %@", accountPubkey, accountPubkey)
        fr.sortDescriptors = [NSSortDescriptor(keyPath: \CloudDMState.lastMessageTimestamp_, ascending: false)]
        return (try? context.fetch(fr)) ?? []
    }
    
    static func fetchByParticipants(participants: Set<String>, context: NSManagedObjectContext) -> [CloudDMState] {
        let fr = CloudDMState.fetchRequest()
        fr.predicate = NSPredicate(format: "participantPubkeys_ == %@", participants.sorted().joined(separator: ""))
        fr.sortDescriptors = [NSSortDescriptor(keyPath: \CloudDMState.lastMessageTimestamp_, ascending: false)]
        return (try? context.fetch(fr)) ?? []
    }
    
    static func fetchByParticipants(participants: Set<String>, andAccountPubkey accountPubkey: String, context: NSManagedObjectContext) -> CloudDMState? {
        let fr = CloudDMState.fetchRequest()
        fr.predicate = NSPredicate(format: "accountPubkey_ == %@ AND participantPubkeys_ == %@", accountPubkey, CloudDMState.getConversationId(for: participants))
        fr.sortDescriptors = [NSSortDescriptor(keyPath: \CloudDMState.lastMessageTimestamp_, ascending: false)]
        return try? context.fetch(fr).first
    }
    
    static func create(accountPubkey: String, participants: Set<String>, context: NSManagedObjectContext) -> CloudDMState {
        let newGroupDMSstate = CloudDMState(context: context)
        newGroupDMSstate.accountPubkey_ = accountPubkey
        newGroupDMSstate.participantPubkeys = participants
        newGroupDMSstate.contactPubkey_ = participants.subtracting([accountPubkey]).first
        newGroupDMSstate.disappearingMessagesSetting = .undecided
        return newGroupDMSstate
    }

    @MainActor
    func updateUnread() {
        Task { @MainActor in _ = await getUnread() }
    }

    @MainActor
    func getUnread(in eventContext: NSManagedObjectContext = bg()) async -> Int {
        guard contactPubkey_ != nil || participantPubkeys_ != nil,
              let accountPubkey = accountPubkey_ else { return 0 }
        let conversationId = self.conversationId
        // A cloud merge may advance the cursor while the importer queue is busy.
        // Requery before publishing so a late result cannot restore an old badge.
        while !Task.isCancelled && !isDeleted {
            let unreadSince = markedReadAt_ ?? .distantPast
            let count: Int = await eventContext.perform {
                let request = Event.fetchRequest()
                // A sender's clock can run ahead. A DM already imported when we
                // read the conversation stays read without advancing the synced
                // cursor into the future. Older rows may have the model default.
                let missingImportDate = Date(timeIntervalSinceReferenceDate: -978332400)
                request.predicate = NSPredicate(
                    format: "kind IN %@ AND groupId == %@ AND pubkey != %@ AND created_at > %lld AND (insertedAt > %@ OR insertedAt == %@)",
                    [4, 14], conversationId, accountPubkey, Int64(unreadSince.timeIntervalSince1970),
                    unreadSince as NSDate, missingImportDate as NSDate
                )
                return (try? eventContext.count(for: request)) ?? 0
            }
            guard !isDeleted else { return 0 }
            guard unreadSince == (markedReadAt_ ?? .distantPast) else { continue }
            objectWillChange.send()
            cachedViewUnread = count
            return count
        }
        return 0
    }
}
