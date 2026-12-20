//
//  NXPostsFeedPrefetcher.swift
//  Nostur
//
//  Created by Fabian Lachman on 03/08/2024.
//

import Foundation
import UIKit
import Nuke

private func prefetchPosts(at paths: [IndexPath], sectionCounts: [Int], posts: [NRPost], leadingRows: Int) -> [NRPost] {
    let mapping = NXFeedIndexMapping(
        sectionCounts: sectionCounts, itemCount: posts.count,
        leadingNonPostRows: leadingRows, trailingNonPostRows: NXFeedIndexMapping.paginationRowCount
    )
    return paths.compactMap { path in
        guard let index = mapping.itemIndex(for: path) else { return nil }
        return posts[index]
    }
}

class NXPostsFeedPrefetcher: NSObject, UICollectionViewDataSourcePrefetching {
        
    weak var columnViewModel: NXColumnViewModel?
    var imageRequestTargetSize: CGSize?
    
    func collectionView(_ collectionView: UICollectionView, prefetchItemsAt indexPaths: [IndexPath]) {
        guard let columnViewModel, case .posts(let nrPosts) = columnViewModel.viewState else {
            return
        }
        let imageRequestTargetSize = imageRequestTargetSize
        
        let counts = (0..<collectionView.numberOfSections).map { collectionView.numberOfItems(inSection: $0) }
        let postsForIndexPaths = prefetchPosts(at: indexPaths, sectionCounts: counts, posts: nrPosts,
                                               leadingRows: columnViewModel.feedLeadingNonPostRowCount)
        guard !postsForIndexPaths.isEmpty else { return }
        
        bg().perform { [weak columnViewModel] in
            guard columnViewModel != nil else { return }
            
            var imageRequests: [ImageRequest] = []
            var imageRequestsPFP: [ImageRequest] = []
            
            for item in postsForIndexPaths {
                if !item.missingPs.isEmpty {
                    QueuedFetcher.shared.enqueue(pTags: item.missingPs)
#if DEBUG
                    L.fetching.debug("🟠🟠 Prefetcher: \(item.missingPs.count) missing contacts (event.pubkey or event.pTags) for: \(item.id)")
#endif
                }

                // Resolve repost contents before their rows enter the viewport. This avoids
                // replacing the estimated-height placeholder while the user can see it.
                if item.isRepost,
                   item.noteRowAttributes.firstQuote == nil,
                   let firstQuoteId = item.firstQuoteId {
                    EventRelationsQueue.shared.addAwaitingEvent(item.event, debugInfo: "NXPostsFeedPrefetcher.repost")
                    QueuedFetcher.shared.enqueue(id: firstQuoteId)
                }
                
                // Everything below here is image or link preview fetching, skip if low data mode
                guard !SettingsStore.shared.lowDataMode else { continue }
                
                if let pictureUrl = item.contact.pictureUrl, pictureUrl.absoluteString.prefix(7) != "http://" {
                    imageRequestsPFP.append(pfpImageRequestFor(pictureUrl))
                }
                
                imageRequestsPFP.append(contentsOf: item
                    .parentPosts
                    .compactMap { $0.contact.pictureUrl }
                    .filter { $0.absoluteString.prefix(7) != "http://" }
                    .map { pfpImageRequestFor($0) }
                )
                
                for element in item.contentElements {
                    switch element {
                    case .image(let mediaContent):
                        if mediaContent.url.scheme == "blossom" || mediaContent.url.absoluteString.prefix(7) == "http://" { continue }
                        // SHOULD BE SAME AS IN MediaViewVM:
                        imageRequests.append(makeImageRequest(
                            mediaContent.url,
                            label: "prefetch",
                            targetSize: MediaFrameLayout.rowTargetSize(
                                for: mediaContent.dimensions,
                                feedTarget: imageRequestTargetSize
                            )
                        ))
                    case .imageGrid(let items):
                        let gridTargetSize = imageRequestTargetSize.map {
                            gridImageRequestTargetSize(for: $0, columnCount: items.count == 3 ? 3 : 2)
                        }
                        for mediaContent in items.prefix(4) {
                            if mediaContent.url.scheme == "blossom" || mediaContent.url.absoluteString.prefix(7) == "http://" { continue }
                            imageRequests.append(makeImageRequest(
                                mediaContent.url,
                                label: "prefetch",
                                targetSize: gridTargetSize,
                                contentMode: .aspectFill,
                                crop: true
                            ))
                        }
                    default:
                        continue
                    }
                }
                
                // TODO: do parent posts if replies is enabled (PostOrThread)
                //                for parentPost in item.parentPosts {
                //                    // Same as above
                //                    // for element in parentPost.contentElements { }
                //                }
                
                for url in item.linkPreviewURLs.filter({ $0.absoluteString.prefix(7) != "http://" }) {
                    fetchMetaTags(url: url) { result in
                        do {
                            let tags = try result.get()
                            if !tags.isEmpty {
                                LinkPreviewCache.shared.cache.setObject(for: url, value: tags)
#if DEBUG
                                L.og.debug("✓✓ Loaded link preview meta tags from \(url) -[LOG]-")
#endif
                            }
                        }
                        catch { }
                    }
                }
            }
            
            guard !SettingsStore.shared.lowDataMode else { return }
#if DEBUG
            L.og.debug("☘️☘️ Prefetching \(imageRequests.count) + \(imageRequestsPFP.count) -[LOG]-")
#endif
            if !imageRequests.isEmpty {
                ImageProcessing.shared.contentPrefetcher.startPrefetching(with: imageRequests)
            }
            if !imageRequestsPFP.isEmpty {
                ImageProcessing.shared.pfpPrefetcher.startPrefetching(with: imageRequestsPFP)
            }
        }
    }
    
