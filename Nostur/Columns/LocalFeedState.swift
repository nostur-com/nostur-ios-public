//
//  LocalFeedState.swift
//  Nostur
//
//  Created by Fabian Lachman on 25/05/2025.
//

import Foundation
import Combine

public struct LocalFeedStates: Codable {
    public let localFeedStates: [LocalFeedState]
    
    public init(localFeedStates: [LocalFeedState]) {
        self.localFeedStates = localFeedStates
    }
}

public struct LocalFeedState: Codable {
    public let cloudFeedId: String // Cloud Core data field: CloudFeed.id (not ObjectID)
    public let onScreenIds: [String] // ids of posts on screen (order is relevant)
    public let parentIds: Set<String> // ids of parent posts (for reply-enabled feeds)
    public var scrollToId: String? // restore scroll to this post (if there were unread items on save)
    
    public init(cloudFeedId: String, onScreenIds: [String], parentIds: Set<String>, scrollToId: String? = nil) {
        self.cloudFeedId = cloudFeedId
        self.onScreenIds = onScreenIds
        self.parentIds = parentIds
        self.scrollToId = scrollToId
    }
}

// MARK: - Storage
public final class LocalFeedStateManager {
    
 
#if NOSTUR_PERF
    public static let shared = LocalFeedStateManager(initialStates: LocalFeedStates(localFeedStates: []))
#else
    public static let shared = LocalFeedStateManager()
#endif
    
    private let userDefaultsKey = "localFeedStates"
    // Writers stay on the main actor; maintenance reads value snapshots from
    // its background context. Never hold this lock during Core Data or disk I/O.
    private let statesLock = NSLock()
    private var storedStates: LocalFeedStates?
    private var states: LocalFeedStates? {
        get {
            statesLock.lock()
            defer { statesLock.unlock() }
            return storedStates
        }
        set {
            statesLock.lock()
            defer { statesLock.unlock() }
            storedStates = newValue
        }
    }
    private var saveToDiskSub: AnyCancellable?
    private var wipStatesSub: AnyCancellable?

    // Isolated in-memory instance, without persistence or save subscriptions.
    init(initialStates: LocalFeedStates) {
        storedStates = initialStates
    }
    
    private init() {
        loadFromDisk()
        
        wipStatesSub = FeedsCoordinator.shared.saveFeedStatesSubject
            .debounce(for: .seconds(0.1), scheduler: DispatchQueue.main)
            .sink { [weak self] in
                Task { @MainActor in
                    self?.wipeNonPinnedStates()
                }
            }
        
        saveToDiskSub = FeedsCoordinator.shared.saveFeedStatesSubject
            .debounce(for: .seconds(1.5), scheduler: DispatchQueue.main)
            .sink { [weak self] in
                Task { @MainActor in
                    self?.saveToDisk()
                }
            }
    }
    
    // MARK: - Public Interface

    public func getFeedStates() -> [LocalFeedState] {
        return states?.localFeedStates ?? []
    }

    public func loadFromDisk() {
        guard let data = UserDefaults.standard.data(forKey: userDefaultsKey),
              let states = try? JSONDecoder().decode(LocalFeedStates.self, from: data) else {
            Task { @MainActor in
                self.states = nil
            }
            return
        }
        Task { @MainActor in
            self.states = states
        }
    }
    
    @MainActor
    public func saveToDisk() {
        guard let states = self.states,
              let encoded = try? JSONEncoder().encode(states) else {
            return
        }
        UserDefaults.standard.set(encoded, forKey: userDefaultsKey)
#if DEBUG
        L.og.debug("💾 Feed states: saveToDisk() - feeds: \(states.localFeedStates.count) -[LOG]-")
#endif
    }
    
    @MainActor
    public func updateFeedState(_ feedState: LocalFeedState) {
        var currentStates = states?.localFeedStates ?? []
        
        // Remove existing state for this feed if it exists
        currentStates.removeAll { $0.cloudFeedId == feedState.cloudFeedId }
        
        // Add the new state
        currentStates.append(feedState)
        
        // Update in-memory state
        states = LocalFeedStates(localFeedStates: currentStates)
    }
    
    @MainActor
    public func feedState(for cloudFeedId: String) -> LocalFeedState? {
        states?.feedState(for: cloudFeedId)
    }
    
    public func wipeMemory() {
        Task { @MainActor in
            states = LocalFeedStates(localFeedStates: [])
        }
    }
    
    @MainActor
    private func wipeNonPinnedStates() {
        let fr = CloudFeed.fetchRequest()
        fr.predicate = NSPredicate(format: "showAsTab == true OR type == \"following\"")
        
        let pinnedFeedIds: Set<String> = Set(((try? viewContext().fetch(fr)) ?? [])
            .compactMap { $0.id?.uuidString })
        
        var currentStates = states?.localFeedStates ?? []
        
        // Remove existing state if not in pinnedFeedIds
        currentStates.removeAll { pinnedFeedIds.contains($0.cloudFeedId) == false }
        
        // Update in-memory state
        states = LocalFeedStates(localFeedStates: currentStates)
#if DEBUG
        L.og.debug("💾 Feed states: non-pinned states wiped")
#endif
    }
}

// MARK: - Convenience Methods
extension LocalFeedStates {
    public func feedState(for cloudFeedId: String) -> LocalFeedState? {
        localFeedStates.first { $0.cloudFeedId == cloudFeedId }
    }
}


// How are Feed states saved?


// 1. App goes to background (scenePhase) -> .saveFeedStates() -> saveFeedStatesSubject
// 2. After 0.1 sec debounce: Wipe all non-pinned feed states
// 3. After 0.5 sec debounce: Save feed state for each NXColumnViewModel: listenForSaveFeedStates -> saveFeedState()
// 4. After 1.5 sec debounce: Save all feed states to NSUserDefaults (LocalFeedStateManager.saveToDiskSub)
