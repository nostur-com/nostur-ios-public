import SwiftUI
import SwiftUIFlow
import NavigationBackport

struct HashtagColumn: View {
    @State private var config: NXColumnConfig

    init(tags: [String], wotEnabled: Bool) {
        var config = NXColumnConfig(id: "Tags-" + String(UUID().uuidString.prefix(12)),
                                    columnType: .hashtags(wotEnabled: wotEnabled), name: MacColumnType.hashtags(tags).displayName)
        config.setHashtags(Set(tags))
        _config = State(initialValue: config)
    }

    var body: some View {
        Container {
            AvailableWidthContainer {
                NXColumnView(config: config, isVisible: true)
            }
        }
    }
}

struct HashtagColumnEditor: View {
    @Environment(\.theme) private var theme
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var settings = SettingsStore.shared
    @FocusState private var focused: Bool
    @State private var input = ""
    @State private var tags: [String]
    @State private var followed: [String] = []
    @State private var showSpamSettings = false
    @State private var wotEnabled: Bool
    let save: ([String], Bool) -> Void

    init(tags: [String], wotEnabled: Bool, save: @escaping ([String], Bool) -> Void) {
        _tags = State(initialValue: tags)
        _wotEnabled = State(initialValue: wotEnabled)
        self.save = save
    }

    private var selection: [String] { HashtagFeed.adding(input, to: tags) }

    var body: some View {
        NBNavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text("Show posts that match any of these hashtags.")
                        .foregroundStyle(.secondary)
                    HStack {
                        Image(systemName: "number").foregroundStyle(theme.accent)
                        TextField("Add one or more hashtags", text: $input)
                            .textFieldStyle(.plain)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                            .focused($focused)
                            .onSubmit(addInput)
                        Button(action: addInput) {
                            Image(systemName: "plus.circle.fill").font(.title2)
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(selection == tags ? Color.secondary : theme.accent)
                        .disabled(selection == tags)
                        .accessibilityLabel("Add hashtags")
                    }
                    .padding(12)
                    .background(theme.listBackground, in: RoundedRectangle(cornerRadius: 12))
                    .overlay(RoundedRectangle(cornerRadius: 12).stroke(focused ? theme.accent : .secondary.opacity(0.3)))

                    if !tags.isEmpty {
                        chips(tags, selected: true)
                    }
                    let suggestions = followed.filter { !tags.contains($0) }
                    if !suggestions.isEmpty {
                        if followed.count <= 5 {
                            Text("Hashtags you follow")
                                .font(.subheadline.weight(.medium))
                            chips(suggestions, selected: false)
                        } else {
                            DisclosureGroup {
                                chips(suggestions, selected: false)
                                    .padding(.top, 8)
                            } label: {
                                Text("Hashtags you follow")
                                    .font(.subheadline.weight(.medium))
                            }
                        }
                    }
                }
                .padding(24)
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                sourceMenu
            }
            .background(theme.background)
            .nbNavigationDestination(isPresented: $showSpamSettings) {
                SpamFilteringSettings()
                    .navigationTitle("Spam Filtering")
            }
            .navigationTitle("Hashtags")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }
                        .accessibilityLabel("Cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        save(selection, wotEnabled)
                        dismiss()
                    } label: { Image(systemName: "checkmark") }
                    .accessibilityLabel("Save")
                    .disabled(selection.isEmpty)
                }
            }
            .onAppear {
                followed = HashtagFeed.adding((account()?.followingHashtags ?? []).sorted().joined(separator: " "), to: [])
                focused = tags.isEmpty
            }
        }
        .tint(theme.accent)
    }

    private var trustAvailable: Bool {
        settings.webOfTrustLevel != SettingsStore.WebOfTrustLevel.off.rawValue
    }

    private var sourceMenu: some View {
        let trustedOnly = trustAvailable && wotEnabled
        return Menu {
            Button {
                wotEnabled = false
            } label: {
                Text("Everyone")
                Text("Discover people beyond your network.")
                if !trustedOnly { Image(systemName: "checkmark") }
            }
            if trustAvailable {
                Button {
                    wotEnabled = true
                } label: {
                    Text("My web of trust")
                    Text("People you follow, people they follow, and others you trust.")
                    if trustedOnly { Image(systemName: "checkmark") }
                }
            } else {
                Button {
                    showSpamSettings = true
                } label: {
                    Text("My web of trust")
                    Text("Set up Web of Trust in Spam Filtering.")
                    Image(systemName: "chevron.right")
                }
            }
        } label: {
            HStack(spacing: 5) {
                Text("Show posts from")
                    .foregroundStyle(.secondary)
                Text(trustedOnly ? "My web of trust" : "Everyone")
                    .fontWeight(.medium)
                Image(systemName: "chevron.down")
                    .font(.caption2.weight(.semibold))
                    .accessibilityHidden(true)
            }
            .font(.subheadline)
            .padding(.vertical, 12)
            .contentShape(Rectangle())
        }
        .menuIndicator(.hidden)
        .buttonStyle(.plain)
        .accessibilityLabel("Show posts from")
        .accessibilityValue(trustedOnly ? Text("My web of trust") : Text("Everyone"))
        .padding(.horizontal, 24)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(theme.background)
        .overlay(alignment: .top) { Divider() }
    }

    private func addInput() {
        tags = selection
        input = ""
        focused = true
    }

    private func chips(_ values: [String], selected: Bool) -> some View {
        Flow(.vertical, alignment: .topLeading) {
            ForEach(values, id: \.self) { tag in
                Button {
                    if selected { tags.removeAll { $0 == tag } }
                    else { tags.append(tag) }
                } label: {
                    HStack(spacing: 6) {
                        Text(verbatim: "#" + tag).lineLimit(1)
                        Image(systemName: selected ? "xmark" : "plus")
                            .font(.caption.bold())
                    }
                    .font(.body.weight(.medium))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .foregroundStyle(selected ? theme.accent : theme.primary)
                    .background(selected ? theme.accent.opacity(0.13) : Color.secondary.opacity(0.1), in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(selected ? Text("Remove #\(tag)") : Text("Add #\(tag)"))
            }
        }
    }
}
