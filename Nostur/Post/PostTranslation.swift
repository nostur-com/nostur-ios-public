import SwiftUI
import NaturalLanguage
import Translation

@available(iOS 18, macCatalyst 26, *)
enum PostLanguages {
    static let alwaysKey = "postTranslationAlways"
    static let targetKey = "postTranslationTarget"
    static let understoodKey = "postTranslationUnderstood"
    static let buttonKey = "postTranslationButton"

    static func code(_ id: String) -> String {
        Locale.Language(identifier: id).languageCode?.identifier ?? id
    }

    static func understood(_ preference: String) -> Set<String> {
        if preference == "system" { return Set(Locale.preferredLanguages.map(code)) }
        return Set(preference.split(separator: ",").map(String.init))
    }

    enum Mode { case manual, always, understood }

    static func mode(_ id: String, always: String, known: String) -> Mode {
        let language = code(id)
        if understood(always).contains(language) { return .always }
        return understood(known).contains(language) ? .understood : .manual
    }

    static func set(_ mode: Mode, for id: String, always: inout String, known: inout String) {
        let language = code(id)
        var automatic = understood(always)
        var hidden = understood(known)
        if mode == .always { automatic.insert(language) } else { automatic.remove(language) }
        if mode == .understood { hidden.insert(language) } else { hidden.remove(language) }
        always = automatic.sorted().joined(separator: ",")
        if hidden != understood(known) { known = hidden.sorted().joined(separator: ",") }
    }

    static func name(_ id: String) -> String {
        Locale.current.localizedString(forIdentifier: id) ?? id
    }

    static func match(_ id: String, in languages: [String]) -> String? {
        let language = Locale.Language(identifier: id)
        return languages.first { Locale.Language(identifier: $0).isEquivalent(to: language) }
            ?? languages.first { code($0) == code(id) }
    }

    static let supported = Task {
        await LanguageAvailability().supportedLanguages.map(\.minimalIdentifier)
            .sorted { name($0).localizedStandardCompare(name($1)) == .orderedAscending }
    }

    static func target(_ preference: String, in languages: [String]) -> String? {
        for id in [preference, Bundle.main.preferredLocalizations.first ?? "en"] + Locale.preferredLanguages + ["en"] where !id.isEmpty {
            if let match = match(id, in: languages) { return match }
        }
        return nil
    }
}

actor PostLanguageDetector {
    static let shared = PostLanguageDetector()
    private let cache = LRUCache2<String, String>(countLimit: 2000)
    private let recognizer = NLLanguageRecognizer()

    private static let cjkLetter = try! NSRegularExpression(
        pattern: #"[\p{Han}\p{Hiragana}\p{Katakana}\p{Hangul}]"#
    )

    static func hasEnoughLetters(_ sample: String) -> Bool {
        let letters = String(sample.lazy.filter(\.isLetter).prefix(6))
        if letters.count == 6 { return true }
        guard letters.count >= 2 else { return false }
        // Count actual script letters so a single kana alongside "OK" doesn't qualify.
        return cjkLetter.numberOfMatches(in: letters, range: NSRange(letters.startIndex..., in: letters)) >= 2
    }

    func cached(event: String) -> String? {
        cache.retrieveObject(at: event)
    }

    func detect(event: String, text: String) -> String {
        if let result = cache.retrieveObject(at: event) { return result }
        guard !Task.isCancelled else { return "" }
        let sample = TranslationText.cleaned(String(text.prefix(1200)))
        var result = ""
        if Self.hasEnoughLetters(sample) {
            recognizer.reset()
            recognizer.processString(sample)
            if let language = recognizer.dominantLanguage,
               recognizer.languageHypotheses(withMaximum: 2)[language, default: 0] >= 0.65 {
                result = language.rawValue
            }
        }
        cache.setObject(for: event, value: result)
        return result
    }
}

// Keep interactive ranges and attachments intact. Only ordinary prose goes to Apple.
enum TranslationText {
    private static let protected = try! NSRegularExpression(
        pattern: #"(?i)https?://\S+|(?:nostr:)?(?:npub|nprofile|nevent|note|naddr|nsec)1[a-z0-9]+|[#@][\p{L}\p{M}\d_]+|:\w+:|\uFFFC|\n+"#
    )

