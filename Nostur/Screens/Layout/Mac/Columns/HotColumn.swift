//
//  HotColumn.swift
//  Nostur
//
//  Created by Fabian Lachman on 13/10/2025.
//

import SwiftUI
import NavigationBackport

struct HotColumn: View {
    @Environment(\.theme) var theme
    @StateObject private var vm = HotViewModel()
    @State private var showSettings = false
    
    var body: some View {
        Hot(isColumn: true)
            .environmentObject(vm)
            .modifier { // need to hide glass bg in 26+
                if #available(iOS 26.0, *) {
                    $0.toolbar {
                        refreshButton
                            .sharedBackgroundVisibility(.hidden)
                        settingsButton
                            .sharedBackgroundVisibility(.hidden)
                    }
                }
                else {
                    $0.toolbar {
                        refreshButton
                        settingsButton
                    }
                }
            }
            .sheet(isPresented: $showSettings) {
                NBNavigationStack {
                    HotFeedSettings(hotVM: vm)
                        .environment(\.theme, theme)
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) {
                                Button("Close", systemImage: "xmark") {
                                  showSettings = false
                                }
                            }
                        }
                }
                .nbUseNavigationStack(.whenAvailable) // .never is broken on macCatalyst, showSettings = false will not dismiss  .sheet(isPresented: $showSettings) ..
                .presentationBackgroundCompat(theme.listBackground)
            }
    }
    
    @ToolbarContentBuilder
    private var settingsButton: some ToolbarContent {
        ToolbarItem(placement: .navigationBarTrailing) {
            Button(String(localized: "Feed Settings", comment: "Menu item for toggling feed settings"), systemImage: "gearshape") {
                showSettings = true
            }
        }
    }
    
    @ToolbarContentBuilder
    private var refreshButton: some ToolbarContent {
        ToolbarItem(placement: .navigationBarTrailing) {
            HotColumnRefreshButton(vm: vm, progressLabel: "Refreshing For You")
        }
    }
}

struct HotColumnRefreshButton: View {
    @ObservedObject var vm: HotViewModel
    let progressLabel: LocalizedStringKey
    @State private var isRefreshing = false

    var body: some View {
        if isRefreshing {
            ProgressView()
                .controlSize(.small)
                .frame(width: 24, height: 24)
                .accessibilityLabel(progressLabel)
        } else if vm.state == .ready || vm.state == .timeout {
            Button {
                guard !isRefreshing else { return }
                isRefreshing = true
                Task { @MainActor in
                    defer { isRefreshing = false }
                    await vm.refresh()
                }
            } label: {
                Image(systemName: "arrow.clockwise")
                    .frame(width: 24, height: 24)
            }
            .accessibilityLabel("Refresh")
            .help("Refresh")
        }
    }
}

#Preview {
    HotColumn()
}
