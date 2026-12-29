import CoreData
import CryptoKit
import Foundation

/// Local-only migration evidence. A receipt proves equality at a particular
/// fetch, never iCloud delivery, permission to publish, or which revision wins.
actor FollowingRecoveryJournal {
    struct Capture: Codable, Sendable {
        let id: UUID
        let source: FollowingMigration
    }

    private struct Receipt: Codable { let id: UUID }

    private let root: URL

    init(directory: URL) {
        root = directory.appendingPathComponent("FollowingRecovery-v1", isDirectory: true)
    }

    // Fingerprint the full input, including raw private fields, duplicate row
    // identities and nil values. Identical retries share one immutable capture.
    private func directory(for source: FollowingMigration) throws -> URL {
        guard isValidPubkey(source.owner), source.owner.utf8.count == 64,
              !source.rows.isEmpty, source.rows.allSatisfy({ $0.owner == Data(source.owner.utf8) })
        else { throw FollowingMigration.Failure.wrongAccount }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let digest = SHA256.hash(data: try encoder.encode(source))
        return root.appendingPathComponent(source.owner, isDirectory: true)
            .appendingPathComponent(Data(digest).hexEncodedString2, isDirectory: true)
    }

    /// Write to a sibling first. Installing by hard link never overwrites a
    /// previous attempt, even if a second writer won the race.
    private func install<T: Codable>(_ value: T, at url: URL) throws -> T {
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path) {
            let temporary = url.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
            defer { try? fm.removeItem(at: temporary) }
            let data = try PropertyListEncoder().encode(value)
            #if targetEnvironment(macCatalyst)
            // macOS rejects iOS complete protection. Restrict the staged file
            // to its owner before installing it inside the app sandbox.
            try data.write(to: temporary, options: .withoutOverwriting)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temporary.path)
            #else
            try data.write(to: temporary, options: [.withoutOverwriting, .completeFileProtection])
            #endif
            do {
                try fm.linkItem(at: temporary, to: url)
            } catch CocoaError.fileWriteFileExists {
                // Always reopen and validate the winner.
            }
        }
        return try PropertyListDecoder().decode(T.self, from: Data(contentsOf: url))
    }

    /// Persist before parsing so invalid or competing legacy rows survive.
    func capture(_ source: FollowingMigration) throws -> Capture {
        let folder = try directory(for: source)
        var local = root
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
        var attributes = URLResourceValues()
        attributes.isExcludedFromBackup = true
        try local.setResourceValues(attributes)
        #if targetEnvironment(macCatalyst)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: local.path)
        #endif
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let saved = try install(Capture(id: UUID(), source: source), at: folder.appendingPathComponent("source"))
        guard saved.source.owner == source.owner, saved.source.rows == source.rows
        else { throw FollowingMigration.Failure.invalidRevision }
        return saved
    }

    func stage(_ capture: Capture) throws -> FollowingMigration.Revision {
        let folder = try directory(for: capture.source)
        let revision = try capture.source.prepare(id: capture.id)
        let saved = try install(revision, at: folder.appendingPathComponent("public"))
        guard saved == revision else { throw FollowingMigration.Failure.invalidRevision }
        return saved
    }

    /// Reopen both files and refetch *all* rows for this account, even on a
    /// previously successful run. Never infer freshness from the receipt.
    func verify(_ capture: Capture, in container: NSPersistentContainer) async throws -> FollowingMigration.Revision {
        let folder = try directory(for: capture.source)
        let decoder = PropertyListDecoder()
        let saved = try decoder.decode(Capture.self, from: Data(contentsOf: folder.appendingPathComponent("source")))
        guard saved.id == capture.id, saved.source.owner == capture.source.owner,
              saved.source.rows == capture.source.rows else { throw FollowingMigration.Failure.invalidRevision }
        let revision = try decoder.decode(FollowingMigration.Revision.self, from: Data(contentsOf: folder.appendingPathComponent("public")))
        let context = container.newBackgroundContext()
        let owner = saved.source.owner
        let current = try await context.perform {
            let request = CloudAccount.fetchRequest()
            request.predicate = NSPredicate(format: "publicKey_ == %@", owner)
            let rows = try context.fetch(request).map(LegacyFollowingRow.init)
            return FollowingMigration(owner: owner, rows: rows)
        }
        try saved.source.verify(revision, expectedID: saved.id, current: current)
        let receipt = try install(Receipt(id: saved.id), at: folder.appendingPathComponent("verified"))
        guard receipt.id == saved.id else { throw FollowingMigration.Failure.invalidRevision }
        return revision
    }

    /// Offline recovery returns every locally verified candidate, without
    /// selecting one by directory order, date or list size. Missing storage
    /// and unreadable files must not masquerade as an empty following list.
    func verifiedCopies(for owner: String, startup: Bool = false) throws -> [FollowingMigration.Revision] {
        guard owner.utf8.count == 64, isValidPubkey(owner) else { throw FollowingMigration.Failure.wrongAccount }
        let account = root.appendingPathComponent(owner, isDirectory: true)
        let folders: [URL]
        do { folders = try FileManager.default.contentsOfDirectory(at: account, includingPropertiesForKeys: nil) }
        catch CocoaError.fileReadNoSuchFile where startup { return [] }
        let decoder = PropertyListDecoder()
        var copies: [FollowingMigration.Revision] = []
        for folder in folders {
            let receipt: Receipt
            do {
                receipt = try decoder.decode(Receipt.self, from: Data(contentsOf: folder.appendingPathComponent("verified")))
            } catch CocoaError.fileReadNoSuchFile {
                // An interrupted capture may contain the only surviving copy.
                if startup { throw FollowingMigration.Failure.missingSource }
                continue
            }
            let saved = try decoder.decode(Capture.self, from: Data(contentsOf: folder.appendingPathComponent("source")))
            guard saved.source.owner == owner, saved.id == receipt.id,
                  try directory(for: saved.source).lastPathComponent == folder.lastPathComponent
            else { throw FollowingMigration.Failure.invalidRevision }
            let revision = try decoder.decode(FollowingMigration.Revision.self, from: Data(contentsOf: folder.appendingPathComponent("public")))
            try saved.source.verify(revision, expectedID: receipt.id, current: saved.source)
            copies.append(revision)
        }
        return copies
    }
}
