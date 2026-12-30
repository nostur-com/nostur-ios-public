//
//  FollowButton.swift
//  Nostur
//
//  Created by Fabian Lachman on 09/01/2025.
//

import SwiftUI
import CoreData

struct FollowButton: View {
    
    public let pubkey: String
    
    // To lock FollowButton to this account (instead of current active account) (TODO)
//    public var forAccountPubkey: String? = nil
//    @State private var forAccount: CloudAccount? = nil

    @State private var showStartNewList: Bool = false
    
    @ObservedObject private var fg: FollowingGuardian = .shared
    
    @State private var followState: FollowState = .unfollowed
    @State private var disabled: Bool = false
    
    
    @AppStorage("activeAccountPublicKey") private var activeOwner = ""

    private func tap(migratedOwner: String? = nil) {
        guard isFullAccount() else { showReadOnlyMessage(); return }
        guard let la = AccountsState.shared.loggedInAccount else { return }

        guard fg.canPublishContactList(for: la.account) else {
            if canStartNewList { showStartNewList = true }
            else if fg.followingStore.reviews[la.pubkey] != nil { fg.presentReview(for: la.pubkey) }
            else {
                fg.checkForUpdatedContactList()
                fg.discoverIfNeeded(for: la.account)
                fg.showAlert(.notLoaded)
            }
            return
        }

        if let migratedOwner {
            guard la.pubkey == migratedOwner, la.account.publicKey == migratedOwner else { return }
            la.follow(pubkey, migrated: true)
        } else {
            la.toggleFollow(pubkey)
        }
        followState = getFollowState(la.account, pubkey: pubkey)
    }

    var body: some View {
        Group {
            if followState == .privateFollowing {
                LegacyPrivateFollowButton(owner: activeOwner, pubkey: pubkey) { owner in
                    tap(migratedOwner: owner)
                }
                .id(activeOwner + pubkey)
            } else {
                Button { tap() } label: {
                    FollowButtonInner(isFollowing: followState == .following, isPrivateFollowing: false)
                }
            }
        }
        .disabled(disabled)
        // Not a confirmationDialog: iOS 26 hides its Cancel button
        .alert("No following list found. Start a new one?", isPresented: $showStartNewList) {
            Button("Start new list") {
                guard let la = AccountsState.shared.loggedInAccount else { return }
                disabled = true
                Task { @MainActor in
                    defer { disabled = false }
                    let key = la.pubkey
                    guard await fg.startContactList(for: la.account), key == la.pubkey else {
                        if key == la.pubkey { fg.showAlert(.notLoaded) }
                        return
                    }
                    followState = .following
                    la.follow(pubkey)
                }
            }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("If you already follow people in another app, the new list can replace that list.")
        }
        
        .onAppear {
            guard let la = AccountsState.shared.loggedInAccount else { return }
            followState = getFollowState(la.account, pubkey: pubkey)
            fg.discoverIfNeeded(for: la.account)
        }
        
        .onReceive(receiveNotification(.activeAccountChanged)) { notification in
            let account = notification.object as! CloudAccount
            showStartNewList = false
            followState = getFollowState(account, pubkey: pubkey)
            fg.discoverIfNeeded(for: account)
        }
        
        // TODO: Should also pass and check account on .followsChanged
        .onReceive(receiveNotification(.followsChanged)) { notification in
            guard notification.object is Set<String> else { return }
            
            guard let la = AccountsState.shared.loggedInAccount else { return }
            followState = getFollowState(la.account, pubkey: pubkey)
        }
    }

    private var canStartNewList: Bool {
        guard let la = AccountsState.shared.loggedInAccount else { return false }
        return fg.canStartContactList(for: la.account)
    }
}



// Only legacy silent contacts need this lookup. Do not fetch a receipt
// for every profile row, or infer public membership from list membership.
private struct LegacyPrivateFollowButton: View {
    let owner: String
    let pubkey: String
    let tap: (String?) -> Void
    private var lookup: PrivateFollowsLookup
    @FetchRequest private var receipts: FetchedResults<CloudTask>
    @State private var checked: (value: String, migrated: Bool)?

