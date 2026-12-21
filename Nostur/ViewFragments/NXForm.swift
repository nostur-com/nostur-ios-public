//
//  NXForm.swift
//  Nostur
//
//  Created by Fabian Lachman on 29/08/2025.
//
import SwiftUI

// Form with boilerplate for reuse instead of default Form. Sets correct form (list) background, row background
// with plain flag to use default SwiftUI spacing or not
struct NXForm<Content: View>: View {
    @Environment(\.theme) private var theme
    private var content: Content
    private var plain: Bool
    private let compact: Bool
    
    init(plain: Bool = false, compact: Bool = false, @ViewBuilder content: () -> Content) {
        self.content = content()
        self.plain = plain
        self.compact = compact
    }
    
    var body: some View {
        if plain {
            self.plainBody
        }
        else {
            self.normalBody
        }
    }
    
    @ViewBuilder
    var normalBody: some View {
        Form {
            Group {
                content
            }
            .listRowBackground(theme.background)
            
            .modifier {
                if compact {
                    $0.listRowInsets(EdgeInsets(top: 4, leading: 14, bottom: 4, trailing: 12))
                } else if #available(iOS 26.0, *), IS_CATALYST {
                    $0.listRowBackground(theme.background)
                      .listRowInsets(.init(top: 10, leading: 20, bottom: 8, trailing: 10))
                }
                else {
                    $0
                }
            }
        }
        .transformEnvironment(\.defaultMinListRowHeight) { height in
            if compact { height = 32 }
        }
        .scrollContentBackgroundHidden()
        .background(theme.listBackground)
        .modifier {
            if #available(iOS 17.0, *), compact {
                $0.listSectionSpacing(.compact)
            } else if #available(iOS 26.0, *), IS_CATALYST {
                $0.listSectionSpacing(.compact)
            }
            else {
                $0
            }
        }
    }
    
    @ViewBuilder
    var plainBody: some View {
        Form {
            Group {
                content
            }
            .foregroundColor(theme.accent)
            .listRowBackground(theme.background)
            .listRowInsets(EdgeInsets())
            .listSectionSeparator(.hidden)
            .listRowSeparator(.hidden)
        }
        .scrollContentBackgroundHidden()
        .background(theme.listBackground)
        .listRowInsets(EdgeInsets())
        .listStyle(.plain)
    }
}
