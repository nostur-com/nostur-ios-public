//
//  FollowButton.swift
//  Nostur
//
//  Created by Fabian Lachman on 09/01/2025.
//

import SwiftUI

struct FollowButton: View {
    
    public let pubkey: String
    
    // To lock FollowButton to this account (instead of current active account) (TODO)
//    public var forAccountPubkey: String? = nil
//    @State private var forAccount: CloudAccount? = nil

    @State private var showStartNewList: Bool = false
    
    @ObservedObject private var fg: FollowingGuardian = .shared
    
    @State private var followState: FollowState = .unfollowed
    @State private var disabled: Bool = false
    
    
    var body: some View {
        Button {
            guard isFullAccount() else { showReadOnlyMessage(); return }
            guard let la = AccountsState.shared.loggedInAccount else { return }
            
            guard fg.didReceiveContactListThisSession else { showStartNewList = true; return }

            if la.isFollowing(pubkey: pubkey) {
                if !isPrivateFollowing(pubkey) {
                    followState = .privateFollowing
                    la.follow(pubkey, privateFollow: true)
                }
                else {
                    followState = .unfollowed
                    la.unfollow(pubkey)
                }
            }
            else {
                followState = .following
                la.follow(pubkey, privateFollow: false)
            }
        } label: {
            FollowButtonInner(isFollowing: followState == .following || followState == .privateFollowing, isPrivateFollowing: followState == .privateFollowing)
        }
        .disabled(disabled || (!fg.didReceiveContactListThisSession && !canStartNewList))
        // Not a confirmationDialog: iOS 26 hides its Cancel button
        .alert("No following list found. Start a new one?", isPresented: $showStartNewList) {
            Button("Start new list") {
                guard let la = AccountsState.shared.loggedInAccount else { return }
                disabled = true
                Task { @MainActor in
                    defer { disabled = false }
                    guard await fg.startContactList(for: la.account) else { return }
                    followState = .following
                    la.follow(pubkey, privateFollow: false)
                }
            }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("If you already follow people in another app, the new list can replace that list.")
        }
        
        .onAppear {
            guard let la = AccountsState.shared.loggedInAccount else { return }
            followState = getFollowState(la.account, pubkey: pubkey)
            Task { await fg.searchContactList(for: la.account) }
        }
        
        .onReceive(receiveNotification(.activeAccountChanged)) { notification in
            let account = notification.object as! CloudAccount
            showStartNewList = false
            followState = getFollowState(account, pubkey: pubkey)
            Task { await fg.searchContactList(for: account) }
        }
        
        // TODO: Should also pass and check account on .followsChanged
        .onReceive(receiveNotification(.followsChanged)) { notification in
            guard notification.object is Set<String> else { return }
            
            guard let la = AccountsState.shared.loggedInAccount else { return }
            followState = getFollowState(la.account, pubkey: pubkey)
        }
    }
    
    private func getFollowState(_ account: CloudAccount, pubkey: String) -> FollowState {
        if account.privateFollowingPubkeys.contains(pubkey) {
            return .privateFollowing
        }
        else if (account.followingPubkeys.contains(pubkey)) {
            return .following
        }
        else {
            return .unfollowed
        }
    }

    private var canStartNewList: Bool {
        guard let la = AccountsState.shared.loggedInAccount else { return false }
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
                        
                        withAnimation {
                            followState = .following
                            didFollow = true
                        }
                        la.follow(pubkey, privateFollow: false)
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
    
    private func getFollowState(_ account: CloudAccount, pubkey: String) -> FollowState {
        if account.privateFollowingPubkeys.contains(pubkey) {
            return .privateFollowing
        }
        else if (account.followingPubkeys.contains(pubkey)) {
            return .following
        }
        else {
            return .unfollowed
        }
    }
}

enum FollowState {
    case following
    case privateFollowing
    case unfollowed
}
