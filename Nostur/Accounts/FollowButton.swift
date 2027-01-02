//
//  FollowButton.swift
//  Nostur
//
//  Created by Fabian Lachman on 09/01/2025.
//

import SwiftUI

struct FollowButton: View {
    
    public let pubkey: String
    
    var forAccountPubkey: String? = nil

    @State private var showStartNewList: Bool = false
    
    @ObservedObject private var fg: FollowingGuardian = .shared
    
    @State private var followState: FollowState = .unfollowed
    @State private var disabled: Bool = false
    
    
    @State private var displayedOwner = ""

    private func tap() {
        guard isFullAccount() else { showReadOnlyMessage(); return }
        guard let la = AccountsState.shared.loggedInAccount,
              forAccountPubkey == nil || forAccountPubkey == la.account.publicKey else { return }

        // A cloud import or account switch can land between drawing and
        // tapping. Never turn a stale Unfollow into a public Follow.
        // The first tap can also arrive before onAppear stored the owner.
        if displayedOwner.isEmpty {
            updateState(la.account)
        }
        guard displayedOwner == la.account.publicKey, followState == getFollowState(la.account, pubkey: pubkey) else {
            updateState(la.account)
            return
        }
        if canStartNewList && followState == .unfollowed { showStartNewList = true; return }
        fg.requestFollow(pubkey, following: followState == .unfollowed, on: la.account)
        updateState(la.account)
    }

    private func updateState(_ account: CloudAccount) {
        displayedOwner = account.publicKey
        followState = getFollowState(account, pubkey: pubkey)
    }

    var body: some View {
        Button { tap() } label: {
            FollowButtonInner(isFollowing: followState != .unfollowed, isPrivateFollowing: followState == .privateFollowing)
        }
        .disabled(disabled)
        // Not a confirmationDialog: iOS 26 hides its Cancel button
        .alert("No following list found. Start a new one?", isPresented: $showStartNewList) {
            Button("Start new list") {
                guard forAccountPubkey == nil, let la = AccountsState.shared.loggedInAccount else { return }
                disabled = true
                Task { @MainActor in
                    defer { disabled = false }
                    let key = la.pubkey
                    guard await fg.startContactList(for: la.account), key == la.pubkey else { return }
                    fg.requestFollow(pubkey, following: true, on: la.account)
                    updateState(la.account)
                }
            }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("If you already follow people in another app, the new list can replace that list.")
        }
        
        .onAppear {
            guard let la = AccountsState.shared.loggedInAccount else { return }
            updateState(la.account)
            fg.discoverIfNeeded(for: la.account)
        }
        
        .onReceive(receiveNotification(.activeAccountChanged)) { notification in
            let account = notification.object as! CloudAccount
            showStartNewList = false
            updateState(account)
            fg.discoverIfNeeded(for: account)
        }
        
        // TODO: Should also pass and check account on .followsChanged
        .onReceive(receiveNotification(.followsChanged)) { notification in
            guard notification.object is Set<String> else { return }
            
            guard let la = AccountsState.shared.loggedInAccount else { return }
            updateState(la.account)
        }
    }

    private var canStartNewList: Bool {
        // A recovery row is never a request to replace a missing list.
        guard forAccountPubkey == nil, let la = AccountsState.shared.loggedInAccount else { return false }
        return fg.canStartContactList(for: la.account)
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
                        
                        fg.requestFollow(pubkey, following: false, on: la.account)
                        withAnimation {
                            followState = .unfollowed
                            didFollow = false
                        }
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
                        
                        fg.requestFollow(pubkey, following: true, on: la.account)
                        withAnimation {
                            followState = .following
                            didFollow = true
                        }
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
@MainActor
func getFollowState(_ account: CloudAccount, pubkey: String) -> FollowState {
    if account.pendingSilentFollows.contains(pubkey) { return .privateFollowing }
    return FollowingGuardian.shared.followingStore.projectedPeople(account).contains(pubkey) ? .following : .unfollowed
}

enum FollowState {
    case following
    case privateFollowing
    case unfollowed
}
