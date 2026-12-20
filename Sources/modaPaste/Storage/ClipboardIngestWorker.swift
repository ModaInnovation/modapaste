import AppKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

struct CapturedPasteboardPayload: Sendable {
    enum Content: Sendable {
        case files([String])
        case image(data: Data, isPNG: Bool)
        case text(String, richData: Data?, richExtension: String?)
    }

    let content: Content
    let sourceApp: String?
    let sourceBundleID: String?
    let capturedAt: Date
}

enum PasteboardReader {
    @MainActor
    static func readPayload(
        from pasteboard: NSPasteboard,
        filterSensitiveContent: Bool,
        customIgnoredBundleIDs: Set<String>,
        frontmostApp: NSRunningApplication? = NSWorkspace.shared.frontmostApplication,
        capturedAt: Date = .now
    ) -> CapturedPasteboardPayload? {
        let sourceBundleID = PrivacyPolicy.resolveSourceBundleID(
            pasteboard: pasteboard,
            frontmostBundleID: frontmostApp?.bundleIdentifier
        )
        if PrivacyPolicy.shouldBlock(
            pasteboard: pasteboard,
            sourceBundleID: sourceBundleID,
            filterSensitiveContent: filterSensitiveContent,
            customIgnoredBundleIDs: customIgnoredBundleIDs
        ) {
            return nil
        }

        let sourceApp = resolveSourceAppName(
            sourceBundleID: sourceBundleID,
            frontmostApp: frontmostApp
        )

        let fileURLs = pasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL]
        let pngData = pasteboard.data(forType: .png)

        // Priority 1: Finder file URLs (unless a single non-Finder temp/image URL accompanies valid PNG data).
        if let fileURLs, !fileURLs.isEmpty {
            let isFinder = sourceBundleID?.caseInsensitiveCompare("com.apple.finder") == .orderedSame
            if !isFinder,
               fileURLs.count == 1,
               let pngData,
               !pngData.isEmpty,
               ClipboardIngestWorker.isValidImageData(pngData),
               (isTemporaryFileURL(fileURLs[0]) || isImageFileURL(fileURLs[0])) {
                return CapturedPasteboardPayload(
                    content: .image(data: pngData, isPNG: true),
                    sourceApp: sourceApp,
                    sourceBundleID: sourceBundleID,
                    capturedAt: capturedAt
                )
            }

            let paths = fileURLs.map(\.path)
            return CapturedPasteboardPayload(
                content: .files(paths),
                sourceApp: sourceApp,
                sourceBundleID: sourceBundleID,
                capturedAt: capturedAt
            )
        }

        // Priority 2: Image data (PNG / TIFF).
        if let pngData, !pngData.isEmpty, ClipboardIngestWorker.isValidImageData(pngData) {
            return CapturedPasteboardPayload(
                content: .image(data: pngData, isPNG: true),
                sourceApp: sourceApp,
                sourceBundleID: sourceBundleID,
                capturedAt: capturedAt
            )
        }
        if let tiffData = pasteboard.data(forType: .tiff), !tiffData.isEmpty {
            return CapturedPasteboardPayload(
                content: .image(data: tiffData, isPNG: false),
                sourceApp: sourceApp,
                sourceBundleID: sourceBundleID,
                capturedAt: capturedAt
            )
        }

        // Priority 3: Text (with optional RTF / HTML rich blob).
        if let value = pasteboard.string(forType: .string), !value.isEmpty {
            let richData: Data?
            let richExtension: String?
            if let rtf = pasteboard.data(forType: .rtf), !rtf.isEmpty {
                richData = rtf
                richExtension = "rtf"
            } else if let html = pasteboard.data(forType: .html), !html.isEmpty {
                richData = html
                richExtension = "html"
            } else {
                richData = nil
                richExtension = nil
            }
            return CapturedPasteboardPayload(
                content: .text(value, richData: richData, richExtension: richExtension),
                sourceApp: sourceApp,
                sourceBundleID: sourceBundleID,
                capturedAt: capturedAt
            )
        }

