import XCTest
import SwiftUI
@testable import Nostur

@available(iOS 18, macCatalyst 26, *)
final class PostTranslationTests: XCTestCase {
    func testTranslationMotionOnlyForVisibleIdleChanges() {
        for change in [TranslatePost.Change.translated, .showOriginal] {
            let visible = change.transaction(visible: true, idle: true, reduceMotion: false)
            XCTAssertEqual(visible.animation, .easeInOut(duration: 0.22))
            XCTAssertFalse(visible.disablesAnimations)
            XCTAssertNil(change.transaction(visible: true, idle: false, reduceMotion: false).animation)
            XCTAssertNil(change.transaction(visible: false, idle: true, reduceMotion: false).animation)
            XCTAssertNil(change.transaction(visible: true, idle: true, reduceMotion: true).animation)
        }
        let cached = TranslatePost.Change.restore.transaction(visible: true, idle: true, reduceMotion: false)
        XCTAssertNil(cached.animation)
        XCTAssertTrue(cached.disablesAnimations)
    }

    func testLanguagePreferences() {
        let supported = ["nl", "de", "en", "ja"]
        XCTAssertEqual(PostLanguages.target("nl-NL", in: supported), "nl")
        XCTAssertEqual(PostLanguages.target("en-GB", in: supported), "en")
        XCTAssertEqual(PostLanguages.understood("en,nl"), ["en", "nl"])
        XCTAssertTrue(PostLanguages.understood("").isEmpty)
        XCTAssertEqual(PostLanguages.understood("system"), Set(Locale.preferredLanguages.map(PostLanguages.code)))
        XCTAssertNil(PostLanguages.match("fr", in: supported))
    }

    func testPreservesLinkedNamesAndWhitespace() {
        let original = NSMutableAttributedString(string: "👋 Hola Alice Smith\n  Buen día #nostr ")
        let name = (original.string as NSString).range(of: "Alice Smith")
        let link = URL(string: "nostur:npub1abc")!
        original.addAttribute(.link, value: link, range: name)
        let result = TranslationText.replacing(original, using: ["👋 Hola": "👋 Hello", "Buen día": "Good morning"])
        XCTAssertEqual(result.string, "👋 Hello Alice Smith\n  Good morning #nostr ")
        let location = (result.string as NSString).range(of: "Alice Smith").location
        XCTAssertEqual(result.attribute(.link, at: location, effectiveRange: nil) as? URL, link)
        XCTAssertEqual(original.string, "👋 Hola Alice Smith\n  Buen día #nostr ")
    }

    func testSkipsNonProse() {
        let text = "https://example.com/abc nostr:npub1abc #nostr @user :emoji: 🦋"
        XCTAssertTrue(TranslationText.ranges(in: NSAttributedString(string: text)).isEmpty)
        XCTAssertFalse(TranslationText.cleaned(text).contains(where: \.isLetter))
    }

    func testRepeatedFragments() {
        let text = NSAttributedString(string: "Bonjour\nBonjour\n#nostr")
        XCTAssertEqual(TranslationText.replacing(text, using: ["Bonjour": "Hello"]).string, "Hello\nHello\n#nostr")
    }

    @MainActor
    func testNestedQuotesDetectAndToggleIndependently() async {
        let detector = PostLanguageDetector()
        let cache = TranslatePost.Cache()
        let parent = TranslatePost.Key(event: "parent", target: "en")
        let quote = TranslatePost.Key(event: "quote", target: "en")
        let nested = TranslatePost.Key(event: "nested", target: "en")
        let posts = [(parent, "そのまま食べるのがおすすめです。"),
                     (quote, "有言実行マン"),
                     (nested, "【メモ】サーモン200gとモッツァレラチーズをごま油、醤油、みりんに漬けるだけ")]
        for (key, text) in posts {
            let language = await detector.detect(event: key.event, text: text)
            XCTAssertEqual(language, "ja", key.event)
            cache[key] = TranslatePost.Result(source: language, strings: [text: "translated"], automatic: true)
        }
        cache[quote]?.showing = false
        XCTAssertEqual(cache[parent]?.showing, true)
        XCTAssertEqual(cache[quote]?.showing, false)
        XCTAssertEqual(cache[nested]?.showing, true)
    }

    func testShortPostScriptThresholds() {
        for text in ["ねむ", "眠い", "カナ", "谢谢", "謝謝", "안녕", "abcdef"] {
            XCTAssertTrue(PostLanguageDetector.hasEnoughLetters(text), text)
        }
        for text in ["OK", "GM", "LOL", "hello", "ね！", "猫🐱", "한", "OKね", "#ねむい https://example.com"] {
            XCTAssertFalse(PostLanguageDetector.hasEnoughLetters(TranslationText.cleaned(text)), text)
        }
    }

