//
//  ContactsSearch.swift
//  Nostur
//
//  Created by Fabian Lachman on 01/03/2023.
//

import SwiftUI
import Combine

struct ContactsSearch: View, Equatable {
    static func == (lhs: ContactsSearch, rhs: ContactsSearch) -> Bool {
        lhs.followingPubkeys == rhs.followingPubkeys && lhs.compactRows == rhs.compactRows
    }
    
    @Environment(\.dismiss) private var dismiss
    @Environment(\.theme) private var theme

    @State private var searchText = ""

    public let followingPubkeys: Set<String>
    public var prompt: String
    public var doneButtonText: String = "Add"
    public var compactRows = false
    public var disabledPubkeys: Set<String> = []
    public var onSelectContacts: ((Set<Contact>) -> Void)?
    public var onSelectContact: ((Contact) -> Void)?
    public var onToggleOn: ((String) -> Void)?
    
    @FetchRequest(
        sortDescriptors: [NSSortDescriptor(keyPath: \Contact.updated_at, ascending: false)],
        predicate: NSPredicate(value: false),
        animation: .none)
    private var contacts: FetchedResults<Contact>

    private var filteredContacts: [Contact] {
        let wot = WebOfTrust.shared
        // An npub is one exact person, so show the result also when we don't follow
        let showAll = contactFilter == "All" || npubSearch.state != .idle
        if WOT_FILTER_ENABLED() {
            return contacts
                .filter {
                    // normal following/all filter
                    showAll || followingPubkeys.contains($0.pubkey)
                }
                // WoT enabled, so put in-WoT before non-WoT
                .sorted(by: { wot.isAllowed($0.pubkey) && !wot.isAllowed($1.pubkey) })
                // Put following before non-following
                .sorted(by: { followingPubkeys.contains($0.pubkey) && !followingPubkeys.contains($1.pubkey) })
        }
        else {
            // WoT disabled, just normal following/all filter
            return contacts
                .filter {
                    showAll || followingPubkeys.contains($0.pubkey)
                }
                // Put following before non-following
                .sorted(by: { followingPubkeys.contains($0.pubkey) && !followingPubkeys.contains($1.pubkey) })
        }
    }
    
    @StateObject private var npubSearch = NpubSearch()
    @State private var selectedContacts: Set<Contact> = []
    @State private var contactFilter = "All"
    
