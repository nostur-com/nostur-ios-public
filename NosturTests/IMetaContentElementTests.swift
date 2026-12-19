import Foundation
import Testing
@testable import Nostur

struct IMetaContentElementTests {
    @Test func repeatedImageURLsKeepDistinctStableGridAndGalleryPositions() {
        let a = "https://example.com/a.jpg"
        let b = "https://example.com/b.jpg"
        let urls = [a, b, a, b]
        let tags: [FastTag] = urls.map {
            ("imeta", "url \($0)", "dim 3024x4032", nil, nil, nil, nil, nil, nil, nil)
        }
        let input = urls.joined(separator: "\n")
        let builder = NRContentElementBuilder.shared
        let (elements, _, gallery) = builder.buildElements(input: input, fastTags: tags)
        guard case .imageGrid(let grid) = filteredForPreview(elements).0.first else {
            Issue.record("Expected an image grid")
            return
        }
        #expect(grid.map { $0.url.absoluteString } == urls)
        #expect(Set(grid.map(\.id)).count == 4)
        #expect(grid.map { gallery.firstIndex(of: $0) } == [0, 1, 2, 3])
        let (_, _, rebuilt) = builder.buildElements(input: input, fastTags: tags)
        #expect(rebuilt == gallery)
        let (_, _, tagsOnly) = builder.buildElements(input: "", fastTags: tags)
        #expect(tagsOnly == gallery)
    }

    @Test func nip92FallbacksReachImageAndGallery() {
        let hash = "abe36d1c95c7782006b05623d133f2adea49f34fbbf71636e4a9f775b57bb0ec"
        let primary = "https://24242.io/\(hash).png"
        let fallback = "https://blossom.primal.net/\(hash).png"
        let tag: FastTag = ("imeta", "url \(primary)", "m image/png", "x \(hash)", "size 177655", "dim 1170x2532", "fallback \(fallback)", nil, nil, nil)
        let (elements, _, gallery) = NRContentElementBuilder.shared.buildElements(input: primary, fastTags: [tag])
        guard case .image(let image) = elements.first else {
            Issue.record("Expected image")
            return
        }
        #expect(image.fallbackURLs.map(\.absoluteString) == [fallback])
        #expect(gallery.first?.fallbackURLs == image.fallbackURLs)
        #expect(image.dimensions == CGSize(width: 1170, height: 2532))
        #expect(galleryItemFromIMetaFastTag(tag)?.fallbackURLs == image.fallbackURLs)
        #expect(findImeta([tag], url: "https://other.example/image.png") == nil)
    }

