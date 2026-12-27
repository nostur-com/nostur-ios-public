//
//  NRContentElementBuilder.swift
//  Nostur
//
//  Created by Fabian Lachman on 12/05/2023.
//

import Foundation
import SwiftUI
import NostrEssentials

typealias FastTag = (String, String, String?, String?, String?, String?, String?, String?, String?, String?)

class NRContentElementBuilder {
    
    private init() { }
    static let shared = NRContentElementBuilder()
    let context = bg()
    
    func buildElements(input: String, fastTags: [FastTag], event: Event? = nil, primaryColor: Color? = nil, previewImages: [PostedImageMeta] = [], previewVideos: [PostedVideoMeta] = [], isPreviewContext: Bool = false) -> ([ContentElement], [URL], [GalleryItem]) {
#if DEBUG
            if Thread.isMainThread && ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PREVIEWS"] != "1" {
                L.og.info("☠️☠️☠️☠️ renderElements on MAIN thread....")
            }
#endif
        
        let range = NSRange(location: 0, length: input.utf16.count)
        
        var result: [ContentElement] = []
        var linkPreviewUrls: [URL] = []
        var galleryItems: [GalleryItem] = []
        var imageCounts: [String: Int] = [:]
        func appendImage(_ image: GalleryItem) {
            let item = image.numberedOccurrence(using: &imageCounts)
            result.append(.image(item))
            galleryItems.append(item)
        }

        var lastMatchEnd = 0
        
