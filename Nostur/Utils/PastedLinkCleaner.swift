import UIKit

enum PastedLinkCleaner {
    static let settingKey = "remove_tracking_from_pasted_links"
    static let enabledByDefault = true

    private static let linkDetector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)
    private static let trackingParameters: Set<String> = [
        "_ga", "_gl", "_hsenc", "_hsmi", "dclid", "fbclid", "gbraid", "gclid",
        "li_fat_id", "mc_cid", "mc_eid", "mkt_tok", "msclkid", "srsltid",
        "ttclid", "twclid", "wbraid", "yclid"
    ]

    static func clean(_ text: NSAttributedString) -> NSAttributedString {
        let source = text.string
        let range = NSRange(location: 0, length: text.length)
        let result = NSMutableAttributedString(attributedString: text)

        text.enumerateAttribute(.link, in: range) { value, linkRange, _ in
            let url = (value as? URL) ?? (value as? String).flatMap { URL(string: $0) }
            if let url, let cleaned = cleanURL(url.absoluteString, url: url), let destination = URL(string: cleaned) {
                result.addAttribute(.link, value: destination, range: linkRange)
            }
        }

        guard source.contains("?"), let linkDetector else { return result }
        let plainText = source as NSString
        for match in linkDetector.matches(in: source, range: range).reversed() {
            guard let url = match.url,
                  let cleaned = cleanURL(plainText.substring(with: match.range), url: url) else { continue }
            result.replaceCharacters(in: match.range, with: cleaned)
        }
        return result
    }

    private static func cleanURL(_ original: String, url: URL) -> String? {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host?.lowercased() else { return nil }
        let fragmentStart = original.firstIndex(of: "#") ?? original.endIndex
        guard let queryStart = original[..<fragmentStart].firstIndex(of: "?") else { return nil }
        let query = original[original.index(after: queryStart)..<fragmentStart]
        // Work with the original query so retained escapes, delimiters and key order survive.
        let items = query.split(separator: "&", omittingEmptySubsequences: false)
        let names = items.map { item in
            let name = String(item.prefix(while: { $0 != "=" }))
            return (name.removingPercentEncoding ?? name).lowercased()
        }
        // Changing any query item can invalidate a signed URL.
        guard !names.contains(where: {
            $0 == "signature" || $0 == "sig" || $0 == "key-pair-id"
                || $0.hasPrefix("x-amz-") || $0.hasPrefix("x-goog-")
        }) else { return nil }

        let isYouTube = host == "youtu.be" || host == "youtube.com" || host.hasSuffix(".youtube.com")
        let retained = zip(items, names).filter { _, name in
            !name.hasPrefix("utm_") && !trackingParameters.contains(name) && !(isYouTube && name == "si")
        }
        guard retained.count != items.count else { return nil }
        let cleanedQuery = retained.map(\.0).joined(separator: "&")
        let querySuffix = retained.contains(where: { !$0.0.isEmpty }) ? "?" + cleanedQuery : ""
        return String(original[..<queryStart]) + querySuffix + original[fragmentStart...]
    }
}

@MainActor
final class PastedLinkDelegate: NSObject, UITextPasteDelegate {
    static let shared = PastedLinkDelegate()
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        super.init()
    }

    func textPasteConfigurationSupporting(
        _ textPasteConfigurationSupporting: any UITextPasteConfigurationSupporting,
        combineItemAttributedStrings itemStrings: [NSAttributedString],
        for textRange: UITextRange
    ) -> NSAttributedString {
        let enabled = defaults.object(forKey: PastedLinkCleaner.settingKey) as? Bool
            ?? PastedLinkCleaner.enabledByDefault
        let combined = NSMutableAttributedString()
        for item in itemStrings {
            combined.append(enabled ? PastedLinkCleaner.clean(item) : item)
        }
        return combined
    }
}
