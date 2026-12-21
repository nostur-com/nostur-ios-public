import Foundation
import ZIPFoundation
import CryptoKit

// Local-only. Never add this to the portable PostSnapshot manifest.
struct SnapshotPrivateReplies: Codable, Sendable {
    let account: String
    let replies: [SnapshotEvent]
}

struct SnapshotRecord: Identifiable, Codable, Sendable {
    let id: UUID
    let rootID: String
    let date: Date
    let mode: SnapshotMode
    let title: String
    let count: Int
    let missing: Int
    let imported: Bool
    var author: Author? = nil
    var restricted: Bool? = nil

    struct Author: Codable, Sendable {
        let pubkey: String
        let name: String?
        let pictureFile: String?

        init(_ snapshot: PostSnapshot) {
            let key = snapshot.root.pubkey
            let profile = snapshot.profiles[key]
            let displayName = profile?.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            pubkey = key
            name = displayName.isEmpty ? nil : String(displayName.prefix(120))
            pictureFile = profile?.picture.flatMap { snapshot.media[$0] }
        }
    }
}

struct SnapshotAuthorGroup: Identifiable, Sendable {
    let id: String
    let name: String?
    let picture: URL?
    let records: [SnapshotRecord]
}

enum SnapshotError: LocalizedError {
    case invalid, missingPost, tooLarge, localOnly
    var errorDescription: String? {
        switch self {
        case .localOnly: return String(localized: "Restricted posts can only be saved locally.")
        case .invalid: return String(localized: "This ZIP is damaged or isn't a supported Nostur snapshot.")
        case .missingPost: return String(localized: "Couldn't find a signed copy of this post. Check your relay connections and try again.")
        case .tooLarge: return String(localized: "This snapshot exceeds the archive size limit.")
        }
    }
}

