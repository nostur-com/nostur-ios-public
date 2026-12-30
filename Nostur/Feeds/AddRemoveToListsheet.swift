//
//  AddRemoveToListsheet.swift
//  Nostur
//
//  Created by Fabian Lachman on 26/04/2023.
//

import SwiftUI
import Combine
import NavigationBackport

struct AddRemoveToListsheet: View {
    
    @Environment(\.theme) var theme
    @Environment(\.dismiss) var dismiss
    @ObservedObject var nrContact: NRContact
    public var onDismiss: (() -> Void)?
    
    // only contact lists, not relay lists
    @FetchRequest(
        sortDescriptors: [NSSortDescriptor(keyPath: \CloudFeed.createdAt, ascending: false)],
        predicate: NSPredicate(format: "type == %@ OR type == nil", CloudFeedType.pubkeys.rawValue),
        animation: .none)
    private var fetchedLists: FetchedResults<CloudFeed>
    @AppStorage("activeAccountPublicKey") private var activeOwner = ""
    private var lists: [CloudFeed] { CloudFeed.visibleFeeds(fetchedLists, for: activeOwner) }
    
    var body: some View {
        NXForm {
            ForEach(lists) { list in
                ListMembershipRow(list: list, pubkey: nrContact.pubkey) {
                    if list.sharedList {
                        updatedSharedLists.insert(list)
                    }
                }
            }
            
            // Add to new list
            NavigationLink {
                EnterNewListNameSheet(onAdd: { newListName in
                    addToNewList(newListName, pubkey: nrContact.pubkey)
                })
                                       
            } label: {
                HStack {
                    Image(systemName: "plus.circle")
                    Text("New list...")
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .foregroundColor(theme.accent)
            }
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("Done", systemImage: "checkmark") {
                    onDismiss?()
                    DataProvider.shared().saveToDiskNow(.viewContext)
                    for list in lists {
                        sendNotification(.listPubkeysChanged, NewPubkeysForList(subscriptionId: list.subscriptionId, pubkeys: list.contactPubkeys))
                    }
                    broadcastUpdatedSharedLists()
                }
                .buttonStyleGlassProminent()
            }
        }
        .navigationTitle(String(localized:"Add/remove from Lists", comment: "Navigation title for screen to add or remove contacts to a feed"))
        .navigationBarTitleDisplayMode(.inline)
    }
    
    
    @State var updatedSharedLists: Set<CloudFeed> = []
    
    private func broadcastUpdatedSharedLists() {
        for sharedList in updatedSharedLists {
            if let accountPubkey = sharedList.accountPubkey,
               let fullAccount = AccountsState.shared.accounts.first(where: { $0.publicKey ==  accountPubkey }) {
                publishList(sharedList, account: fullAccount)
            }
        }
    }
    
    private func addToNewList(_ listName: String, pubkey: String) {
        let newList = CloudFeed(context: DataProvider.shared().viewContext)
        newList.id = UUID()
        newList.name = listName
        newList.showAsTab = true
        newList.createdAt = .now
        newList.order = 0
        newList.type = CloudFeedType.pubkeys.rawValue
        newList.contactPubkeys.insert(pubkey)
        
        
        // Resume Where Left: Default on for contact-based. Default off for relay-based
        newList.continue = true
    }
}


struct ListMembershipRow: View {
    @Environment(\.theme) private var theme
    @ObservedObject var list: CloudFeed
    let pubkey: String
    let onChange: () -> Void

    var body: some View {
        let isMember = list.contactPubkeys.contains(pubkey)
        Button {
            var members = list.contactPubkeys
            if members.contains(pubkey) {
                members.remove(pubkey)
            } else {
                members.insert(pubkey)
            }
            list.contactPubkeys = members
            if list.isSilentFollowsList { list.markUserEdited() }
            onChange()
        } label: {
            HStack {
                Image(systemName: isMember ? "checkmark.circle.fill" : "circle")
                    .foregroundColor(isMember ? theme.accent : .secondary)
                    .accessibilityHidden(true)
                ListRow(list: list, showPin: false)
                    .foregroundColor(theme.accent)
            }
            .contentShape(Rectangle())
        }
        .accessibilityAddTraits(isMember ? .isSelected : [])
    }
}

struct EnterNewListNameSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var listName: String = ""
    @FocusState private var isFocused: Bool

    var onAdd: (String) -> Void
    
    var body: some View {
        NXForm {
            Section("Enter list name") {
                TextField(text: $listName, prompt: Text("List name")) {
                    Text("Enter list name")
                }
                .focused($isFocused)
            }
        }
        
        .onAppear {
            isFocused = true
        }
        
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("Add", systemImage: "checkmark") {
                    guard isValid else { return }
                    // TODO: add validation
                    onAdd(listName.trimmingCharacters(in: .whitespaces))
                    dismiss()
                }
                .buttonStyleGlassProminent()
                .disabled(!isValid)
            }
        }
    }
    
    var isValid: Bool {
        listName.trimmingCharacters(in: .whitespaces).count > 0
    }
}

#Preview {
    PreviewContainer({ pe in
        pe.loadContacts()
        pe.loadCloudFeeds()
    }) {
        NBNavigationStack {
            if let nrContact = PreviewFetcher.fetchNRContact() {
                AddRemoveToListsheet(nrContact: nrContact)
                    .environment(\.theme, Themes.GREEN)
            }
        }
    }
}