        (isPreviewContext ? Self.previewRegex : Self.regex).enumerateMatches(in: input, options: [], range: range) { match, _, _ in
            if let match = match {
                let matchRange = match.range
                let nonMatchRange = NSRange(location: lastMatchEnd, length: matchRange.location - lastMatchEnd)
                let nonMatch = textAfterExtractedMedia(
                    (input as NSString).substring(with: nonMatchRange),
                    elements: result
                )
                let matchString = (input as NSString).substring(with: matchRange)
                let parsedURL = URL(string: matchString)
                let pathExtension = parsedURL?.pathExtension.lowercased() ?? ""
                
                if !nonMatch.isEmpty {
                    result.append(ContentElement.text(NRTextParser.shared.parseText(fastTags: fastTags, event: event, text:nonMatch, primaryColor: primaryColor)))
                }
                
                // Use the final extension, not a suffix earlier in the filename
                // or query (for example, an MP4 named .gif.mp4).
                if matchString.hasPrefix("blossom:") {
                    if BlossomURI(matchString) != nil, let url = parsedURL {
                        appendImage(GalleryItem(url: url, pubkey: event?.pubkey, eventId: event?.id))
                    } else {
                        result.append(.text(NRTextParser.shared.parseText(fastTags: fastTags, event: event, text: matchString, primaryColor: primaryColor)))
                    }
                }
                else if Self.imageFileExtensions.contains(pathExtension) {
                    if let url = parsedURL {
                        let iMeta: iMetaInfo? = findImeta(fastTags, url: matchString)
                        appendImage(GalleryItem(url: url, pubkey: event?.pubkey, eventId: event?.id, dimensions: iMeta?.size, blurhash: iMeta?.blurHash, encryptedFile: iMeta?.encryptedFile, fallbackURLs: iMeta?.fallbackURLs ?? [], thumbnail: iMeta?.thumbnail))
                    }
                    else {
                        result.append(ContentElement.text(NRTextParser.shared.parseText(fastTags: fastTags, event: event, text:matchString, primaryColor: primaryColor)))
                    }
                }
                else if Self.videoFileExtensions.contains(pathExtension) {
                    if let url = parsedURL {
                        let iMeta: iMetaInfo? = findImeta(fastTags, url: matchString)
                        result.append(ContentElement.video(MediaContent(url: url, dimensions: iMeta?.size, blurHash: iMeta?.blurHash, encryptedFile: iMeta?.encryptedFile)))
                    }
                    else {
                        result.append(ContentElement.text(NRTextParser.shared.parseText(fastTags: fastTags, event: event, text:matchString, primaryColor: primaryColor)))
                    }
                }
                else if matchString.hasRegexMatch(Self.otherUrlsPattern) {
                    if let url = parsedURL {
                        let iMeta = findImeta(fastTags, url: matchString)
                        if iMeta?.mimeType?.hasPrefix("image/") == true {
                            appendImage(GalleryItem(url: url, pubkey: event?.pubkey, eventId: event?.id, dimensions: iMeta?.size, blurhash: iMeta?.blurHash, encryptedFile: iMeta?.encryptedFile, fallbackURLs: iMeta?.fallbackURLs ?? [], thumbnail: iMeta?.thumbnail))
                        }
                        else if iMeta?.mimeType?.hasPrefix("video/") == true {
                            result.append(ContentElement.video(MediaContent(url: url, dimensions: iMeta?.size, blurHash: iMeta?.blurHash, encryptedFile: iMeta?.encryptedFile)))
                        }
                        else {
                            result.append(ContentElement.linkPreview(url))
                            linkPreviewUrls.append(url)
                        }
                    }
                    else {
                        result.append(ContentElement.text(NRTextParser.shared.parseText(fastTags: fastTags, event: event, text:matchString, primaryColor: primaryColor)))
                    }
                }
                else if matchString.hasRegexMatch(Self.npubPattern) {
                    let match = matchString.replacingOccurrences(of: "\n", with: "")
                                            .replacingOccurrences(of: "@", with: "")
                    result.append(ContentElement.npub1(match))
                }
                else if matchString.hasRegexMatch(isPreviewContext ? Self.previewNotePattern : Self.notePattern) {
                    let match = matchString.replacingOccurrences(of: "nostr:", with: "")
                                            .replacingOccurrences(of: "@", with: "")
                    result.append(ContentElement.note1(match))
                }
                else if let value = matchString.firstCapture(Self.previewImagePlaceholder) {
                    if let index = Int(value), let preview = previewImages[safe: index] {
                        result.append(ContentElement.postPreviewImage(preview))
                    }
                }
                else if let value = matchString.firstCapture(Self.previewVideoPlaceholder) {
                    if let index = Int(value), let preview = previewVideos[safe: index] {
                        result.append(ContentElement.postPreviewVideo(preview))
                    }
                }
                else if let code = matchString.firstCapture(Self.codePattern) {
                    result.append(ContentElement.code(code))
                }
                else if matchString.hasRegexMatch(isPreviewContext ? Self.previewNeventPattern : Self.neventPattern) {
                    do {
                        let match = matchString.replacingOccurrences(of: "nostr:", with: "")
                                                .replacingOccurrences(of: "@", with: "")
                        let identifier = try ShareableIdentifier(match)
                        result.append(ContentElement.nevent1(identifier))
                        
                    }
                    catch {
                        L.og.notice("problem decoding nevent in event.id: \(event?.id ?? "?") - \(matchString)")
                        result.append(ContentElement.text(NRTextParser.shared.parseText(fastTags: fastTags, event: event, text:matchString, primaryColor: primaryColor)))
                    }
                }
                else if matchString.hasRegexMatch(isPreviewContext ? Self.previewNaddrPattern : Self.naddrPattern) {
                    do {
                        let match = matchString.replacingOccurrences(of: "nostr:", with: "")
                                                .replacingOccurrences(of: "@", with: "")
                        let identifier = try ShareableIdentifier(match)
                        result.append(ContentElement.naddr1(identifier))
                        
                    }
                    catch {
                        L.og.notice("problem decoding naddr in event.id: \(event?.id ?? "?") - \(matchString)")
                        result.append(ContentElement.text(NRTextParser.shared.parseText(fastTags: fastTags, event: event, text:matchString, primaryColor: primaryColor)))
                    }
                }
                else if matchString.hasRegexMatch(Self.nprofilePattern) {
                    do {
                        let match = matchString.replacingOccurrences(of: "\n", with: "")
                                                .replacingOccurrences(of: "@", with: "")
                        let identifier = try ShareableIdentifier(match)
                        result.append(ContentElement.nprofile1(identifier))
                    }
                    catch {
                        L.og.notice("problem decoding nevent in profile.pubkey: \(event?.id ?? "?") - \(matchString)")
                        result.append(ContentElement.text(NRTextParser.shared.parseText(fastTags: fastTags, event: event, text:matchString, primaryColor: primaryColor)))
                    }
                }
                else if matchString.hasRegexMatch(Self.lightningInvoicePattern) {
                    result.append(ContentElement.lnbc(matchString))
                }
                else if matchString.hasRegexMatch(Self.cashuTokenPattern) {
                    result.append(ContentElement.cashu(matchString))
                }
                else {
                    result.append(ContentElement.text(NRTextParser.shared.parseText(fastTags: fastTags, event: event, text:matchString, primaryColor: primaryColor)))
                }
                
                lastMatchEnd = matchRange.location + matchRange.length
            }
        }
        