    static func cleaned(_ text: String) -> String {
        protected.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: " ")
    }

    static func ranges(in text: NSAttributedString) -> [NSRange] {
        let string = text.string as NSString
        var ranges = [NSRange]()
        func append(_ range: NSRange) {
            let part = string.substring(with: range).trimmingCharacters(in: .whitespacesAndNewlines)
            guard part.contains(where: \.isLetter) else { return }
            ranges.append(string.range(of: part, options: .literal, range: range))
        }
        text.enumerateAttribute(.link, in: NSRange(location: 0, length: text.length)) { link, range, _ in
            guard link == nil else { return }
            var start = range.location
            for match in protected.matches(in: text.string, range: range) {
                append(NSRange(location: start, length: match.range.location - start))
                start = NSMaxRange(match.range)
            }
            append(NSRange(location: start, length: NSMaxRange(range) - start))
        }
        return ranges
    }

    static func replacing(_ text: NSAttributedString, using translations: [String: String]) -> NSAttributedString {
        let result = NSMutableAttributedString(attributedString: text)
        for range in ranges(in: text).reversed() {
            if let translation = translations[(text.string as NSString).substring(with: range)] {
                result.replaceCharacters(in: range, with: translation)
            }
        }
        return result
    }
}

// Keep automatic sessions serial across columns. A cancelled waiter skips its work
// after its predecessor finishes, without letting later jobs overtake that predecessor.
@MainActor
final class AutomaticTranslationQueue {
    static let shared = AutomaticTranslationQueue()
    private var tail: Task<Void, Never>?

    func run(_ work: @escaping @MainActor () async -> Void) async {
        let previous = tail
        let job = Task(priority: .utility) { @MainActor in
            await previous?.value
            guard !Task.isCancelled else { return }
            await work()
        }
        tail = job
        await withTaskCancellationHandler {
            await job.value
        } onCancel: {
            job.cancel()
        }
    }
}

struct PostTranslation {
    let event: String
    let visible: Bool
    let busy: Bool
    let source: String?
    let rendered: [String: AttributedStringWithPs]
    let toggle: () -> Void
    let language: String?
    let automatic: Bool
    let changeAutomatic: () -> Void
    let never: () -> Void
}

private struct PostTranslationKey: EnvironmentKey {
    static let defaultValue: PostTranslation? = nil
}

// Read at the point of replacement without invalidating the entire thread on each drag.
final class TranslationScrollState {
    var isIdle = true
}

extension EnvironmentValues {
    @Entry var translationScroll: TranslationScrollState? = nil

    var postTranslation: PostTranslation? {
        get { self[PostTranslationKey.self] }
        set { self[PostTranslationKey.self] = newValue }
    }
}

