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
                let previews = await context.perform {
                    upcoming(plan: plan, authors: authors, until: until, context: context).flatMap { post -> [(String, URL)] in
                        guard [1,20].contains(post.kind), !post.isMutedByWords,
                              !post.fastTags.contains(where: { $0.0 == "content-warning" || ($0.0 == "t" && $0.1.lowercased() == "nsfw") })
                        else { return [] }
                        return post.fastTags.compactMap(feedThumbnail).prefix(4).map { (post.pubkey, $0) }
                    }
                }
                let thumbnails = await feedRequests(previews, follows: follows, plan: plan, thumbnail: true)
                guard wifi(monitor.currentPath), !Task.isCancelled else { return }
                let avatars = ImageProcessing.shared.pfp
                let content = ImageProcessing.shared.content
                let missing = missingOriginals(requests, pipeline: avatars).map { ($0, avatars, false) }
                    + missingOriginals(thumbnails, pipeline: content).prefix(5).map { ($0, content, true) }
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
                    for (request, pipeline, thumbnail) in missing {
                        guard let cache = pipeline.configuration.dataCache as? DataCache else { continue }
                        batch.addTask {
                            guard wifi(monitor.currentPath), await allowed(plan),
                                  let (data, response) = try? await downloads.data(for: request),
                                  response?.url?.scheme == "https", wifi(monitor.currentPath), await allowed(plan),
                                  store(data, for: request, pipeline: pipeline, thumbnail: thumbnail) else { return }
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

    // Call only from the owning context.
    static func upcoming(plan: BackgroundFeedRefresh, authors: Set<String>, until: Int,
                         context: NSManagedObjectContext) -> [Event] {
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
        return (try? context.fetch(events)) ?? []
    }

    static func pictures(plan: BackgroundFeedRefresh, authors: Set<String>, until: Int,
                         context: NSManagedObjectContext) async -> [(String, URL)] {
        await context.perform {
            let posts = upcoming(plan: plan, authors: authors, until: until, context: context)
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
                                     plan: BackgroundFeedRefresh, thumbnail: Bool = false) -> [ImageRequest] {
        guard allowed(plan) else { return [] }
        let policy = SettingsStore.shared.autoDownloadFrom
        return candidates.compactMap { key, url in
            guard url.absoluteString.hasPrefix("https://"), url.host != nil,
                  url.pathExtension.lowercased() != "gif", !blocks().contains(key) else { return nil }
            if !follows.contains(key), policy != AutodownloadLevel.all.rawValue {
                guard policy == AutodownloadLevel.onlyWoT.rawValue,
                      WebOfTrust.shared.theWoTisReady, WebOfTrust.shared.isAllowed(key) else { return nil }
            }
            return thumbnail ? ImageRequest(url: url) : pfpImageRequestFor(url)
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

    static func store(_ data: Data, for request: ImageRequest, pipeline: ImagePipeline, thumbnail: Bool = false) -> Bool {
        guard request.processors.isEmpty, data.count <= byteLimit,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetStatus(source) == .statusComplete, CGImageSourceGetCount(source) == 1,
              ProfileImageSafety.isSafeImageDimensions(data, policy: .profilePicture),
              !pipeline.cache.containsData(for: request) else { return false }
        if thumbnail {
            guard let metadata = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let width = metadata[kCGImagePropertyPixelWidth] as? Int,
                  let height = metadata[kCGImagePropertyPixelHeight] as? Int,
                  max(width, height) <= 1024 else { return false }
        }
        pipeline.cache.storeCachedData(data, for: request)
        return true
    }
}