        let nonMatchRange = NSRange(location: lastMatchEnd, length: input.utf16.count - lastMatchEnd)
        let nonMatch = textAfterExtractedMedia(
            (input as NSString).substring(with: nonMatchRange),
            elements: result
        )
        
        if !nonMatch.isEmpty {
            result.append(ContentElement.text(NRTextParser.shared.parseText(fastTags: fastTags, event: event, text:nonMatch, primaryColor: primaryColor)))
        }
        
        // for kind:20 image urls are not in text but only as imeta:
        if galleryItems.isEmpty {
            galleryItems = fastTags
                .compactMap { galleryItemFromIMetaFastTag($0, pubkey: event?.pubkey, eventId: event?.id) }
                .map { $0.numberedOccurrence(using: &imageCounts) }
        }
        
        return (result, linkPreviewUrls, galleryItems)
    }
    
    // Same as buildElements(), but with a image/video/other url matching removed
    // and uses .parseMD instead of .parseText
    func buildArticleElements(_ event: Event) -> ([ContentElement], [URL], [GalleryItem]) {
        if Thread.isMainThread && ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PREVIEWS"] != "1" {
            L.og.info("☠️☠️☠️☠️ buildArticleElements on MAIN thread....")
        }
        let input = event.noteTextPrepared
        
        let range = NSRange(location: 0, length: input.utf16.count)
        
        var result: [ContentElement] = []
        var lastMatchEnd = 0
        Self.articleRegex.enumerateMatches(in: input, options: [], range: range) { match, _, _ in
            if let match = match {
                let matchRange = match.range
                let nonMatchRange = NSRange(location: lastMatchEnd, length: matchRange.location - lastMatchEnd)
                let nonMatch = (input as NSString).substring(with: nonMatchRange)
                let matchString = (input as NSString).substring(with: matchRange)
                
                result.append(ContentElement.md(NRTextParser.shared.parseMD(event, text:nonMatch)))
                
                if matchString.hasRegexMatch(Self.npubPattern) {
                    let match = matchString.replacingOccurrences(of: "\n", with: "")
                                            .replacingOccurrences(of: "@", with: "")
                    result.append(ContentElement.npub1(match))
                }
                else if matchString.hasRegexMatch(Self.notePattern) {
                    let match = matchString.replacingOccurrences(of: "nostr:", with: "")
                                            .replacingOccurrences(of: "@", with: "")
                    result.append(ContentElement.note1(match))
                }
                else if matchString.hasRegexMatch(Self.neventPattern) {
                    do {
                        let match = matchString.replacingOccurrences(of: "nostr:", with: "")
                                                .replacingOccurrences(of: "@", with: "")
                        let identifier = try ShareableIdentifier(match)
                        result.append(ContentElement.nevent1(identifier))
                        
                    }
                    catch {
                        L.og.notice("problem decoding nevent in event.id: \(event.id) - \(matchString)")
                        result.append(ContentElement.md(NRTextParser.shared.parseMD(event, text:matchString)))
                    }
                }
                else if matchString.hasRegexMatch(Self.naddrPattern) {
                    do {
                        let match = matchString.replacingOccurrences(of: "nostr:", with: "")
                                                .replacingOccurrences(of: "@", with: "")
                        let identifier = try ShareableIdentifier(match)
                        result.append(ContentElement.naddr1(identifier))
                        
                    }
                    catch {
                        L.og.notice("problem decoding naddr in event.id: \(event.id) - \(matchString)")
                        result.append(ContentElement.md(NRTextParser.shared.parseMD(event, text:matchString)))
                    }
                }
                else if matchString.hasRegexMatch(Self.nprofilePattern) {
                    do {
                        let match = matchString.replacingOccurrences(of: "\n", with: "")
                                                .replacingOccurrences(of: "@", with: "")
                        let identifier = try ShareableIdentifier(match)
                        result.append(ContentElement.nprofile1(identifier))
                    }
                    catch {
                        L.og.notice("problem decoding nevent in profile.pubkey: \(event.id) - \(matchString)")
                        result.append(ContentElement.md(NRTextParser.shared.parseMD(event, text:matchString)))
                    }
                }
                else if matchString.hasRegexMatch(Self.lightningInvoicePattern) {
                    result.append(ContentElement.lnbc(matchString))
                }
                else if matchString.hasRegexMatch(Self.cashuTokenPattern) {
                    result.append(ContentElement.cashu(matchString))
                }
                else if let code = matchString.firstCapture(Self.codePattern) {
                    result.append(ContentElement.code(code))
                }
                else {
                    result.append(ContentElement.md(NRTextParser.shared.parseMD(event, text:matchString)))
                }
                
                lastMatchEnd = matchRange.location + matchRange.length
            }
        }
        
        let nonMatchRange = NSRange(location: lastMatchEnd, length: input.utf16.count - lastMatchEnd)
        let nonMatch = (input as NSString).substring(with: nonMatchRange)
        
        result.append(ContentElement.md(NRTextParser.shared.parseMD(event, text:nonMatch)))
        return (result, [], [])
    }
    
    
    static let imageUrlPattern = ###"(?i)https?:\/\/\S+?\.(?:png#?|jpe?g#?|heic#?|gif#?|webp#?|avif#?)(\??\S+){0,1}\b"###
    static let previewImagePlaceholder = ###"--@!\^@(\d+)@\^!@--"###
    private static let imageFileExtensions: Set<String> = ["png", "jpg", "jpeg", "heic", "gif", "webp", "avif"]
    private static let videoFileExtensions: Set<String> = ["mp4", "mov", "m3u8", "m4v", "mp3", "m4a"]
    static let previewVideoPlaceholder = ###"-V-@!\^@(\d+)@\^!@-V-"###
    static let videoUrlPattern = ###"(?i)https?:\/\/\S+?\.(?:mp4#?|mov#?|m3u8#?|m4v#?|mp3#?|m4a#?)(\??\S+){0,1}\b"###
    static let lightningInvoicePattern = ###"(?i)\blnbc(?:[0-9]+[munp]?)?1[023456789ac-hj-np-z]{20,}\b"###
    static let cashuTokenPattern = ###"(?:cashu:)?(cashu[AB][A-Za-z0-9_-]*)"###
    
    // In preview, don't render without "nostr:" to discourage wrong creation
    static let previewNotePattern = ###"(nostr:|@)(note1[023456789acdefghjklmnpqrstuvwxyz]{58})"###
    static let previewNeventPattern = ###"(nostr:|@)(nevent1[023456789acdefghjklmnpqrstuvwxyz]+)\b"###
    static let previewNaddrPattern = ###"(nostr:|@)(naddr1[023456789acdefghjklmnpqrstuvwxyz]+)\b"###
    
    // Try to render everything, including wrong
    static let notePattern = ###"(nostr:|@?)(?<!/)(note1[023456789acdefghjklmnpqrstuvwxyz]{58})"###
    static let neventPattern = ###"(nostr:|@?)(?<!/)(nevent1[023456789acdefghjklmnpqrstuvwxyz]+)\b"###
    static let naddrPattern = ###"(nostr:|@?)(?<!/)(naddr1[023456789acdefghjklmnpqrstuvwxyz]+)\b"###
    static let codePattern = ###"```([\s\S]*?)```"###
    
    // These become cards so
    // no nostr: here, because we do that in TextParser (inline)
    // only if there is a newline before, else we also do that in TextParser (inline)
    static let nprofilePattern = ###"(?:\n@?)(?<!/)(nprofile1[023456789acdefghjklmnpqrstuvwxyz]+)\b"###
    static let npubPattern = ###"(?:\n@?)(?<!/)(npub1[023456789acdefghjklmnpqrstuvwxyz]{58})"### // no nostr: here, because we do that in TextParser
    
    static let otherUrlsPattern = ###"(?i)https?:\/\/(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}(?::\d{1,5})?(?:\/[\S]*)?(?<![\.,:;!?])"###
    
    // For kind 1 or similar text notes
    static let pattern = "\(BlossomURI.pattern)|\(previewImagePlaceholder)|\(previewVideoPlaceholder)|\(imageUrlPattern)|\(lightningInvoicePattern)|\(cashuTokenPattern)|\(npubPattern)|\(notePattern)|\(nprofilePattern)|\(neventPattern)|\(naddrPattern)|\(videoUrlPattern)|\(otherUrlsPattern)|\(codePattern)"
    static let regex = try! NSRegularExpression(pattern: pattern)
    
    static let previewPattern = "\(BlossomURI.pattern)|\(previewImagePlaceholder)|\(previewVideoPlaceholder)|\(imageUrlPattern)|\(lightningInvoicePattern)|\(cashuTokenPattern)|\(npubPattern)|\(previewNotePattern)|\(nprofilePattern)|\(previewNeventPattern)|\(previewNaddrPattern)|\(videoUrlPattern)|\(otherUrlsPattern)|\(codePattern)"
    static let previewRegex = try! NSRegularExpression(pattern: previewPattern)
    
    // For long form articles (kind 30023), no image urls, video urls, other urls, as these are handled by markdown
    static let articlePattern = "\(previewImagePlaceholder)|\(previewVideoPlaceholder)|\(lightningInvoicePattern)|\(cashuTokenPattern)|\(npubPattern)|\(notePattern)|\(nprofilePattern)|\(neventPattern)|\(naddrPattern)|\(codePattern)"
    static let articleRegex = try! NSRegularExpression(pattern: articlePattern)
}

