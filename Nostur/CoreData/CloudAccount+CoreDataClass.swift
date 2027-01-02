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
        // A relay merge cannot replace a protected queue entry with an
        // unchecked signature while the user is waiting to publish an edit.
        guard !Unpublisher.shared.queue.contains(where: {
            $0.nEvent.publicKey == publicKey && $0.savedEdit != nil
        }) else { return }
        publishContactList(safeMode, restoring: restoring, removing: people, removingHashtags: removingHashtags, saved: nil)
    }

    @MainActor
    func publishContactList(_ safeMode: Bool = false, restoring: Bool = false,
                            removing people: Set<String>, removingHashtags: Set<String>, saved: FollowingStore.SavedEdit?) {
        let store = FollowingGuardian.shared.followingStore
        let key = publicKey
        guard !store.saving(key) else { return }
        if let saved, !saved.ordinary, LegacyFollowingRow(self) != saved.row { return }
        // Last stop. Use FollowingGuardian.changeFollows before you change the follows, so the user knows why.
        let ordinary = saved?.ordinary == true && FollowingGuardian.shared.canApplyOrdinaryFollow(of: self)
        let review = FollowingGuardian.shared.followingStore.reviews[publicKey]
        let reviewAllowsCurrentRow = review.map {
            $0.pubkeys.isSubset(of: displayedFollows.people.union(privateFollowingPubkeys))
        } ?? true
        guard ordinary || !FollowingGuardian.shared.followingStore.awaitingStartup(publicKey),
              ordinary ? reviewAllowsCurrentRow : review == nil,
              restoring || ordinary || (saved != nil ? FollowingGuardian.shared.canEditFollows(of: self) : FollowingGuardian.shared.canPublishContactList(for: self)) else {
            L.og.error("🔴🔴 The contact list did not load yet, not publishing a new one")
            return
        }
        guard var clEvent: NEvent = AccountManager.createContactListEvent(account: self)
        else {
            if let saved, saved.refollow { offerRefollowRetry(saved) }
            L.og.error("🔴🔴 Could not create new clEvent")
            return
        }
        
        if safeMode {
            clEvent.createdAt = NTimestamp(timestamp: Int((Date().timeIntervalSince1970 - (604800))))
        }
        
        if !restoring { store.record(self, origin: .local) }
        var removals = store.pendingRemovals(for: key)
        removals.people.formUnion(people)
        removals.people.subtract(displayedFollows.people)
        removals.hashtags.formUnion(removingHashtags)
        removals.hashtags.subtract(displayedFollows.hashtags)

        if isNC {
            let request = UUID()
            let expected = clEvent.withId()
            store.signing[key] = (request, removals)
            if let saved, saved.refollow {
                Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 60_000_000_000)
                    guard let self, store.signing[key]?.id == request else { return }
                    store.signing[key] = nil
                    self.offerRefollowRetry(saved)
                }
            }
            // An older signed list must not leave the queue while we wait.
            Unpublisher.shared.queue.removeAll { $0.type == .contactList && $0.nEvent.publicKey == key }
            RemoteSignerManager.shared.requestSignature(forEvent: expected, usingAccount: self) { [weak self] signed in
                Task { @MainActor in
                    guard let self else {
                        if store.signing[key]?.id == request { store.signing[key] = nil }
                        return
                    }
                    await self.finishContactListSignature(signed, owner: key, request: request,
                                                          expectedID: expected.id, saved: saved)
                }
            }
        }
        else {
            _ = Unpublisher.shared.publishLast(clEvent, ofType: .contactList, removals: removals, savedEdit: saved)
        }
    }

    @MainActor
    private func offerRefollowRetry(_ saved: FollowingStore.SavedEdit) {
        let guardian = FollowingGuardian.shared
        let store = guardian.followingStore
        guard !isDeleted, LegacyFollowingRow(self) == saved.row else { return }
        let owner = publicKey
        let source = store.latest[owner]?.id
        var used = false
        guardian.signingRetries[owner] = { [weak self] in
            guard !used else { return }
            used = true
            Task { @MainActor in
                do {
                    try await saved.writer.verify(saved.revision, owner: owner, row: saved.row)
                    guard let self, !self.isDeleted, self.isFullAccount,
                          AccountsState.shared.activeAccountPublicKey == owner, guardian.accountPubkey == owner,
                          AccountsState.shared.accounts.contains(where: { $0 === self }),
                          LegacyFollowingRow(self) == saved.row, guardian.canPublishContactList(for: self),
                          store.latest[owner]?.id == source, store.signing[owner] == nil,
                          Unpublisher.shared.queuedContactList(of: owner) == nil else { throw FollowingMigration.Failure.sourceChanged }
                    self.publishContactList(removing: [], removingHashtags: [], saved: saved)
                } catch { }
            }
        }
    }

    @MainActor
    func finishContactListSignature(_ signed: NEvent, owner key: String, request: UUID,
                                    expectedID: String, saved: FollowingStore.SavedEdit?) async {
        let store = FollowingGuardian.shared.followingStore
        guard store.signing[key]?.id == request else { return }
        if let saved, !saved.ordinary {
            do { try await saved.writer.verify(saved.revision, owner: key, row: saved.row) }
            catch {
                if store.signing[key]?.id == request {
                    store.signing[key] = nil
                    return
                }
                return
            }
        }
        guard let pending = store.signing[key], pending.id == request else { return }
        store.signing[key] = nil
        guard !self.isDeleted, self.publicKey == key else { return }
        guard signed.publicKey == key, signed.id == expectedID,
              (try? signed.verified(logInvalidID: false)) == true else {
            if let saved, saved.refollow { offerRefollowRetry(saved) }
            return
        }
        if let saved {
            guard saved.reviewIsCurrent(owner: key, store: store),
                  saved.ordinary || LegacyFollowingRow(self) == saved.row, store.canQueue(signed),
                  saved.ordinary ? FollowingGuardian.shared.canApplyOrdinaryFollow(of: self)
                                 : FollowingGuardian.shared.canEditFollows(of: self) else { return }
        }
        let people = Set(signed.pTags()), hashtags = Set(signed.tTags().map { $0.lowercased() })
        // Only re-sign additive changes. A smaller snapshot can be
        // a stale cloud import and must never trigger publication.
        let current = displayedFollows
        guard people.isSubset(of: current.people),
              hashtags.isSubset(of: current.hashtags) else { return }
        guard people == current.people, hashtags == current.hashtags else {
            self.publishNewContactList(restoring: true, removing: pending.removals.people,
                                       removingHashtags: pending.removals.hashtags)
            return
        }
        _ = Unpublisher.shared.publishLast(signed, ofType: .contactList, removals: pending.removals, savedEdit: saved)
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
