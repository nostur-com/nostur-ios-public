//
//  FollowedBy.swift
//  Nostur
//
//  Created by Fabian Lachman on 13/11/2023.
//

import SwiftUI
import Combine
import CoreData
import NostrEssentials

let FOLLOWED_BY_MIN_HEIGHT = 24.0

struct FollowedBy: View {
    @Environment(\.containerID) private var containerID
    
    public var pubkey: Pubkey? = nil
    public var alignment: HorizontalAlignment = .leading
    public var minimal: Bool = false
    public var showZero: Bool = false
    public var showHeaderText: Bool = true
    
    var profileFollows: Set<Pubkey>? = nil

    @State private var commonFollowerPFPs: [(Pubkey, URL)] = []
    
    private var textAlignment: Alignment {
        if alignment == HorizontalAlignment.leading {
            return Alignment.leading
        }
        else if alignment == HorizontalAlignment.trailing {
            return Alignment.trailing
        }
        return Alignment.center
    }
    
    private var firstRow: ArraySlice<(Pubkey, URL)> {
        commonFollowerPFPs.prefix(15)
    }
    
    private var secondRow: ArraySlice<(Pubkey, URL)> {
        commonFollowerPFPs.dropFirst(15).prefix(15)
    }
    
    var body: some View {
        VStack(alignment: alignment) {
            if (!commonFollowerPFPs.isEmpty || showZero) {
                if !minimal && showHeaderText {
                    if commonFollowerPFPs.isEmpty {
                        Text("Followed by 0 others you follow").font(.caption)
                            .frame(maxWidth: .infinity, alignment: textAlignment)
                    }
                    else {
                        Text("Followed by").font(.caption)
                            .frame(maxWidth: .infinity, alignment: textAlignment)
                    }
                }
                HStack(spacing: 2) {
                    ForEach(firstRow, id: \.0) { follower in
                        MiniPFP(pictureUrl: follower.1)
                            .highPriorityGesture( // Unsure why first/left mini pfps are sometimes untappable with normal onTap
                                TapGesture()
                                    .onEnded { _ in
                                        navigateTo(ContactPath(key: follower.0), context: containerID)
                                    }
                            )
                    }
                }
                .frame(maxWidth: .infinity, alignment: textAlignment)
                
                if !minimal {
                    HStack(spacing: 2) {
                        ForEach(secondRow, id: \.0) { follower in
                            MiniPFP(pictureUrl: follower.1)
                                .highPriorityGesture( // Unsure why first/left mini pfps are sometimes untappable with normal onTap
                                    TapGesture()
                                        .onEnded { _ in
                                            navigateTo(ContactPath(key: follower.0), context: containerID)
                                        }
                                )
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: textAlignment)
                }
            }
            if minimal && commonFollowerPFPs.count > 16 {
                Text("+\(commonFollowerPFPs.count - 15) others").font(.caption)
                    .frame(maxWidth: .infinity, alignment: textAlignment)
            }
            else if commonFollowerPFPs.count > 31 {
                Text("and \(commonFollowerPFPs.count - 30) others you follow").font(.caption)
                    .frame(maxWidth: .infinity, alignment: textAlignment)
            }
            else if commonFollowerPFPs.count > 30 {
                Text("and 1 other person you follow").font(.caption)
                    .frame(maxWidth: .infinity, alignment: textAlignment)
            }
        }
        .frame(minHeight: FOLLOWED_BY_MIN_HEIGHT)
        .frame(maxWidth: .infinity)
        .task(id: FollowedByQuery(target: pubkey, profileFollows: profileFollows)) {
            commonFollowerPFPs = []
            guard let pubkey,
                  let follows = profileFollows ?? AccountsState.shared.loggedInAccount?.account.followingMembership.people,
                  !follows.isEmpty else { return }

            let query = FollowedByQuery(target: pubkey, profileFollows: profileFollows)
            let context = bg()
            let updates = query.updates(in: context)
            let subscriptionId = "FollowedBy-" + UUID().uuidString
            var requested = false
            defer {
                if requested { ConnectionPool.shared.closeSubscription(subscriptionId) }
            }
            for await _ in updates {
                let pictures = await context.perform {
                    FollowedByQuery.pictures(for: pubkey, follows: follows, in: context)
                }
                guard !Task.isCancelled else { return }
                withAnimation { commonFollowerPFPs = pictures }
                if !requested, profileFollows != nil, pictures.count < 30 {
                    requested = true
                    nxReq(Filters(authors: follows, kinds: [3], tagFilter: TagFilter(tag: "p", values: [pubkey]), limit: 30),
                          subscriptionId: subscriptionId)
                }
            }
        }
    }
}

struct LazyFollowedBy: View {
    
