//
//  Settings.swift
//  Nostur
//
//  Created by Fabian Lachman on 23/02/2023.
//

import SwiftUI
import Combine
import CoreData
import Nuke
import NavigationBackport

struct Settings: View {
    @Environment(\.containerID) private var containerID
    @EnvironmentObject private var la: LoggedInAccount
    @Environment(\.theme) private var theme
    @ObservedObject private var settings: SettingsStore = .shared
    
    @State var deleteAccountIsShown = false
    @State private var showAnySigner = false
    

    var body: some View {
#if DEBUG
        let _ = nxLogChanges(of: Self.self)
#endif
        NXForm {
            
            NavigationLink {
                AppearanceSettings()
            } label: {
                settingsLabel(Text("Appearance"), systemImage: "switch.2")
            }
            
  
            Section {
                NavigationLink {
                    PostingAndUploadingSettings()
                } label: {
                    settingsLabel(Text("Posting & Media Uploading"), systemImage: "icloud.and.arrow.up")
                }
                
                if #available(iOS 18, macCatalyst 26, *) {
                    NavigationLink {
                        PostTranslationSettings()
                    } label: {
                        settingsLabel(Text("Translation"), systemImage: "translate")
                    }
                }

                NavigationLink {
                    ZapsSettings()
                } label: {
                    settingsLabel(Text("Zaps"), systemImage: "bolt")
                }
            }
            
            Section {
                NavigationLink {
                    RelaysAndConnectionsSettings()
                } label: {
                    settingsLabel(Text("Relay Connections"), systemImage: "point.3.filled.connected.trianglepath.dotted")
                }
                
                NavigationLink {
                    SpamFilteringSettings()
                } label: {
                    settingsLabel(Text("Spam Filtering"), systemImage: "checkmark.shield")
                }
            }
                  
            Section(header: Text("Data Usage", comment: "Setting heading on settings screen")) {
                Toggle(isOn: $settings.lowDataMode) {
                    VStack(alignment: .leading) {
                        Text("Low Data Mode", comment: "Setting on settings screen")
                        Text("Will not download media and previews", comment:"Setting on settings screen")
                            .font(.footnote)
                            .foregroundColor(.secondary)
                    }
                }
            }
            
            NavigationLink {
                DatabaseAndCacheSettings()
            } label: {
                settingsLabel(Text("Database & Cache"), systemImage: "cylinder.split.1x2")
            }

            if !la.account.isNC {
                Section(header: Text("Account")) {
                    Button { showAnySigner = true } label: {
                        settingsLabel(Text("Signer"), systemImage: "signature")
                    }

                    if la.account.privateKey != nil {
                        NavigationLink {
                            PrivateKeySettings()
                        } label: {
                            settingsLabel(Text("Private key"), systemImage: "key.fill")
                        }

                        Button(role: .destructive) {
                            deleteAccountIsShown = true
                        } label: {
                            Label(String(localized:"Delete account", comment: "Button to delete account"), systemImage: "trash")
                        }
                    }
                }
                .listRowBackground(theme.background)
            }

            Section(header: Text("About")) {
                Text("Nostur \(APP_VERSION) (Build: \(CI_BUILD_NUMBER))")
                    .onTapGesture {
#if DEBUG
                        FeedDebugControls.shared.isVisible.toggle()
#else
                        SidebarEarlyAccess.yearReview.tapVersion()
#endif
                    }
                Text("[__Source code__](https://github.com/nostur-com/nostur-ios-public)")
            }
        }
        .nosturNavBgCompat(theme: theme)
        .navigationTitle("Settings")
        .sheet(isPresented: $showAnySigner) {
            NBNavigationStack {
                AnySigner()
                    .environment(\.theme, theme)
                    .environmentObject(la)
            }
            .nbUseNavigationStack(.never)
            .presentationBackgroundCompat(theme.listBackground)
        }
        .sheet(isPresented: $deleteAccountIsShown) {
            NRNavigationStack {
                DeleteAccountSheet()
            }
            .environmentObject(la)
            .presentationBackgroundCompat(theme.listBackground)
        }

    }

    private func settingsLabel(_ title: Text, systemImage: String) -> some View {
        Label {
            title
        } icon: {
            Image(systemName: systemImage)
                .foregroundStyle(theme.accent)
        }
    }
}

struct Settings_Previews: PreviewProvider {
    static var previews: some View {
        PreviewContainer({ pe in
            pe.loadAccounts()
        }) {
            NBNavigationStack {
                Settings()
            }
        }
    }
}


protocol Localizable: RawRepresentable where RawValue: StringProtocol {}

extension Localizable {
    var localized: String {
        NSLocalizedString(String(rawValue), comment: "")
    }
}

struct FooterConfiguratorLink: View {
    @Environment(\.theme) private var theme
    @ObservedObject private var settings: SettingsStore = .shared
    
    var body: some View {
        NavigationLink(destination: {
            FooterConfigurator(footerButtons: $settings.footerButtons)
                .background(theme.listBackground)
        }, label: {
            HStack {
                Text("Reaction buttons")
                Spacer()
                Text(settings.footerButtons)
            }
        })
    }
}

struct RelayMasteryLink: View {
    @Environment(\.theme) private var theme
    @State private var relays: [CloudRelay] = []
    
    var body: some View {
        NavigationLink(destination: {
            RelayMastery(relays: relays)
                .presentationBackgroundCompat(theme.listBackground)
                .onAppear {
                    relays = CloudRelay.fetchAll()
                }
        }, label: {
            VStack(alignment: .leading) {
                Text("Announce your relays...")
                Text("Relays others will use to find your content")
                    .font(.footnote)
                    .foregroundColor(.secondary)
            }
        })
    }
}


struct RelaysLink: View {
    @Environment(\.theme) private var theme
    
    var body: some View {
        NavigationLink(destination: {
            RelaysView()
                .presentationBackgroundCompat(theme.listBackground)
        }, label: {
            VStack(alignment: .leading) {
                Text("Configure your relays...")
                Text("Relays Nostur uses to find or publish content")
                    .font(.footnote)
                    .foregroundColor(.secondary)
            }
        })
    }
}

struct RelaysStatsLink: View {
    @Environment(\.theme) private var theme
    @State private var disabledRelayCount: Int = 0

    var body: some View {
        NavigationLink(destination: {
            RelayStatsView(stats: ConnectionPool.shared.connectionStats)
                .presentationBackgroundCompat(theme.listBackground)
        }, label: {
            VStack(alignment: .leading) {
                Text("Relay connection stats")
                if disabledRelayCount > 0 {
                    Text("(\(disabledRelayCount) relays disabled)")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
            }
        })
        .onAppear {
            refreshDisabledRelayCount()
        }
        .onReceive(NotificationCenter.default.publisher(for: .disabledRelaysDidChange)) { _ in
            refreshDisabledRelayCount()
        }
    }

    private func refreshDisabledRelayCount() {
        disabledRelayCount = DisabledRelaysStore.count()
    }
}
