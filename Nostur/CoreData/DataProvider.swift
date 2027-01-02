//
//  DataProvider.swift
//  Nostur
//
//  Created by Fabian Lachman on 27/01/2023.
//

import CoreData
import Combine

class DataProvider: ObservableObject {
    
    var subscriptions = Set<AnyCancellable>()
    /// Emitted after another process or CloudKit changes a persistent store.
    /// Consumers refetch the values they need instead of relying on a particular
    /// registered managed object to publish a SwiftUI change.
    let cloudStoreRemoteChangeSubject = PassthroughSubject<Void, Never>()
    
    // Debounced save to disk, 8 seconds.
    public func saveToDisk(_ saveContext: SaveContext = .all, completion: (() -> Void)? = nil) {
#if DEBUG
        L.og.debug("💾💾 saveToDisk requested -[LOG]-")
#endif
        self.saveToDiskSubject.send((saveContext, completion))
    }
    
    public func saveToDiskNow(_ saveContext: SaveContext = .all, completion: (() -> Void)? = nil) {
        self._saveToDisk(saveContext, completion: completion)
    }
    
    private var saveToDiskSubject = PassthroughSubject<(SaveContext, (() -> Void)?), Never>()
    
    public var bgStored: NSManagedObjectContext? // IMPORTING, PREPARING, TRANSFORMING FOR VIEW
    
    /// A shared data provider for use within the main app bundle.
    static let live = DataProvider()
    
    /// A data provider for use with canvas previews.
    static let preview: DataProvider = {
        let provider = DataProvider(inMemory: true)
        return provider
    }()
    
    private let inMemory: Bool
    private var notificationToken: NSObjectProtocol?
    private var cloudKitEventToken: NSObjectProtocol?
    private let cloudKitImportsLock = NSLock()
    private var activeCloudKitImports: Set<UUID> = []

    #if DEBUG
    func simulateImport(_ id: UUID, active: Bool) {
        cloudKitImportsLock.withLock {
            if active { activeCloudKitImports.insert(id) }
            else { activeCloudKitImports.remove(id) }
        }
    }
    #endif

    var hasActiveCloudKitImport: Bool {
        cloudKitImportsLock.withLock { !activeCloudKitImports.isEmpty }
    }

    // CloudKit schedules imports. Give an import already in flight a brief
    // chance to finish without holding up background refresh indefinitely.
    func waitForActiveCloudKitImports() async {
        let deadline = ProcessInfo.processInfo.systemUptime + 2
        while cloudKitImportsLock.withLock({ !activeCloudKitImports.isEmpty }),
              ProcessInfo.processInfo.systemUptime < deadline, !Task.isCancelled {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }
    
    private init(inMemory: Bool = false) {
        self.inMemory = inMemory
        
        saveToDiskSubject
            .debounce(for: .seconds(8.0), scheduler: RunLoop.main)
            .sink { [unowned self] (saveContextType, completion) in
                self._saveToDisk(saveContextType, completion: completion)
            }
            .store(in: &subscriptions)
    }
    
    var databaseProblem = false
    var databaseProblemDescription:String = ""
    
    /// A persistent container to set up the Core Data stack.
    lazy var container: NSPersistentCloudKitContainer = {
        /// - Tag: persistentContainer
        let container = NSPersistentCloudKitContainer(name: "NosturCloud")
        
#if NOSTUR_PERF
        let defaultDirectoryURL = FeedBenchmark.storeDirectory
#else
        let defaultDirectoryURL = NSPersistentContainer.defaultDirectoryURL()
#endif
        
        // Create a store description for a local store
        let localStoreLocation = defaultDirectoryURL.appendingPathComponent("Nostur.sqlite")
        let localStoreDescription = NSPersistentStoreDescription(url: localStoreLocation)
        localStoreDescription.configuration = "Local"
            
        // Create a store description for a CloudKit-backed local store
        let cloudStoreLocation = defaultDirectoryURL.appendingPathComponent("NosturCloud.sqlite")
        let cloudStoreDescription = NSPersistentStoreDescription(url: cloudStoreLocation)
        cloudStoreDescription.configuration = "Cloud"
        cloudStoreDescription.setOption(true as NSNumber, forKey: NSPersistentHistoryTrackingKey)
        cloudStoreDescription.setOption(true as NSNumber, forKey: NSPersistentStoreRemoteChangeNotificationPostOptionKey)

        
        if inMemory {
            // Previews still need both model configurations. Two SQLite stores
            // cannot share /dev/null reliably on Mac Catalyst, so use actual
            // in-memory stores and keep their distinct description URLs.
            localStoreDescription.type = NSInMemoryStoreType
            cloudStoreDescription.type = NSInMemoryStoreType
        }
        else {
#if DEBUG
            L.og.info("🚀🚀🚀🚀🚀🚀🚀🚀🚀🚀🚀🚀🚀🚀🚀 \(localStoreDescription.url?.absoluteString ?? "") -[LOG]-")
#endif
            localStoreDescription.setOption(FileProtectionType.completeUntilFirstUserAuthentication as NSObject, forKey: NSPersistentStoreFileProtectionKey)
            cloudStoreDescription.setOption(FileProtectionType.completeUntilFirstUserAuthentication as NSObject, forKey: NSPersistentStoreFileProtectionKey)
#if !NOSTUR_PERF
            cloudStoreDescription.cloudKitContainerOptions = NSPersistentCloudKitContainerOptions(containerIdentifier: "iCloud.com.nostur.data")
#endif
        }
        
        // Update the container's list of store descriptions
        container.persistentStoreDescriptions = [cloudStoreDescription, localStoreDescription]

        cloudKitEventToken = NotificationCenter.default.addObserver(
            forName: NSPersistentCloudKitContainer.eventChangedNotification,
            object: container,
            queue: nil
        ) { [weak self] notification in
            guard let self,
                  let event = notification.userInfo?[NSPersistentCloudKitContainer.eventNotificationUserInfoKey]
                    as? NSPersistentCloudKitContainer.Event,
                  event.type == .import else { return }
            self.cloudKitImportsLock.withLock {
                if event.endDate == nil {
                    self.activeCloudKitImports.insert(event.identifier)
                } else {
                    self.activeCloudKitImports.remove(event.identifier)
                }
            }
        }
            
        // Load both stores
        var newError:NSError?
        container.loadPersistentStores { storeDescription, error in
            newError = error as NSError?
        }
        if newError != nil {
            self.databaseProblem = true
            self.databaseProblemDescription = newError?.userInfo.description ?? ""
            
            localStoreDescription.url = URL(fileURLWithPath: "/dev/null")
            cloudStoreDescription.url = URL(fileURLWithPath: "/dev/null")
            
            container.loadPersistentStores { storeDescription, error in
                if let error = error as NSError? {
                    L.og.error("Unresolved error \(error), \(error.userInfo)")
                }
            }
        }
        
        container.viewContext.automaticallyMergesChangesFromParent = true
        container.viewContext.mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy
        container.viewContext.undoManager = nil
        container.viewContext.name = "nostur-viewContext"

        self.notificationToken = NotificationCenter.default.addObserver(
            forName: .NSPersistentStoreRemoteChange,
            object: container.persistentStoreCoordinator,
            queue: nil
        ) { [weak self] _ in
            self?.cloudStoreRemoteChangeSubject.send()
        }
        
        return container
    }()
    
    lazy var bg: NSManagedObjectContext = {
        #if DEBUG
        if ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PREVIEWS"] == "1" {
            return container.viewContext
        }
        #endif
        if let bgStored {
            return bgStored
        }
        
        // bg is child of store
        let newBG = container.newBackgroundContext() // 74 MB
        
        // Or: bg is child of viewContext: 100 MB instead of 74 MB
//        let newBG = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
//        newBG.parent = container.viewContext
        
        newBG.automaticallyMergesChangesFromParent = true
        newBG.mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy
        newBG.undoManager = nil
        newBG.name = "nostur-bg-context"
        self.bgStored = newBG
        return newBG
    }()
    
