//
//  ContactListHandler.swift
//  Nostur
//
//  Created by Fabian Lachman on 30/11/2025.
//

import Foundation
import CoreData


func handleContactList(_ event: NEvent, subscriptionId: String?) {
    if event.kind == .contactList {
        if ExploreAuthors.seeds.contains(event.publicKey) {
            Task { @MainActor in ExploreDiscovery.shared.receive(event) }
        }
        if event.publicKey == AccountsState.shared.activeAccountPublicKey { // To enable Follow button we need to have received a contact list
            DispatchQueue.main.async {
                FollowingGuardian.shared.didReceiveContactListThisSession = true
#if DEBUG
                L.og.info("🙂🙂 FollowingGuardian.didReceiveContactListThisSession")
#endif
            }
        }

        
        // Send new following list notification, but skip if it is for building the Web of Trust
        if let subId = subscriptionId, subId.prefix(7) != "WoTFol-" {
            let n = event
            DispatchQueue.main.async {
                sendNotification(.newFollowingListFromRelay, n)
            }
        }
    }
}