public typealias Ptag = String

// NOTE: When adding types, update ContentRenderer AND DMContentRenderer
enum ContentElement: Hashable, Identifiable {
    var id: Self { self }
    case code(String) // dont parse anything here
    case text(AttributedStringWithPs) // text notes
    case md(MarkdownContentWithPs) // long form articles
    case npub1(String)
    case note1(String)
    case noteHex(String)
    case lnbc(String)
    case cashu(String)
    case link(String, URL)
    case image(GalleryItem)
    /// Adaptive grid for rows containing 2+ consecutive images (not used in detail).
    case imageGrid([GalleryItem])
    case video(MediaContent)
    case linkPreview(URL, id: UUID = UUID())
    case postPreviewImage(PostedImageMeta)
    case postPreviewVideo(PostedVideoMeta)
    case nevent1(ShareableIdentifier)
    case nprofile1(ShareableIdentifier)
    case nrPost(NRPost) // embedded post, already processed for rendering
    case naddr1(ShareableIdentifier)
}

/// Media URLs, link previews, and their surrounding text are rendered as separate elements.
/// Whitespace immediately after an extracted URL only separated the URL from the
/// following content and should not become leading whitespace in the text view.
private func textAfterExtractedMedia(_ text: String, elements: [ContentElement]) -> String {
    guard let previousElement = elements.last else { return text }

    switch previousElement {
    case .image, .video, .postPreviewImage, .postPreviewVideo, .linkPreview:
        return String(text.drop(while: { $0.isWhitespace }))
    default:
        return text
    }
}