@available(iOS 18, macCatalyst 26, *)
struct TranslatePost: ViewModifier {
    let post: NRPost
    @Environment(\.feedLayoutStabilizer) private var stabilizer
    @Environment(\.scenePhase) private var phase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.translationScroll) private var translationScroll
    @AppStorage(PostLanguages.alwaysKey) private var always = ""
    @AppStorage(PostLanguages.buttonKey) private var enabled = true
    @AppStorage(PostLanguages.targetKey) private var target = ""
    @AppStorage(PostLanguages.understoodKey) private var understood = "system"

    struct Key: Hashable {
        let event: String
        let target: String
    }

    struct Result {
        let id = UUID()
        let source: String
        let strings: [String: String]
        var showing = true
        var automatic = false
    }

    @MainActor final class Cache {
        // Apple resolves the app-language preference asynchronously. Once resolved,
        // new rows can look up the exact target before their first layout.
        private var destinations: [String: String] = [:]

        func resolve(_ preference: String, in languages: [String]) -> String? {
            if let destination = destinations[preference] { return destination }
            let destination = PostLanguages.target(preference, in: languages)
            destinations[preference] = destination
            return destination
        }

        func restored(event: String, preference: String, always: String) -> (Key, Result)? {
            guard let target = destinations[preference] else { return nil }
            let key = Key(event: event, target: target)
            guard let result = self[key], result.showing,
                  !result.automatic || PostLanguages.understood(always).contains(PostLanguages.code(result.source))
            else { return nil }
            return (key, result)
        }

        private let entries = LRUCache2<Key, Result>(totalCostLimit: 2_000_000, countLimit: 250)

        subscript(key: Key) -> Result? {
            get { entries.retrieveObject(at: key) }
            set {
                let cost = newValue?.strings.reduce(0) { $0 + $1.key.utf8.count + $1.value.utf8.count } ?? 0
                entries.setObject(for: key, value: newValue, cost: cost)
            }
        }
    }

    private static let cache = Cache()
    private struct Display {
        let key: Key
        let resultID: UUID
        let source: String
        var rendered = [String: AttributedStringWithPs]()

        init(key: Key, result: Result, post: NRPost) {
            self.key = key
            resultID = result.id
            source = PostLanguages.name(result.source)
            for case .text(let block) in post.contentElementsDetail {
                guard let text = block.output else { continue }
                let translated = TranslationText.replacing(text, using: result.strings)
                rendered[block.input] = AttributedStringWithPs(input: translated.string, output: translated, pTags: [])
            }
        }
    }

    // StateObject runs this initializer once per mounted row. Rebuild from its
    // current attributed blocks so the shared cache only retains plain strings.
    @MainActor private final class Row: ObservableObject {
        @Published var display: Display?

        init(post: NRPost, cache: Cache) {
            let defaults = UserDefaults.standard
            if let (key, result) = cache.restored(event: post.id,
                                                  preference: defaults.string(forKey: PostLanguages.targetKey) ?? "",
                                                  always: defaults.string(forKey: PostLanguages.alwaysKey) ?? "") {
                display = Display(key: key, result: result, post: post)
            }
        }
    }

    init(post: NRPost) {
        self.post = post
        _row = StateObject(wrappedValue: Row(post: post, cache: Self.cache))
    }

    @StateObject private var row: Row
    @State private var preparedKey: Key?
    private var key: Key? { preparedKey ?? row.display?.key }
    private var source: String? { row.display?.source }
    @State private var detected: String?
    @State private var configuration: TranslationSession.Configuration?
    @State private var failed = false
    @State private var visible = false
    @State private var revision = UUID()

    private struct Detection: Equatable {
        let event: String
        let target: String
        let needed: Bool
    }

    private struct Request: Equatable {
        let key: Key
        let language: String
    }

    private var request: Request? {
        guard #available(iOS 26, macCatalyst 26, *), visible, phase == .active,
              !always.isEmpty, let key, key.event == post.id, let detected,
              source == nil, configuration == nil,
              PostLanguages.understood(always).contains(PostLanguages.code(detected)) else { return nil }
        return Request(key: key, language: detected)
    }

    private var blocks: [AttributedStringWithPs] {
        post.contentElementsDetail.compactMap {
            if case .text(let block) = $0, block.output != nil { return block }
            return nil
        }
    }

    private var presentation: PostTranslation? {
        guard let key, key.event == post.id else { return nil }
        let mode = detected.map { PostLanguages.mode($0, always: always, known: understood) }
        let showButton = enabled && mode != nil && mode != .understood
        return PostTranslation(event: key.event, visible: showButton || source != nil || configuration != nil,
                               busy: configuration != nil, source: source, rendered: row.display?.rendered ?? [:],
                               toggle: { toggle(key) }, language: detected.map(PostLanguages.name),
                               automatic: mode == .always,
                               changeAutomatic: { changeMode(mode == .always ? .manual : .always) },
                               never: { changeMode(.understood) })
    }

    private func changeMode(_ mode: PostLanguages.Mode) {
        guard let detected else { return }
        PostLanguages.set(mode, for: detected, always: &always, known: &understood)
    }

    func body(content: Content) -> some View {
        let detection = Detection(event: post.id, target: target, needed: enabled || !always.isEmpty)
        let pending = request
        content
            .environment(\.postTranslation, presentation)
            .task(id: detection, priority: .utility) { await prepare(detection) }
            .onScrollVisibilityChange(threshold: 0.05) { visible = $0 }
            .onChange(of: always) { _, selection in
                guard let key, let result = Self.cache[key], result.automatic,
                      !PostLanguages.understood(selection).contains(PostLanguages.code(result.source)) else { return }
                present(nil, for: key)
            }
            .task(id: pending, priority: .utility) {
                guard #available(iOS 26, macCatalyst 26, *), let pending else { return }
                await automaticallyTranslate(pending)
            }
            .translationTask(configuration) { session in
                guard let key, configuration != nil else { return }
                await translate(session, key: key, automatic: false)
            }
            .alert("Couldn’t translate this post", isPresented: $failed) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("Check that the language pair is supported and the languages are downloaded.")
            }
    }

    private func prepare(_ detection: Detection) async {
        guard post.contentElementsDetail.contains(where: {
            if case .text(let block) = $0 { return block.output != nil }
            return false
        }) else { return }
        let languages = await PostLanguages.supported.value
        guard !Task.isCancelled, let destination = Self.cache.resolve(detection.target, in: languages) else { return }
        let current = Key(event: detection.event, target: destination)
        if key != current {
            configuration = nil
            detected = nil
        }
        preparedKey = current
        let restore = Self.cache.restored(event: current.event, preference: detection.target, always: always)?.1
        if row.display?.resultID != restore?.id { present(restore, for: current) }
        guard detection.needed else { detected = nil; return }

        let detector = PostLanguageDetector.shared
        let id: String
        if let language = await detector.cached(event: current.event) {
            id = language
        } else {
            guard !Task.isCancelled else { return }
            var sample = ""
            for case .text(let block) in post.contentElementsDetail {
                if !sample.isEmpty { sample.append(" ") }
                sample.append(contentsOf: block.input.prefix(1200 - sample.count))
                if sample.count >= 1200 { break }
            }
            id = await detector.detect(event: current.event, text: sample)
        }
        guard !Task.isCancelled, key == current, !id.isEmpty,
              let match = PostLanguages.match(id, in: languages),
              PostLanguages.code(match) != PostLanguages.code(destination) else { return }
        detected = match
    }

    @available(iOS 26, macCatalyst 26, *)
    private func automaticallyTranslate(_ pending: Request) async {
        do { try await Task.sleep(for: .milliseconds(400)) } catch { return }
        await AutomaticTranslationQueue.shared.run {
            guard request == pending, stabilizer?.translationIsActive != false else { return }
            if let cached = Self.cache[pending.key] {
                if cached.showing { present(cached, for: pending.key) }
                return
            }
            // Installed-only sessions cannot ask for downloads while scrolling.
            let from = Locale.Language(identifier: pending.language)
            let to = Locale.Language(identifier: pending.key.target)
            guard await LanguageAvailability().status(from: from, to: to) == .installed,
                  !Task.isCancelled, request == pending else { return }
            let session = TranslationSession(installedSource: from, target: to)
            await translate(session, key: pending.key, automatic: true)
        }
    }

    private func toggle(_ key: Key) {
        guard self.key == key, configuration == nil else { return }
        if source != nil {
            Self.cache[key]?.showing = false
            present(nil, for: key, change: .showOriginal)
        } else if var result = Self.cache[key] {
            result.showing = true
            result.automatic = false
            Self.cache[key] = result
            present(result, for: key)
        } else {
            revision = UUID()
            configuration = .init(source: detected.map { Locale.Language(identifier: $0) },
                                  target: Locale.Language(identifier: key.target))
        }
    }

    enum Change {
        case restore, translated, showOriginal

        func transaction(visible: Bool, idle: Bool, reduceMotion: Bool) -> Transaction {
            let animate = self != .restore && visible && idle && !reduceMotion
            var transaction = Transaction(animation: animate ? .easeInOut(duration: 0.22) : nil)
            transaction.disablesAnimations = !animate
            return transaction
        }
    }

    private func present(_ result: Result?, for key: Key, change: Change = .restore) {
        let token = UUID()
        revision = token
        let update = {
            guard revision == token, self.key == key else { return }
            if let result, result.automatic {
                guard visible, phase == .active,
                      PostLanguages.understood(always).contains(PostLanguages.code(result.source)),
                      Self.cache[key]?.showing == true else { return }
            }
            // Anchored updates can be queued. Check motion when the change actually lands.
            let idle = stabilizer?.canAnimateTranslation ?? translationScroll?.isIdle ?? false
            let transaction = change.transaction(visible: visible && phase == .active,
                                                 idle: idle, reduceMotion: reduceMotion)
            let display = result.map { Display(key: key, result: $0, post: post) }
            withTransaction(transaction) {
                row.display = display
            }
        }
        if let stabilizer {
            stabilizer.performAnchored(reason: "translation row resized", update)
        } else {
            update()
        }
    }

    @MainActor private func translate(_ session: TranslationSession, key: Key, automatic: Bool) async {
        defer { if !automatic && self.key == key { configuration = nil } }
        let token = revision
        var strings = Set<String>()
        for block in blocks {
            guard let text = block.output else { continue }
            for range in TranslationText.ranges(in: text) {
                strings.insert((text.string as NSString).substring(with: range))
            }
        }
        guard !strings.isEmpty else { failed = !automatic; return }
        do {
            let responses = try await session.translations(from: strings.map { .init(sourceText: $0) })
            guard !Task.isCancelled, self.key == key, token == revision else { return }
            guard let first = responses.first, responses.count == strings.count else { failed = !automatic; return }
            let result = Result(source: first.sourceLanguage.minimalIdentifier,
                                strings: Dictionary(responses.map { ($0.sourceText, $0.targetText) }, uniquingKeysWith: { a, _ in a }), automatic: automatic)
            Self.cache[key] = result
            present(result, for: key, change: .translated)
        } catch {
            if !automatic && !Task.isCancelled && self.key == key { failed = true }
        }
    }
}