        // Fallback: non-PNG/TIFF pasteboard image representation.
        if let image = NSImage(pasteboard: pasteboard),
           let tiff = image.tiffRepresentation,
           !tiff.isEmpty {
            return CapturedPasteboardPayload(
                content: .image(data: tiff, isPNG: false),
                sourceApp: sourceApp,
                sourceBundleID: sourceBundleID,
                capturedAt: capturedAt
            )
        }

        return nil
    }

    static func resolveSourceAppName(
        sourceBundleID: String?,
        frontmostApp: NSRunningApplication?
    ) -> String? {
        guard let sourceBundleID, !sourceBundleID.isEmpty else {
            return frontmostApp?.localizedName
        }
        if let frontmostApp,
           let frontmostID = frontmostApp.bundleIdentifier,
           frontmostID.caseInsensitiveCompare(sourceBundleID) == .orderedSame {
            return frontmostApp.localizedName
        }
        if let running = NSRunningApplication.runningApplications(withBundleIdentifier: sourceBundleID).first,
           let name = running.localizedName,
           !name.isEmpty {
            return name
        }
        return PrivacyPolicy.displayName(forBundleID: sourceBundleID)
    }

    static func isTemporaryFileURL(_ url: URL) -> Bool {
        let path = url.standardizedFileURL.path
        let prefixes = [
            "/var/folders/",
            "/private/var/folders/",
            "/tmp/",
            "/private/tmp/",
            FileManager.default.temporaryDirectory.standardizedFileURL.path,
        ]
        return prefixes.contains { prefix in
            let normalized = prefix.hasSuffix("/") ? prefix : prefix + "/"
            return path.hasPrefix(normalized)
        }
    }

    static func isImageFileURL(_ url: URL) -> Bool {
        let ext = url.pathExtension
        guard !ext.isEmpty, let type = UTType(filenameExtension: ext) else {
            return false
        }
        return type.conforms(to: .image)
    }
}

struct ProcessedImageArtifacts: Sendable {
    let contentHash: String
    let imageBlobPath: String
    let thumbBlobPath: String?
    let pixelWidth: Int?
    let pixelHeight: Int?
}