    func collectionView(_ collectionView: UICollectionView, cancelPrefetchingForItemsAt indexPaths: [IndexPath]) {
        guard let columnViewModel, case .posts(let nrPosts) = columnViewModel.viewState else {
            return
        }
        let imageRequestTargetSize = imageRequestTargetSize
        
        let counts = (0..<collectionView.numberOfSections).map { collectionView.numberOfItems(inSection: $0) }
        let postsForIndexPaths = prefetchPosts(at: indexPaths, sectionCounts: counts, posts: nrPosts,
                                               leadingRows: columnViewModel.feedLeadingNonPostRowCount)
        guard !postsForIndexPaths.isEmpty else { return }
        
        bg().perform { [weak columnViewModel] in
            guard columnViewModel != nil else { return }
            
            var imageRequests: [ImageRequest] = []
            var imageRequestsPFP: [ImageRequest] = []
            
            for item in postsForIndexPaths {
                
                if !item.missingPs.isEmpty {
                    QueuedFetcher.shared.dequeue(pTags: item.missingPs)
                }
                
                // Everything below here is image or link preview fetching, skip if low data mode
                guard !SettingsStore.shared.lowDataMode else { continue }
                
                if let pictureUrl = item.contact.pictureUrl, pictureUrl.absoluteString.prefix(7) != "http://" {
                    imageRequestsPFP.append(pfpImageRequestFor(pictureUrl))
                }
                
                imageRequestsPFP.append(contentsOf: item
                    .parentPosts
                    .compactMap { $0.contact.pictureUrl }
                    .filter { $0.absoluteString.prefix(7) != "http://" }
                    .map { pfpImageRequestFor($0) }
                )
                
                for element in item.contentElements {
                    switch element {
                    case .image(let mediaContent):
                        if mediaContent.url.scheme == "blossom" || mediaContent.url.absoluteString.prefix(7) == "http://" { continue }
                        // SHOULD BE SAME AS IN MediaViewVM:
                        imageRequests.append(makeImageRequest(
                            mediaContent.url,
                            label: "cancel prefetch",
                            targetSize: MediaFrameLayout.rowTargetSize(
                                for: mediaContent.dimensions,
                                feedTarget: imageRequestTargetSize
                            )
                        ))
                    case .imageGrid(let items):
                        let gridTargetSize = imageRequestTargetSize.map {
                            gridImageRequestTargetSize(for: $0, columnCount: items.count == 3 ? 3 : 2)
                        }
                        for mediaContent in items.prefix(4) {
                            if mediaContent.url.scheme == "blossom" || mediaContent.url.absoluteString.prefix(7) == "http://" { continue }
                            imageRequests.append(makeImageRequest(
                                mediaContent.url,
                                label: "cancel prefetch",
                                targetSize: gridTargetSize,
                                contentMode: .aspectFill,
                                crop: true
                            ))
                        }
                    default:
                        continue
                    }
                }
                
                // TODO: do parent posts if replies is enabled (PostOrThread)
                //                for parentPost in item.parentPosts {
                //                    // Same as above
                //                    // for element in parentPost.contentElements { }
                //                }
            }
            
            guard !SettingsStore.shared.lowDataMode else { return }
            if !imageRequests.isEmpty {
                ImageProcessing.shared.contentPrefetcher.stopPrefetching(with: imageRequests)
            }
            if !imageRequestsPFP.isEmpty {
                ImageProcessing.shared.pfpPrefetcher.stopPrefetching(with: imageRequestsPFP)
            }
        }
    }
}


