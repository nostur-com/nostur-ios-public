import SwiftUI

@available(iOS 18, macCatalyst 26, *)
struct PostTranslationSettings: View {
    @AppStorage(PostLanguages.buttonKey) private var enabled = true
    @AppStorage(PostLanguages.targetKey) private var target = ""
    @AppStorage(PostLanguages.understoodKey) private var understood = "system"
    @AppStorage(PostLanguages.alwaysKey) private var always = ""
    @State private var supported: [String]?

    var body: some View {
        NXForm {
            if let supported {
                if supported.isEmpty {
                    Text("Translation is unavailable on this device.")
                } else {
                    preferences(supported)
                }
            } else {
                ProgressView()
            }
        }
        .navigationTitle("Translation")
        .task { supported = await PostLanguages.supported.value }
    }

    @ViewBuilder private func preferences(_ languages: [String]) -> some View {
        Section {
            Toggle("Show translation button", isOn: $enabled)
            Picker("Translate to", selection: $target) {
                Text("App language").tag("")
                ForEach(languages, id: \.self) { id in
                    Text(PostLanguages.name(id)).tag(id)
                }
            }
        } footer: {
            Text("Tap Translate in a post’s header or menu. Apple may ask you to download languages for on-device translation.")
        }

        Section {
            NavigationLink {
                languageList(languages, mode: .understood)
                    .navigationTitle("Languages I understand")
            } label: {
                languageLabel(Text("Languages I understand"), selection: understood)
            }
            if #available(iOS 26, macCatalyst 26, *) {
                NavigationLink {
                    languageList(languages, mode: .always)
                        .navigationTitle("Always translate")
                } label: {
                    languageLabel(Text("Always translate"), selection: always)
                }
            }
        } footer: {
            if #available(iOS 26, macCatalyst 26, *) {
                Text("Automatic translation uses downloaded languages only. Tap Translate on a post to download a missing language.")
            }
        }
    }

    private func languageLabel(_ title: Text, selection: String) -> some View {
        let names = PostLanguages.understood(selection).map(PostLanguages.name).sorted()
        return VStack(alignment: .leading) {
            title
            Group {
                if names.isEmpty { Text("None") } else { Text(names.joined(separator: ", ")) }
            }
            .font(.footnote)
            .foregroundColor(.secondary)
            .lineLimit(1)
        }
    }

    private func languageList(_ languages: [String], mode: PostLanguages.Mode) -> some View {
        let codes = Set(languages.map(PostLanguages.code)).sorted {
            PostLanguages.name($0).localizedStandardCompare(PostLanguages.name($1)) == .orderedAscending
        }
        return NXForm {
            Section {
                if mode == .understood {
                    Button("Use device languages") {
                        understood = "system"
                        always = PostLanguages.understood(always).subtracting(PostLanguages.understood("system")).sorted().joined(separator: ",")
                    }
                    .disabled(understood == "system" && PostLanguages.understood(always).isDisjoint(with: PostLanguages.understood("system")))
                }
                ForEach(codes, id: \.self) { code in
                    Toggle(PostLanguages.name(code), isOn: Binding(
                        get: { PostLanguages.mode(code, always: always, known: understood) == mode },
                        set: { value in
                            PostLanguages.set(value ? mode : .manual, for: code, always: &always, known: &understood)
                        }
                    ))
                }
            } footer: {
                if mode == .understood {
                    Text("Hide the translation button for these languages. Translate remains available in the post menu.")
                } else {
                    Text("Translate visible posts automatically. Choose Show original to keep a particular post in its original language.")
                }
            }
        }
    }
}
