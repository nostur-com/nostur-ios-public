//
//  QueuedFetcher.swift
//  Nostur
//
//  Created by Fabian Lachman on 12/05/2023.
//

import Foundation
import Combine
import OrderedCollections

class QueuedFetcher {
    static let shared = QueuedFetcher()
    
    private let profiles = ProfileFetchBatcher { keys in
        bg().perform { req(RM.getUserMetadata(pubkeys: keys)) }
    }
    private var idQueue = Set<String>()
    private var aTagQueue = Set<String>()
    
    // TODO: finish recent cache - add recently tried queue, to not retry the same over and over..
    private var recentIds = OrderedSet<String>()
    private var recentATags = OrderedSet<String>()
    static let RECENT_LIMIT: Int = 300
    
    private var fetchSubscription: AnyCancellable?
    private var fetchSubject = PassthroughSubject<Void, Never>()
    private var ctx = bg()
    
    
    init() {
        setupDebouncedFetcher()
    }
    
    public func addRecentP(pTag: String) {
        profiles.received(pTag)
    }

    // call from bg context!
    public func addRecentId(id: String) {
        guard !recentIds.contains(id) else { return }
        recentIds.append(id)
        if recentIds.count > Self.RECENT_LIMIT {
            recentIds.removeFirst(100)
        }
    }    
    // call from bg context!
    public func addRecentATag(aTag: String) {
        guard !recentATags.contains(aTag) else { return }
        recentATags.append(aTag)
        if recentATags.count > Self.RECENT_LIMIT {
            recentATags.removeFirst(100)
        }
    }
    
    public func enqueue(pTag: String) { profiles.enqueue([pTag]) }
    public func enqueue(pTags: [String]) { profiles.enqueue(Set(pTags)) }
    public func enqueue(pTags: Set<String>) { profiles.enqueue(pTags) }
    public func dequeue(pTag: String) { profiles.cancel([pTag]) }
    public func dequeue(pTags: [String]) { profiles.cancel(Set(pTags)) }
    public func dequeue(pTags: Set<String>) { profiles.cancel(pTags) }

    public func enqueue(id: String) {
        guard !recentIds.contains(id) else { return }
        ctx.perform { [weak self] in
            self?.idQueue.insert(id)
            self?.fetchSubject.send()
        }
    }
    
    public func enqueue(aTag: String) {
        guard !recentATags.contains(aTag) else { return }
        ctx.perform { [weak self] in
            self?.aTagQueue.insert(aTag)
            self?.fetchSubject.send()
        }
    }
    
    public func enqueue(ids: [String]) {
        guard !ids.isEmpty else { return }
        let newIds = Set(ids).subtracting(recentIds)
        guard !newIds.isEmpty else { return }
        ctx.perform { [weak self] in
            self?.idQueue.formUnion(Set(newIds))
            self?.fetchSubject.send()
        }
    }
    
    public func enqueue(ids: Set<String>) {
        guard !ids.isEmpty else { return }
        let newIds = ids.subtracting(recentIds)
        guard !newIds.isEmpty else { return }
        ctx.perform { [weak self] in
            self?.idQueue.formUnion(newIds)
            self?.fetchSubject.send()
        }
    }
    
    public func dequeue(id: String) {
        ctx.perform { [weak self] in
            self?.idQueue.remove(id)
        }
    }
    
    public func dequeue(ids: [String]) {
        ctx.perform { [weak self] in
            self?.idQueue.subtract(Set(ids))
        }
    }
    
    private func setupDebouncedFetcher() {
        fetchSubscription = fetchSubject
            .debounce(for: .seconds(0.05), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                self?.ctx.perform { [weak self] in
                    guard let self, !self.idQueue.isEmpty else { return }
                    req(RM.getEvents(ids: Array(self.idQueue.prefix(500))))
                    self.idQueue.removeAll()
                }

                // aTag
                self?.ctx.perform { [weak self] in
                    guard let self else { return }
                    guard !self.aTagQueue.isEmpty else { return }
                    for aTagString in self.aTagQueue {
                        guard let aTag = try? ATag(aTagString) else { continue }
                        req(RM.getArticle(pubkey: aTag.pubkey, kind: Int(aTag.kind), definition: aTag.definition, subscriptionId: "AT-\(UUID().uuidString)"))
                    }
                    self.aTagQueue.removeAll()
                }
            }
    }
    
}

// Start the window with the first missing profile. Continuous scrolling must
// neither reset the deadline nor wait for the main run loop to leave tracking.
final class ProfileFetchBatcher {
    private let queue = DispatchQueue(label: "Nostur.profileFetch", qos: .userInitiated)
    private var pending = OrderedSet<String>()
    private var recent = OrderedSet<String>()
    private var scheduled = false
    private let send: ([String]) -> Void

    init(send: @escaping ([String]) -> Void) {
        self.send = send
    }

    func received(_ key: String) {
        queue.async {
            self.pending.remove(key)
            self.recent.append(key)
            if self.recent.count > QueuedFetcher.RECENT_LIMIT {
                self.recent.removeFirst(100)
            }
        }
    }

    func enqueue(_ keys: Set<String>) {
        guard !keys.isEmpty else { return }
        queue.async {
            self.pending.formUnion(keys.subtracting(self.recent))
            self.scheduleIfNeeded()
        }
    }

    func cancel(_ keys: Set<String>) {
        queue.async { self.pending.subtract(keys) }
    }

    private func scheduleIfNeeded() {
        guard !scheduled, !pending.isEmpty else { return }
        scheduled = true
        queue.asyncAfter(deadline: .now() + .milliseconds(50)) {
            self.scheduled = false
            let batch = Array(self.pending.prefix(500))
            guard !batch.isEmpty else { return }
            self.pending.removeFirst(batch.count)
            self.send(batch)
            self.scheduleIfNeeded()
        }
    }
}
