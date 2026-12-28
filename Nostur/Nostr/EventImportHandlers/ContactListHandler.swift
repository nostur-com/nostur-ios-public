//
//  ContactListHandler.swift
//  Nostur
//
//  Created by Fabian Lachman on 30/11/2025.
//

import Foundation
import CoreData


// Called on the importer context after Event.saveEvent. Only our own lists
// need an early save. Queue it behind this batch so multiple lists share it.
func handleContactList(_ event: NEvent, subscriptionId: String?, context: NSManagedObjectContext) {
    if ExploreAuthors.seeds.contains(event.publicKey) {
        Task { @MainActor in ExploreDiscovery.shared.receive(event) }
    }
    let notify = subscriptionId.map { !$0.hasPrefix("WoTFol-") } ?? false
    guard AccountsState.shared.bgAccountPubkeys.contains(event.publicKey)
            || event.publicKey == AccountsState.shared.activeAccountPublicKey else {
        if notify { DispatchQueue.main.async { sendNotification(.newFollowingListFromRelay, event) } }
        return
    }

    context.perform {
        do {
            if context.hasChanges { try context.save() }
        } catch {
            L.og.error("Could not save following list. Waiting for a successful import.")
            return
        }
        guard let latest = FollowingGuardian.newestContactList(of: event.publicKey, queued: nil, context: context),
              latest.id == event.id, (try? event.verified(logInvalidID: false)) == true else { return }
        Task { @MainActor in
            FollowingGuardian.shared.receivedNewContactList(event)
            if notify { sendNotification(.newFollowingListFromRelay, event) }
        }
    }
}
