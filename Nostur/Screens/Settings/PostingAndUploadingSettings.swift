//
//  SpamFilteringSettings.swift
//  Nostur
//
//  Created by Fabian Lachman on 23/01/2026.
//

import SwiftUI
import NavigationBackport

struct PostingAndUploadingSettings: View {
    @Environment(\.theme) private var theme
    @ObservedObject private var settings: SettingsStore = .shared
    
    @AppStorage("nip96_api_url") private var nip96ApiUrl = ""
    @AppStorage("media_upload_service") private var mediaUploadService = ""
    @AppStorage(PastedLinkCleaner.settingKey) private var removeTrackingFromLinks = PastedLinkCleaner.enabledByDefault
    
    @State private var blossomConfiguratorShown = false
    @State private var proofOfWorkShown = false
    @AppStorage(PostProofOfWork.secondsKey) private var proofOfWorkSeconds = PostProofOfWork.savedSeconds()
    
    var body: some View {
        NXForm {
            Section(header: Text("Media uploading", comment:"Setting heading on settings screen")) {
                
                MediaUploadServicePicker()
                
                if !nip96ApiUrl.isEmpty {
                    VStack(alignment: .leading) {
                        Text("Now using:")
                        Text(nip96ApiUrl)
                            .font(.caption)
                    }
                    .foregroundColor(theme.secondary)
                }
                
                if mediaUploadService == BLOSSOM_LABEL {
                    Button("Configure blossom server(s)") {
                        blossomConfiguratorShown = true
                    }
                    .sheet(isPresented: $blossomConfiguratorShown) {
                        NBNavigationStack {
                            BlossomServerList()
                                .environment(\.theme, theme)
                                .presentationBackgroundCompat(theme.listBackground)
                        }
                        .nbUseNavigationStack(.never)
                        .presentationBackgroundCompat(theme.listBackground)
                    }
                }
            }
            
            Section {
                PostingToggle()
                Toggle(isOn: $removeTrackingFromLinks) {
                    Text("Remove tracking from links", comment: "Toggle for removing tracking parameters from pasted links")
                }
            } header: {
                Text("Posting", comment: "Setting heading on settings screen")
            } footer: {
                Text("Cleans links when you paste them into posts or chats.", comment: "Explains when the link tracking setting applies")
            }

            Section {
                Button {
                    proofOfWorkShown = true
                } label: {
                    HStack {
                        Text("Proof of Work")
                        Spacer()
                        (PostProofOfWork.clampedSeconds(proofOfWorkSeconds) > 0 ? Text("On") : Text("Off"))
                            .foregroundStyle(.secondary)
                    }
                }
                .sheet(isPresented: $proofOfWorkShown) {
                    NBNavigationStack {
                        PostProofOfWorkSettings()
                    }
                    .nbUseNavigationStack(.never)
                    .presentationBackgroundCompat(theme.listBackground)
                }
            }
        }
    }
}

#Preview {
    PostingAndUploadingSettings()
}
