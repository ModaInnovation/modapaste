import AppKit
import Foundation
import ImageIO

enum ImageDownsampler {
    static func panelPreviewMaxPixelSize(
        pointSize: CGSize = CGSize(width: 720, height: 480),
        scale: CGFloat = NSScreen.main?.backingScaleFactor ?? 2
    ) -> Int {
        let longest = max(pointSize.width, pointSize.height)
        return max(1, Int((longest * max(scale, 1)).rounded(.up)))
    }

    static func pixelSize(of image: NSImage) -> (width: Int, height: Int) {
        if let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            return (cgImage.width, cgImage.height)
        }
        if let rep = image.representations.max(by: { $0.pixelsWide * $0.pixelsHigh < $1.pixelsWide * $1.pixelsHigh }) {
            return (max(rep.pixelsWide, 1), max(rep.pixelsHigh, 1))
        }
        return (max(Int(image.size.width.rounded(.up)), 1), max(Int(image.size.height.rounded(.up)), 1))
    }

    static func cacheCost(of image: NSImage) -> Int {
        let size = pixelSize(of: image)
        return max(1, size.width * size.height * 4)
    }

    static func sourcePixelSize(at url: URL) -> (width: Int, height: Int)? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else {
            return nil
        }
        let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
        let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
        guard width > 0, height > 0 else { return nil }
        return (width, height)
    }

    static func downsampleCGImage(at url: URL, maxPixelSize: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let pixelCap = max(1, maxPixelSize)
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: pixelCap,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    static func downsampleImage(at url: URL, maxPixelSize: Int, scale: CGFloat = NSScreen.main?.backingScaleFactor ?? 2) -> NSImage? {
        guard let cgImage = downsampleCGImage(at: url, maxPixelSize: maxPixelSize) else { return nil }
        let pointScale = max(scale, 1)
        return NSImage(
            cgImage: cgImage,
            size: NSSize(
                width: CGFloat(cgImage.width) / pointScale,
                height: CGFloat(cgImage.height) / pointScale
            )
        )
    }
}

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

    /// 底部卡片的图片区约 200pt 宽，已存的缩略图不够清晰，从原图按此尺寸解码。
    static let cardPixelSize = 440

    func loadThumbnail(for item: PasteItem, store: HistoryStore, card: Bool = false) async -> NSImage? {
        guard item.kind == .image else { return nil }
        guard let path = (card ? item.imageBlobPath : nil) ?? item.thumbBlobPath ?? item.imageBlobPath else { return nil }
        let cacheKey = card ? "card:\(path)" : path
        if let existing = cache.object(forKey: cacheKey as NSString) {
            return existing
        }

        let thumbURL = item.thumbBlobPath.flatMap(store.blobURL(for:))
        let imageURL = item.imageBlobPath.flatMap(store.blobURL(for:))
        let maxPixel = card ? Self.cardPixelSize : ClipboardIngestWorker.maxThumbnailPixelSize
        let sources = (card ? [imageURL, thumbURL] : [thumbURL, imageURL]).compactMap { $0 }

        let loaded: NSImage? = await Task.detached(priority: .userInitiated) {
            for url in sources {
                if let image = ImageDownsampler.downsampleImage(at: url, maxPixelSize: maxPixel) {
                    return image
                }
            }
            return nil
        }.value

        if let loaded {
            cache.setObject(loaded, forKey: cacheKey as NSString, cost: ImageDownsampler.cacheCost(of: loaded))
        }
        return loaded
    }

    func loadFullImage(
        for item: PasteItem,
        store: HistoryStore,
        maxPixelSize: Int = ImageDownsampler.panelPreviewMaxPixelSize()
    ) async -> (image: NSImage?, byteSize: Int64?) {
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
            let image = ImageDownsampler.downsampleImage(at: url, maxPixelSize: maxPixelSize)
            return (image, size)
        }.value

        if let image = result.0 {
            fullImageCache.setObject(image, forKey: path as NSString, cost: ImageDownsampler.cacheCost(of: image))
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
