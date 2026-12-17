//
//  ContactsToggleSheet.swift
//  Nostur
//
//  Created by Fabian Lachman on 30/09/2023.
//

import SwiftUI
import UIKit
import NavigationBackport

struct ContactsToggleSheet: View {
    @Environment(\.theme) private var theme
    @Environment(\.dismiss) private var dismiss
    public var requiredP: String? = nil
    public var available: Set<NRContact>
    @Binding public var selected: Set<NRContact>
    @Binding public var unselected: Set<NRContact>
    
    private var nrContactList: [NRContact] {
        Array(available)
            .sorted(by: { $0.pubkey == requiredP && $1.pubkey != requiredP })
    }
    
    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                Divider()
                // if we don't have requiredP in contactList, render placeholder here:
                if let requiredP = requiredP, nrContactList.first(where: { $0.pubkey == requiredP }) == nil {
                    HStack(spacing: 10) {
                        Button { } label: {
                            Image(systemName:  "checkmark.circle.fill")
                                .padding(.vertical, 10)
                        }
                        Text(requiredP.prefix(11))
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Spacer()
                        Text("required")
                            .font(.system(size: 12.0))
                            .italic()
                    }
                    .padding(.vertical, 10)
                    .disabled(true)
                    .opacity(0.5)
                    Divider()
                }
                
                // contacts to toggle (but disable toggle for requiredP)
                ForEach(nrContactList) { nrContact in
                    let isRequired = nrContact.pubkey == requiredP
                    let isSelected = selected.contains(nrContact)
                    HStack(spacing: 10) {
                        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                            .padding(.vertical, 10)
                        PFP(pubkey: nrContact.pubkey, nrContact: nrContact)
                        Text(nrContact.anyName)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        if isRequired {
                            Spacer()
                            Text("required")
                                .font(.system(size: 12.0))
                                .italic()
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 10)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                    .opacity(isRequired ? 0.5 : 1.0)
                    .background {
                        ContactSelectionControl(
                            name: nrContact.anyName,
                            isSelected: isSelected,
                            isRequired: isRequired
                        ) {
                            if selected.contains(nrContact) {
                                selected.remove(nrContact)
                                unselected.insert(nrContact)
                            }
                            else {
                                selected.insert(nrContact)
                                unselected.remove(nrContact)
                            }
                        }
                        .disabled(isRequired)
                    }
                    Divider()
                }
                
            }
        }
        .environment(\.theme, theme)
        .navigationTitle("Notify selection (\(selected.count))")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarLeading) {
                if available.count > 4 {
                    if selected.count == available.count {
                        Image(systemName: "checklist.checked")
                            .onTapGesture {
                                selected = available.filter { $0.pubkey == requiredP }
                            }
                    }
                    else {
                        Image(systemName: "checklist.unchecked")
                            .onTapGesture {
                                selected = available
                            }
                    }
                }
            }
            
            ToolbarItem(placement: .confirmationAction) {
                Button("Done", systemImage: "checkmark") {
                    dismiss()
                }
            }
        }
        .padding(10)        
    }
}

// A native control covers the complete row, including unpainted space on Catalyst.
private struct ContactSelectionControl: UIViewRepresentable {
    let name: String
    let isSelected: Bool
    let isRequired: Bool
    let action: () -> Void

    func makeUIView(context: Context) -> UIButton {
        let button = UIButton(type: .custom)
        // Keep a painted hit surface on Catalyst while letting the sheet material show through.
        button.backgroundColor = UIColor.black.withAlphaComponent(0.02)
        let coordinator = context.coordinator
        button.addAction(UIAction { _ in
            coordinator.action()
        }, for: .touchUpInside)
        return button
    }

    func updateUIView(_ button: UIButton, context: Context) {
        context.coordinator.action = action
        button.isEnabled = !isRequired
        button.isSelected = isSelected
        button.accessibilityLabel = name
        button.accessibilityTraits = isSelected ? [.button, .selected] : .button
        if isRequired {
            button.accessibilityTraits.insert(.notEnabled)
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(action: action)
    }

    final class Coordinator {
        var action: () -> Void

        init(action: @escaping () -> Void) {
            self.action = action
        }
    }
}

#Preview("Replying to selector") {
    PreviewContainer({ pe in
        pe.loadContacts()
    }) {
        NBNavigationStack {
            ReplyingToEditableTester()
        }
    }
}
