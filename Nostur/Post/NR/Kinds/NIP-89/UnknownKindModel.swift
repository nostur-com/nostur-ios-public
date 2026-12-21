//
//  UnknownKindModel.swift
//  Nostur
//
//  Created by Fabian Lachman on 03/01/2024.
//

import Foundation
import NostrEssentials
import CoreData

// Discovers web apps that advertise support for a post kind.
class UnknownKindModel: ObservableObject {
    @Published var state: ViewState = .loading
    
    enum ViewState {
        case loading
        case ready(([SuggestedApp],String))
        case timeout
    }
    
    private let backlog = Backlog(timeout: 8.0, auto: true, backlogDebugName: "UnknownKindModel")
    @MainActor
    func load(unknownKind: Int64, eventId: String, pubkey: String, dTag: String?, alt: String?, relays: [String] = []) {
        let context = bg()
        let updateApps: () -> Void = { [weak self] in
            context.perform { [weak self] in
                guard let self else { return }
                let apps = self.fetchApps(kind: unknownKind, context: context)
                let suggestedApps = self.buildSuggestedApps(apps, kind: unknownKind, eventId: eventId, pubkey: pubkey, dTag: dTag, relays: relays)
                let title = alt ?? String(localized: "Unknown post type (kind: \(unknownKind))")
                let state: ViewState = apps.isEmpty ? .timeout : .ready((suggestedApps, title))
                DispatchQueue.main.async { [weak self] in
                    self?.state = state
                }
            }
        }
        let reqTask = ReqTask(
            reqCommand: { taskId in
                context.perform {
                    let filters = [Filters(kinds: [31990], tagFilter: TagFilter(tag: "k", values: ["\(unknownKind)"]), limit: 200)]
                    
                    if let reqJson = NostrEssentials.ClientMessage(type: .REQ, subscriptionId: taskId, filters: filters).json() {
                        req(reqJson)
                    }
                }
            },
            processResponseCommand: { _, _, _ in updateApps() },
            timeoutCommand: { _ in updateApps() })
        
        backlog.add(reqTask)
        reqTask.fetch()
    }
    
    private func fetchApps(kind: Int64, context: NSManagedObjectContext) -> [Event] {
        let kindString = "\(kind)"
        let request = NSFetchRequest<Event>(entityName: "Event")
        request.predicate = NSPredicate(format: "kind == 31990 AND mostRecentId == nil")
        request.sortDescriptors = [NSSortDescriptor(keyPath: \Event.created_at, ascending: false)]
        let apps = (try? context.fetch(request)) ?? []
        
        return apps.filter {
            // Only apps which have tag ["k", "<kind here>"]
            $0.fastTags.first(where: { $0.0 == "k" && $0.1 == kindString }) != nil
        }
    }
    
    private func buildSuggestedApps(_ handlers: [Event], kind: Int64, eventId: String, pubkey: String, dTag: String?, relays: [String]) -> [SuggestedApp] {
        let decoder = JSONDecoder()
        return handlers.compactMap { handler in
            guard let content = handler.content,
                  let metadata = try? decoder.decode(NSetMetadata.self, from: Data(content.utf8)),
                  let webURL = resolveWebUrl(handler: handler, kind: kind, eventId: eventId, pubkey: pubkey, dTag: dTag, relays: relays),
                  BrowserSigningPolicy.origin(webURL) != nil else { return nil }

            return SuggestedApp(
                id: handler.aTag,
                name: (metadata.name ?? metadata.display_name) ?? "",
                description: metadata.about,
                logoUrl: metadata.picture.flatMap { URL(string: $0) },
                openUrl: webURL,
                publisher: handler.pubkey
            )
        }
    }

    private func resolveWebUrl(handler: Event, kind: Int64, eventId: String, pubkey: String, dTag: String?, relays: [String]) -> URL? {
        let webHandlers = handler.fastTags.filter { $0.0 == "web" }

        // Addressable subjects use naddr. A handler may mark the template "naddr",
        // or publish an untyped "<bech32>" URL, which is what Alexandria does.
        if let dTag, !dTag.isEmpty,
           let naddrHandler = webHandlers.first(where: { $0.2 == "naddr" })
            ?? webHandlers.first(where: { ($0.2 ?? "").isEmpty && $0.1.contains("<bech32>") }) {
            guard let naddr = try? NostrEssentials.ShareableIdentifier("naddr", kind: Int(kind), pubkey: pubkey, dTag: dTag, relays: relays)
            else { return nil }
            return NIP89WebLink.url(template: naddrHandler.1, identifier: naddr.identifier)
        }
        else if !eventId.isEmpty, let neventHandler = webHandlers.first(where: { $0.2 == "nevent" }) {
            guard let nevent = try? NostrEssentials.ShareableIdentifier("nevent", id: eventId)
            else { return nil }
            return NIP89WebLink.url(template: neventHandler.1, identifier: nevent.identifier)
        }
        else if !eventId.isEmpty, let noteHandler = webHandlers.first(where: { $0.2 == "note" }) ?? webHandlers.first {
            guard let note = try? NostrEssentials.ShareableIdentifier("note", id: eventId)
            else { return nil }
            return NIP89WebLink.url(template: noteHandler.1, identifier: note.identifier)
        }
        return nil
    }
}

enum NIP89WebLink {
    /// Fills a kind-31990 `web` template. The template has to contain `<bech32>`.
    static func url(template: String, identifier: String) -> URL? {
        guard template.contains("<bech32>"),
              let url = URL(string: template.replacingOccurrences(of: "<bech32>", with: identifier)),
              BrowserSigningPolicy.origin(url) != nil else { return nil }
        return url
    }
}

struct SuggestedApp: Identifiable {
    public let id: String
    public let name: String
    public var description: String?
    public var logoUrl: URL?
    public let openUrl: URL
    public var publisher: Pubkey? = nil
}
