//
//  CloudAccount+CoreDataClass.swift
//  Nostur
//
//  Created by Fabian Lachman on 06/11/2023.
//
//

import Foundation
import CoreData

@objc(CloudAccount)
public class CloudAccount: NSManagedObject {
    var noPrivateKey = false
 
    public func loadFollowingCache() -> [String: FollowCache] {
        var cache = Dictionary(grouping: follows) { contact in
            contact.pubkey
        }
        .compactMapValues({ contacts -> FollowCache? in
            guard let contact = contacts.first else { return nil }
            let pfpURL: URL? = if let picture = contact.picture, picture.prefix(7) != "http://" {
                URL(string: picture)
            }
            else {
                nil
            }
            return FollowCache(
                anyName: contact.anyName,
                pfpURL: pfpURL,
                bgContact: contact)
        })
        
        // Always include entries for all accounts in AccountsState.accounts
        let missingAccountPubkeys = AccountsState.shared.bgAccountPubkeys.subtracting(cache.keys)
        if !missingAccountPubkeys.isEmpty {
            let bgContext = bg()
            let bgAccounts = CloudAccount.fetchAccounts(context: bgContext).filter { missingAccountPubkeys.contains($0.publicKey) }
            for bgAccount in bgAccounts {
                let pfpURL: URL? = if let picture = bgAccount.picture_, picture.prefix(7) != "http://" {
                    URL(string: picture)
                }
                else {
                    nil
                }
                cache[bgAccount.publicKey] = FollowCache(
                    anyName: bgAccount.anyName,
                    pfpURL: pfpURL,
                    bgContact: nil)
            }
            // For accounts with no CloudAccount record yet, add a minimal entry using the pubkey
            let foundPubkeys = Set(bgAccounts.map { $0.publicKey })
            for pubkey in missingAccountPubkeys.subtracting(foundPubkeys) {
                cache[pubkey] = FollowCache(anyName: pubkey, pfpURL: nil, bgContact: nil)
            }
        }
        
        return cache
    }
    
    public func getFollowingPublicKeys(includeBlocked: Bool = false) -> Set<String> {
        let withSelfIncluded = Set([publicKey]).union(followingPubkeys)
        if includeBlocked {
            return withSelfIncluded
        }
        let withoutBlocked = withSelfIncluded.subtracting(AppState.shared.bgAppState.blockedPubkeys)
        return withoutBlocked
    }
    
    @MainActor
    public func publishNewContactList(_ safeMode: Bool = false, restoring: Bool = false) {
        // Last stop. Use FollowingGuardian.changeFollows before you change the follows, so the user knows why.
        guard restoring || FollowingGuardian.shared.canPublishContactList(for: self) else {
            L.og.error("🔴🔴 The contact list did not load yet, not publishing a new one")
            return
        }
        guard var clEvent: NEvent = AccountManager.createContactListEvent(account: self)
        else {
            L.og.error("🔴🔴 Could not create new clEvent")
            return
        }
        
        if safeMode {
            clEvent.createdAt = NTimestamp(timestamp: Int((Date().timeIntervalSince1970 - (604800))))
        }
        
        if self.isNC {
            RemoteSignerManager.shared.requestSignature(forEvent: clEvent, usingAccount: self, whenSigned: { signedEvent in
                // A signer can sign with the key of another account. That would replace the list of that account.
                guard signedEvent.publicKey == clEvent.publicKey else { return }
                _ = Unpublisher.shared.publishLast(signedEvent, ofType: .contactList)
            })
        }
        else {
            _ = Unpublisher.shared.publishLast(clEvent, ofType: .contactList)
        }
    }
    
    // Cache because:  20.00 ms    0.1%    10.00 ms                 CloudAccount.privateFollowingPubkeys.getter
    var followingPubkeysCache: Set<String> = []
    var privateFollowingPubkeysCache: Set<String> = []

    func invalidateFollowingCaches() {
        followingPubkeysCache = []
        privateFollowingPubkeysCache = []
    }
    
    var npub: String {
        // Logout can invalidate the account while SwiftUI still holds a row for it.
        // Do not trap on cleared attributes or cache a value across key changes.
        guard !isDeleted, let publicKey = publicKey_ else { return "" }
        return (try? NIP19(prefix: "npub", hexString: publicKey).displayString) ?? ""
    }
}

/// Value snapshot used to detect CloudKit changes to the parts of CloudAccount which drive
/// account-backed feeds. NSManagedObject identity/equality cannot detect an in-place merge.
struct CloudAccountFeedChangeToken: Equatable {
    let objectID: NSManagedObjectID
    let publicKey: String?
    let followingPubkeys: String?
    let privateFollowingPubkeys: String?
    let followingHashtags: String?

    init(_ account: CloudAccount) {
        objectID = account.objectID
        publicKey = account.publicKey_
        followingPubkeys = account.followingPubkeys_
        privateFollowingPubkeys = account.privateFollowingPubkeys_
        followingHashtags = account.followingHashtags_
    }
}

extension CloudAccount {
    var feedChangeToken: CloudAccountFeedChangeToken { CloudAccountFeedChangeToken(self) }
}