class NXPostsFeedTablePrefetcher: NSObject, UITableViewDataSourcePrefetching {
        
    weak var columnViewModel: NXColumnViewModel?
    var imageRequestTargetSize: CGSize?
    
    func tableView(_ tableView: UITableView, prefetchRowsAt indexPaths: [IndexPath]) {
        guard let columnViewModel, case .posts(let nrPosts) = columnViewModel.viewState else {
            return
        }
        let imageRequestTargetSize = imageRequestTargetSize
        
        let counts = (0..<tableView.numberOfSections).map { tableView.numberOfRows(inSection: $0) }
        let postsForIndexPaths = prefetchPosts(at: indexPaths, sectionCounts: counts, posts: nrPosts,
                                               leadingRows: columnViewModel.feedLeadingNonPostRowCount)
        guard !postsForIndexPaths.isEmpty else { return }
        
        bg().perform { [weak columnViewModel] in
            guard columnViewModel != nil else { return }
            
            var imageRequests: [ImageRequest] = []
            var imageRequestsPFP: [ImageRequest] = []
            
            for item in postsForIndexPaths {
                if !item.missingPs.isEmpty {
                    QueuedFetcher.shared.enqueue(pTags: item.missingPs)
#if DEBUG
                    L.fetching.debug("🟠🟠 Prefetcher: \(item.missingPs.count) missing contacts (event.pubkey or event.pTags) for: \(item.id)")
#endif
                }

                // Resolve repost contents before their rows enter the viewport. This avoids
                // replacing the estimated-height placeholder while the user can see it.
                if item.isRepost,
                   item.noteRowAttributes.firstQuote == nil,
                   let firstQuoteId = item.firstQuoteId {
                    EventRelationsQueue.shared.addAwaitingEvent(item.event, debugInfo: "NXPostsFeedTablePrefetcher.repost")
                    QueuedFetcher.shared.enqueue(id: firstQuoteId)
                }
                
                // Everything below here is image or link preview fetching, skip if low data mode
                guard !SettingsStore.shared.lowDataMode else { continue }
                
                if let pictureUrl = item.contact.pictureUrl, pictureUrl.absoluteString.prefix(7) != "http://" {
                    imageRequestsPFP.append(pfpImageRequestFor(pictureUrl))
                }
                
                imageRequestsPFP.append(contentsOf: item
                    .parentPosts
                    .compactMap { $0.contact.pictureUrl }
                    .filter { $0.absoluteString.prefix(7) != "http://" }
                    .map { pfpImageRequestFor($0) }
                )
                
                for element in item.contentElements {
                    switch element {
                    case .image(let mediaContent):
                        if mediaContent.url.scheme == "blossom" || mediaContent.url.absoluteString.prefix(7) == "http://" { continue }
                        // SHOULD BE SAME AS IN MediaViewVM:
                        imageRequests.append(makeImageRequest(
                            mediaContent.url,
                            label: "prefetch",
                            targetSize: MediaFrameLayout.rowTargetSize(
                                for: mediaContent.dimensions,
                                feedTarget: imageRequestTargetSize
                            )
                        ))
                    case .imageGrid(let items):
                        let gridTargetSize = imageRequestTargetSize.map {
                            gridImageRequestTargetSize(for: $0, columnCount: items.count == 3 ? 3 : 2)
                        }
                        for mediaContent in items.prefix(4) {
                            if mediaContent.url.scheme == "blossom" || mediaContent.url.absoluteString.prefix(7) == "http://" { continue }
                            imageRequests.append(makeImageRequest(
                                mediaContent.url,
                                label: "prefetch",
                                targetSize: gridTargetSize,
                                contentMode: .aspectFill,
                                crop: true
                            ))
                        }
                    default:
                        continue
                    }
                }
                
                // TODO: do parent posts if replies is enabled (PostOrThread)
                //                for parentPost in item.parentPosts {
                //                    // Same as above
                //                    // for element in parentPost.contentElements { }
                //                }
                
                for url in item.linkPreviewURLs.filter({ $0.absoluteString.prefix(7) != "http://" }) {
                    fetchMetaTags(url: url) { result in
                        do {
                            let tags = try result.get()
                            if !tags.isEmpty {
                                LinkPreviewCache.shared.cache.setObject(for: url, value: tags)
#if DEBUG
                                L.og.debug("✓✓ Loaded link preview meta tags from \(url)")
#endif
                            }
                        }
                        catch { }
                    }
                }
            }
            
            guard !SettingsStore.shared.lowDataMode else { return }
#if DEBUG
            L.og.debug("☘️☘️ Prefetching \(imageRequests.count) + \(imageRequestsPFP.count) -[LOG]-")
#endif
            if !imageRequests.isEmpty {
                ImageProcessing.shared.contentPrefetcher.startPrefetching(with: imageRequests)
            }
            if !imageRequestsPFP.isEmpty {
                ImageProcessing.shared.pfpPrefetcher.startPrefetching(with: imageRequestsPFP)
            }
        }
    }
    