    init(owner: String, pubkey: String, tap: @escaping (String?) -> Void) {
        self.owner = owner
        self.pubkey = pubkey
        self.tap = tap
        lookup = PrivateFollowsLookup(owner: owner)
        _receipts = FetchRequest(sortDescriptors: [], predicate: NSPredicate(
            format: "accountPubkey_ == %@ AND type_ == %@", owner, CloudTask.CloudTaskType.silentFollowsCopied.rawValue))
    }

    var body: some View {
        let value = receipts.count == 1 ? receipts.first?.value : nil
        let migrated = checked?.migrated == true && checked?.value == value && lookup.feed != nil
        Button { tap(migrated ? owner : nil) } label: {
            FollowButtonInner(isFollowing: !migrated, isPrivateFollowing: !migrated)
        }
        .disabled(value != nil && checked?.value != value)
        .task(id: value) {
            guard let value else { return }
            let copied = await SilentFollowMigration.wasCopied(pubkey, owner: owner, value: value)
            guard !Task.isCancelled else { return }
            checked = (value, copied)
        }
    }
}

struct FollowLink: View {
    
    public let pubkey: String
    @Environment(\.theme) private var theme
    @ObservedObject private var fg: FollowingGuardian = .shared
    
    @State private var followState: FollowState = .unfollowed
    @State private var disabled: Bool = false
    @State private var didFollow: Bool = false
    
    
    var body: some View {
        ZStack {
            if didFollow {
                Text("Unfollow")
                    .foregroundColor(theme.accent)
                    .fontWeightBold()
                    .highPriorityGesture(TapGesture().onEnded {
                        guard let la = AccountsState.shared.loggedInAccount else { return }
                        
                        guard fg.canPublishContactList(for: la.account) else {
                            if fg.followingStore.reviews[la.pubkey] != nil { fg.presentReview(for: la.pubkey) }
                            else { fg.showAlert(.notLoaded) }
                            return
                        }
                        withAnimation {
                            followState = .unfollowed
                            didFollow = false
                        }
                        la.unfollow(pubkey)
                    })
            }
            else if pubkey == AccountsState.shared.activeAccountPublicKey ||  followState == .following || followState == .privateFollowing || !fg.didReceiveContactListThisSession {
                EmptyView()
            }
            else {
                Text("Follow")
                    .foregroundColor(theme.accent)
                    .fontWeightBold()
                    .highPriorityGesture(TapGesture().onEnded {
                        guard isFullAccount() else { showReadOnlyMessage(); return }
                        guard let la = AccountsState.shared.loggedInAccount else { return }
                        
                        guard fg.canPublishContactList(for: la.account) else {
                            if fg.followingStore.reviews[la.pubkey] != nil { fg.presentReview(for: la.pubkey) }
                            else { fg.showAlert(.notLoaded) }
                            return
                        }
                        withAnimation {
                            followState = .following
                            didFollow = true
                        }
                        la.follow(pubkey)
                    })
            }
        }
        
        
        .onAppear {
            guard let la = AccountsState.shared.loggedInAccount else { return }
            followState = getFollowState(la.account, pubkey: pubkey)
        }
        
        .onReceive(receiveNotification(.activeAccountChanged)) { notification in
            let account = notification.object as! CloudAccount
            didFollow = false
            followState = getFollowState(account, pubkey: pubkey)
        }
        
        // TODO: Should also pass and check account on .followsChanged
        .onReceive(receiveNotification(.followsChanged)) { notification in
            guard notification.object is Set<String> else { return }
            
            guard let la = AccountsState.shared.loggedInAccount else { return }
            followState = getFollowState(la.account, pubkey: pubkey)
        }
    }
}

// Keep the legacy privacy indicator until the account has a verified
// private list. There is no longer an action that enters this state.
private func getFollowState(_ account: CloudAccount, pubkey: String) -> FollowState {
    if account.privateFollowingPubkeys.contains(pubkey) { return .privateFollowing }
    return account.followingPubkeys.contains(pubkey) ? .following : .unfollowed
}

enum FollowState {
    case following
    case privateFollowing
    case unfollowed
}
