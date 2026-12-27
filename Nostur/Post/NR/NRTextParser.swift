//
//  NRTextBuilder.swift
//  Nostur
//
//  Created by Fabian Lachman on 12/05/2023.
//

import Foundation
import MarkdownUI
import SwiftUI

// Renders links for the text parts of post contents (in TEXT)
// Handles profile links
// Tag links
// Other links
// DOES NOT handle note links or image links, because those are embeds, handled by ContentRenderer
class NRTextParser { // TEXT things
    static let shared = NRTextParser()
    private let context = bg()
    
    private let paragraphStyle = NSMutableParagraphStyle()
    private var attributes: [NSAttributedString.Key: NSObject]
    private var lastColor = Themes.default.theme.primary
    private let emptyString = NSAttributedString(string: "")
    // Keep Markdown delimiters, entities, control characters, auto-links
    // (including www.example.com) and Nostr expansions on the full path.
    private static let markupOrReference = try! NSRegularExpression(
        pattern: ##"[\x00-\x09\x0B-\x1F*_~`\[\]<>\\&@:#|$^]|\.(?=\S)|naddr1"##
    )
    private let nxEmptyString = AttributedString("")
    
    private init() { 
        self.hashtagIcons = Self.prepareHashtagIcons()
        self.paragraphStyle.lineBreakMode = .byWordWrapping

        self.attributes = [
            .font: UIFont.nosturBody(),
            .foregroundColor: UIColor(lastColor),
            .paragraphStyle: paragraphStyle
        ]
    }
    
    /// Call after Mac text size (or Dynamic Type) changes so new parses use the updated font.
    func refreshFontsForTextSize() {
        attributes[.font] = UIFont.nosturBody()
        reloadHashtagIcons()
    }

    func parseText(fastTags: [FastTag], event: Event? = nil, text: String, primaryColor: Color? = nil) -> AttributedStringWithPs {
        
        if let primaryColor, primaryColor != lastColor { // need this before "\n" check or DM colors are broken
            self.lastColor = primaryColor
            self.attributes[.foregroundColor] = UIColor(primaryColor)
        }
        
        if text == "\n" || text == "" {
            return AttributedStringWithPs(input: text, nxOutput: nxEmptyString, pTags: [], event: event)
        }

        if Self.markupOrReference.firstMatch(in: text, range: NSRange(location: 0, length: text.utf16.count)) == nil {
            // Match the trailing tap target and newline handling used below.
            let plain = (text.hasSuffix("\n") ? String(text.dropLast()) : text) + " "
            return AttributedStringWithPs(
                input: text, nxOutput: AttributedString(plain),
                output: NSAttributedString(string: plain, attributes: attributes),
                pTags: [], event: event
            )
        }

        // Remove image links + Handle naddr1...
        // because they get rendered as embeds in PostDetail.
        // and NoteRow shows them in ImageViewer
        var newText = Self.replaceNaddrWithMarkdownLinks(
            in: self.removeImageLinks(
                text: text
            )
        )
        
        // Handle URLS
        newText = Self.replaceURLsWithMarkdownLinks(in: newText)

        // Handle #hashtags
        newText = Self.replaceHashtagsWithMarkdownLinks(in: newText)
        

        // NIP-08, handle #[0] #[1] etc
        let textWithPs = parseTagIndexedMentions(fastTags: fastTags, event: event, text: newText)

        // NIP-28 handle nostr:npub1, nostr:nprofile ...
        var newerTextWithPs = parseUserMentions(event: event, text: textWithPs.text)
        if newerTextWithPs.text.suffix(1) == "\n" {
            newerTextWithPs.text = String(newerTextWithPs.text.dropLast(1))
        }
        
        // Hashtag (or other url) at the end makes the whole empty space at end of view recognized as hashtag url, so tap to navigate to detail becomes tap to hashtag instead
        // Workaround by adding a space on the end. Also see NRNTextFixed.Coordinator.tapResponse(tapGesture: UITapGestureRecognizer).
        newerTextWithPs.text = newerTextWithPs.text + " "
        
        let emojiMap = NIP30CustomEmoji.emojiMap(from: fastTags)
        let hasCustomEmoji = NIP30CustomEmoji.containsRenderableShortcode(in: newerTextWithPs.text, emojiMap: emojiMap)

        do {
            let hasIcon = newerTextWithPs.text.contains("#") &&
                Self.htRegex.firstMatch(in: newerTextWithPs.text, range: NSRange(location: 0, length: newerTextWithPs.text.utf16.count)) != nil
            if hasIcon || hasCustomEmoji {
                let mutableAttributedString = try NSMutableAttributedString(markdown: newerTextWithPs.text, options: AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace))
                
                mutableAttributedString.addNIP30CustomEmojis(emojiMap: emojiMap)
                mutableAttributedString.addHashtagIcons()
                
                mutableAttributedString.addAttributes(
                    attributes,
                    range: NSRange(location: 0, length: mutableAttributedString.length)
                )
                mutableAttributedString.concealNIP30CustomEmojiShortcodesIfNeeded()
                            
                return AttributedStringWithPs(input: text, output: NSAttributedString(attributedString: mutableAttributedString), pTags: textWithPs.pTags + newerTextWithPs.pTags, event: event)
            }
            else {
                
                // Still need this for isDetail to get selectable text (UITextView)
                let mutableAttributedString = try NSMutableAttributedString(markdown: newerTextWithPs.text, options: AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace))
                
                mutableAttributedString.addAttributes(
                    attributes,
                    range: NSRange(location: 0, length: mutableAttributedString.length)
                )
                
                // Only for Text(), should be faster, less .makeUITextView
                let nxOutput = try AttributedString(markdown: newerTextWithPs.text, options: AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace))
                
