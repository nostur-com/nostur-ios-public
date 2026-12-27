//
//  NRContentMarkdownRenderer.swift
//  Nostur
//
//  Created by Fabian Lachman on 22/06/2023.
//

import SwiftUI
import MarkdownUI
import NukeUI

// Same as NRContentTextRenderer, but with Markdown instead of AttributedString
struct NRContentMarkdownRenderer: View {
    @Environment(\.theme) private var theme
    @ObservedObject private var settings: SettingsStore = .shared
    public let markdownContentWithPs: MarkdownContentWithPs
    public let fullWidth = false
    public var maxWidth: CGFloat
    var isArticleDetail = false
    var lazySections = false
    @State private var update: MarkdownContentWithPs? = nil
    
    private var articleFontSize: CGFloat {
        22 * settings.textSizeScale
    }
    
    var body: some View {
        let current = update ?? markdownContentWithPs
        Group {
            if isArticleDetail, lazySections, let source = current.sectionSource {
                ArticleMarkdownSections(source: source, original: current.output, render: styledMarkdown)
                    .id(current.id)
            } else {
                styledMarkdown(current.output)
            }
        }
            .onReceive(
                ViewUpdates.shared.profileUpdates
                    .receive(on: DispatchQueue.main)
                    .filter { profileUpdate in
                        guard !markdownContentWithPs.input.isEmpty else { return false }
                        guard !markdownContentWithPs.pTags.isEmpty else { return false }
                        return self.markdownContentWithPs.pTags.contains(profileUpdate.pubkey)
                    }
//                    .debounce(for: .seconds(0.05), scheduler: RunLoop.main)
            ) { _ in
                bg().perform {
                    guard let event = markdownContentWithPs.event else { return }
                    let reparsed = NRTextParser.shared.parseMD(event, text: markdownContentWithPs.input)
                    DispatchQueue.main.async {
                        if (self.update ?? self.markdownContentWithPs).output != reparsed.output {
#if DEBUG
        L.og.debug("🍋🍋 Markdown.Reparsed() \(reparsed.input) ----> \(reparsed.output.renderPlainText())")
#endif
                            self.update = reparsed
                        }
                    }
                }
            }
    }

    private func styledMarkdown(_ content: MarkdownContent) -> some View {
        Markdown(content)
            .textSelection(.enabled)
            .markdownBlockStyle(\.table) { configuration in
              configuration.label
                .hScroll(maxWidth: maxWidth)
            }
            .markdownTextStyle() {
                FontFamily(.custom("Charter"))
                ForegroundColor(Color.primary)
                BackgroundColor(Color(.secondarySystemBackground))
                FontSize(articleFontSize)
            }
            .markdownTextStyle(\.link) {
                ForegroundColor(theme.accent)
            }
            .markdownImageProvider(NukeImageProvider(maxWidth: maxWidth, isArticleDetail: isArticleDetail))
            .markdownInlineImageProvider(.nukeImage(maxWidth: maxWidth))
            .frame(maxWidth: .infinity, alignment: .leading)
//            .padding(.horizontal, 20)
    }
}


struct NukeImageProvider: ImageProvider {
    let maxWidth: CGFloat
    
    var isArticleDetail = false
    
    func makeImage(url: URL?) -> some View {
        if let url = url {
            MediaContentView(
                galleryItem: GalleryItem(url: url),
                availableWidth: isArticleDetail ? maxWidth + 2 * ArticleDetailLayout.inset : maxWidth,
                placeholderAspect: 2/1,
                contentMode: .fit,
                resizeToDecodedAspect: isArticleDetail,
                upscale: true,
                autoload: true
            )
            .padding(.horizontal, -ArticleDetailLayout.inset)
        }
        else {
            EmptyView()
        }
    }
}

extension ImageProvider where Self == NukeImageProvider {
    static func nukeImage(maxWidth: CGFloat) -> Self {
        .init(maxWidth: maxWidth)
    }
}

class NukeInlineImageProvider: InlineImageProvider {
    let maxWidth: CGFloat
    
    init(maxWidth: CGFloat) {
        self.maxWidth = maxWidth
    }
    
    func image(with url: URL, label: String) async throws -> Image {
        let imageRequest = makeImageRequest(url, label: "NukeInlineImageProvider")
        
        let task = ImageProcessing.shared.content.imageTask(with: imageRequest)
        
        let response = try await task.response
        
        return Image(uiImage: response.image)
    }
}

extension InlineImageProvider where Self == NukeInlineImageProvider {
    static func nukeImage(maxWidth: CGFloat) -> Self {
        .init(maxWidth: maxWidth)
    }
}


struct NoImageProvider: ImageProvider {
  func makeImage(url: URL?) -> some View {
      EmptyView()
  }
}

extension ImageProvider where Self == NoImageProvider {
  static var noImage: Self {
    .init()
  }
}

class NoInlineImageProvider: InlineImageProvider {
    func image(with url: URL, label: String) async throws -> Image {
        return Image(systemName: "photo")
    }
}

extension InlineImageProvider where Self == NoInlineImageProvider {
  static var noImage: Self {
    .init()
  }
}