actor ClipboardIngestWorker {
    static let maxThumbnailPixelSize = 164

    private let store: HistoryStore

    init(store: HistoryStore) {
        self.store = store
    }

    func ingest(_ payload: CapturedPasteboardPayload, into targetStore: HistoryStore? = nil) -> PasteItem? {
        let destination = targetStore ?? store
        switch payload.content {
        case .files(let paths):
            guard !paths.isEmpty else { return nil }
            let hash = ClipboardClassifier.sha256Hex(kind: .file, filePaths: paths)
            let displaySummary = paths.map { URL(fileURLWithPath: $0).lastPathComponent }.joined(separator: ", ")
            return PasteItem(
                kind: .file,
                contentHash: hash,
                text: displaySummary,
                filePaths: paths,
                sourceBundleID: payload.sourceBundleID,
                sourceApp: payload.sourceApp,
                charCount: displaySummary.count,
                createdAt: payload.capturedAt,
                lastUsedAt: payload.capturedAt
            )

        case .image(let rawData, let isPNG):
            guard let artifacts = Self.processAndStoreImage(
                rawData: rawData,
                isPNG: isPNG,
                into: destination
            ) else { return nil }
            return PasteItem(
                kind: .image,
                contentHash: artifacts.contentHash,
                text: "",
                imageBlobPath: artifacts.imageBlobPath,
                thumbBlobPath: artifacts.thumbBlobPath,
                sourceBundleID: payload.sourceBundleID,
                sourceApp: payload.sourceApp,
                charCount: 0,
                pixelWidth: artifacts.pixelWidth,
                pixelHeight: artifacts.pixelHeight,
                createdAt: payload.capturedAt,
                lastUsedAt: payload.capturedAt
            )

        case .text(let value, let richData, let richExtension):
            guard !value.isEmpty else { return nil }
            let classification = ClipboardClassifier.classifyText(value)
            let hash = ClipboardClassifier.sha256Hex(kind: classification.kind, text: value)
            var richBlobPath: String?
            if let richData, let richExtension, !richData.isEmpty {
                let relativePath = "\(HistoryStore.blobsDirectoryName)/\(hash).\(richExtension)"
                if (try? destination.writeBlob(data: richData, relativePath: relativePath)) != nil {
                    richBlobPath = relativePath
                }
            }
            return PasteItem(
                kind: classification.kind,
                contentHash: hash,
                text: value,
                richBlobPath: richBlobPath,
                colorHex: classification.colorHex,
                sourceBundleID: payload.sourceBundleID,
                sourceApp: payload.sourceApp,
                charCount: value.count,
                createdAt: payload.capturedAt,
                lastUsedAt: payload.capturedAt
            )
        }
    }

    static func isValidImageData(_ data: Data) -> Bool {
        guard !data.isEmpty,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int,
              let height = props[kCGImagePropertyPixelHeight] as? Int else {
            return false
        }
        return width > 0 && height > 0
    }

    static func processAndStoreImage(
        rawData: Data,
        isPNG: Bool,
        into store: HistoryStore
    ) -> ProcessedImageArtifacts? {
        guard !rawData.isEmpty else { return nil }
        let pngData: Data
        if isPNG {
            guard isValidImageData(rawData) else { return nil }
            pngData = rawData
        } else if let converted = convertToPNG(data: rawData), isValidImageData(converted) {
            pngData = converted
        } else {
            return nil
        }

        let hash = ClipboardClassifier.sha256Hex(kind: .image, payload: pngData)
        let imageRelPath = "\(HistoryStore.blobsDirectoryName)/\(hash).png"
        do {
            try store.writeBlob(data: pngData, relativePath: imageRelPath)
        } catch {
            return nil
        }

        let metadata = extractMetadataAndThumbnail(fromPNG: pngData, maxPixelSize: maxThumbnailPixelSize)
        var thumbRelPath: String?
        if let jpegData = metadata.thumbnailJPEG {
            let candidate = "\(HistoryStore.thumbsDirectoryName)/\(hash).jpg"
            if (try? store.writeBlob(data: jpegData, relativePath: candidate)) != nil {
                thumbRelPath = candidate
            }
        }

        return ProcessedImageArtifacts(
            contentHash: hash,
            imageBlobPath: imageRelPath,
            thumbBlobPath: thumbRelPath,
            pixelWidth: metadata.width,
            pixelHeight: metadata.height
        )
    }

    static func convertToPNG(data: Data) -> Data? {
        if let bitmap = NSBitmapImageRep(data: data),
           let png = bitmap.representation(using: .png, properties: [:]) {
            return png
        }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            return nil
        }
        let mutableData = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            mutableData,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }
        CGImageDestinationAddImage(destination, cgImage, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return mutableData as Data
    }

    static func extractMetadataAndThumbnail(
        fromPNG data: Data,
        maxPixelSize: Int = maxThumbnailPixelSize
    ) -> (width: Int?, height: Int?, thumbnailJPEG: Data?) {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            return (nil, nil, nil)
        }
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let width = properties?[kCGImagePropertyPixelWidth] as? Int
        let height = properties?[kCGImagePropertyPixelHeight] as? Int

        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let cgThumb = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return (width, height, nil)
        }

        let jpegData = encodeJPEG(cgImage: cgThumb, quality: 0.78)
        return (width, height, jpegData)
    }

    private static func encodeJPEG(cgImage: CGImage, quality: CGFloat) -> Data? {
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            output,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }
        let options: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: quality,
        ]
        CGImageDestinationAddImage(destination, cgImage, options as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }
}
