//
//  CloudAccountBgFetchRequest.swift
//  Nostur
//
//  Created by Fabian Lachman on 20/01/2024.
//

import Foundation
import CoreData

class CloudAccountBgFetchRequest: NSObject, NSFetchedResultsControllerDelegate  {
    
    private let recovery = FollowingRecoveryJournal(directory: NSPersistentContainer.defaultDirectoryURL())
    let frc: NSFetchedResultsController<CloudAccount>
    
    override init() {
        let fr = CloudAccount.fetchRequest()
        fr.sortDescriptors = [NSSortDescriptor(keyPath: \CloudAccount.lastLoginAt_, ascending: false)]
        self.frc = NSFetchedResultsController(fetchRequest: fr, managedObjectContext: bg(), sectionNameKeyPath: nil, cacheName: nil)
        super.init()
        frc.delegate = self

        bg().perform { [weak self] in
            do {
                try self?.frc.performFetch()
                guard let items = self?.frc.fetchedObjects else { return }
#if DEBUG
                L.og.debug("BGAccountFetchRequest CloudAccounts: \(items.count) -[LOG]-")
#endif
                self?.onChange(items)
            }
            catch {
                L.og.error("🔴🔴🔴 BGAccountFetchRequest failed to fetch items \(error.localizedDescription) -[LOG]-")
            }
        }    }
    
    func onChange(_ accounts: [CloudAccount]) {
        removeDuplicateAccounts(accounts: accounts)
    }
    
    func controllerDidChangeContent(_ controller: NSFetchedResultsController<NSFetchRequestResult>) {
        guard let accounts = controller.fetchedObjects as? [CloudAccount] else { return }
        onChange(accounts)
    }
    
    private func removeDuplicateAccounts(accounts: [CloudAccount]) {
        // FRC callbacks run on the owning context. Keep all original raw
        // values before any cleanup, including duplicate or malformed tokens.
        let groups = Dictionary(grouping: accounts.filter { !$0.isDeleted }, by: { $0.publicKey })
        for (owner, rows) in groups where rows.count > 1 {
            guard !owner.isEmpty else { continue }
            let source = FollowingMigration(owner: owner, rows: rows.map(LegacyFollowingRow.init))
            Task { [recovery] in
                do {
                    let provider = DataProvider.shared()
                    try await DuplicateAccountCleanup.run(source, journal: recovery,
                                                          in: provider.container, observing: bg())
                } catch {
                    L.cloud.debug("Duplicate account cleanup deferred. Original accounts retained.")
                }
            }
        }

        var repairedFlags = false
        accounts.forEach { account in
            account.noPrivateKey = false // clear old cache method

            // check if "full_account" flag is missing, set it if we have private key
            if !account.flagsSet.contains("full_account") && account.privateKey != nil {
                account.flagsSet.insert("full_account")
                repairedFlags = true
            }
        }

        if repairedFlags { DataProvider.shared().saveToDiskNow(.bgContext) }

        let accountsCount = accounts.count
        Task { @MainActor in
            guard accountsCount != AccountsState.shared.accounts.count else { return }
            if AccountsState.shared.accounts.contains(where: { $0.publicKey == AccountsState.shared.activeAccountPublicKey }) {
                AccountsState.shared.loadAccountsState(loadAnyAccount: false)
            }
            else {
                AccountsState.shared.loadAccountsState(loadAnyAccount: true)
            }
        }
    }
}

/// Re-fetch with a fresh context and the default error merge policy. A
/// concurrent save must fail cleanup instead of overwriting newer membership.
enum DuplicateAccountCleanup {
    static func fetch(_ owner: String, context: NSManagedObjectContext) throws -> [CloudAccount] {
        let request = CloudAccount.fetchRequest()
        request.predicate = NSPredicate(format: "publicKey_ == %@", owner)
        return try context.fetch(request)
    }

    static func run(_ source: FollowingMigration, journal: FollowingRecoveryJournal,
                    in container: NSPersistentContainer, observing context: NSManagedObjectContext) async throws {
        // Persist and reopen even malformed and conflicting candidates. Only
        // equal, valid public, silent and hashtag sets may proceed.
        let capture = try await journal.capture(source)
        _ = try capture.source.prepare()
        let provider = DataProvider.shared()
        await provider.waitForActiveCloudKitImports()
        guard !provider.hasActiveCloudKitImport, !Task.isCancelled else { return }
        let owner = source.owner
        let unchanged = try await context.perform {
            let current = try fetch(owner, context: context)
            return !current.contains(where: { $0.hasChanges }) &&
                FollowingMigration(owner: owner, rows: current.map(LegacyFollowingRow.init)).rows == source.rows
        }
        guard unchanged else { throw FollowingMigration.Failure.sourceChanged }
        let view = container.viewContext
        let hasPendingEdits = await view.perform {
            [view.insertedObjects, view.updatedObjects, view.deletedObjects].contains { changes in
                changes.contains { ($0 as? CloudAccount)?.publicKey_ == owner }
            }
        }
        guard !hasPendingEdits else { throw FollowingMigration.Failure.sourceChanged }
        let writer = container.newBackgroundContext()
        try await writer.perform {
            let accounts = try fetch(source.owner, context: writer)
            let current = FollowingMigration(owner: source.owner, rows: accounts.map(LegacyFollowingRow.init))
            guard current.rows == source.rows, accounts.count > 1 else {
                throw FollowingMigration.Failure.sourceChanged
            }
            let sorted = accounts.sorted { $0.mostRecentItemDate > $1.mostRecentItemDate }
            let existingAccount = sorted[0]
            // Membership matches exactly. Preserve the survivor's raw strings.
            for duplicateAccount in sorted.dropFirst() {
                existingAccount.flagsSet.formUnion(duplicateAccount.flagsSet)

                existingAccount.lastFollowerCreatedAt = max(existingAccount.lastFollowerCreatedAt, duplicateAccount.lastFollowerCreatedAt)
                existingAccount.lastSeenPostCreatedAt = max(existingAccount.lastSeenPostCreatedAt, duplicateAccount.lastSeenPostCreatedAt)
                existingAccount.lastSeenZapCreatedAt = max(existingAccount.lastSeenZapCreatedAt, duplicateAccount.lastSeenZapCreatedAt)
                existingAccount.lastSeenRepostCreatedAt = max(existingAccount.lastSeenRepostCreatedAt, duplicateAccount.lastSeenRepostCreatedAt)
                existingAccount.lastSeenReactionCreatedAt = max(existingAccount.lastSeenReactionCreatedAt, duplicateAccount.lastSeenReactionCreatedAt)
                existingAccount.lastSeenDMRequestCreatedAt = max(existingAccount.lastSeenDMRequestCreatedAt, duplicateAccount.lastSeenDMRequestCreatedAt)
                existingAccount.lastProfileReceivedAt = max(existingAccount.lastProfileReceivedAt ?? .distantPast, duplicateAccount.lastProfileReceivedAt ?? .distantPast)
                existingAccount.lastLoginAt = max(existingAccount.lastLoginAt, duplicateAccount.lastLoginAt)
                writer.delete(duplicateAccount)
            }
            guard !DataProvider.shared().hasActiveCloudKitImport, !Task.isCancelled else { return }
            try writer.save()
        }
    }
}
