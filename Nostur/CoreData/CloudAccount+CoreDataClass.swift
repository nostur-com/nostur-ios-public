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
        let withSelfIncluded = followingMembership.people.union([publicKey])
        if includeBlocked {
            return withSelfIncluded
        }
        let withoutBlocked = withSelfIncluded.subtracting(AppState.shared.bgAppState.blockedPubkeys)
        return withoutBlocked
    }
    
    @MainActor
    public func publishNewContactList(_ safeMode: Bool = false, restoring: Bool = false,
                                      removing people: Set<String> = [], removingHashtags: Set<String> = []) {
        // Last stop. Use FollowingGuardian.changeFollows before you change the follows, so the user knows why.
        guard !FollowingGuardian.shared.followingStore.awaitingStartup(publicKey),
              FollowingGuardian.shared.followingStore.reviews[publicKey] == nil,
              restoring || FollowingGuardian.shared.canPublishContactList(for: self) else {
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
        
        let store = FollowingGuardian.shared.followingStore
        let key = publicKey
        if !restoring { store.record(self, origin: .local) }
        var removals = store.pendingRemovals(for: key)
        removals.people.formUnion(people)
        removals.people.subtract(followingPubkeys)
        removals.hashtags.formUnion(removingHashtags)
        removals.hashtags.subtract(followingHashtags)

        if isNC {
            let request = UUID()
            let expected = clEvent.withId()
            store.signing[key] = (request, removals)
            // An older signed list must not leave the queue while we wait.
            Unpublisher.shared.queue.removeAll { $0.type == .contactList && $0.nEvent.publicKey == key }
            RemoteSignerManager.shared.requestSignature(forEvent: expected, usingAccount: self) { [weak self] signed in
                Task { @MainActor in
                    guard let pending = store.signing[key], pending.id == request else { return }
                    store.signing[key] = nil
                    guard signed.publicKey == key, signed.id == expected.id,
                          let self, !self.isDeleted, self.publicKey == key else { return }
                    guard (try? signed.verified(logInvalidID: false)) == true else { return }
                    let people = Set(signed.pTags()), hashtags = Set(signed.tTags().map { $0.lowercased() })
                    // Only re-sign additive changes. A smaller snapshot can be
                    // a stale cloud import and must never trigger publication.
                    guard people.isSubset(of: self.followingPubkeys),
                          hashtags.isSubset(of: self.followingHashtags) else { return }
                    guard people == self.followingPubkeys, hashtags == self.followingHashtags else {
                        self.publishNewContactList(restoring: true, removing: pending.removals.people,
                                                   removingHashtags: pending.removals.hashtags)
                        return
                    }
                    _ = Unpublisher.shared.publishLast(signed, ofType: .contactList, removals: pending.removals)
                }
            }
        }
        else {
            _ = Unpublisher.shared.publishLast(clEvent, ofType: .contactList, removals: removals)
        }
    }

    // CloudKit merges and rollbacks can bypass the Swift setters. Reuse a
    // parsed set only while the managed field still contains its source.
    struct FollowingKeysCache {
        let source: String
        let people: Set<String>
    }
    var followingPubkeysCache: FollowingKeysCache?
    var privateFollowingPubkeysCache: FollowingKeysCache?

    func invalidateFollowingCaches() {
        followingPubkeysCache = nil
        privateFollowingPubkeysCache = nil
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
    /// People change in place. Only these values require rebuilding a column.
    struct Configuration: Equatable {
        let objectID: NSManagedObjectID
        let publicKey: String?
        let followingHashtags: String?
    }

    var configuration: Configuration {
        Configuration(objectID: objectID, publicKey: publicKey, followingHashtags: followingHashtags)
    }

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