// MARK: - Image grid (Kind1 note rows)

/// True when text is empty or only whitespace/newlines (can sit between image URLs).
private func isWhitespaceOnlyText(_ element: ContentElement) -> Bool {
    guard case .text(let attributed) = element else { return false }
    return attributed.input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
}

/// Collapse every uninterrupted group of 2+ images into an `.imageGrid`.
/// Whitespace-only text between image URLs is ignored. Used for note rows only
/// (not detail), and safe to call when some groups are already collapsed.
func collapseImageGrids(_ elements: [ContentElement]) -> [ContentElement] {
    var result: [ContentElement] = []
    var index = elements.startIndex

    while index < elements.endIndex {
        guard case .image = elements[index] else {
            result.append(elements[index])
            index = elements.index(after: index)
            continue
        }

        var images: [GalleryItem] = []
        var cursor = index

        imageRun: while cursor < elements.endIndex {
            switch elements[cursor] {
            case .image(let item):
                images.append(item)
                cursor = elements.index(after: cursor)
            default:
                guard isWhitespaceOnlyText(elements[cursor]) else {
                    break imageRun
                }
                var nextIndex = elements.index(after: cursor)
                while nextIndex < elements.endIndex,
                      isWhitespaceOnlyText(elements[nextIndex]) {
                    nextIndex = elements.index(after: nextIndex)
                }
                guard nextIndex < elements.endIndex,
                      case .image = elements[nextIndex] else {
                    break imageRun
                }
                cursor = nextIndex
            }
        }

        if images.count >= 2 {
            while let last = result.last, isWhitespaceOnlyText(last) {
                result.removeLast()
            }
            result.append(.imageGrid(images))

            var nextIndex = cursor
            while nextIndex < elements.endIndex, isWhitespaceOnlyText(elements[nextIndex]) {
                nextIndex = elements.index(after: nextIndex)
            }
            index = nextIndex
        }
        else {
            result.append(elements[index])
            index = elements.index(after: index)
        }
    }

    return result
}