    func tableView(_ tableView: UITableView, cancelPrefetchingForRowsAt indexPaths: [IndexPath]) {
        guard let columnViewModel, case .posts(let nrPosts) = columnViewModel.viewState else {
            return
        }
        let imageRequestTargetSize = imageRequestTargetSize
        
        let counts = (0..<tableView.numberOfSections).map { tableView.numberOfRows(inSection: $0) }
        let postsForIndexPaths = prefetchPosts(at: indexPaths, sectionCounts: counts, posts: nrPosts,
                                               leadingRows: columnViewModel.feedLeadingNonPostRowCount)
        guard !postsForIndexPaths.isEmpty else { return }
        
        bg().perform { [weak columnViewModel] in
            guard columnViewModel != nil else { return }
            
            var imageRequests: [ImageRequest] = []
            var imageRequestsPFP: [ImageRequest] = []
            
            for item in postsForIndexPaths {
                
                if !item.missingPs.isEmpty {
                    QueuedFetcher.shared.dequeue(pTags: item.missingPs)
                }
                
                // Everything below here is image or link preview fetching, skip if low data mode
                guard !SettingsStore.shared.lowDataMode else { continue }
                
                if let pictureUrl = item.contact.pictureUrl, pictureUrl.absoluteString.prefix(7) != "http://" {
                    imageRequestsPFP.append(pfpImageRequestFor(pictureUrl))
                }
                
                imageRequestsPFP.append(contentsOf: item
                    .parentPosts
                    .compactMap { $0.contact.pictureUrl }
                    .filter { $0.absoluteString.prefix(7) != "http://" }
                    .map { pfpImageRequestFor($0) }
                )
                
                for element in item.contentElements {
                    switch element {
                    case .image(let mediaContent):
                        if mediaContent.url.scheme == "blossom" || mediaContent.url.absoluteString.prefix(7) == "http://" { continue }
                        // SHOULD BE SAME AS IN MediaViewVM:
                        imageRequests.append(makeImageRequest(
                            mediaContent.url,
                            label: "cancel prefetch",
                            targetSize: MediaFrameLayout.rowTargetSize(
                                for: mediaContent.dimensions,
                                feedTarget: imageRequestTargetSize
                            )
                        ))
                    case .imageGrid(let items):
                        let gridTargetSize = imageRequestTargetSize.map {
                            gridImageRequestTargetSize(for: $0, columnCount: items.count == 3 ? 3 : 2)
                        }
                        for mediaContent in items.prefix(4) {
                            if mediaContent.url.scheme == "blossom" || mediaContent.url.absoluteString.prefix(7) == "http://" { continue }
                            imageRequests.append(makeImageRequest(
                                mediaContent.url,
                                label: "cancel prefetch",
                                targetSize: gridTargetSize,
                                contentMode: .aspectFill,
                                crop: true
                            ))
                        }
                    default:
                        continue
                    }
                }
                
                // TODO: do parent posts if replies is enabled (PostOrThread)
                //                for parentPost in item.parentPosts {
                //                    // Same as above
                //                    // for element in parentPost.contentElements { }
                //                }
            }
            
            guard !SettingsStore.shared.lowDataMode else { return }
            if !imageRequests.isEmpty {
                ImageProcessing.shared.contentPrefetcher.stopPrefetching(with: imageRequests)
            }
            if !imageRequestsPFP.isEmpty {
                ImageProcessing.shared.pfpPrefetcher.stopPrefetching(with: imageRequestsPFP)
            }
        }
    }
}
