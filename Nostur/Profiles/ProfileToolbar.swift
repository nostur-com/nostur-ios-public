//
//  ProfileToolbar.swift
//  Nostur
//
//  Created by Fabian Lachman on 24/02/2025.
//

import SwiftUI
import NavigationBackport

struct ProfileToolbar: View {
    @Environment(\.theme) private var theme
    public let pubkey: String
    @ObservedObject public var nrContact: NRContact
    @ObservedObject var scrollPosition: NXScrollPosition
    @Binding var editingAccount: CloudAccount?
    @Binding var search: String?
    @FocusState private var focused: Bool

    private var avatar: some View {
        PFP(pubkey: pubkey, nrContact: nrContact, size: 25)
            .overlay(Circle().strokeBorder(theme.listBackground, lineWidth: 1))
            .allowsHitTesting(false)
    }

    private var searchField: some View {
        TextField("", text: Binding(get: { search ?? "" }, set: { search = $0 }))
            .textFieldStyle(.plain)
            .font(.headline)
            .textInputAutocapitalization(.never)
            .disableAutocorrection(true)
            .submitLabel(.search)
            .accessibilityLabel("Search posts and replies")
            .focused($focused)
            .onSubmit { focused = false }
    }

    private var cancelSearch: some View {
        Button {
            focused = false
            search = nil
        } label: {
            Image(systemName: "xmark.circle.fill")
                .foregroundStyle(.secondary)
                .frame(width: 28, height: 28)
        }
        .accessibilityLabel("Cancel")
    }

    // Keep the title field mounted so the first tap goes directly to the
    // text input, even while the profile name is still visible.
    private var titleSearch: some View {
        HStack(spacing: 2) {
            avatar
            searchField
                .frame(height: 28)
                .overlay(alignment: .leading) {
                    if search == nil {
                        Text(verbatim: nrContact.anyName)
                            .font(.headline)
                            .lineLimit(1)
                            .allowsHitTesting(false)
                    }
                }
                .onChange(of: focused) { active in
                    if active && search == nil { search = "" }
                }
            if search != nil { cancelSearch }
        }
        .contentShape(Rectangle().inset(by: -8))
        .simultaneousGesture(TapGesture().onEnded {
            // Include the avatar and glass padding in the initial tap target.
            focused = true
        }, including: search == nil ? .all : .subviews)
    }

    var body: some View {
        HStack(spacing: 2) {
            if usesTitleArea {
                titleSearch
            }
            else if search != nil {
                avatar
                searchField.onAppear { focused = true }
                cancelSearch
            }
            else {
                Button { search = "" } label: {
                    HStack(spacing: 2) {
                        avatar
                        Text(verbatim: nrContact.anyName)
                            .font(.headline)
                            .lineLimit(1)
                        Spacer(minLength: 0)
                    }
                    .frame(height: 28)
                    .contentShape(Rectangle().inset(by: AVAILABLE_26 ? -8 : 0))
                }
                .buttonStyle(.plain)
                .accessibilityHint("Search posts and replies")

                if !AVAILABLE_26 {
                    if pubkey == AccountsState.shared.activeAccountPublicKey {
                        Button {
                            guard let account = account() else { return }
                            guard isFullAccount(account) else { showReadOnlyMessage(); return }
                            editingAccount = account
                        } label: {
                            Text("Edit profile", comment: "Button to edit own profile")
                        }
                        .buttonStyle(NosturButton())
                        .layoutPriority(2)
                    }
                    else {
                        FollowButton(pubkey: nrContact.pubkey)
                            .layoutPriority(2)
                    }
                }
            }
        }
        .modifier {
            if #available(iOS 26.0, *) {
                $0.padding(8)
                  .glassEffect(.clear.tint(Color.white.opacity(0.15)))
            }
            else {
                $0
            }
        }
        .offset(y: verticalOffset)
        .frame(height: usesTitleArea ? 44 : 55)
        .clipped()
        .contentShape(Rectangle())
        .allowsHitTesting(verticalOffset < (usesTitleArea ? 44 : 51))
    }

    private var usesTitleArea: Bool { AVAILABLE_26 && !IS_CATALYST }

    private var verticalOffset: CGFloat {
        let offset = search == nil ? scrollPosition.toolbarOffset : 2
        return usesTitleArea ? offset - 2 : offset
    }
}