import MarkdownUI

// For text notes
struct MediaContent: Hashable {
    let id = UUID()
    func hash(into hasher: inout Hasher) {
        return hasher.combine(id)
    }
    var url: URL
    var dimensions: CGSize?
    var blurHash: String?
    var encryptedFile: FileMessageInfo?
    
    var aspect: CGFloat {
        if let dimensions {
            return dimensions.height / dimensions.width
        } else {
            return 1
        }
    }
}

// For text notes
struct AttributedStringWithPs: Hashable {
    let id = UUID()
    func hash(into hasher: inout Hasher) {
        return hasher.combine(id)
    }
    
    var input: String
    var nxOutput: AttributedString? // Render faster with Text() but doesn't support hashtag icons
    var output: NSAttributedString? // For selectable text, but slow because .makeUITextView only use when needed (hashtags or selectable text)
    var pTags: [Ptag]
    var missingPs: Set<String> = [] 
    weak var event: Event?
}

// For long form articles
struct MarkdownContentWithPs: Hashable {
    let id = UUID()
    func hash(into hasher: inout Hasher) {
        return hasher.combine(id)
    }
    
    var input: String
    var output: MarkdownContent
    var sectionSource: String? = nil
    var pTags: [Ptag]
    weak var event: Event?
}

// Helper function to extract all values from a FastTag
private func getTagValues(_ tag: FastTag) -> [String?] {
    return [tag.1, tag.2, tag.3, tag.4, tag.5, tag.6, tag.7, tag.8, tag.9]
}

