//
//  Hot+FeedSettings.swift
//  Nostur
//
//  Created by Fabian Lachman on 07/09/2023.
//

import SwiftUI

struct HotFeedSettings: View {
    @ObservedObject var hotVM: HotViewModel
    @AppStorage("enable_hot_feed") private var enableHotFeed: Bool = true
    
    var body: some View {
        NXForm {
            Section {
                Picker("Time frame", selection: Binding(get: { hotVM.ago }, set: { hours in
                    guard hours != hotVM.ago else { return }
                    hotVM.ago = hours
                    hotVM.reload()
                })) {
                    Text("48h").tag(48)
                    Text("24h").tag(24)
                    Text("12h").tag(12)
                    Text("8h").tag(8)
                    Text("4h").tag(4)
                    Text("2h").tag(2)
                }
                .pickerStyle(.segmented)
            } header: { Text("For You time frame") }

            Section {
                Text("For You ranks posts by how many people you follow reacted to or reposted them during the selected time frame. Each person counts once per post. Refreshing can change the order even when the posts stay the same.")
            } header: { Text("About For You") }
            
            if !IS_DESKTOP_COLUMNS() {
                Toggle(isOn: $enableHotFeed, label: {
                    Text("Show feed in feed selector")
                })
            }
        }
    }
}

import NavigationBackport

struct HotFeedSettingsTester: View {

    var body: some View {
        NBNavigationStack {
            HotFeedSettings(hotVM: HotViewModel())
                .environmentObject(Themes.default)
        }
        .onAppear {
            Themes.default.loadPurple()
        }
    }
}


struct HotFeedSettings_Previews: PreviewProvider {
    static var previews: some View {
        PreviewContainer {
            HotFeedSettingsTester()
        }
    }
}