    public var pubkey: Pubkey? = nil
    public var alignment: HorizontalAlignment = .leading
    public var minimal: Bool = false
    
    @State private var didLoad = false
    @State private var timer: Timer?
    
    var body: some View {
        Container {
            if didLoad {
                FollowedBy(pubkey: pubkey, alignment: alignment, minimal: minimal)
            }
            else {
                Color.clear
                    .frame(height: FOLLOWED_BY_MIN_HEIGHT)
            }
        }
        .onAppear {
            guard !didLoad else { return }
            self.load()
        }
        .onDisappear {
            self.cancel()
        }
    }
    
    private func load() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: false) { _ in
            withAnimation {
                didLoad = true
            }
        }
    }
    
    private func cancel() {
        timer?.invalidate()
        timer = nil
    }
}

struct FollowedByQuery: Equatable {
    let target: Pubkey?
    // Only the profile opts into live updates and relay reads. Never send private follows.
    let profileFollows: Set<Pubkey>?

    func updates(in context: NSManagedObjectContext) -> AsyncStream<Void> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            guard let profileFollows else {
                continuation.yield(())
                continuation.finish()
                return
            }
            // Inspect changes synchronously on the posting context. Only a refresh signal leaves it.
            let observer = NotificationCenter.default.publisher(for: .NSManagedObjectContextObjectsDidChange, object: context)
                .filter { notification in
                    [NSInsertedObjectsKey, NSUpdatedObjectsKey].contains { key in
                        guard let objects = notification.userInfo?[key] as? Set<NSManagedObject> else { return false }
                        return objects.contains { object in
                            if let event = object as? Event {
                                return event.kind == 3 && profileFollows.contains(event.pubkey)
                            }
                            if let contact = object as? Contact {
                                return profileFollows.contains(contact.pubkey) && contact.changedValuesForCurrentEvent().keys.contains("picture")
                            }
                            return false
                        }
                    }
                }
                .map { _ in () }
                .debounce(for: .milliseconds(250), scheduler: DispatchQueue.main)
                .sink { continuation.yield(()) }
            continuation.yield(())
            continuation.onTermination = { _ in observer.cancel() }
        }
    }

    static func pictures(for target: Pubkey, follows: Set<Pubkey>, in context: NSManagedObjectContext) -> [(Pubkey, URL)] {
        let request = Event.fetchRequest()
        request.predicate = NSPredicate(format: "kind == 3 AND pubkey IN %@ AND deletedById == nil AND tagsSerialized CONTAINS %@", follows, serializedP(target))
        let authors = Set(((try? context.fetch(request)) ?? []).compactMap { event in
            event.fastPs.contains { $0.1 == target } ? event.pubkey : nil
        })
        guard !authors.isEmpty else { return [] }
        return Contact.fetchByPubkeys(authors, context: context)
            .compactMap { contact -> (Pubkey, URL)? in
                guard let url = contact.pictureUrl, url.scheme != "http" else { return nil }
                return (contact.pubkey, url)
            }
            .uniqued(on: { $0.0 })
            .sorted { $0.0 < $1.0 }
    }
}