                return AttributedStringWithPs(input: text, nxOutput: nxOutput, output: NSAttributedString(attributedString: mutableAttributedString), pTags: textWithPs.pTags + newerTextWithPs.pTags, event: event)
            }
        }
        catch {
            let mutableAttributedString = NSMutableAttributedString(string: newerTextWithPs.text)
            
            mutableAttributedString.addHashtagIcons()
            
            mutableAttributedString.addAttributes(
                attributes,
                range: NSRange(location: 0, length: mutableAttributedString.length)
            )
#if DEBUG
            L.og.error("NRTextParser: \(error), text was: \(newerTextWithPs.text), event: \(event?.id ?? "?")")
#endif
            return AttributedStringWithPs(input:text, output: NSAttributedString(attributedString: mutableAttributedString), pTags: textWithPs.pTags + newerTextWithPs.pTags, event:event)
        }
    }
    
    func parseMD(_ event: Event, text: String) -> MarkdownContentWithPs {

        // 1) Replace naddr
        // 2) NIP-08, handle #[0] #[1] etc
        let textWithPs = parseTagIndexedMentions(
            fastTags: event.fastTags,
            event: event,
            // Replace [..](nostr:....) with interal [..](nostur:...)
            text:  Self.replaceNaddrWithMarkdownLinksMD(in: text)
        )
        
        // NIP-28 handle nostr:npub1, nostr:nprofile ...
        // Does not match [..](nostr:....) because it has already been replaced with [..](nostur:...) above
        var newerTextWithPs = parseUserMentions(event: event, text: textWithPs.text)
        if newerTextWithPs.text.suffix(1) == "\n" {
            newerTextWithPs.text = String(newerTextWithPs.text.dropLast(1))
        }

        newerTextWithPs.text = Self.replaceHashtagsWithMarkdownLinks(in: newerTextWithPs.text)
//        print(newerTextWithPs.text)
        let finalText = MarkdownContent(newerTextWithPs.text)
        
//        print(finalText)
        
        let a = MarkdownContentWithPs(input: text, output: finalText,
                                      sectionSource: ArticleMarkdown.sectionSource(newerTextWithPs.text),
                                      pTags: textWithPs.pTags + newerTextWithPs.pTags, event: event)
        return a
    }

    func copyPasteText(fastTags: [FastTag], event: Event? = nil, text: String) -> TextWithPs {
        // NIP-08, handle #[0] #[1] etc
        let textWithPs = parseTagIndexedMentions(fastTags: fastTags, event: event, text: text, plainText: true)

        // NIP-28 handle nostr:npub1, nostr:nprofile ...
        let newerTextWithPs = parseUserMentions(event: event, text: textWithPs.text, plainText: true)

        return TextWithPs(text: newerTextWithPs.text, pTags: textWithPs.pTags + newerTextWithPs.pTags)
    }

    // NIP-08 (deprecated in favor of NIP-27)
    private func parseTagIndexedMentions(fastTags: [FastTag], event: Event? = nil, text: String, plainText: Bool = false) -> TextWithPs {
        guard !fastTags.isEmpty else { return TextWithPs(text: text, pTags: []) }

        var pTags = [Ptag]()
        var eTags = [String]()
        var newText = text
        let nsRange = NSRange(location: 0, length: text.utf16.count)
        let matches = NEvent.indexedMentionRegex15.matches(in: text, options: [], range: nsRange)
        guard !matches.isEmpty else { return TextWithPs(text: text, pTags: []) }
        let codeRanges = Self.markdownCodeNSRanges(in: text)

        for match in matches.prefix(150).reversed() { // 100 limit for sanity
            let entireMatchRange = match.range(at: 0)
            if Self.intersectsCodeRange(entireMatchRange, codeRanges: codeRanges) {
                continue
            }
            
            let range = match.range(at: 1)
            guard let swiftRange = Range(range, in: text),
                  let tagIndex = Int(text[swiftRange]),
                  tagIndex < fastTags.count else {
                continue
            }
            
            let tag = fastTags[tagIndex]

            if tag.0 == "p", !pTags.contains(tag.1) {
                pTags.append(tag.1)
                let replacementString = !plainText ?
                    "[@\(contactUsername(fromPubkey: tag.1, event: event).escapeMD())](nostur:p:\(tag.1))" :
                    "@\(contactUsername(fromPubkey: tag.1, event: event))"
                if let entireSwiftRange = Range(entireMatchRange, in: newText) {
                    newText = newText.replacingOccurrences(of: String(newText[entireSwiftRange]), with: replacementString)
                }
            } else if tag.0 == "e", !eTags.contains(tag.1) {
                guard let key = try? NIP19(prefix: "note", hexString: tag.1) else { continue }
                let replacementString = !plainText ?
                    "[@\(String(key.displayString).prefix(11))](nostur:e:\(tag.1))" :
                    "@\(String(key.displayString).prefix(11))"
                if let entireSwiftRange = Range(entireMatchRange, in: newText) {
                    newText = newText.replacingOccurrences(of: String(newText[entireSwiftRange]), with: replacementString)
                    eTags.append(tag.1)
                }
            }
        }
        
        return TextWithPs(text: newText, pTags: pTags)
    }

    
    // Cached regex
    static let npubNprofRegex = try! NSRegularExpression(pattern: "(@npub1[023456789acdefghjklmnpqrstuvwxyz]{58})|(nostr:npub1[023456789acdefghjklmnpqrstuvwxyz]{58})|(nostr:nprofile1[023456789acdefghjklmnpqrstuvwxyz]+)\\b", options: [])
    
    // NIP-27 handle nostr:npub or nostr:nprofile
    private func parseUserMentions(event: Event? = nil, text: String, plainText: Bool = false) -> TextWithPs {
        let nsRange = NSRange(location: 0, length: text.utf16.count)
        let matches = Self.npubNprofRegex.matches(in: text, range: nsRange)
        guard !matches.isEmpty else { return TextWithPs(text: text, pTags: []) }
        let codeRanges = Self.markdownCodeNSRanges(in: text)
        var replacedString = text
        var pTags = [Ptag]()

        var sanityIndex = 0
        for match in matches.reversed() {
            if sanityIndex > 600 { break }
            sanityIndex += 1
            if Self.intersectsCodeRange(match.range, codeRanges: codeRanges) {
                continue
            }
            var replacement = (replacedString as NSString).substring(with: match.range)
            
            let pub1OrProfile1 = replacement.prefix(11) == "nostr:npub1" || replacement.prefix(6) == "@npub1"
                ? "npub1"
                : "nprofile1"
            
            replacement = replacement
                .replacingOccurrences(of: "@", with: "")
                .replacingOccurrences(of: "nostr:", with: "")
            
            switch pub1OrProfile1 {
                case "npub1":
                    do {
                        let pubkey = try toPubkey(replacement)
                        pTags.append(pubkey)
                        if !plainText {
                            replacement = "[@\(contactUsername(fromPubkey: pubkey, event: event).escapeMD())](nostur:p:\(pubkey))"
                        }
                        else {
                            replacement = "" + contactUsername(fromPubkey: pubkey, event: event)
                        }
                    }
                    catch {
                        L.og.debug("problem decoding npub")
                    }
                case "nprofile1":
                    do {
                        let identifier = try ShareableIdentifier(replacement)
                        if let pubkey = identifier.pubkey {
                            pTags.append(pubkey)
                            if !plainText {
                                replacement = "[@\(contactUsername(fromPubkey: pubkey, event: event).escapeMD())](nostur:p:\(pubkey))"
                            }
                            else {
                                replacement = "" + contactUsername(fromPubkey: pubkey, event: event)
                            }
                        }
                    }
                    catch {
                        L.og.debug("problem decoding nprofile")
                    }
                default:
                    break
            }
            
          
            if let range = Range(match.range, in: replacedString) {
                replacedString.replaceSubrange(range, with: replacement)
            }
        }

        return TextWithPs(text: replacedString, pTags: pTags)
    }


    private func removeImageLinks(text:String) -> String {
        guard text.contains("http") else {
            return text
        }
        
        return Self.replaceRegexOutsideMarkdownCode(
            in: text,
            regex: Self.imageLinkRegex,
            template: ""
        )
    }

    // Takes a string and replaces any link with a markdown link. Also handles subdomains
    static func replaceURLsWithMarkdownLinks(in string: String) -> String {
        guard string.contains("ws://") || string.contains("wss://") else {
            return string
        }
        
        return replaceRegexOutsideMarkdownCode(
            in: string,
            regex: relayURLRegex,
            template: "[$0](nostur:add_relay:$0)"
        )
//            .replacingOccurrences(of: #"(?!.*\.\.)(?<!(https?:\/\/|wss?:\/\/))(?<!\S)[a-zA-Z0-9\-\.]+(?:\.[a-zA-Z]{2,999}+)+([\/\?\=\&\#\.]\@?[\w-]+)*\/?"#,
//                                  with: "[$0](https://$0)",
//                                  options: .regularExpression) // REPLACE ALL DOMAINS WITHOUT PROTOCOL, WITH MARKDOWN LINK AND ADD PROTOCOL
//            .replacingOccurrences(of: #"(?!.*\.\.)(?<!\S)([\w+]+\:\/\/)?[a-zA-Z0-9\-\.]+(?:\.[a-zA-Z]{2,999}+)+([\/\?\=\&\#\%\+\.]\@?[\S]+)*\/?"#,
//                                  with: "[$0]($0)",
//                                  options: .regularExpression) // REPLACE THE REMAINING URLS THAT HAVE PROTOCOL, BUT IGNORE ALREADY MARKDOWNED LINKS
    }
    
    static func replaceNaddrWithMarkdownLinks(in string: String) -> String {
        guard string.contains("naddr1") else {
            return string
        }
        
        return replaceRegexOutsideMarkdownCode(
            in: string,
            regex: naddrRegex,
            template: "[naddr1...](nostur:nostr:$1)"
        )
    }
    
    // Special version for markdown, replace [..](nostr:...) with [..](nostur:..)
    static func replaceNaddrWithMarkdownLinksMD(in string: String) -> String {
        guard string.contains("](nostr:") else {
            return string
        }
        
        return replaceRegexOutsideMarkdownCode(
            in: string,
            regex: nostrMarkdownLinkRegex,
            template: "](nostur:"
        )
    }

    static func replaceHashtagsWithMarkdownLinks(in string: String) -> String {
        guard string.contains("#") else {
            return string
        }
        
        return replaceRegexOutsideMarkdownCode(
            in: string,
            regex: hashtagRegex,
            template: "[$0](nostur:t:$2)"
        )
    }
    
    static func markdownCodeRanges(in string: String) -> [Range<String.Index>] {
        guard string.contains("`") else { return [] }
        var ranges: [Range<String.Index>] = []
        var index = string.startIndex
        
        while index < string.endIndex {
            guard string[index] == "`" else {
                index = string.index(after: index)
                continue
            }
            
            let openingStart = index
            let openingTickCount = backtickRunLength(in: string, from: index)
            let contentStart = string.index(index, offsetBy: openingTickCount)
            var searchIndex = contentStart
            var closingEnd: String.Index?
            
            while searchIndex < string.endIndex {
                guard string[searchIndex] == "`" else {
                    searchIndex = string.index(after: searchIndex)
                    continue
                }
                
                let closingTickCount = backtickRunLength(in: string, from: searchIndex)
                let isClosingMatch: Bool
                
                if openingTickCount >= 3 {
                    isClosingMatch = closingTickCount >= openingTickCount
                }
                else {
                    isClosingMatch = closingTickCount == openingTickCount
                }
                
                if isClosingMatch {
                    closingEnd = string.index(searchIndex, offsetBy: closingTickCount)
                    break
                }
                
                searchIndex = string.index(searchIndex, offsetBy: closingTickCount)
            }
            
            if let closingEnd {
                ranges.append(openingStart..<closingEnd)
                index = closingEnd
            }
            else {
                ranges.append(openingStart..<string.endIndex)
                break
            }
        }
        
        return ranges
    }
    
    private static func markdownCodeNSRanges(in string: String) -> [NSRange] {
        markdownCodeRanges(in: string).map { NSRange($0, in: string) }
    }
    
    private static func replaceRegexOutsideMarkdownCode(in string: String, regex: NSRegularExpression, template: String) -> String {
        guard string.contains("`") else {
            let nsRange = NSRange(location: 0, length: string.utf16.count)
            return regex.stringByReplacingMatches(in: string, options: [], range: nsRange, withTemplate: template)
        }
        
        let codeRanges = markdownCodeRanges(in: string)
        guard !codeRanges.isEmpty else {
            let nsRange = NSRange(location: 0, length: string.utf16.count)
            return regex.stringByReplacingMatches(in: string, options: [], range: nsRange, withTemplate: template)
        }
        
        var output = ""
        var cursor = string.startIndex
        
        for codeRange in codeRanges {
            if cursor < codeRange.lowerBound {
                output += replaceRegex(regex, in: String(string[cursor..<codeRange.lowerBound]), template: template)
            }
            output += String(string[codeRange])
            cursor = codeRange.upperBound
        }
        
        if cursor < string.endIndex {
            output += replaceRegex(regex, in: String(string[cursor..<string.endIndex]), template: template)
        }
        
        return output
    }
    
    private static func replaceRegex(_ regex: NSRegularExpression, in text: String, template: String) -> String {
        let nsRange = NSRange(location: 0, length: text.utf16.count)
        return regex.stringByReplacingMatches(in: text, options: [], range: nsRange, withTemplate: template)
    }
    
    private static func intersectsCodeRange(_ range: NSRange, codeRanges: [NSRange]) -> Bool {
        guard range.location != NSNotFound, range.length > 0 else {
            return false
        }
        
        return codeRanges.contains { codeRange in
            NSIntersectionRange(range, codeRange).length > 0
        }
    }
    
    private static func backtickRunLength(in string: String, from index: String.Index) -> Int {
        var runLength = 0
        var cursor = index
        
        while cursor < string.endIndex, string[cursor] == "`" {
            runLength += 1
            cursor = string.index(after: cursor)
        }
        
        return runLength
    }
    
    // hashtag -> image name
    static let hashtags = ["#bitcoin": "HashtagBitcoin",
                               "#btc": "HashtagBitcoin",
                               "#sats": "HashtagBitcoin",
                               "#satoshis": "HashtagBitcoin",
                               "#биткоин": "HashtagBitcoin",
                               "#nostur": "HashtagNostur",
                               "#nostr": "HashtagNostr",
                               "#lightning": "HashtagLightning",
                               "#zapping": "HashtagLightning",
                               "#zapper": "HashtagLightning",
                               "#zapped": "HashtagLightning",
                               "#zaps": "HashtagLightning",
                               "#zap": "HashtagLightning",
                               "#nostrich": "HashtagNostrich",
                               "#eth": "HashtagShitcoin",
                               "#ethereum": "HashtagShitcoin",
                               "#bnb": "HashtagShitcoin",
                               "#sol": "HashtagShitcoin",
                               "#solana": "HashtagShitcoin",
                               "#xrp": "HashtagShitcoin",
                               "#cardano": "HashtagShitcoin",
                               "#ada": "HashtagShitcoin",
                               "#dogecoin": "HashtagShitcoin",
                               "#doge": "HashtagShitcoin",
                               "#bitcoincash": "HashtagShitcoin",
                               "#bch": "HashtagShitcoin",
                               "#bsv": "HashtagShitcoin",
                               "#bitcoinsv": "HashtagShitcoin",
                               "#iota": "HashtagShitcoin",
                               "#ftt": "HashtagShitcoin",
                               "#fil": "HashtagShitcoin",
                               "#filecoin": "HashtagShitcoin",
                               "#xlm": "HashtagShitcoin",
                               "#stellar": "HashtagShitcoin",
                               "#aptos": "HashtagShitcoin",
                               "#apt": "HashtagShitcoin",
                               "#near": "HashtagShitcoin",
                               "#icp": "HashtagShitcoin",
                               "#shib": "HashtagShitcoin",
                               "#link": "HashtagShitcoin",
                               "#chainlink": "HashtagShitcoin",
                               "#polygon": "HashtagShitcoin",
                               "#matic": "HashtagShitcoin",
                               "#dot": "HashtagShitcoin",
                               "#polkadot": "HashtagShitcoin",
                               "#tron": "HashtagShitcoin",
                               "#trx": "HashtagShitcoin",
                               "#avax": "HashtagShitcoin",
                               "#avalanche": "HashtagShitcoin",
                               "#litecoin": "HashtagShitcoin",
                               "#ltc": "HashtagShitcoin",
                               "#toncoin": "HashtagShitcoin",
                               "#ton": "HashtagShitcoin",
                               "#zcash": "HashtagShitcoin",
                               "#zec": "HashtagShitcoin",
                               "#dash": "HashtagShitcoin",
                               "#monero": "HashtagShitcoin",
                               "#xmr": "HashtagShitcoin",
                               "#hex": "HashtagShitcoin",
                               "#pls": "HashtagShitcoin",
                               "#pulsechain": "HashtagShitcoin",
                               "#nano": "HashtagShitcoin",
                               "#xno": "HashtagShitcoin",
                               "#nostriches": "HashtagNostrich"]
    
    // Cached regex that is used in NSMutableAttributedString.addHashtagIcons()
    static let htRegex = try! NSRegularExpression(pattern: "\\b\(hashtags.keys.joined(separator: "\\b|"))\\b", options: [.caseInsensitive])
    static let hashtagRegex = try! NSRegularExpression(pattern: ###"(?<![/\?]|[\p{L}\p{N}_])(\#)([\p{L}\p{N}_]+)(?=$|[^\p{L}\p{N}_])"###, options: [])
    static let imageLinkRegex = try! NSRegularExpression(pattern: #"(?i)https?:\/\/\S+?\.(?:png#?|jpe?g#?|heic#?|gif#?|webp#?|bmp#?|avif#?)(\??\S+){0,1}\b"#, options: [])
    static let relayURLRegex = try! NSRegularExpression(pattern: #"(wss?:\/\/)([a-zA-Z0-9](?:[a-zA-Z0-9\-]{0,61}[a-zA-Z0-9])?(?:\.[a-zA-Z0-9](?:[a-zA-Z0-9\-]{0,61}[a-zA-Z0-9])?)*)(?::\d+)?(?:\/[\w\-\/]*)*(?:\?[\w=&\-]*)?"#, options: [])
    static let naddrRegex = try! NSRegularExpression(pattern: ###"(?:nostr:)?(naddr1[023456789acdefghjklmnpqrstuvwxyz]+)\b"###, options: [])
    static let nostrMarkdownLinkRegex = try! NSRegularExpression(pattern: ###"]\(nostr:"###, options: [])
    
    // Build NSAttributedString hashtag icons once for reuse in NSMutableAttributedString.addHashtagIcons()
    public var hashtagIcons: [String: NSAttributedString]
    
    static public func prepareHashtagIcons() -> [String: NSAttributedString] {
        let font = UIFont.nosturBody()
        let size = (font.capHeight - font.pointSize).rounded() / 2
        
        return Self.hashtags.mapValues { imageName in
            let attachment = NSTextAttachment()
            attachment.image = UIImage(named: imageName)
            attachment.bounds = CGRect(x: 0, y: size, width: font.pointSize, height: font.pointSize)
            
            let attributedImageString = NSAttributedString(attachment: attachment)
            return attributedImageString
        }
    }
    
    func reloadHashtagIcons() {
        self.hashtagIcons = Self.prepareHashtagIcons()
    }
}

struct TextWithPs: Hashable {
    var text: String
    var pTags: [Ptag]
}

extension String {
    func escapeMD() -> String {
        return self
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "**", with: "\\*\\*")
            .replacingOccurrences(of: "[", with: "\\[")
            .replacingOccurrences(of: "]", with: "\\]")
            .replacingOccurrences(of: "/", with: "\\/")
            .replacingOccurrences(of: "__", with: "\\_\\_")
    }
}


extension AttributedString {
    func prefix(_ maxLength: Int) -> AttributedString {
        let string = String(self.characters.prefix(maxLength))
        return AttributedString(string)
    }
}