    var body: some View {
//#if DEBUG
//        let _ = nxLogChanges(of: Self.self)
//#endif
        VStack {
            Group {
                SearchBox(prompt: prompt, text: $searchText)

                if (followingPubkeys.count > 1 || 1 == 1) {
                    Picker(String(localized:"Filter contacts", comment: "Label to filter contacts"), selection: $contactFilter) {
                        Text("Following", comment: "Menu choice to filter by Following").tag("Following")
                        Text("All", comment: "Menu choice to filter by All").tag("All")
                    }
                    .pickerStyle(.segmented)
                }
            }
            .padding(.horizontal)
            ScrollView {
                if npubSearch.state != .idle && filteredContacts.isEmpty {
                    if npubSearch.state == .searching {
                        ProgressView()
                    }
                    else {
                        Text("No profile found")
                            .foregroundColor(Color.secondary)
                    }
                }
                LazyVStack {
                    ForEach(filteredContacts) { contact in
                        HStack(alignment: compactRows ? .center : .top, spacing: compactRows ? 10 : 8) {
                            if onSelectContacts != nil {
                                Button {
                                    guard !disabledPubkeys.contains(contact.pubkey) else { return }
                                    if selectedContacts.contains(contact) {
                                        selectedContacts.remove(contact)
                                    }
                                    else {
                                        selectedContacts.insert(contact)
                                        onToggleOn?(contact.pubkey)
                                    }
                                } label: {
                                    if selectedContacts.contains(contact) {
                                        Image(systemName:  "checkmark.circle.fill")
                                            .foregroundStyle(theme.accent)
                                            .padding(.top, compactRows ? 0 : 18)
                                    }
                                    else {
                                        Image(systemName:  "circle")
                                            .foregroundColor(Color.secondary)
                                            .padding(.top, compactRows ? 0 : 18)
                                    }
                                }
                                .opacity(disabledPubkeys.contains(contact.pubkey) ? 0 : 1.0)
                                .buttonStyle(.plain)
                            }
                            VStack(spacing: 0) {
                                if compactRows {
                                    CompactContactSelectionRow(contact: contact) {
                                        toggle(contact)
                                    }
                                } else {
                                    ContactSearchResultRow(contact: contact) {
                                        toggle(contact)
                                    }
                                    LazyFollowedBy(pubkey: contact.pubkey, alignment: .trailing, minimal: true)
                                }
                            }
                        }
                        Divider()
                            .padding(.leading, compactRows ? 64 : 0)
                    }
                    
                    if onSelectContacts != nil && !compactRows {
                        if selectedContacts.count > 0 {
                            Text("\(selectedContacts.count) contacts selected")
                                .frame(maxWidth: .infinity, alignment: .center)
                                .font(.footnote)
                                .foregroundColor(Color.gray)
                        }
                    }
                }
            }
            .padding(10)
        }
        .onChange(of: searchText) { searchString in
            npubSearch.cancel()

            let searchTrimmed = searchString.trimmingCharacters(in: .whitespacesAndNewlines)

            guard searchTrimmed.count > 1 else { return }

            // try npub
            if (searchTrimmed.prefix(5) == "npub1") {
                do {
                    let key = try NIP19(displayString: searchTrimmed)
                    contacts.nsPredicate = NSPredicate(format: "pubkey = %@", key.hexString)
                    npubSearch.start(key.hexString)
                    req(RM.getUserMetadata(pubkey: key.hexString), relayType: .READ)
                    req(RM.getUserMetadata(pubkey: key.hexString), relayType: .SEARCH_ONLY)
                }
                catch {
                    L.og.debug("npub1 search fail \(error)")
                }
            }
            // search in names/usernames
            else {
                contacts.nsPredicate = NSPredicate(format: "name CONTAINS[cd] %@ OR display_name CONTAINS[cd] %@", searchTrimmed, searchTrimmed)
            }
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                if onSelectContacts != nil {
                    Button(selectedContacts.count > 1 ? "\(doneButtonText) (\(selectedContacts.count))" : doneButtonText) {
                        guard let onSelectContacts = onSelectContacts else { return }
                        onSelectContacts(selectedContacts)
                    }
                    .disabled(selectedContacts.isEmpty)
                }
                else {
                    EmptyView() // No button, tap on row is already "select"
                }
            }
        }
    }

    private func toggle(_ contact: Contact) {
        guard !disabledPubkeys.contains(contact.pubkey) else { return }
        if let onSelectContact {
            onSelectContact(contact)
        } else if selectedContacts.contains(contact) {
            selectedContacts.remove(contact)
        } else {
            selectedContacts.insert(contact)
            onToggleOn?(contact.pubkey)
        }
    }
}

/// The contact list reads from the view context, but the importer writes profiles to bg().
/// The normal save waits until imports are quiet for 8 seconds, which may never happen
/// on a busy feed. So save bg() as soon as we have the profile.
@MainActor
final class NpubSearch: ObservableObject {
    enum State { case idle, searching, timedOut }
    @Published private(set) var state: State = .idle

    private var profileUpdate: AnyCancellable?
    private var timeout: Task<Void, Never>?

    func start(_ pubkey: String, timeoutNanoseconds: UInt64 = 5_500_000_000) {
        cancel()
        state = .searching

        // Also after the timeout, so a late profile still appears
        profileUpdate = ViewUpdates.shared.profileUpdates
            .filter { $0.pubkey == pubkey }
            .sink { _ in DataProvider.shared().saveToDiskNow(.bgContext) }

        // The profile may already be in bg()
        DataProvider.shared().saveToDiskNow(.bgContext)

        timeout = Task { [weak self] in
            try? await Task.sleep(nanoseconds: timeoutNanoseconds)
            guard !Task.isCancelled else { return }
            self?.state = .timedOut
        }
    }

    func cancel() {
        profileUpdate = nil
        timeout?.cancel()
        timeout = nil
        state = .idle
    }
}

private struct CompactContactSelectionRow: View {
    @ObservedObject var contact: Contact
    let onSelect: () -> Void

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 12) {
                PFP(pubkey: contact.pubkey, contact: contact, size: 44)
                VStack(alignment: .leading, spacing: 2) {
                    Text(contact.anyName)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    if let about = contact.about, !about.isEmpty {
                        Text(about)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

import NavigationBackport

struct ContactsSearch_Previews: PreviewProvider {
    
    @State static var selectedContacts:Set<Contact> = []
    static var previews: some View {
        PreviewContainer({ pe in
            pe.loadContacts()
        }) {
            NBNavigationStack {
                ContactsSearch(
                    followingPubkeys: follows(),
                    prompt: "Search",
                    onSelectContacts: { _ in }
                )
            }
        }
    }
}