    @Test func fallbackOnlyMetadataPreservesRepeatedValidURLs() {
        let tag: FastTag = ("imeta", "url https://example.com/image.jpg", "fallback https://mirror.example/first", "fallback https://mirror.example/second?token=123", "fallback https://mirror.example/first", "fallback file:///tmp/image.jpg", "fallback relative.jpg", "fallback https:///", nil, nil)
        #expect(iMetaFromFastTag(tag)?.fallbackURLs.map(\.absoluteString) == [
            "https://mirror.example/first", "https://mirror.example/second?token=123"
        ])
    }

    @Test(arguments: ["2268.0x4032.0", "2268x4032"])
    func primalDimensionsReservePortraitHeight(dim: String) {
        let url = "https://blossom.primal.net/d16ab2ef0201236e96106696bf06d8a0bcbc1884f8628993a7a1ad9debac8005.jpg"
        let tag: FastTag = ("imeta", "url \(url)", "m jpeg", "dim \(dim)", nil, nil, nil, nil, nil, nil)
        let (elements, _, _) = NRContentElementBuilder.shared.buildElements(input: url, fastTags: [tag])
        guard case .image(let image) = elements.first else {
            Issue.record("Expected the Primal post's JPEG to render as an image")
            return
        }
        #expect(image.dimensions == CGSize(width: 2268, height: 4032))
        #expect(image.aspect == CGFloat(0.5625))
    }

    @Test(arguments: ["0x4032", "-2268x4032", "nanx4032", "infx4032", "2268x0"])
    func invalidDimensionsAreIgnored(dim: String) {
        let tag: FastTag = ("imeta", "url https://example.com/image.jpg", "dim \(dim)", nil, nil, nil, nil, nil, nil, nil)
        #expect(iMetaFromFastTag(tag)?.size == nil)
    }

    @Test func sentenceAfterLinkPreviewHasNoLeadingSpace() {
        let sentence = "now shows notes as open graph images when linked"
        for isPreviewContext in [false, true] {
            let (elements, _, _) = NRContentElementBuilder.shared.buildElements(
                input: "https://haloapp.fyi/ " + sentence,
                fastTags: [],
                isPreviewContext: isPreviewContext
            )
            #expect(elements.count == 2)
            guard case .linkPreview(let url, _) = elements.first,
                  case .text(let text) = elements.last else {
                Issue.record("Expected a URL preview followed by the sentence")
                return
            }
            #expect(url.absoluteString == "https://haloapp.fyi/")
            #expect(text.input == sentence)
            #expect(text.output?.string == sentence + " ")
            #expect(text.nxOutput.map { String($0.characters) } == sentence + " ")
        }
    }

    @Test(arguments: [
        "https://gifs.nostr.build/mp4/orig/304a45b9e7525b07af121dc30c84076d9107335eb1f061de5425fb8a389af151.gif.mp4",
        "https://cdn.example.com/animation.GIF.MP4?poster=preview.jpg",
        "https://cdn.example.com/folder.gif/clip.mp4"
    ])
    func finalVideoExtensionTakesPrecedenceOverImageSuffix(url: String) {
        for isPreviewContext in [false, true] {
            let (elements, linkPreviewURLs, galleryItems) = NRContentElementBuilder.shared.buildElements(
                input: "Test if this works\n\n\n\(url)",
                fastTags: [],
                isPreviewContext: isPreviewContext
            )
            guard case .video(let video) = elements.last else {
                Issue.record("Expected the complete MP4 URL to be rendered as a video")
                return
            }
            #expect(video.url.absoluteString == url)
            #expect(linkPreviewURLs.isEmpty)
            #expect(galleryItems.isEmpty)
        }
    }

    @Test(arguments: [
        "https://cdn.example.com/animation.mp4.gif",
        "https://cdn.example.com/animation.gif?download=clip.mp4",
        "https://cdn.example.com/photo.JPG#preview.mp4"
    ])
    func finalImageExtensionTakesPrecedenceOverVideoSuffix(url: String) {
        let (elements, linkPreviewURLs, galleryItems) = NRContentElementBuilder.shared.buildElements(input: url, fastTags: [])
        guard case .image(let image) = elements.first else {
            Issue.record("Expected the final image extension to determine the media type")
            return
        }
        #expect(image.url.absoluteString == url)
        #expect(linkPreviewURLs.isEmpty)
        #expect(galleryItems.map(\.url.absoluteString) == [url])
    }

    @Test func extensionlessImageURLUsesIMetaMimeType() {
        let url = "https://cdn.example.com/media/0123456789abcdef"
        let tag: FastTag = (
            "imeta",
            "url \(url)",
            "m image/jpeg",
            "dim 1200x800",
            nil, nil, nil, nil, nil, nil
        )

        let (elements, linkPreviewURLs, galleryItems) = NRContentElementBuilder.shared.buildElements(
            input: url,
            fastTags: [tag]
        )

        #expect(elements.count == 1)
        guard case .image(let image) = elements.first else {
            Issue.record("Expected the extensionless URL to be rendered as an image")
            return
        }
        #expect(image.url.absoluteString == url)
        #expect(image.dimensions == CGSize(width: 1200, height: 800))
        #expect(linkPreviewURLs.isEmpty)
        #expect(galleryItems.map(\.url.absoluteString) == [url])
    }

    @Test func extensionlessURLWithoutImageMimeTypeRemainsLinkPreview() {
        let url = "https://example.com/posts/0123456789abcdef"
        let tag: FastTag = (
            "imeta",
            "url \(url)",
            "m application/octet-stream",
            nil, nil, nil, nil, nil, nil, nil
        )

        let (elements, linkPreviewURLs, galleryItems) = NRContentElementBuilder.shared.buildElements(
            input: url,
            fastTags: [tag]
        )

        #expect(elements.count == 1)
        guard case .linkPreview(let parsedURL, _) = elements.first else {
            Issue.record("Expected a non-image URL to remain a link preview")
            return
        }
        #expect(parsedURL.absoluteString == url)
        #expect(linkPreviewURLs.map(\.absoluteString) == [url])
        #expect(galleryItems.isEmpty)
    }

    @Test func separatorWhitespaceAfterLeadingMediaIsNotRenderedAsText() {
        let urls = [
            "https://cdn.example.com/first.jpg",
            "https://cdn.example.com/second.jpg",
            "https://cdn.example.com/third.jpg",
            "https://cdn.example.com/fourth.jpg"
        ]
        let postText = "The off grid cabin we are building is all dried in."
        let input = urls.joined(separator: " ") + " " + postText

        let (elements, _, _) = NRContentElementBuilder.shared.buildElements(
            input: input,
            fastTags: []
        )

        #expect(elements.count == 5)
        for element in elements.prefix(4) {
            guard case .image = element else {
                Issue.record("Expected each leading media URL to be extracted as an image")
                return
            }
        }
        guard case .text(let text) = elements.last else {
            Issue.record("Expected text after the leading media")
            return
        }
        #expect(text.input == postText)
    }

    @Test func leadingWhitespaceInTextOnlyContentIsPreserved() {
        let input = " Intentionally indented text"

        let (elements, _, _) = NRContentElementBuilder.shared.buildElements(
            input: input,
            fastTags: []
        )

        guard case .text(let text) = elements.first else {
            Issue.record("Expected a text element")
            return
        }
        #expect(text.input == input)
    }
}

extension IMetaContentElementTests {
    @Test func mediaDimensionsInURLFragmentsStillApply() {
        let url = "https://example.com/image.jpg"
        #expect(findImetaFromUrl(url) == nil)
        #expect(findImetaFromUrl(url + "#x=abc&dim=1920x1080")?.size == CGSize(width: 1920, height: 1080))
        #expect(findImetaFromUrl(url + "#dim=invalid") == nil)
    }

    @Test func classificationPreservesCapturesAndPreviewRules() {
        let builder = NRContentElementBuilder.shared
        let code = "café 🦉\nlet count = 42"
        let note = "note1" + String(repeating: "q", count: 58)
        let npub = "npub1" + String(repeating: "q", count: 58)
        let inputs: [(String, ContentElement)] = [
            ("```" + code + "```", .code(code)),
            ("\n@" + npub, .npub1(npub)),
            ("nostr:" + note, .note1(note)),
            ("cashuAfixture", .cashu("cashuAfixture"))
        ]
        for (input, expected) in inputs {
            for preview in [false, true] {
                let (elements, _, _) = builder.buildElements(input: input, fastTags: [], isPreviewContext: preview)
                #expect(elements == [expected])
            }
        }
        let bare = builder.buildElements(input: note, fastTags: [])
        #expect(bare.0 == [.note1(note)])
        let preview = builder.buildElements(input: note, fastTags: [], isPreviewContext: true)
        #expect(!preview.0.contains(.note1(note)))
    }
}
