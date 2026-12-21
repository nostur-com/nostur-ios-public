import CoreData
import ImageIO
import Network
import Nuke
import UIKit

enum BackgroundAvatarPrefetch {
    static let maxDownloads = 10
    static let byteLimit = 2_000_000 / maxDownloads

    static func configuration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.allowsCellularAccess = false
        config.allowsExpensiveNetworkAccess = false
        config.allowsConstrainedNetworkAccess = false
        config.waitsForConnectivity = false
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForResource = 5
        return config
    }

    static func wifi(_ path: NWPath) -> Bool {
        path.status == .satisfied && path.usesInterfaceType(.wifi) &&
            !path.usesInterfaceType(.cellular) && !path.isExpensive && !path.isConstrained
    }

    @MainActor
    static func allowed(_ plan: BackgroundFeedRefresh) -> Bool {
        !Task.isCancelled && UIApplication.shared.applicationState == .background &&
            !SettingsStore.shared.lowDataMode && !ProcessInfo.processInfo.isLowPowerModeEnabled &&
            vpnGuardOK() && BackgroundFeedRefresh.pending(account: AccountsState.shared.activeAccountPublicKey) == plan
    }

    @MainActor
    static func run(plan: BackgroundFeedRefresh, authors: Set<String>, follows: Set<String>, until: Int) async {
        guard allowed(plan) else { return }
        let monitor = NWPathMonitor()
        let paths = AsyncStream<Bool>(bufferingPolicy: .bufferingNewest(1)) { stream in
            monitor.pathUpdateHandler = { path in stream.yield(wifi(path)) }
        }
        monitor.start(queue: DispatchQueue(label: "com.nostur.avatar.wifi", qos: .utility))
        defer { monitor.cancel() }

        // Cancel only this batch on foreground, path loss, expiration or timeout.
        await withTaskGroup(of: Void.self) { group in
            group.addTask { try? await Task.sleep(nanoseconds: 5_000_000_000) }
            group.addTask {
                for await _ in NotificationCenter.default.notifications(named: UIApplication.willEnterForegroundNotification) { break }
            }
            group.addTask {
                for await ok in paths where !ok { break }
            }
            group.addTask(priority: .utility) {
                // Wait for the first path evaluation before doing any database work.
                for _ in 0..<10 {
                    if wifi(monitor.currentPath) { break }
                    guard !Task.isCancelled else { return }
                    try? await Task.sleep(nanoseconds: 50_000_000)
                }
                guard wifi(monitor.currentPath), !Task.isCancelled else { return }
                let context = DataProvider.shared().newTaskContext()
                let candidates = await pictures(plan: plan, authors: authors, until: until, context: context)
                let requests = await feedRequests(candidates, follows: follows, plan: plan)
                guard !requests.isEmpty, wifi(monitor.currentPath), !Task.isCancelled else { return }
                let pipeline = ImageProcessing.shared.pfp
                guard let cache = pipeline.configuration.dataCache as? DataCache else { return }
                let missing = missingOriginals(requests, pipeline: pipeline)
                guard !missing.isEmpty else { return }
                let loader = DataLoader(configuration: configuration())
                loader.prefersIncrementalDelivery = true
                defer { loader.session.invalidateAndCancel() }
                let downloads = ImagePipeline {
                    $0.dataLoader = LimitedDataLoader(underlying: loader, byteLimit: byteLimit)
                    $0.dataLoadingQueue.maxConcurrentOperationCount = 2
                    $0.imageCache = nil
                    $0.dataCache = nil
                    $0.isResumableDataEnabled = false
                }
                await withTaskGroup(of: Void.self) { batch in
                    for request in missing {
                        batch.addTask {
                            guard wifi(monitor.currentPath), await allowed(plan),
                                  let (data, response) = try? await downloads.data(for: request),
                                  response?.url?.scheme == "https", !Task.isCancelled,
                                  store(data, for: request, pipeline: pipeline) else { return }
                            // DataCache normally delays disk writes past task completion.
                            cache.flush(for: pipeline.cache.makeDataCacheKey(for: request))
                        }
                    }
                }
            }
            await group.next()
            group.cancelAll()
        }
    }

    static func pictures(plan: BackgroundFeedRefresh, authors: Set<String>, until: Int,
                         context: NSManagedObjectContext) async -> [(String, URL)] {
        await context.perform {
            guard let blocked = try? CloudBlocked.fetchBlockedPubkeys(context: context) else { return [] }
            let eligible = authors.subtracting(blocked)
            guard !eligible.isEmpty else { return [] }
            let events = Event.fetchRequest()
            // The relay query includes a five-minute overlap for catch-up. Only
            // warm avatars for posts newer than the previous top row.
            let since = max(plan.since + 300, until - 86400)
            var filters = [NSPredicate(format: "created_at > %lld AND created_at <= %lld AND pubkey IN %@ AND kind IN %@ AND flags != %@",
                                        Int64(since), Int64(until), eligible, plan.kinds, "is_update")]
            if plan.includeReplies == false {
                filters.append(NSPredicate(format: "replyToRootId == nil AND replyToId == nil"))
            }
            events.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: filters)
            events.sortDescriptors = [NSSortDescriptor(key: "created_at", ascending: plan.remember == true)]
            events.fetchLimit = 15
            guard let posts = try? context.fetch(events), !posts.isEmpty else { return [] }
            let keys = posts.map(\.pubkey)
            let contacts = Contact.fetchByPubkeys(Set(keys), context: context)
            return keys.compactMap { key in
                guard let url = contacts.first(where: { $0.pubkey == key })?.pictureUrl else { return nil }
                return (key, url)
            }
        }
    }

    @MainActor
    private static func feedRequests(_ candidates: [(String, URL)], follows: Set<String>,
                                     plan: BackgroundFeedRefresh) -> [ImageRequest] {
        guard allowed(plan) else { return [] }
        let policy = SettingsStore.shared.autoDownloadFrom
        return candidates.compactMap { key, url in
            guard url.absoluteString.hasPrefix("https://"), url.host != nil,
                  url.pathExtension.lowercased() != "gif", !blocks().contains(key) else { return nil }
            if !follows.contains(key), policy != AutodownloadLevel.all.rawValue {
                guard policy == AutodownloadLevel.onlyWoT.rawValue,
                      WebOfTrust.shared.theWoTisReady, WebOfTrust.shared.isAllowed(key) else { return nil }
            }
            return pfpImageRequestFor(url)
        }
    }

    static func missingOriginals(_ requests: [ImageRequest], pipeline: ImagePipeline) -> [ImageRequest] {
        var seen = Set<String>()
        var result = [ImageRequest]()
        for request in requests {
            // Nuke looks up the resized avatar first, then strips processors
            // before requesting the original. Never put raw bytes at the resize key.
            var original = request
            original.processors = []
            guard seen.insert(pipeline.cache.makeDataCacheKey(for: original)).inserted,
                  !pipeline.cache.containsData(for: request), !pipeline.cache.containsData(for: original) else { continue }
            result.append(original)
            if result.count == maxDownloads { break }
        }
        return result
    }

    static func store(_ data: Data, for request: ImageRequest, pipeline: ImagePipeline) -> Bool {
        guard request.processors.isEmpty, data.count <= byteLimit,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetStatus(source) == .statusComplete, CGImageSourceGetCount(source) == 1,
              ProfileImageSafety.isSafeImageDimensions(data, policy: .profilePicture),
              !pipeline.cache.containsData(for: request) else { return false }
        pipeline.cache.storeCachedData(data, for: request)
        return true
    }
}