struct iMetaInfo: Sendable {
    var thumbnail: URL? = nil
    var size: CGSize?
    var blurHash: String?
    var mimeType: String? = nil
    var encryptedFile: FileMessageInfo? = nil
    var fallbackURLs: [URL] = []
    var hash: String? = nil
    var fileSize: Int? = nil
    
    var aspect: CGFloat? {
        if let size {
            return size.width / size.height
        } else {
            return nil
        }
    }
    
    var duration: Int?
    var waveform: [Int]?
}

func findImeta(_ fastTags: [FastTag], url:String) -> iMetaInfo? {
    // DIP-01
    // Find any tag that is 'imeta' and has matching 'url'
    let imetaTag: FastTag? = fastTags.first(where: { tag in
        guard tag.0 == "imeta" else { return false }
        
        // Check each value in the tag for a URL match
        return getTagValues(tag).contains { value in
            guard let value = value else { return false }
            let parts = value.split(separator: " ", maxSplits: 1)
            return parts.count == 2 && String(parts[0]) == "url" && String(parts[1]) == url
        }
    })
    
    
    if let imetaTag {
        return iMetaFromFastTag(imetaTag)
    }
    
    // NIP-54
    if let imeta = findImetaFromUrl(url) { return imeta }
    
    return nil
}

// Never substitute an original or a third-party host for a missing preview.
func feedThumbnail(_ tag: FastTag) -> URL? {
    guard tag.0 == "imeta", let original = imageUrlFromIMetaFastTag(tag),
          original.scheme == "https", let host = original.host, !host.isEmpty,
          ["jpg", "jpeg", "png", "webp", "heic", "avif"].contains(original.pathExtension.lowercased()) else { return nil }
    let fields = getTagValues(tag).compactMap { $0 }
    guard !fields.contains(where: { $0.hasPrefix("decryption-") || $0.lowercased() == "m image/gif" }),
          let value = fields.first(where: { $0.hasPrefix("thumb ") }),
          let url = URL(string: String(value.dropFirst(6))),
          url.scheme == "https", url.host == host, url.port == original.port, url.user == nil, url.password == nil,
          url.path != original.path, ["jpg", "jpeg", "png", "webp"].contains(url.pathExtension.lowercased())
    else { return nil }
    return url
}

func iMetaFromFastTag(_ fastTag: FastTag) -> iMetaInfo? {
    var size: CGSize?
    var blurHash: String?
    var mimeType: String?
    var url: String?
    var decryptionKey: Data?
    var decryptionNonce: Data?
    var originalHash: String?
    var encryptedHash: String?
    var fileSize: Int?
    var fallbackURLs: [URL] = []

    for value in getTagValues(fastTag) {
        guard let value = value else { continue }
        let parts = value.split(separator: " ", maxSplits: 1)
        guard parts.count == 2 else { continue }

        if parts[0] == "url" {
            url = String(parts[1])
        }
        else if parts[0] == "fallback",
                let fallback = URL(string: String(parts[1])),
                ["https", "http"].contains(fallback.scheme?.lowercased() ?? ""),
                let host = fallback.host, !host.isEmpty,
                !fallbackURLs.contains(fallback) {
            fallbackURLs.append(fallback)
        }
        else if parts[0] == "dim" {
            let dim = parts[1].split(separator: "x", maxSplits: 1)
            if dim.count == 2,
               let width = Double(dim[0]), let height = Double(dim[1]),
               width.isFinite, height.isFinite, width > 0, height > 0 {
                size = CGSize(width: width, height: height)
            }
        }
        else if parts[0] == "blurhash" {
            blurHash = String(parts[1])
        }
        else if parts[0] == "m" {
            mimeType = String(parts[1]).lowercased()
        }
        else if parts[0] == "decryption-key" {
            decryptionKey = Data(hexOrBase64: String(parts[1]))
        }
        else if parts[0] == "decryption-nonce" {
            decryptionNonce = Data(hexOrBase64: String(parts[1]))
        }
        else if parts[0] == "ox" {
            originalHash = String(parts[1])
        }
        else if parts[0] == "x" || parts[0] == "sha256" {
            encryptedHash = String(parts[1])
        }
        else if parts[0] == "size" {
            fileSize = Int(parts[1])
        }
    }

    let encryptedFile: FileMessageInfo? = if let url, let mimeType,
                                             let decryptionKey, decryptionKey.count == 32,
                                             let decryptionNonce, decryptionNonce.count == 12 || decryptionNonce.count == 16 {
        FileMessageInfo(
            url: url,
            mimeType: mimeType,
            encryptionAlgorithm: "aes-gcm",
            decryptionKey: decryptionKey,
            decryptionNonce: decryptionNonce,
            encryptedHash: encryptedHash,
            originalHash: originalHash,
            fileSize: fileSize,
            dimensions: size.map { "\(Int($0.width))x\(Int($0.height))" },
            blurhash: blurHash
        )
    }
    else {
        nil
    }
    
    let thumbnail = feedThumbnail(fastTag)
    if thumbnail != nil || blurHash != nil || size != nil || mimeType != nil || encryptedFile != nil || !fallbackURLs.isEmpty {
        return iMetaInfo(thumbnail: thumbnail, size: size, blurHash: blurHash, mimeType: mimeType, encryptedFile: encryptedFile, fallbackURLs: fallbackURLs, hash: encryptedHash, fileSize: fileSize)
    }
    
    return nil
}