    lazy var viewContext: NSManagedObjectContext = {
        return container.viewContext
    }()
    
    /// Creates and configures a private queue context.
    public func newTaskContext() -> NSManagedObjectContext {
        // Create a private queue context.
        /// - Tag: newBackgroundContext
        let taskContext = container.newBackgroundContext()
        taskContext.automaticallyMergesChangesFromParent = true
        taskContext.mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy
        // Set unused undoManager to nil for macOS (it is nil by default on iOS)
        // to reduce resource requirements.
        taskContext.undoManager = nil
        return taskContext
    }
    
    private func _saveToDisk(_ saveContextType: SaveContext, completion: (() -> Void)? = nil) { // TODO: replace all viewContext.save() with this save
#if DEBUG
        L.og.debug("💾💾 DataProvider.shared()_saveToDisk -[LOG]-")
#endif
        if saveContextType == .viewContext {
            self._viewContextSave(completion)
        }
        else if saveContextType == .bgContext {
            self._bgContextSave(completion)
        }
        else if saveContextType == .all {
            self._bgContextSave {
                self._viewContextSave(completion)
            }
        }
    }
    
    private func _bgContextSave(_ completion: (() -> Void)? = nil) {
        let bg = self.bgStored ?? self.bg

        // The caller's thread says nothing about whether it owns this private
        // queue context. Backlog timeouts, for example, arrive on their own
        // serial queue. Every read and save must therefore be scheduled through
        // the context, including debug-only access to registeredObjects.
        bg.perform {
#if DEBUG
            L.og.debug("💾💾 BG: Registered objects: \(bg.registeredObjects.count) -[LOG]-")
#endif
            if bg.hasChanges {
                do {
                    try bg.save()
                }
                catch {
                    L.og.error("🔴🔴 Could not save bgContext \(error)")
                }
            }

            completion?()
        }
    }
    
    private func _viewContextSave(_ completion: (() -> Void)? = nil) {
        self.container.viewContext.perform {
#if DEBUG
            L.og.debug("💾💾 VIEWCONTEXT: Registered objects: \(self.container.viewContext.registeredObjects.count) -[LOG]-")
#endif
            if self.container.viewContext.hasChanges {
                try? self.container.viewContext.save()
#if DEBUG
                L.og.debug("💾💾💾💾 Saved to disk / iCloud 💾💾💾💾 -[LOG]-")
#endif
            }
            completion?()
        }
    }

    // 254    468.00 ms    0.9%    254.00 ms                static DataProvider.shared()
    static func shared() -> DataProvider {
        // Use an in-memory store for previews
        #if DEBUG
        if ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PREVIEWS"] == "1" {
            return DataProvider.preview
        }
        #endif
        return DataProvider.live
    }
    
    public enum SaveContext {
        case bgContext
        case viewContext
        case all
    }
}

func viewContext() -> NSManagedObjectContext {
    DataProvider.shared().viewContext
}

func bg() -> NSManagedObjectContext {
    (DataProvider.shared().bgStored ?? DataProvider.shared().bg) // .bg lazy computed, so may have thread contention issues when used a lot, try to directly access .bgStored here.
}

func context() -> NSManagedObjectContext {
    if Thread.isMainThread {
        return DataProvider.shared().viewContext
    }
    else {
        return (DataProvider.shared().bgStored ?? DataProvider.shared().bg)
    }
}
