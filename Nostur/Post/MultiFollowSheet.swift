//
//  MultiFollowSheet.swift
//  Nostur
//
//  Created by Fabian Lachman on 17/09/2023.
//

import SwiftUI

struct MultiFollowSheet: View {
    public let pubkey: String
    public let name: String
    public var onDismiss: (() -> Void)?
    
    @Environment(\.theme) private var theme
    
    private var accounts: [CloudAccount] { // Only accounts with private key
        AccountsState.shared.accounts.filter { $0.isFullAccount }
    }
    
    private var firstRow: ArraySlice<CloudAccount> {
        accounts.prefix(6)
    }
    
    private var secondRow: ArraySlice<CloudAccount> {
        accounts.dropFirst(6).prefix(6)
    }
    
    private var thirdRow: ArraySlice<CloudAccount> {
        accounts.dropFirst(12).prefix(6)
    }
    
    @State private var followingOn = Set<String>()
    
    func toggleAccount(_ account: CloudAccount) {
        // Decide now. The change can run later, and also twice when the user taps again.
        let isFollowing = isFollowingOn(account)
        FollowingGuardian.shared.changeFollows(of: account) {
            if isFollowing {
                followingOn.remove(account.publicKey)
                unfollow(pubkey, account: account)
            }
            else if FollowingGuardian.shared.followingStore.followExplicitly(pubkey, on: account) {
                followingOn.insert(account.publicKey)
                didFollow(pubkey, account: account)
            }
        }
    }
    
    private func isFollowingOn(_ account: CloudAccount) -> Bool {
        followingOn.contains(account.publicKey)
    }
    
    var body: some View {
        VStack(alignment: .center, spacing: 30) {
            Text("Follow \(name) on")
            VStack(spacing: 30) {
                HStack {
                    ForEach(firstRow) { account in
                        VStack {
                            PFP(pubkey: account.publicKey, account: account, size: 50)
                                .overlay(alignment: .top) {
                                    Text(account.anyName)
                                        .font(.system(size: 10))
                                        .lineLimit(1)
                                        .frame(width: 50)
                                        .fixedSize()
                                        .offset(y: -15)
                                }
                                .overlay(alignment: .bottom) {
                                    if isFollowingOn(account) {
                                        Text("Following", comment: "Shown when you follow someone in the multi follow sheet")
                                            .font(.system(size: 10))
                                            .lineLimit(1)
                                            .fixedSize()
                                            .foregroundColor(.white)
                                            .padding(.horizontal, 7)
                                            .padding(.vertical, 2)
                                            .background(theme.accent)
                                            .cornerRadius(13)
                                            .offset(y: 10)
                                    }
                                }
                                .onTapGesture {
                                    toggleAccount(account)
                                }
                                .opacity(isFollowingOn(account) ? 1.0 : 0.25)
                        }
                    }
                }
                HStack {
                    ForEach(secondRow) { account in
                        VStack {
                            PFP(pubkey: account.publicKey, account: account, size: 50)
                                .overlay(alignment: .top) {
                                    Text(account.anyName)
                                        .font(.system(size: 10))
                                        .lineLimit(1)
                                        .frame(width: 50)
                                        .fixedSize()
                                        .offset(y: -15)
                                }
                                .overlay(alignment: .bottom) {
                                    if isFollowingOn(account) {
                                        Text("Following", comment: "Shown when you follow someone in the multi follow sheet")
                                            .font(.system(size: 10))
                                            .lineLimit(1)
                                            .fixedSize()
                                            .foregroundColor(.white)
                                            .padding(.horizontal, 7)
                                            .padding(.vertical, 2)
                                            .background(theme.accent)
                                            .cornerRadius(13)
                                            .offset(y: 10)
                                    }
                                }
                                .onTapGesture {
                                    toggleAccount(account)
                                }
                                .opacity(isFollowingOn(account) ? 1.0 : 0.25)
                        }
                    }
                }
                HStack {
                    ForEach(thirdRow) { account in
                        VStack {
                            PFP(pubkey: account.publicKey, account: account, size: 50)
                                .overlay(alignment: .top) {
                                    Text(account.anyName)
                                        .font(.system(size: 10))
                                        .lineLimit(1)
                                        .frame(width: 50)
                                        .fixedSize()
                                        .offset(y: -15)
                                }
                                .overlay(alignment: .bottom) {
                                    if isFollowingOn(account) {
                                        Text("Following", comment: "Shown when you follow someone in the multi follow sheet")
                                            .font(.system(size: 10))
                                            .lineLimit(1)
                                            .fixedSize()
                                            .foregroundColor(.white)
                                            .padding(.horizontal, 7)
                                            .padding(.vertical, 2)
                                            .background(theme.accent)
                                            .cornerRadius(13)
                                            .offset(y: 10)
                                    }
                                }
                                .onTapGesture {
                                    toggleAccount(account)
                                }
                                .opacity(isFollowingOn(account) ? 1.0 : 0.25)
                        }
                    }
                }
            }
        }
        .onAppear {
            followingOn = Set(
                accounts
                    .filter({ $0.getFollowingPublicKeys(includeBlocked: true).contains(pubkey) })
                    .map({ $0.publicKey })
            )
        }
        .onReceive(FollowingGuardian.shared.followingStore.editFinished) { owner in
            guard let account = accounts.first(where: { $0.publicKey == owner }) else { return }
            if account.getFollowingPublicKeys(includeBlocked: true).contains(pubkey) {
                followingOn.insert(owner)
            } else {
                followingOn.remove(owner)
            }
        }
        .toolbar {

            ToolbarItem(placement: .cancellationAction) {
                Button("Close", systemImage: "xmark") {
                    onDismiss?()
                }
            }
        }
    }
    
    private func didFollow(_ pubkey: String, account: CloudAccount) {
        let owner = account.publicKey
        bg().perform {
            let contact = Contact.instance(of: pubkey)
            contact.couldBeImposter = 0
            contact.similarToPubkey = nil

            Task { @MainActor in
                if AccountsState.shared.activeAccountPublicKey == owner {
                    AccountsState.shared.loggedInAccount?.reloadFollows()
                    sendNotification(.followingAdded, pubkey) // For WoT
                }
                DataProvider.shared().saveToDiskNow()
            }
        }
    }
    

    private func unfollow(_ pubkey: String, account: CloudAccount) {
        guard FollowingGuardian.shared.followingStore.edit(account, removing: [pubkey]) else { return }
        if account == Nostur.account() {
            AccountsState.shared.loggedInAccount?.reloadFollows()
        }

    }
}
