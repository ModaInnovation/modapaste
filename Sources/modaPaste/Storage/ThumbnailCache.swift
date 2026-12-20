import AppKit
import Foundation
import ImageIO

@MainActor
final class ThumbnailCache {
    private let cache = NSCache<NSString, NSImage>()
    private let fullImageCache = NSCache<NSString, NSImage>()

    init(countLimit: Int = 120, totalCostLimit: Int = 24 * 1024 * 1024) {
        cache.countLimit = countLimit
        cache.totalCostLimit = totalCostLimit
        fullImageCache.countLimit = 16
        fullImageCache.totalCostLimit = 48 * 1024 * 1024
    }

    func cachedImage(for path: String) -> NSImage? {
        cache.object(forKey: path as NSString)
    }

    func cachedFullImage(for path: String) -> NSImage? {
        fullImageCache.object(forKey: path as NSString)
    }

    func loadThumbnail(for item: PasteItem, store: HistoryStore) async -> NSImage? {
        guard item.kind == .image else { return nil }
        let cacheKey = item.thumbBlobPath ?? item.imageBlobPath
        guard let cacheKey else { return nil }
        if let existing = cache.object(forKey: cacheKey as NSString) {
            return existing
        }

        let thumbURL = item.thumbBlobPath.flatMap(store.blobURL(for:))
        let imageURL = item.imageBlobPath.flatMap(store.blobURL(for:))
        let maxPixel = ClipboardIngestWorker.maxThumbnailPixelSize

        let loaded: NSImage? = await Task.detached(priority: .userInitiated) {
            if let thumbURL,
               let image = NSImage(contentsOf: thumbURL) {
                return image
            }
            if let imageURL,
               let source = CGImageSourceCreateWithURL(imageURL as CFURL, nil) {
                let options: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: maxPixel,
                    kCGImageSourceShouldCacheImmediately: true,
                ]
                if let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) {
                    return NSImage(
                        cgImage: cgImage,
                        size: NSSize(width: cgImage.width, height: cgImage.height)
                    )
                }
            }
            return nil
        }.value

        if let loaded {
            let cost = max(1, Int(loaded.size.width * loaded.size.height * 4))
            cache.setObject(loaded, forKey: cacheKey as NSString, cost: cost)
        }
        return loaded
    }

    func loadFullImage(for item: PasteItem, store: HistoryStore) async -> (image: NSImage?, byteSize: Int64?) {
        guard item.kind == .image, let path = item.imageBlobPath else {
            return (nil, nil)
        }
        guard let url = store.blobURL(for: path) else {
            return (nil, nil)
        }
        if let existing = fullImageCache.object(forKey: path as NSString) {
            let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value
            return (existing, size)
        }

        let result: (NSImage?, Int64?) = await Task.detached(priority: .userInitiated) {
            let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
            let size = (attrs?[.size] as? NSNumber)?.int64Value
            let image = NSImage(contentsOf: url)
            return (image, size)
        }.value

        if let image = result.0 {
            let cost = max(1, Int(image.size.width * image.size.height * 4))
            fullImageCache.setObject(image, forKey: path as NSString, cost: cost)
        }
        return result
    }

    func evict(paths: [String]) {
        for path in paths {
            cache.removeObject(forKey: path as NSString)
            fullImageCache.removeObject(forKey: path as NSString)
        }
    }

    func evictAll() {
        cache.removeAllObjects()
        fullImageCache.removeAllObjects()
    }
}

@MainActor
final class AppIconCache {
    private let cache = NSCache<NSString, NSImage>()
    private var missingBundleIDs: Set<String> = []

    init(countLimit: Int = 64) {
        cache.countLimit = countLimit
    }

    func cachedIcon(for bundleID: String) -> NSImage? {
        cache.object(forKey: bundleID as NSString)
    }

    func loadIcon(for bundleID: String?) async -> NSImage? {
        guard let raw = bundleID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        if let cached = cache.object(forKey: raw as NSString) {
            return cached
        }
        if missingBundleIDs.contains(raw) {
            return nil
        }

        let loaded: NSImage? = await Task.detached(priority: .utility) {
            guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: raw) else {
                return nil
            }
            let icon = NSWorkspace.shared.icon(forFile: url.path)
            icon.size = NSSize(width: 32, height: 32)
            return icon
        }.value

        if let loaded {
            cache.setObject(loaded, forKey: raw as NSString)
        } else {
            missingBundleIDs.insert(raw)
        }
        return loaded
    }
}
