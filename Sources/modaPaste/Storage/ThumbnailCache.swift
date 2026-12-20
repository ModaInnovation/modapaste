import AppKit
import Foundation
import ImageIO

@MainActor
final class ThumbnailCache {
    private let cache = NSCache<NSString, NSImage>()

    init(countLimit: Int = 120, totalCostLimit: Int = 24 * 1024 * 1024) {
        cache.countLimit = countLimit
        cache.totalCostLimit = totalCostLimit
    }

    func cachedImage(for path: String) -> NSImage? {
        cache.object(forKey: path as NSString)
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

    func evict(paths: [String]) {
        for path in paths {
            cache.removeObject(forKey: path as NSString)
        }
    }

    func evictAll() {
        cache.removeAllObjects()
    }
}
