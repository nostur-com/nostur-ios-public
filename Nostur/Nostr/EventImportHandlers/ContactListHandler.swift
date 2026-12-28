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
        if AccountsState.shared.bgAccountPubkeys.contains(event.publicKey) {
            DispatchQueue.main.async {
                FollowingGuardian.shared.receivedNewContactList(event)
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
