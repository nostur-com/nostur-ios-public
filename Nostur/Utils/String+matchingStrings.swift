//
//  String+matchingStrings.swift
//  Nostur
//
//  Created by Fabian Lachman on 25/01/2023.
//

import Foundation

extension String: Error {}

extension String {
    
    var short:String {
        String(self.prefix(min(self.count,11)))
    }
    
    private static let regexCache: [String: NSRegularExpression] = {
        let patterns = [
            NRContentElementBuilder.videoUrlPattern,
            NRContentElementBuilder.imageUrlPattern,
            NRContentElementBuilder.previewImagePlaceholder,
            NRContentElementBuilder.previewVideoPlaceholder,
            NRContentElementBuilder.lightningInvoicePattern,
            NRContentElementBuilder.cashuTokenPattern,
            NRContentElementBuilder.npubPattern,
            NRContentElementBuilder.notePattern,
            NRContentElementBuilder.neventPattern,
            NRContentElementBuilder.naddrPattern,
            NRContentElementBuilder.nprofilePattern,
            NRContentElementBuilder.previewNotePattern,
            NRContentElementBuilder.previewNeventPattern,
            NRContentElementBuilder.previewNaddrPattern,
            NRContentElementBuilder.otherUrlsPattern,
            NRContentElementBuilder.codePattern,
            "^(npub1)([023456789acdefghjklmnpqrstuvwxyz]{58})$",
            #"@(npub1|note1)([023456789acdefghjklmnpqrstuvwxyz]{58})"#,
            #"(nsec1)([023456789acdefghjklmnpqrstuvwxyz]{58})"#,
            "(?<![/\\?]|\\b)(\\#)([^\\s\\[]{2,})\\b",
            "^(nostr:)(npub1|note1)([023456789acdefghjklmnpqrstuvwxyz]{58})$",
            "^(nostur:)(p:|e:)([0-9a-z]{64})$",
            "^(nostr:)(p:|e:)([0-9a-z]{64})$",
            "^(nostur:t:)(\\S+)$"
        ]
        return Dictionary(uniqueKeysWithValues: patterns.map { ($0, try! NSRegularExpression(pattern: $0)) })
    }()

    private static func expression(for pattern: String) -> NSRegularExpression {
        regexCache[pattern] ?? (try! NSRegularExpression(pattern: pattern))
    }

    /// Avoid extracting and copying every capture when classifying a post token.
    func hasRegexMatch(_ pattern: String) -> Bool {
        Self.expression(for: pattern).firstMatch(in: self, range: NSRange(location: 0, length: utf16.count)) != nil
    }

    func firstCapture(_ pattern: String) -> String? {
        guard let match = Self.expression(for: pattern).firstMatch(in: self, range: NSRange(location: 0, length: utf16.count)),
              match.numberOfRanges > 1, match.range(at: 1).location != NSNotFound else { return nil }
        return (self as NSString).substring(with: match.range(at: 1))
    }

    func matchingStrings(regex: String) -> [[String]] {
        let regex = Self.expression(for: regex)
        let nsString = self as NSString
        let results  = regex.matches(in: self, options: [], range: NSMakeRange(0, nsString.length))
        return results.map { result in
            (0..<result.numberOfRanges).map {
                result.range(at: $0).location != NSNotFound
                    ? nsString.substring(with: result.range(at: $0))
                    : ""
            }
        }
    }
}