    func testShortPostLanguageRecognition() async {
        let detector = PostLanguageDetector()
        for (text, expected) in [("ねむい", "ja"), ("眠い", "ja"), ("谢谢", "zh"), ("안녕", "ko")] {
            let detected = await detector.detect(event: text, text: text)
            XCTAssertEqual(PostLanguages.code(detected), expected, text)
        }
    }

    func testDetectionSkipsShortAndLinkOnlyPosts() async {
        let detector = PostLanguageDetector()
        let short = await detector.detect(event: "1", text: "OK!")
        let link = await detector.detect(event: "2", text: "https://example.com/hello #bonjour")
        let spanish = await detector.detect(event: "3", text: "Esta es una frase escrita en español para comprobar la detección del idioma.")
        XCTAssertEqual(short, "")
        XCTAssertEqual(link, "")
        XCTAssertEqual(spanish, "es")
    }

    @MainActor
    func testCacheSeparatesEventsAndTargetsAndRetainsHiddenResult() async {
        let cache = TranslatePost.Cache()
        let key = TranslatePost.Key(event: "a", target: "en")
        cache[key] = TranslatePost.Result(source: "es", strings: ["Hola": "Hello"])
        XCTAssertTrue(cache[key]?.showing == true)
        cache[key]?.showing = false
        XCTAssertEqual(cache[key]?.showing, false)
        XCTAssertEqual(cache[key]?.strings["Hola"], "Hello")
        XCTAssertNil(cache[.init(event: "b", target: "en")])
        XCTAssertNil(cache[.init(event: "a", target: "nl")])
    }

    @MainActor
    func testFirstLayoutRestoresOnlyVisibleTranslationsForResolvedTarget() async {
        let cache = TranslatePost.Cache()
        let key = TranslatePost.Key(event: "post", target: "en")
        let result = TranslatePost.Result(source: "es", strings: ["Hola": "Hello"], automatic: true)
        cache[key] = result
        XCTAssertNil(cache.restored(event: "post", preference: "", always: "es"))
        XCTAssertEqual(cache.resolve("en-GB", in: ["en", "nl"]), "en")
        XCTAssertEqual(cache.resolve("nl", in: ["en", "nl"]), "nl")
        XCTAssertEqual(cache.restored(event: "post", preference: "en-GB", always: "es")?.1.id, result.id)
        XCTAssertNil(cache.restored(event: "post", preference: "nl", always: "es"))
        XCTAssertNil(cache.restored(event: "post", preference: "en-GB", always: ""))
        cache[key]?.automatic = false
        XCTAssertNotNil(cache.restored(event: "post", preference: "en-GB", always: ""))
        cache[key]?.showing = false
        XCTAssertNil(cache.restored(event: "post", preference: "en-GB", always: "es"))
    }

    func testAutomaticAndUnderstoodPreferencesAreExclusive() {
        var always = "fr"
        var known = "nl,es"
        PostLanguages.set(.always, for: "es-MX", always: &always, known: &known)
        XCTAssertEqual(always, "es,fr")
        XCTAssertEqual(known, "nl")
        XCTAssertEqual(PostLanguages.mode("es", always: always, known: known), .always)
        PostLanguages.set(.understood, for: "es", always: &always, known: &known)
        XCTAssertEqual(always, "fr")
        XCTAssertEqual(known, "es,nl")
        PostLanguages.set(.manual, for: "fr", always: &always, known: &known)
        XCTAssertEqual(PostLanguages.mode("fr", always: always, known: known), .manual)
    }

    @MainActor
    func testQueueSerializesAndSkipsCancelledPosts() async {
        let queue = AutomaticTranslationQueue()
        var events = [String]()
        var resume: CheckedContinuation<Void, Never>?
        let first = Task {
            await queue.run {
                events.append("start")
                await withCheckedContinuation { resume = $0 }
                events.append("end")
            }
        }
        while resume == nil { await Task.yield() }
        let skipped = Task { await queue.run { events.append("skipped") } }
        skipped.cancel()
        let next = Task { await queue.run { events.append("next") } }
        await Task.yield()
        XCTAssertEqual(events, ["start"])
        resume?.resume()
        await first.value
        await skipped.value
        await next.value
        XCTAssertEqual(events, ["start", "end", "next"])
    }
}