// NIP-54
func findImetaFromUrl(_ url: String) -> iMetaInfo? {
    // Dimensions are the only URL metadata consumed here.
    guard url.contains("dim=") else { return nil }
    let splits = url.split(separator: "#", maxSplits: 1)
    guard let metaParams = splits.last else { return nil }
    let metaSplits = metaParams.split(separator: "&")
//    var dim:CGSize?
//    var m:String? // Disabled for now
//    var x:String? // Disabled for now
    for meta in metaSplits {
        if String(meta).prefix(4) == "dim=" {
            let dims = String(String(meta).dropFirst(4)).split(separator: "x").compactMap { Double($0) }
            guard dims.count == 2 else { continue }
            return iMetaInfo(size: CGSize(width: dims[0], height: dims[1]))
        }
        // Disabled for now:
//        else if String(meta).prefix(2) == "x=" {
//            x = String(String(meta).dropFirst(2))
//        }
//        else if String(meta).prefix(2) == "m=" {
//            m = String(meta).dropFirst(2).removingPercentEncoding
//        }
    }
    return nil
//    return ...
}

func imageUrlFromIMetaFastTag(_ tag: FastTag) -> URL? {
    guard tag.0 == "imeta" else { return nil }

    let mimeType = getTagValues(tag).compactMap { value -> String? in
        guard let value else { return nil }
        let parts = value.split(separator: " ", maxSplits: 1)
        guard parts.count == 2, parts[0] == "m" else { return nil }
        return String(parts[1]).lowercased()
    }.first

    // Keep supporting older image imeta tags without `m`, but respect an
    // explicitly declared non-image MIME type.
    guard mimeType == nil || mimeType?.hasPrefix("image/") == true else { return nil }
    
    for value in getTagValues(tag) {
        guard let value = value else { continue }
        let property = value.components(separatedBy: " ")
        if property.count >= 2 && property[0] == "url" {
            return URL(string: property[1])
        }
    }
    
    return nil
}


func galleryItemFromIMetaFastTag(_ tag: FastTag, pubkey: String? = nil, eventId: String? = nil) -> GalleryItem? {
    guard let url = imageUrlFromIMetaFastTag(tag) else { return nil }
    let iMeta: iMetaInfo? = iMetaFromFastTag(tag)
    return GalleryItem(url: url, pubkey: pubkey, eventId: eventId, dimensions: iMeta?.size, blurhash: iMeta?.blurHash, encryptedFile: iMeta?.encryptedFile, fallbackURLs: iMeta?.fallbackURLs ?? [], thumbnail: iMeta?.thumbnail)
}