actor SnapshotFiles {
    static let shared = SnapshotFiles()
    static let manifest = "snapshot.json"
    static let manifestLimit = 32 * 1024 * 1024
    static let fileLimit = 250 * 1024 * 1024
    static let totalLimit = 1024 * 1024 * 1024
    private let base: URL
    private let fm = FileManager.default

    init(base: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("PostSnapshots", isDirectory: true)) {
        self.base = base
    }

    // All operations that publish a version or release shared files stay on
    // this actor, without suspension points between checking and committing.
    var mediaDirectory: URL { base.appendingPathComponent("Media", isDirectory: true) }

    func directory(_ record: SnapshotRecord) -> URL {
        base.appendingPathComponent(record.rootID).appendingPathComponent(record.id.uuidString)
    }

    private func children(_ url: URL) throws -> [URL] {
        try fm.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)
    }

    private func versionFolders() throws -> [URL] {
        try children(base).filter { SnapshotEvent.isHex($0.lastPathComponent, length: 64) }
            .flatMap { try children($0).filter { UUID(uuidString: $0.lastPathComponent) != nil } }
    }

    private func readRecord(_ folder: URL) throws -> SnapshotRecord {
        let data = try Data(contentsOf: folder.appendingPathComponent("record.json"))
        var item = try JSONDecoder().decode(SnapshotRecord.self, from: data)
        guard item.id == UUID(uuidString: folder.lastPathComponent),
              SnapshotEvent.isHex(item.rootID, length: 64) else { throw SnapshotError.invalid }
        // Older local indexes have no author. Backfill once on the files
        // actor without changing the saved manifest or the exported ZIP.
        if item.author == nil, let saved = try? readManifest(item, in: folder) {
            item.author = .init(saved)
            try? JSONEncoder().encode(item).write(to: folder.appendingPathComponent("record.json"), options: .atomic)
        }
        return item
    }

    func records() throws -> [SnapshotRecord] {
        try fm.createDirectory(at: base, withIntermediateDirectories: true)
        var legacy = [SnapshotRecord]()
        for folder in try children(base) where UUID(uuidString: folder.lastPathComponent) != nil {
            guard let item = try? readRecord(folder) else { continue }
            do {
                try migrate(item, from: folder)
            } catch {
                // A failed migration (for example, low disk space) must not
                // hide the old version or make its original files unreadable.
                if !fm.fileExists(atPath: directory(item).path) { legacy.append(item) }
            }
        }
        let current = try versionFolders().compactMap { folder -> SnapshotRecord? in
            guard let item = try? readRecord(folder), item.rootID == folder.deletingLastPathComponent().lastPathComponent else { return nil }
            return item
        }
        return (current + legacy).sorted {
            $0.date == $1.date ? $0.id.uuidString < $1.id.uuidString : $0.date > $1.date
        }
    }

    func libraryIndex() throws -> (records: [SnapshotRecord], authors: [SnapshotAuthorGroup]) {
        let records = try records()
        // Preserve first-seen order in the newest-first index. If a newer
        // capture missed a profile, use an earlier saved version for the header.
        var order = [String]()
        var groups = [String: [SnapshotRecord]]()
        for record in records {
            let key = record.author?.pubkey ?? "post-" + record.rootID
            if groups[key] == nil { order.append(key) }
            groups[key, default: []].append(record)
        }
        let authors = order.map { key -> SnapshotAuthorGroup in
            let items = groups[key] ?? []
            let name = items.lazy.compactMap { $0.author?.name }.first
            var picture: URL?
            for item in items {
                guard let file = item.author?.pictureFile, Self.validName(file) else { continue }
                picture = mediaFolder(item).appendingPathComponent(file)
                break
            }
            return SnapshotAuthorGroup(id: key, name: name, picture: picture, records: items)
        }
        return (records, authors)
    }

    func stage() throws -> URL {
        let folder = base.appendingPathComponent(".partial-" + UUID().uuidString)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private func migrate(_ record: SnapshotRecord, from old: URL) throws {
        // A crash after publication can leave both directories. Only retire
        // the old copy once the new manifest and all its files are present.
        if !fm.fileExists(atPath: directory(record).path) {
            let snapshot = try readManifest(record, in: old)
            try publish(snapshot, record: record, source: old, migrating: true)
        } else {
            let saved = try readManifest(record, in: directory(record))
            guard try readRecord(directory(record)).id == record.id,
                  saved.media.values.allSatisfy({ fm.fileExists(atPath: mediaDirectory.appendingPathComponent($0).path) })
            else { throw SnapshotError.invalid }
        }
        try fm.removeItem(at: old)
    }

    func save(_ snapshot: PostSnapshot, folder: URL, imported: Bool = false, privateReplies: SnapshotPrivateReplies? = nil) throws -> SnapshotRecord {
        let record = SnapshotRecord(id: UUID(), rootID: snapshot.root.id, date: snapshot.date,
                                    mode: snapshot.mode, title: String(snapshot.root.preview.prefix(120)),
                                    count: snapshot.interactions.count,
                                    missing: snapshot.missing.count + snapshot.warnings.count, imported: imported)
        let saved = try publish(snapshot, record: record, source: folder, migrating: false, privateReplies: privateReplies)
        try? fm.removeItem(at: folder)
        return saved
    }

    @discardableResult
    private func publish(_ snapshot: PostSnapshot, record: SnapshotRecord, source: URL, migrating: Bool, privateReplies: SnapshotPrivateReplies? = nil) throws -> SnapshotRecord {
        guard SnapshotEvent.isHex(record.rootID, length: 64), snapshot.root.id == record.rootID else { throw SnapshotError.invalid }
        let pending = try stage()
        defer { try? fm.removeItem(at: pending) }
        try fm.createDirectory(at: mediaDirectory, withIntermediateDirectories: true)
        let destination = directory(record)
        try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)

        // Preserve the first extension for identical bytes served with
        // different suffixes. The URL itself is never a storage key.
        var existing = [String: String]()
        for name in try fm.contentsOfDirectory(atPath: mediaDirectory.path) where Self.validName(name) {
            existing[String(name.prefix(64))] = name
        }
        var canonical = [String: String]()
        var installed = Set<String>()
        do {
            for name in Set(snapshot.media.values).sorted() {
                try Task.checkCancellation()
                guard Self.validName(name) else { throw SnapshotError.invalid }
                let digest = String(name.prefix(64))
                let input = source.appendingPathComponent(name)
                // New captures and ZIP imports already hash their staged bytes.
                if migrating, try Self.digest(input) != digest { throw SnapshotError.invalid }
                if let shared = existing[digest] {
                    let stored = mediaDirectory.appendingPathComponent(shared)
                    guard fm.contentsEqual(atPath: input.path, andPath: stored.path) else { throw SnapshotError.invalid }
                    canonical[name] = shared
                } else {
                    let target = mediaDirectory.appendingPathComponent(name)
                    if migrating {
                        let copy = pending.appendingPathComponent(name)
                        try fm.copyItem(at: input, to: copy)
                        try fm.moveItem(at: copy, to: target)
                    } else {
                        try fm.moveItem(at: input, to: target)
                    }
                    installed.insert(name)
                    existing[digest] = name
                    canonical[name] = name
                }
            }
            var saved = snapshot
            saved.media = snapshot.media.mapValues { canonical[$0] ?? $0 }
            let data = try JSONEncoder().encode(saved)
            guard data.count <= Self.manifestLimit else { throw SnapshotError.tooLarge }
            try data.write(to: pending.appendingPathComponent(Self.manifest))
            var record = record
            record.author = .init(saved)
            record.restricted = saved.root.isRestricted
            if let privateReplies {
                guard !record.imported, record.mode == .interactions,
                      SnapshotEvent.isHex(privateReplies.account, length: 64) else { throw SnapshotError.invalid }
                var url = pending.appendingPathComponent("private-\(privateReplies.account).json")
                try JSONEncoder().encode(privateReplies).write(to: url, options: [.atomic, .completeFileProtection])
                var values = URLResourceValues()
                values.isExcludedFromBackup = true
                try url.setResourceValues(values)
            }
            try JSONEncoder().encode(record).write(to: pending.appendingPathComponent("record.json"))
            try Task.checkCancellation()
            try fm.moveItem(at: pending, to: destination)
            return record
        } catch {
            releaseUnused(installed)
            throw error
        }
    }

    private func location(_ record: SnapshotRecord) -> URL {
        let current = directory(record)
        return fm.fileExists(atPath: current.path) ? current : base.appendingPathComponent(record.id.uuidString)
    }

    func mediaFolder(_ record: SnapshotRecord) -> URL {
        let folder = location(record)
        return folder == directory(record) ? mediaDirectory : folder
    }

    private func readManifest(_ record: SnapshotRecord, in folder: URL) throws -> PostSnapshot {
        let data = try Data(contentsOf: folder.appendingPathComponent(Self.manifest))
        let snapshot = try JSONDecoder().decode(PostSnapshot.self, from: data)
        guard snapshot.version == 1, snapshot.root.id == record.rootID,
              snapshot.media.values.allSatisfy(Self.validName) else { throw SnapshotError.invalid }
        return snapshot
    }

    func load(_ record: SnapshotRecord) throws -> PostSnapshot {
        try readManifest(record, in: location(record))
    }

    func privateReplies(_ record: SnapshotRecord, account: String) throws -> [SnapshotEvent] {
        guard !record.imported, record.mode == .interactions, SnapshotEvent.isHex(account, length: 64) else { return [] }
        let url = directory(record).appendingPathComponent("private-\(account).json")
        guard fm.fileExists(atPath: url.path) else { return [] }
        let saved = try JSONDecoder().decode(SnapshotPrivateReplies.self, from: Data(contentsOf: url))
        return saved.account == account ? saved.replies : []
    }

    // Manifests are the source of truth, including versions with a damaged
    // record.json. Never infer ownership from the filtered list shown in UI.
    private struct References: Decodable {
        let version: Int
        let media: [String: String]
    }

    private func releaseUnused(_ candidates: Set<String>) {
        guard !candidates.isEmpty else { return }
        var unused = candidates
        do {
            for folder in try versionFolders() {
                let data = try Data(contentsOf: folder.appendingPathComponent(Self.manifest))
                let refs = try JSONDecoder().decode(References.self, from: data)
                guard refs.version == 1 else { return }
                unused.subtract(refs.media.values)
                if unused.isEmpty { return }
            }
        } catch { return }
        for name in unused where Self.validName(name) {
            try? fm.removeItem(at: mediaDirectory.appendingPathComponent(name))
        }
    }

    func delete(_ record: SnapshotRecord) throws {
        let folder = location(record)
        let snapshot = try readManifest(record, in: folder)
        guard folder == directory(record) else {
            try fm.removeItem(at: folder)
            return
        }
        let old = base.appendingPathComponent(record.id.uuidString)
        if fm.fileExists(atPath: old.path) { try migrate(record, from: old) }
        try fm.removeItem(at: folder)
        let parent = folder.deletingLastPathComponent()
        if (try? children(parent).isEmpty) == true { try? fm.removeItem(at: parent) }
        releaseUnused(Set(snapshot.media.values))
    }

    func export(_ record: SnapshotRecord) throws -> URL {
        let folder = location(record)
        let media = mediaFolder(record)
        let snapshot = try load(record)
        guard !snapshot.root.isRestricted else { throw SnapshotError.localOnly }
        // Only the portable manifest and referenced media. Never zip the version directory.
        let destination = fm.temporaryDirectory.appendingPathComponent("Nostur-\(record.rootID.prefix(12))-\(UUID().uuidString).zip")
        do {
            let archive = try Archive(url: destination, accessMode: .create)
            try archive.addEntry(with: Self.manifest, relativeTo: folder)
            for name in Set(snapshot.media.values).sorted() {
                try Task.checkCancellation()
                try archive.addEntry(with: name, relativeTo: media)
            }
            return destination
        } catch {
            try? fm.removeItem(at: destination)
            throw error
        }
    }

    static func digest(_ url: URL) throws -> String {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var hash = SHA256()
        while let chunk = try file.read(upToCount: 256 * 1024), !chunk.isEmpty {
            try Task.checkCancellation()
            hash.update(data: chunk)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func validName(_ name: String) -> Bool {
        let parts = name.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 2 && SnapshotEvent.isHex(String(parts[0]), length: 64)
            && PostSnapshot.mediaTypes.contains(String(parts[1]))
    }

    // Only extract flat files explicitly named by our manifest. Constrain the
    // actual streamed bytes too, independently of the ZIP directory's claims.
    func openZIP(_ url: URL) throws -> SnapshotRecord {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let folder = try stage()
        defer { try? fm.removeItem(at: folder) }
        guard let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              size <= Self.totalLimit + Self.manifestLimit + 4_000_000 else { throw SnapshotError.tooLarge }
        let archive = try Archive(url: url, accessMode: .read)
        var entries = [String: ZIPFoundation.Entry]()
        var remaining = Self.totalLimit
        for entry in archive {
            guard entry.type == .file, entries[entry.path] == nil,
                  entry.path == Self.manifest || Self.validName(entry.path),
                  entries.count <= PostSnapshot.maxFiles else { throw SnapshotError.invalid }
            let limit = entry.path == Self.manifest ? Self.manifestLimit : min(remaining, Self.fileLimit)
            guard entry.uncompressedSize <= UInt64(limit) else { throw SnapshotError.tooLarge }
            if entry.path != Self.manifest { remaining -= Int(entry.uncompressedSize) }
            entries[entry.path] = entry
        }
        guard let manifest = entries.removeValue(forKey: Self.manifest) else { throw SnapshotError.invalid }
        func read(_ entry: ZIPFoundation.Entry, write: (Data) throws -> Void) throws {
            var left = Int(entry.uncompressedSize)
            let crc = try archive.extract(entry) { chunk in
                try Task.checkCancellation()
                guard chunk.count <= left else { throw SnapshotError.tooLarge }
                left -= chunk.count
                try write(chunk)
            }
            guard left == 0, crc == entry.checksum else { throw SnapshotError.invalid }
        }
        var json = Data()
        try read(manifest) { json.append($0) }
        guard let snapshot = try? JSONDecoder().decode(PostSnapshot.self, from: json),
              snapshot.version == 1, snapshot.mode != .off, PostSnapshot.kinds.contains(snapshot.root.kind),
              snapshot.mode == .interactions || snapshot.interactions.isEmpty,
              snapshot.interactions.count + snapshot.embedded.count <= PostSnapshot.maxEvents,
              snapshot.profiles.count <= PostSnapshot.maxEvents * 2 + 2,
              Set(entries.keys) == Set(snapshot.media.values) else { throw SnapshotError.invalid }
        var ids = Set<String>()
        for event in [snapshot.root] + snapshot.interactions + snapshot.embedded {
            try Task.checkCancellation()
            guard ids.insert(event.id).inserted, PostSnapshot.isAllowed(event), event.kind != 0 else { throw SnapshotError.invalid }
        }
        for (key, profile) in snapshot.profiles {
            guard SnapshotEvent.isHex(key, length: 64) else { throw SnapshotError.invalid }
            if let event = profile.metadata {
                guard event.pubkey == key, event.kind == 0, PostSnapshot.isAllowed(event),
                      let original = SnapshotProfile(event), original.picture == profile.picture,
                      original.name == profile.name else { throw SnapshotError.invalid }
            }
        }
        if let trace = snapshot.opening {
            for event in snapshot.profiles.values.compactMap(\.metadata) + trace.extraProfiles {
                guard event.kind == 0, ids.insert(event.id).inserted, PostSnapshot.isAllowed(event) else { throw SnapshotError.invalid }
            }
            try trace.validate(events: ids, root: snapshot.root.id)
        }
        for (name, entry) in entries {
            let target = folder.appendingPathComponent(name)
            try Data().write(to: target)
            let file = try FileHandle(forWritingTo: target)
            defer { try? file.close() }
            try read(entry) { try file.write(contentsOf: $0) }
            guard try Self.digest(target) == String(name.prefix(64)) else { throw SnapshotError.invalid }
        }
        return try save(snapshot, folder: folder, imported: true)
    }
}
