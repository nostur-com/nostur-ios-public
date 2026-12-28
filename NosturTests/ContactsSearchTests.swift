import CoreData
import XCTest
@testable import Nostur

@MainActor
final class ContactsSearchTests: XCTestCase {
    private var pubkey = ""

    override func setUp() async throws {
        pubkey = (UUID().uuidString + UUID().uuidString).replacingOccurrences(of: "-", with: "").lowercased()
    }

    override func tearDown() async throws {
        let pubkey = pubkey
        await bg().perform {
            guard let contact = Contact.fetchByPubkey(pubkey, context: bg()) else { return }
            bg().delete(contact)
            try? bg().save()
        }
    }

    func testProfileImportedDuringTheSearchAppearsInList() async throws {
        let list = try ContactList(pubkey)
        let search = NpubSearch()
        search.start(pubkey)

        await importProfile()

        await fulfillment(of: [list.didChange], timeout: 3)
        XCTAssertEqual(list.pubkeys, [pubkey])
    }

    func testProfileImportedBeforeTheSearchAppearsInList() async throws {
        let list = try ContactList(pubkey)
        await importProfile()

        let search = NpubSearch()
        search.start(pubkey)

        await fulfillment(of: [list.didChange], timeout: 3)
        XCTAssertEqual(list.pubkeys, [pubkey])
    }

    func testProfileImportedAfterTheTimeoutAppearsInList() async throws {
        let list = try ContactList(pubkey)
        let search = NpubSearch()
        search.start(pubkey, timeoutNanoseconds: 20_000_000)
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(search.state, .timedOut)

        await importProfile()

        await fulfillment(of: [list.didChange], timeout: 3)
        XCTAssertEqual(list.pubkeys, [pubkey])
    }

    func testSearchTimesOutWhileImporterIsBusy() async {
        let release = DispatchSemaphore(value: 0)
        let held = expectation(description: "Importer context held")
        let context = bg()
        let holding = Task { await context.perform { held.fulfill(); release.wait() } }
        defer { release.signal(); holding.cancel() }
        await fulfillment(of: [held], timeout: 1)

        let search = NpubSearch()
        search.start(pubkey, timeoutNanoseconds: 20_000_000)
        XCTAssertEqual(search.state, .searching)
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(search.state, .timedOut)
    }

    func testNewSearchCancelsOldTimeout() async {
        let search = NpubSearch()
        search.start(pubkey, timeoutNanoseconds: 20_000_000)
        search.start(pubkey)
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(search.state, .searching)
    }

    func testCancelStopsTimeout() async {
        let search = NpubSearch()
        search.start(pubkey, timeoutNanoseconds: 20_000_000)
        search.cancel()
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(search.state, .idle)
    }

    /// Does the same as the importer: writes to the background context, without a save.
    private func importProfile() async {
        var event = NEvent(content: NSetMetadata(name: "Alice"))
        event.publicKey = pubkey
        await bg().perform { [event] in
            Contact.saveOrUpdateContact(event: event, context: bg())
        }
    }
}

/// Reads contacts in the same way as the @FetchRequest in ContactsSearch.
@MainActor
private final class ContactList: NSObject, NSFetchedResultsControllerDelegate {
    let didChange = XCTestExpectation(description: "Contact list changed")
    private let controller: NSFetchedResultsController<Contact>

    var pubkeys: [String] { (controller.fetchedObjects ?? []).map(\.pubkey) }

    init(_ pubkey: String) throws {
        let request = Contact.fetchRequest()
        request.sortDescriptors = [NSSortDescriptor(keyPath: \Contact.updated_at, ascending: false)]
        request.predicate = NSPredicate(format: "pubkey = %@", pubkey)
        controller = NSFetchedResultsController(fetchRequest: request, managedObjectContext: viewContext(),
                                                sectionNameKeyPath: nil, cacheName: nil)
        super.init()
        didChange.assertForOverFulfill = false
        controller.delegate = self
        try controller.performFetch()
    }

    nonisolated func controllerDidChangeContent(_ controller: NSFetchedResultsController<NSFetchRequestResult>) {
        didChange.fulfill()
    }
}
