import XCTest
import Nuke
import UIKit
import CoreData
import NostrEssentials
@testable import Nostur

final class PostSnapshotTests: XCTestCase {
    private func signed(_ text: String, kind: Int = 1, tags: [[String]] = [], keys: Keys? = nil) throws -> SnapshotEvent {
        let signer = try keys ?? Keys.newKeys()
        var event = NEvent(publicKey: signer.publicKeyHex, content: text, kind: NEventKind(id: kind), tags: tags.map(Nostur.NostrTag.init))
        return try JSONDecoder().decode(SnapshotEvent.self, from: JSONEncoder().encode(event.sign(signer)))
    }

    private func storage() -> (URL, SnapshotFiles) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        return (folder, SnapshotFiles(base: folder))
    }

    func testSnapshotMentionsUseOnlyArchivedNamesAndPreserveCode() throws {
        let key = String(repeating: "ab", count: 32)
        let id = npub(key)
        let profile = try NostrEssentials.ShareableIdentifier("nprofile", pubkey: key, relays: ["wss://example.org"])
        let literal = "`nostr:\(id)` nostr:nprofile1invalid"
        let parsed = SnapshotMentions("👋 nostr:\(id), @\(id) and nostr:\(profile.identifier)! \(literal)")
        XCTAssertEqual(parsed.keys, [key, key, key])
        let named = parsed.rendered(profiles: [key: SnapshotProfile(name: "@[Test]", picture: nil)])
        XCTAssertEqual(String(named.characters), "👋 @[Test], @[Test] and @[Test]! \(literal)")
        XCTAssertEqual(named.runs.compactMap { $0.link?.host }, [key, key, key])
        let old = SnapshotMentions("nostr:\(id)").rendered(profiles: [:])
        XCTAssertEqual(String(old.characters), "@\(id.prefix(11))…\(id.suffix(4))")
        XCTAssertEqual(old.runs.first?.link?.host, key)
    }

    func testSnapshotTextPreservesLongerLinksAndProse() throws {
        let photo = "https://example.org/image.jpg"
        let caption = "📸 a photo \(photo)?size=large"
        let event = try signed("\(caption)\n\(photo)")
        let blocks = SnapshotBlock.build(event, body: event.content, profiles: [:])
        XCTAssertEqual(blocks, [.text(AttributedString("📸 a photo")), .media(photo + "?size=large"), .media(photo)])
    }

    func testSnapshotPreservesInlineLinkAndNestedQuoteOrder() throws {
        let url = try XCTUnwrap(URL(string: "http://npub1690jjwlmcpj0up5qtacx05sxl86ec5d6tflpyhjxr25hqenl7pls9keeq0.fips:8080"))
        let inner = try signed("36 years ago https://home.cern/science")
        let nested = try XCTUnwrap(note1(inner.id))
        let child = try signed("first #nsite via npub.fips\nnostr:\(nested)")
        let ref = try Nostur.ShareableIdentifier(prefix: "nevent", kind: 1, pubkey: child.pubkey, eventId: child.id)
        let root = try signed("Here 🌐\n\n\(url)\n\nFuture!\nnostr:\(ref.bech32string)", tags: [["q", child.id]])
        XCTAssertEqual(SnapshotBlock.build(root, body: root.content, profiles: [:]), [
            .text(AttributedString("Here 🌐")), .link(url), .text(AttributedString("Future!")), .quote(child.id)
        ])
        let blocks = SnapshotBlock.build(child, body: child.content, profiles: [:])
        XCTAssertEqual(blocks.count, 2)
        XCTAssertEqual(blocks.last, .quote(inner.id))
        guard case .text(let text) = blocks.first else { return XCTFail("Missing quoted content") }
        XCTAssertEqual(text.runs.compactMap { $0.link?.scheme }, ["snapshot-tag"])
        XCTAssertTrue(child.quotedIDs.contains(inner.id))
    }

    func testSnapshotModeratesBeforeCountingAndIndentingReplies() throws {
        let author = try Keys.newKeys()
        let root = try signed("post", keys: author)
        let parent = try signed("parent", tags: [["e", root.id, "", "root"]])
        let children = [["e", parent.id, "", "reply"]]
        let untrusted = try signed("unsolicited", tags: children)
        let blocked = try signed("blocked", tags: children)
        let muted = try signed("MUTED", tags: children)
        let trusted = try signed("author reply", tags: children, keys: author)
        let own = try signed("my reply", tags: [["e", trusted.id, "", "reply"]])
        let snapshot = PostSnapshot(version: 1, date: Date(), mode: .interactions, root: root,
                                    interactions: [parent, untrusted, blocked, muted, trusted, own],
                                    embedded: [], profiles: [:], media: [:], missing: [], warnings: [])
        var policy = SnapshotModeration(blocked: [blocked.pubkey], own: [own.pubkey],
                                        mutedWords: ["muted"], allowed: { _ in false })
        let folder = FileManager.default.temporaryDirectory
        let view = SnapshotDocument(snapshot: snapshot, folder: folder, nested: true, moderation: policy)
        XCTAssertEqual(view.replies.map(\.id), [parent.id, trusted.id, own.id])
        XCTAssertTrue(view.replies.allSatisfy { $0.inset == 0 })
        XCTAssertEqual(view.moreReplies.map(\.id), [untrusted.id])
        XCTAssertEqual(view.activity[parent.id]?[.replies], [trusted])
        XCTAssertEqual(view.snapshot.interactions.count, 6)
        policy.allowed = nil
        let all = SnapshotDocument(snapshot: snapshot, folder: folder, nested: true, moderation: policy)
        XCTAssertEqual(all.replies.count, 4)
        XCTAssertTrue(all.moreReplies.isEmpty)
        XCTAssertEqual(all.replies.first { $0.id == trusted.id }?.inset, NestedThreadMetrics.branchInset)
        XCTAssertEqual(all.hiddenIDs, [blocked.id, muted.id])
    }

    func testSnapshotCollapseSkipsOnlyTheSelectedBranch() throws {
        let root = try signed("root")
        let first = try signed("first", tags: [["e", root.id, "", "reply"]])
        let sibling = try signed("sibling", tags: [["e", root.id, "", "reply"]])
        let child = try signed("child", tags: [["e", first.id, "", "reply"]])
        let other = try signed("another conversation")
        let rows = SnapshotReply.thread([child, first, sibling, root, other])
        XCTAssertEqual(rows.first { $0.id == root.id }?.subtreeCount, 4)
        XCTAssertEqual(rows.first { $0.id == first.id }?.subtreeCount, 2)
        XCTAssertEqual(rows.first { $0.id == child.id }?.parent, first.id)
        var folded: Set<String> = [first.id]
        XCTAssertEqual(SnapshotReply.visible(rows, collapsed: folded).map(\.id), rows.map(\.id).filter { $0 != child.id })
        folded.insert(root.id)
        XCTAssertEqual(Set(SnapshotReply.visible(rows, collapsed: folded).map(\.id)), [root.id, other.id])
        folded.remove(root.id)
        XCTAssertFalse(SnapshotReply.visible(rows, collapsed: folded).contains { $0.id == child.id })
        folded.remove(first.id)
        XCTAssertEqual(SnapshotReply.visible(rows, collapsed: folded).map(\.id), rows.map(\.id))
    }

    func testSnapshotThreadKeepsOrphansAndGroupsBranches() throws {
        let parent = try signed("parent")
        let orphan = try signed("orphan", tags: [["e", String(repeating: "a", count: 64)]])
        let first = try signed("first", tags: [["e", parent.id, "", "reply"]])
        let second = try signed("second", tags: [["e", parent.id, "", "reply"]])
        let child = try signed("child", tags: [["e", first.id, "", "reply"]])
        let rows = SnapshotReply.thread([child, second, first, orphan, parent, first])
        XCTAssertEqual(rows.count, 5)
        XCTAssertEqual(Set(rows.filter { $0.inset == 0 }.map(\.id)), [parent.id, orphan.id])
        let index = try XCTUnwrap(rows.firstIndex { $0.id == first.id })
        XCTAssertEqual(rows[index].inset, NestedThreadMetrics.branchInset)
        XCTAssertEqual(rows[index + 1].id, child.id)
        XCTAssertTrue(rows[index + 1].linear)
    }

    // Signed interoperability example published in nostur-com/nids/05.md.
    func testNID05ExampleRoundTrip() async throws {
        let json = #"""
        {
          "version": 1,
          "date": 819491402,
          "mode": "post",
          "root": {
            "pubkey": "76081068171c0c63214588c8254caf371aa456ef2afb92bb104d041654c7c698",
            "tags": [],
            "created_at": 1797798542,
            "id": "3945f88b0f7c03a88a52c377c3833881711840584b3e8bfba6d33eb823a13c67",
            "kind": 1,
            "content": "Hello, snapshots!",
            "sig": "758647abcd898356efabcccabace4a5978b56caaeed4ab28ed67611f0aefbdc14fe72fc03acfdaae3254c7272a331f101772aeb453ddaa3d9ce35e6223fffcc1"
          },
          "embedded": [],
          "interactions": [],
          "profiles": {},
          "media": {},
          "missing": [],
          "warnings": []
        }
        """#
        let snapshot = try JSONDecoder().decode(PostSnapshot.self, from: Data(json.utf8))
        XCTAssertEqual(snapshot.date.timeIntervalSince1970, Double(snapshot.root.createdAt) + 60)
        let (folder, files) = storage()
        defer { try? FileManager.default.removeItem(at: folder) }
        let saved = try await files.save(snapshot, folder: files.stage())
        let zip = try await files.export(saved)
        defer { try? FileManager.default.removeItem(at: zip) }
        let imported = try await files.openZIP(zip)
        let loaded = try await files.load(imported)
        XCTAssertEqual(loaded.root, snapshot.root)
    }

    func testOpeningModesEnforceStartingState() throws {
        let id = String(repeating: "a", count: 64)
        XCTAssertEqual(OpeningMode.postID(" nostr:" + id.uppercased()), id)
        XCTAssertNil(OpeningMode.postID("not an identifier"))
        func check(_ mode: OpeningMode, _ seed: [String], _ delivered: Bool = false) throws {
            let trace = OpeningTrace(duration: 1000, appeared: 800, animatedProfiles: true, seed: seed,
                                     requests: [.init(source: 1, sent: 5, filter: "ids", targets: [id], kinds: [])],
                                     arrivals: delivered ? [.init(request: 0, event: id, time: 200)] : [],
                                     images: [], mode: mode)
            try trace.validate(events: [id, "reply"], root: id)
        }
        try check(.cold, [], true)
        XCTAssertThrowsError(try check(.cold, []))
        XCTAssertThrowsError(try check(.cold, [id], true))
        try check(.root, [id])
        XCTAssertThrowsError(try check(.root, [id, "reply"]))
        try check(.existing, [id, "reply"])
        XCTAssertThrowsError(try check(.existing, []))
    }

#if NOSTUR_RECORD
    func testRealOpeningFiltersBackgroundAndPreservesDuplicates() async throws {
        let post = try signed("opening")
        let (folder, files) = storage()
        defer { try? FileManager.default.removeItem(at: folder) }
        let seed = PostSnapshot(version: 1, date: Date(), mode: .interactions, root: post,
                                interactions: [], embedded: [], profiles: [:], media: [:], missing: [], warnings: [])
        let recorder = OpeningRecorder(seed, animated: true)
        let author = try Keys.newKeys()
        let reply = try signed("test reply", tags: [["e", post.id, "", "root"], ["p", post.pubkey]], keys: author)
        let profile = try signed(#"{"name":"Reply author"}"#, kind: 0, keys: author)
        let unrelated = try signed("unrelated")
        func send(_ event: SnapshotEvent, _ relay: String) throws {
            let json = String(decoding: try JSONEncoder().encode(event), as: UTF8.self)
            recorder.frame("[\"EVENT\",\"test\",\(json)]", relay: relay, sent: false)
        }
        recorder.begin()
        defer { recorder.detach() }
        recorder.detail(post.id)
        for relay in ["a", "b"] {
            recorder.frame(##"["REQ","test",{"#e":["\##(post.id)"]}]"##, relay: relay, sent: true)
            try send(unrelated, relay)
            try send(reply, relay)
            recorder.frame(#"["EOSE","test"]"#, relay: relay, sent: false)
        }
        recorder.frame(#"["REQ","test",{"authors":["\#(reply.pubkey)"],"kinds":[0]}]"#, relay: "a", sent: true)
        try send(profile, "a")
        try await Task.sleep(nanoseconds: 20_000_000)
        let record = try await recorder.finish(files: files)
        XCTAssertNil(OpeningRecorder.active)
        let zip = try await files.export(record)
        defer { try? FileManager.default.removeItem(at: zip) }
        let imported = try await files.openZIP(zip)
        let value = try await files.load(imported)
        let trace = try XCTUnwrap(value.opening)
        XCTAssertEqual(trace.requests.map(\.source), [0, 1, 0])
        XCTAssertEqual(trace.requests.first?.terminal, "EOSE")
        XCTAssertEqual(trace.seed, [post.id])
        XCTAssertEqual(trace.arrivals.map(\.event), [reply.id, reply.id, profile.id])
        XCTAssertEqual(value.interactions, [reply])
    }
#endif

    func testLocalOnlyRestrictedPostsAndOptInPrivateReplies() async throws {
        let (folder, files) = storage()
        defer { try? FileManager.default.removeItem(at: folder) }
        let restricted = try signed("protected", tags: [["-"]])
        let root = try signed("public")
        let account = root.pubkey
        let reply = try signed("secret", tags: [["e", root.id, "", "reply"], ["p", account]])
        let unrelated = try signed("another account", tags: [["e", root.id, "", "reply"], ["p", restricted.pubkey]])
        let dm = try signed("dm", kind: 14, tags: reply.tags)
        let context = DataProvider.preview.newTaskContext()
        try await context.perform {
            for source in [restricted, root, reply, unrelated, dm] {
                let row = Event(context: context)
                row.id = source.id
                row.pubkey = source.pubkey
                row.kind = Int64(source.kind)
                row.created_at = source.createdAt
                row.insertedAt = Date()
                row.content = source.content
                row.tagsSerialized = String(decoding: try JSONEncoder().encode(source.tags), as: UTF8.self)
                if source == restricted || source == root {
                    row.sig = source.sig
                } else {
                    row.sig = ""
                    row.otherId = source.id
                    row.replyToId = root.id
                }
            }
            try context.save()
        }
        func capture(_ post: SnapshotEvent, _ mode: SnapshotMode, owner: String? = nil) async throws -> SnapshotRecord {
            try await SnapshotCapture(provider: .preview, files: files) { _ in }
                .collect(id: post.id, mode: mode, sources: [], privateAccount: owner)
        }
        for mode in [SnapshotMode.post, .interactions] {
            let record = try await capture(restricted, mode)
            XCTAssertEqual(record.restricted, true)
            let saved = try await files.load(record)
            XCTAssertEqual(saved.root, restricted)
            do {
                _ = try await files.export(record)
                XCTFail("Restricted snapshot exported")
            } catch SnapshotError.localOnly {}
        }
        let normal = try await capture(root, .interactions)
        let post = try await capture(root, .post, owner: account)
        let optedIn = try await capture(root, .interactions, owner: account)
        let local = try await files.privateReplies(optedIn, account: account)
        XCTAssertEqual(local.map(\.content), ["secret"])
        XCTAssertEqual(local.first?.parentId, root.id)
        let other = try await files.privateReplies(optedIn, account: restricted.pubkey)
        XCTAssertTrue(other.isEmpty)
        let archive = try await files.export(optedIn)
        defer { try? FileManager.default.removeItem(at: archive) }
        let imported = try await files.openZIP(archive)
        for record in [normal, post, imported] {
            let excluded = try await files.privateReplies(record, account: account)
            XCTAssertTrue(excluded.isEmpty)
        }
        let portable = try await files.load(imported)
        XCTAssertTrue(portable.interactions.isEmpty)
        let document = SnapshotDocument(snapshot: portable, folder: folder, nested: true, privateReplies: local)
        XCTAssertEqual(document.replies.first?.id, reply.id)
    }

    func testCaptureModesUseLocalSignedEventsAndKeepVersions() async throws {
        let (folder, files) = storage()
        defer { try? FileManager.default.removeItem(at: folder) }
        let author = try Keys.newKeys()
        let page = try XCTUnwrap(URL(string: "https://example.org/\(UUID().uuidString)"))
        let cache = LinkPreviewCache.shared.cache
        cache.setObject(for: page, value: ["title": "Original title", "description": "Original description", "ignored": "unused"])
        defer { cache.removeValue(forKey: page) }
        let quoted = try signed("embedded \(page.absoluteString)")
        let mentioned = try signed(#"{"display_name":"Saved name"}"#, kind: 0)
        let root = try signed("root nostr:\(npub(mentioned.pubkey))", tags: [["q", quoted.id]], keys: author)
        let profile = try signed(#"{"name":"Original"}"#, kind: 0, keys: author)
        let reply = try signed("reply", tags: [["e", root.id, "", "root"]])
        let nested = try signed("child", tags: [["e", reply.id, "", "reply"]])
        let reaction = try signed("+", kind: 7, tags: [["e", root.id]])
        let repost = try signed("", kind: 6, tags: [["e", root.id]])
        let quote = try signed("quote", tags: [["q", root.id]])
        let zap = try signed("", kind: 9735, tags: [["e", root.id]])
        let context = DataProvider.preview.newTaskContext()
        try await context.perform {
            for source in [root, profile, mentioned, quoted, reply, nested, reaction, repost, quote, zap] {
                let row = Event(context: context)
                row.id = source.id
                row.pubkey = source.pubkey
                row.kind = Int64(source.kind)
                row.created_at = source.createdAt
                row.insertedAt = Date()
                row.sig = source.sig
                row.content = source.content
                row.tagsSerialized = String(decoding: try JSONEncoder().encode(source.tags), as: UTF8.self)
                row.replyToId = source.parentId
                row.firstQuoteId = source.quotedIDs.first
                if source.kind == 7 { row.reactionToId = root.id }
                if source.kind == 9735 { row.zappedEventId = root.id }
            }
            try context.save()
        }
        let first = try await SnapshotCapture(provider: .preview, files: files) { _ in }
            .collect(id: root.id, mode: .post, sources: [])
        let second = try await SnapshotCapture(provider: .preview, files: files) { _ in }
            .collect(id: root.id, mode: .interactions, sources: [])
        cache.removeValue(forKey: page)
        let post = try await files.load(first)
        XCTAssertEqual(post.root, root)
        XCTAssertEqual(post.embedded, [quoted])
        XCTAssertEqual(post.profiles[root.pubkey]?.metadata, profile)
        XCTAssertEqual(post.profiles[mentioned.pubkey]?.metadata, mentioned)
        XCTAssertTrue(post.interactions.isEmpty)
        let thread = try await files.load(second)
        XCTAssertEqual(Set(thread.interactions.map(\.id)), Set([reply, nested, reaction, repost, quote, zap].map(\.id)))
        let archive = try await files.export(second)
        defer { try? FileManager.default.removeItem(at: archive) }
        let imported = try await files.openZIP(archive)
        XCTAssertTrue(imported.imported)
        XCTAssertEqual(imported.author?.pubkey, root.pubkey)
        let reopened = try await files.load(imported)
        XCTAssertEqual(reopened.interactions, thread.interactions)
        XCTAssertEqual(reopened.linkPreviews?[page.absoluteString], ["title": "Original title", "description": "Original description"])
        let document = SnapshotDocument(snapshot: reopened, folder: folder, nested: true)
        XCTAssertEqual(document.blocks[quoted.id]?.last, .link(page))
        XCTAssertEqual(document.activity[root.id]?[.replies], [reply])
        XCTAssertEqual(document.activity[reply.id]?[.replies], [nested])
        XCTAssertEqual(document.activity[root.id]?[.quotes], [quote])
        XCTAssertEqual(document.activity[root.id]?[.reposts], [repost])
        XCTAssertEqual(document.activity[root.id]?[.zaps], [zap])
        XCTAssertEqual(document.activity[root.id]?[.reactions], [reaction])
        let rendered = SnapshotMentions(reopened.root.content).rendered(profiles: reopened.profiles)
        XCTAssertEqual(String(rendered.characters), "root @Saved name")
        let records = try await files.records()
        XCTAssertEqual(records.count, 3)
    }

    func testOriginalMediaSurvivesExportAndTamperingFails() async throws {
        let (folder, files) = storage()
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = "https://example.org/\(UUID().uuidString).png?v=42"
        let post = try signed("Look \(source)", tags: [["imeta", "url \(source)"]])
        XCTAssertEqual(post.snapshotMedia, [source])
        let stage = try await files.stage()
        let bytes = UIGraphicsImageRenderer(size: CGSize(width: 20, height: 20)).pngData { canvas in
            UIColor.blue.setFill()
            canvas.fill(CGRect(x: 0, y: 0, width: 20, height: 20))
        }
        let request = ImageRequest(url: try XCTUnwrap(URL(string: source)))
        let cache = ImageProcessing.shared.content.cache
        cache.storeCachedData(bytes, for: request)
        defer { cache.removeCachedData(for: request) }
        let media = try await SnapshotMedia.collect([source, source, "file:///private/secret.jpg"], in: stage) { _ in }
        XCTAssertEqual(media.count, 1)
        let name = try XCTUnwrap(media[source])
        XCTAssertTrue(name.hasSuffix(".png"))
        let snapshot = PostSnapshot(version: 1, date: Date(), mode: .post, root: post, interactions: [], embedded: [],
                                    profiles: [:], media: media, missing: [], warnings: [])
        let record = try await files.save(snapshot, folder: stage)
        let archive = try await files.export(record)
        defer { try? FileManager.default.removeItem(at: archive) }
        try await files.delete(record)
        let copy = try await files.openZIP(archive)
        let local = await files.mediaFolder(copy).appendingPathComponent(name)
        XCTAssertEqual(try Data(contentsOf: local), bytes)
        try Data("tampered".utf8).write(to: local)
        let bad = try await files.export(copy)
        defer { try? FileManager.default.removeItem(at: bad) }
        do { _ = try await files.openZIP(bad); XCTFail("Accepted different bytes") }
        catch SnapshotError.invalid {}
        let after = try await files.records()
        XCTAssertEqual(after.count, 1)
    }

    private func version(_ files: SnapshotFiles, post: SnapshotEvent, bytes: Data, ext: String = "png") async throws -> SnapshotRecord {
        let stage = try await files.stage()
        let input = stage.appendingPathComponent("input")
        try bytes.write(to: input)
        let name = try SnapshotFiles.digest(input) + "." + ext
        try FileManager.default.moveItem(at: input, to: stage.appendingPathComponent(name))
        let snapshot = PostSnapshot(version: 1, date: Date(), mode: .post, root: post,
                                    interactions: [], embedded: [], profiles: [:],
                                    media: ["https://example.org/avatar.png": name], missing: [], warnings: [])
        return try await files.save(snapshot, folder: stage)
    }

    private func mediaURL(_ files: SnapshotFiles, _ record: SnapshotRecord) async throws -> URL {
        let snapshot = try await files.load(record)
        let name = try XCTUnwrap(snapshot.media.values.first)
        return await files.mediaFolder(record).appendingPathComponent(name)
    }

    func testSharedMediaAcrossVersionsPostsAndIndependentZIPs() async throws {
        let (base, files) = storage()
        let (otherBase, other) = storage()
        let fm = FileManager.default
        defer { try? fm.removeItem(at: base); try? fm.removeItem(at: otherBase) }
        let post = try signed("one")
        let bytes = Data("original".utf8)
        let first = try await version(files, post: post, bytes: bytes)
        let second = try await version(files, post: post, bytes: bytes)
        let third = try await version(files, post: signed("two"), bytes: bytes, ext: "jpg")
        let changed = try await version(files, post: post, bytes: Data("new".utf8))
        let shared = try await mediaURL(files, first)
        let updated = try await mediaURL(files, changed)
        let directory = await files.directory(first)
        XCTAssertEqual(directory.deletingLastPathComponent().lastPathComponent, post.id)
        XCTAssertEqual(directory.lastPathComponent, first.id.uuidString)
        XCTAssertEqual(Set(try fm.contentsOfDirectory(atPath: directory.path)), ["record.json", "snapshot.json"])
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: shared.deletingLastPathComponent().path).count, 2)
        XCTAssertNotEqual(shared, updated)
        let archive = try await files.export(first)
        defer { try? fm.removeItem(at: archive) }
        let copy = try await files.openZIP(archive)
        for record in [second, third, copy] {
            let path = try await mediaURL(files, record)
            XCTAssertEqual(path, shared)
        }
        try await files.delete(first)
        try await files.delete(changed)
        XCTAssertFalse(fm.fileExists(atPath: updated.path))
        try await files.delete(second)
        try await files.delete(copy)
        XCTAssertFalse(fm.fileExists(atPath: directory.deletingLastPathComponent().path))
        XCTAssertEqual(try Data(contentsOf: shared), bytes)
        let survivingZIP = try await files.export(third)
        defer { try? fm.removeItem(at: survivingZIP) }
        try await files.delete(third)
        XCTAssertFalse(fm.fileExists(atPath: shared.path))
        for zip in [archive, survivingZIP] {
            let imported = try await other.openZIP(zip)
            let path = try await mediaURL(other, imported)
            XCTAssertEqual(try Data(contentsOf: path), bytes)
            try await other.delete(imported)
        }
    }

    func testLibraryGroupsVersionsByRootAuthorAndBackfillsOlderRecords() async throws {
        let (base, files) = storage()
        defer { try? FileManager.default.removeItem(at: base) }
        let author = try Keys.newKeys()
        let first = try signed("one", keys: author)
        let second = try signed("two", keys: author)
        let other = try signed("another author")
        func save(_ post: SnapshotEvent, _ time: Double, _ name: String?) async throws -> SnapshotRecord {
            let profile = SnapshotProfile(name: name, picture: nil)
            let snapshot = PostSnapshot(version: 1, date: Date(timeIntervalSince1970: time), mode: .post,
                                        root: post, interactions: [], embedded: [], profiles: [post.pubkey: profile],
                                        media: [:], missing: [], warnings: [])
            return try await files.save(snapshot, folder: files.stage())
        }
        let oldest = try await save(first, 1, "Previous name")
        let current = try await save(second, 2, "Same name")
        _ = try await save(other, 3, "Same name")
        let newest = try await save(first, 4, nil)
        let folder = await files.directory(current)
        let indexURL = folder.appendingPathComponent("record.json")
        let manifestURL = folder.appendingPathComponent(SnapshotFiles.manifest)
        let original = try Data(contentsOf: manifestURL)
        var legacy = current
        legacy.author = nil
        try JSONEncoder().encode(legacy).write(to: indexURL)
        let index = try await files.libraryIndex()
        XCTAssertEqual(index.authors.map(\.id), [first.pubkey, other.pubkey])
        XCTAssertEqual(index.authors.map(\.name), ["Same name", "Same name"])
        XCTAssertEqual(index.authors.first?.records.map(\.id), [newest.id, current.id, oldest.id])
        let updated = try JSONDecoder().decode(SnapshotRecord.self, from: Data(contentsOf: indexURL))
        XCTAssertEqual(updated.author?.pubkey, first.pubkey)
        XCTAssertEqual(try Data(contentsOf: manifestURL), original)
        try await files.delete(newest)
        let reordered = try await files.libraryIndex()
        XCTAssertEqual(reordered.authors.map(\.id), [other.pubkey, first.pubkey])
    }

    func testLegacyMigrationKeepsIDsAndDeduplicates() async throws {
        let (base, files) = storage()
        let fm = FileManager.default
        defer { try? fm.removeItem(at: base) }
        let bytes = Data("old image".utf8)
        let post = try signed("legacy")
        let first = try await version(files, post: post, bytes: bytes)
        let second = try await version(files, post: post, bytes: bytes)
        let shared = try await mediaURL(files, first)
        for record in [first, second] {
            let folder = await files.directory(record)
            let legacy = base.appendingPathComponent(record.id.uuidString)
            try fm.moveItem(at: folder, to: legacy)
            try fm.copyItem(at: shared, to: legacy.appendingPathComponent(shared.lastPathComponent))
        }
        try fm.removeItem(at: shared)
        let migrated = try await files.records()
        XCTAssertEqual(Set(migrated.map(\.id)), [first.id, second.id])
        let repeated = try await files.records()
        XCTAssertEqual(repeated.count, 2)
        XCTAssertFalse(fm.fileExists(atPath: base.appendingPathComponent(first.id.uuidString).path))
        try await files.delete(first)
        XCTAssertEqual(try Data(contentsOf: shared), bytes)
        try await files.delete(second)
        XCTAssertFalse(fm.fileExists(atPath: shared.path))
    }

    func testUnreadableManifestPreventsUnsafeCleanup() async throws {
        let (base, files) = storage()
        defer { try? FileManager.default.removeItem(at: base) }
        let bytes = Data("shared".utf8)
        let a = try await version(files, post: signed("a"), bytes: bytes)
        let b = try await version(files, post: signed("b"), bytes: bytes)
        let path = try await mediaURL(files, a)
        let manifest = await files.directory(b).appendingPathComponent(SnapshotFiles.manifest)
        try Data("damaged".utf8).write(to: manifest)
        try await files.delete(a)
        XCTAssertEqual(try Data(contentsOf: path), bytes)
    }

    func testPrivateRestrictedAndChangedEventsCannotBeImported() throws {
        XCTAssertFalse(PostSnapshot.isAllowed(try signed("private", kind: 4)))
        XCTAssertFalse(PostSnapshot.isAllowed(try signed("protected", tags: [["-"]])))
        let post = try signed("original")
        XCTAssertTrue(PostSnapshot.isAllowed(post))
        let changed = SnapshotEvent(id: post.id, pubkey: post.pubkey, createdAt: post.createdAt,
                                    kind: post.kind, tags: post.tags, content: "changed", sig: post.sig)
        XCTAssertFalse(PostSnapshot.isAllowed(changed))
    }

    func testResponseTimesTrackArrivalBeforeDecodingAndExcludeOtherTraffic() async throws {
        let relay = "wss://relay.example.com"
        let worker = DispatchQueue(label: "test.snapshot.decoder")
        let inbox = YearReviewRelayInbox(worker: worker)
        let event = try signed("hello")
        let payload = String(decoding: try JSONEncoder().encode(event), as: UTF8.self)
        let done = expectation(description: "snapshot page")
        worker.suspend()
        let start = ProcessInfo.processInfo.systemUptime
        let arrivalCutoff = start + 0.1
        inbox.register(id: "year-a", relay: relay, recordArrivals: true) { result in
            defer { done.fulfill() }
            guard case .success(let page) = result else { return XCTFail("Missing page") }
            XCTAssertEqual(page.events, [event, event])
            XCTAssertEqual(page.arrivals.count, 2)
            XCTAssertTrue(page.arrivals.allSatisfy { $0 >= start && $0 < arrivalCutoff })
        }
        XCTAssertFalse(inbox.route(text: #"["EVENT","Following-1",{}]"#, relay: relay))
        for _ in 0..<2 {
            XCTAssertTrue(inbox.route(text: #"["EVENT","year-a",\#(payload)]"#, relay: relay))
        }
        XCTAssertTrue(inbox.route(text: #"["EOSE","year-a"]"#, relay: relay))
        try? await Task.sleep(nanoseconds: 150_000_000)
        worker.resume()
        await fulfillment(of: [done], timeout: 2)
    }
}
