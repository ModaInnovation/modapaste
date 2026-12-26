import AppKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

struct AppAttribution: Equatable, Sendable {
    let bundleID: String?
    let name: String?
}

extension AppAttribution {
    init?(_ app: NSRunningApplication?) {
        guard let app else { return nil }
        self.init(bundleID: app.bundleIdentifier, name: app.localizedName)
    }
}

/// Lightweight pasteboard data access so tests can stub TIFF/PNG reads without AppKit synthesis.
protocol PasteboardTypedDataReading {
    func data(forType dataType: NSPasteboard.PasteboardType) -> Data?
}

extension NSPasteboard: PasteboardTypedDataReading {}

struct CapturedPasteboardPayload: Sendable {
    enum Content: Sendable {
        case files([String])
        case image(data: Data, isPNG: Bool)
        case text(String, richData: Data?, richExtension: String?)
    }

    let content: Content
    let fallbackContent: Content?
    let sourceApp: String?
    let sourceBundleID: String?
    let capturedAt: Date

    init(content: Content, fallbackContent: Content? = nil, sourceApp: String?, sourceBundleID: String?, capturedAt: Date) {
        self.content = content
        self.fallbackContent = fallbackContent
        self.sourceApp = sourceApp
        self.sourceBundleID = sourceBundleID
        self.capturedAt = capturedAt
    }
}

enum PasteboardReader {
    private static let pngSignature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
    private static let pureImageBundleIDs: Set<String> = [
        "com.apple.preview", "com.apple.screencaptureui", "com.apple.screenshot.launcher",
        "com.apple.photos", "com.apple.imagecapture", "com.adobe.photoshop", "com.adobe.illustrator",
        "com.figma.desktop", "com.bohemiancoding.sketch3", "com.pixelmatorteam.pixelmator",
        "com.pixelmatorteam.pixelmator.x", "com.seriflabs.affinityphoto", "com.seriflabs.affinityphoto2",
        "com.seriflabs.affinitydesigner", "com.seriflabs.affinitydesigner2", "cc.ffitch.shottr",
        "pl.maketheweb.cleanshotx", "com.modainnovation.modashot", "com.liuliu.snipaste",
        "com.techsmith.snagit", "com.plasq.skitch",
    ]
    private static let tabularOrRTFFlavors: Set<String> = [
        "public.rtf", "com.apple.rtfd", "com.apple.flat-rtfd",
        "public.tab-separated-values-text", "public.comma-separated-values-text",
        NSPasteboard.PasteboardType.rtf.rawValue.lowercased(),
        NSPasteboard.PasteboardType.tabularText.rawValue.lowercased(),
    ]
    private static let officeFlavorPrefixes = ["com.microsoft.excel", "com.apple.iwork.", "org.openxmlformats."]
    private static let knownImageExtensions: Set<String> = [
        "png", "jpg", "jpeg", "gif", "webp", "heic", "heif", "bmp", "tif", "tiff", "svg", "avif", "ico",
    ]
    private static let imageFormatQueryKeys: Set<String> = ["format", "fm", "f", "ext", "type", "output", "image_format"]
    private static let extensionlessImageCDNHosts: Set<String> = [
        "images.unsplash.com", "plus.unsplash.com", "pbs.twimg.com",
        "lh3.googleusercontent.com", "lh4.googleusercontent.com", "lh5.googleusercontent.com", "lh6.googleusercontent.com",
        "images.pexels.com", "images.ctfassets.net", "res.cloudinary.com", "miro.medium.com",
        "cdn.discordapp.com", "media.discordapp.net", "avatars.githubusercontent.com",
        "user-images.githubusercontent.com", "private-user-images.githubusercontent.com", "camo.githubusercontent.com",
        "i.imgur.com", "i.redd.it", "preview.redd.it", "cdn.sanity.io", "img.youtube.com", "i.ytimg.com",
    ]
    private static let htmlNoiseRegexes: [NSRegularExpression] = [
        #"<(head|style|script)\b[^>]*>.*?</\1>"#,
        #"<!--.*?-->"#,
    ].map { try! NSRegularExpression(pattern: $0, options: [.caseInsensitive, .dotMatchesLineSeparators]) }
    private static let htmlTagRegex = try! NSRegularExpression(pattern: #"<[^>]+>"#)

    @MainActor
    static func readPayload(
        from pasteboard: NSPasteboard,
        filterSensitiveContent: Bool,
        ignoreSecrets: Bool = true,
        customIgnoredBundleIDs: Set<String>,
        frontmostApp: NSRunningApplication? = NSWorkspace.shared.frontmostApplication,
        attributedApp: AppAttribution? = nil,
        capturedAt: Date = .now,
        dataSource: PasteboardTypedDataReading? = nil
    ) -> CapturedPasteboardPayload? {
        let dataSource = dataSource ?? pasteboard
        let effectiveFrontmostBundleID: String? = (attributedApp != nil) ? attributedApp?.bundleID : frontmostApp?.bundleIdentifier
        let sourceBundleID = PrivacyPolicy.resolveSourceBundleID(
            pasteboard: pasteboard,
            frontmostBundleID: effectiveFrontmostBundleID
        )
        let pasteboardTypes = PrivacyPolicy.allPasteboardTypes(in: pasteboard)
        guard !PrivacyPolicy.shouldBlock(
            pasteboardTypes: pasteboardTypes,
            sourceBundleID: sourceBundleID,
            filterSensitiveContent: filterSensitiveContent,
            customIgnoredBundleIDs: customIgnoredBundleIDs
        ) else { return nil }

        let sourceApp = resolveSourceAppName(sourceBundleID: sourceBundleID, frontmostApp: frontmostApp, attributedApp: attributedApp)
        func makePayload(_ content: CapturedPasteboardPayload.Content, fallback: CapturedPasteboardPayload.Content? = nil) -> CapturedPasteboardPayload {
            CapturedPasteboardPayload(content: content, fallbackContent: fallback, sourceApp: sourceApp, sourceBundleID: sourceBundleID, capturedAt: capturedAt)
        }

        let fileURLs = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
        let pngData = dataSource.data(forType: .png).flatMap { $0.isEmpty ? nil : $0 }
        let usablePNG = usablePNGData(pngData)

        // Priority 1: Finder file URLs (unless a single non-Finder temp/image URL accompanies PNG data).
        if let fileURLs, !fileURLs.isEmpty {
            let paths = fileURLs.map(\.path)
            let isFinder = sourceBundleID?.caseInsensitiveCompare("com.apple.finder") == .orderedSame
            if !isFinder, fileURLs.count == 1, let usablePNG,
               (isTemporaryFileURL(fileURLs[0]) || isImageFileURL(fileURLs[0])) {
                return makePayload(.image(data: usablePNG, isPNG: true), fallback: .files(paths))
            }
            return makePayload(.files(paths))
        }

        // Priority 2 vs 3: Text (when no image is present, or when positive text/document/tabular evidence accompanies an image).
        let rawText = pasteboard.string(forType: .string)
        let htmlData = dataSource.data(forType: .html).flatMap { $0.isEmpty ? nil : $0 }
        // Skip TIFF when a valid in-limit PNG is already present. Requesting `.tiff` from a PNG-only
        // pasteboard makes AppKit synthesize a large bitmap on the main thread.
        let tiffData: Data? = usablePNG == nil
            ? dataSource.data(forType: .tiff).flatMap { $0.isEmpty ? nil : $0 }
            : nil
        let otherImageData = (pngData == nil && tiffData == nil) ? firstOtherImageData(from: dataSource, types: pasteboardTypes) : nil
        let hasAnyImage = pngData != nil || tiffData != nil || otherImageData != nil

        if let value = rawText, !hasAnyImage || shouldPrioritizeTextOverImage(text: value, pasteboardTypes: pasteboardTypes, htmlData: htmlData, sourceBundleID: sourceBundleID) {
            guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  value.utf8.count <= ClipboardIngestWorker.maxTextByteCount,
                  !(ignoreSecrets && PrivacyPolicy.containsHighConfidenceSecret(value)) else { return nil }
            let (richData, richExtension) = readRichPayload(from: dataSource, htmlData: htmlData)
            return makePayload(.text(value, richData: richData, richExtension: richExtension))
        }

        // Image data without main-actor decoding or TIFF conversion.
        if let usablePNG {
            return makePayload(.image(data: usablePNG, isPNG: true))
        }
        if let pngData, pngData.count <= ClipboardIngestWorker.maxImageByteCount {
            let fallback: CapturedPasteboardPayload.Content? = (tiffData?.count ?? .max) <= ClipboardIngestWorker.maxImageByteCount
                ? tiffData.map { .image(data: $0, isPNG: false) } : nil
            return makePayload(.image(data: pngData, isPNG: true), fallback: fallback)
        }
        if let tiffData {
            guard tiffData.count <= ClipboardIngestWorker.maxImageByteCount else { return nil }
            return makePayload(.image(data: tiffData, isPNG: false))
        }
        if let otherImageData {
            guard otherImageData.count <= ClipboardIngestWorker.maxImageByteCount else { return nil }
            return makePayload(.image(data: otherImageData, isPNG: false))
        }
        if let pngData {
            guard pngData.count <= ClipboardIngestWorker.maxImageByteCount else { return nil }
            return makePayload(.image(data: pngData, isPNG: true))
        }
        return nil
    }

    static func usablePNGData(_ data: Data?) -> Data? {
        guard let data, !data.isEmpty,
              data.count <= ClipboardIngestWorker.maxImageByteCount,
              hasPNGSignature(data) else { return nil }
        return data
    }

    static func isPureImageApp(bundleID: String?) -> Bool {
        bundleID.map { !$0.isEmpty && pureImageBundleIDs.contains($0.lowercased()) } ?? false
    }

    static func shouldPrioritizeTextOverImage(
        text: String,
        pasteboardTypes: Set<String>,
        htmlData: Data? = nil,
        sourceBundleID: String?
    ) -> Bool {
        guard hasMeaningfulText(text), !isPureImageApp(bundleID: sourceBundleID) else { return false }
        if hasTabularOrRTFFlavor(in: pasteboardTypes) { return true }
        if let htmlData, !htmlData.isEmpty, !isBareImageURLOrFilename(text), htmlHasNonImageMeaningfulText(htmlData) {
            return true
        }
        return false
    }

    static func hasPNGSignature(_ data: Data) -> Bool {
        data.count >= pngSignature.count && data.prefix(pngSignature.count).elementsEqual(pngSignature)
    }

    private static func hasMeaningfulText(_ text: String) -> Bool {
        !text.replacingOccurrences(of: "\u{FFFC}", with: "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private static func hasTabularOrRTFFlavor(in types: Set<String>) -> Bool {
        types.contains { raw in
            let lower = raw.lowercased()
            return tabularOrRTFFlavors.contains(lower) || officeFlavorPrefixes.contains(where: lower.hasPrefix)
        }
    }

    private static func isImageExtension(_ ext: String) -> Bool {
        let lower = ext.lowercased()
        guard !lower.isEmpty else { return false }
        return knownImageExtensions.contains(lower) || (UTType(filenameExtension: lower)?.conforms(to: .image) == true)
    }

    static func isBareImageURLOrFilename(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.rangeOfCharacter(from: .newlines) == nil,
              !trimmed.contains("\t") else { return false }
        if trimmed.lowercased().hasPrefix("data:image/") { return true }
        if trimmed.rangeOfCharacter(from: .whitespaces) == nil,
           let components = URLComponents(string: trimmed),
           let scheme = components.scheme?.lowercased(),
           (scheme == "http" || scheme == "https"),
           let host = components.host?.lowercased(), !host.isEmpty {
            if isImageExtension(URL(fileURLWithPath: components.path).pathExtension) { return true }
            if let items = components.queryItems, items.contains(where: { item in
                guard imageFormatQueryKeys.contains(item.name.lowercased()), let value = item.value?.lowercased() else { return false }
                return value.hasPrefix("image/") || isImageExtension(value)
            }) { return true }
            if extensionlessImageCDNHosts.contains(host) || (host.hasPrefix("images.") && components.path.count > 1) { return true }
            if host == "github.com", components.path.hasPrefix("/user-attachments/assets/") { return true }
            return false
        }
        guard trimmed.count <= 512 else { return false }
        return isImageExtension(URL(fileURLWithPath: trimmed).pathExtension)
    }

    private static func htmlHasNonImageMeaningfulText(_ htmlData: Data) -> Bool {
        let slice = htmlData.prefix(256 * 1024)
        guard var html = String(data: slice, encoding: .utf8) ?? String(data: slice, encoding: .utf16) else { return false }
        for regex in htmlNoiseRegexes {
            html = regex.stringByReplacingMatches(in: html, range: NSRange(html.startIndex..<html.endIndex, in: html), withTemplate: " ")
        }
        var text = htmlTagRegex.stringByReplacingMatches(in: html, range: NSRange(html.startIndex..<html.endIndex, in: html), withTemplate: " ")
        for (entity, replacement) in [("&nbsp;", " "), ("&amp;", "&"), ("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&#39;", "'")] {
            text = text.replacingOccurrences(of: entity, with: replacement)
        }
        let visible = text.replacingOccurrences(of: "\u{FFFC}", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
        return !visible.isEmpty && !isBareImageURLOrFilename(visible)
    }

    private static func readRichPayload(from dataSource: PasteboardTypedDataReading, htmlData: Data?) -> (Data?, String?) {
        if let rtf = dataSource.data(forType: .rtf), !rtf.isEmpty, rtf.count <= ClipboardIngestWorker.maxRichBlobByteCount {
            return (rtf, "rtf")
        }
        if let htmlData, !htmlData.isEmpty, htmlData.count <= ClipboardIngestWorker.maxRichBlobByteCount {
            return (htmlData, "html")
        }
        return (nil, nil)
    }

    private static func firstOtherImageData(from dataSource: PasteboardTypedDataReading, types: Set<String>) -> Data? {
        let excluded: Set<String> = [NSPasteboard.PasteboardType.png.rawValue, NSPasteboard.PasteboardType.tiff.rawValue]
        for rawType in types.sorted() where !excluded.contains(rawType) && (UTType(rawType)?.conforms(to: .image) == true) {
            if let data = dataSource.data(forType: NSPasteboard.PasteboardType(rawType)), !data.isEmpty { return data }
        }
        return nil
    }

    static func resolveSourceAppName(
        sourceBundleID: String?,
        frontmostApp: NSRunningApplication?,
        attributedApp: AppAttribution? = nil
    ) -> String? {
        guard let sourceBundleID, !sourceBundleID.isEmpty else {
            return attributedApp != nil ? attributedApp?.name : frontmostApp?.localizedName
        }
        if let attributedApp {
            if attributedApp.bundleID?.caseInsensitiveCompare(sourceBundleID) == .orderedSame,
               let name = attributedApp.name, !name.isEmpty {
                return name
            }
        } else if let frontmostApp, frontmostApp.bundleIdentifier?.caseInsensitiveCompare(sourceBundleID) == .orderedSame {
            return frontmostApp.localizedName
        }
        if let name = NSRunningApplication.runningApplications(withBundleIdentifier: sourceBundleID).first?.localizedName, !name.isEmpty {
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
    static let maxImageByteCount = 20 * 1024 * 1024
    static let maxTextByteCount = 1 * 1024 * 1024
    static let maxRichBlobByteCount = 4 * 1024 * 1024

    private let store: HistoryStore

    init(store: HistoryStore) {
        self.store = store
    }

    func ingest(_ payload: CapturedPasteboardPayload, into targetStore: HistoryStore? = nil) -> PasteItem? {
        guard let result = ingestReservingBlobs(payload, into: targetStore) else { return nil }
        result.reservation.release()
        return result.item
    }

    func ingestReservingBlobs(
        _ payload: CapturedPasteboardPayload,
        into targetStore: HistoryStore? = nil
    ) -> (item: PasteItem, reservation: BlobReservation)? {
        let destination = targetStore ?? store
        let reservation = BlobReservation(store: destination)
        if let item = ingestContent(payload.content, payload: payload, into: destination, reservation: reservation) {
            return (item, reservation)
        }
        if let fallback = payload.fallbackContent,
           let item = ingestContent(fallback, payload: payload, into: destination, reservation: reservation) {
            return (item, reservation)
        }
        reservation.release()
        return nil
    }

    private func ingestContent(
        _ content: CapturedPasteboardPayload.Content,
        payload: CapturedPasteboardPayload,
        into destination: HistoryStore,
        reservation: BlobReservation
    ) -> PasteItem? {
        switch content {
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
                into: destination,
                reservation: reservation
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
            guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  value.utf8.count <= Self.maxTextByteCount else {
                return nil
            }
            let classification = ClipboardClassifier.classifyText(value)
            let hash = ClipboardClassifier.sha256Hex(kind: classification.kind, text: value)
            var richBlobPath: String?
            if let richData,
               let richExtension,
               !richData.isEmpty,
               richData.count <= Self.maxRichBlobByteCount {
                let relativePath = "\(HistoryStore.blobsDirectoryName)/\(hash).\(richExtension)"
                reservation.add(relativePath)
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
        into store: HistoryStore,
        reservation: BlobReservation? = nil
    ) -> ProcessedImageArtifacts? {
        guard !rawData.isEmpty, rawData.count <= maxImageByteCount else { return nil }
        let pngData: Data
        if isPNG {
            guard isValidImageData(rawData) else { return nil }
            pngData = rawData
        } else if let converted = convertToPNG(data: rawData),
                  converted.count <= maxImageByteCount,
                  isValidImageData(converted) {
            pngData = converted
        } else {
            return nil
        }

        let hash = ClipboardClassifier.sha256Hex(kind: .image, payload: pngData)
        let imageRelPath = "\(HistoryStore.blobsDirectoryName)/\(hash).png"
        let ownReservation = reservation == nil ? BlobReservation(store: store) : nil
        let activeReservation = reservation ?? ownReservation
        defer { ownReservation?.release() }

        activeReservation?.add(imageRelPath)
        do {
            try store.writeBlob(data: pngData, relativePath: imageRelPath)
        } catch {
            return nil
        }

        let metadata = extractMetadataAndThumbnail(fromPNG: pngData, maxPixelSize: maxThumbnailPixelSize)
        var thumbRelPath: String?
        if let jpegData = metadata.thumbnailJPEG {
            let candidate = "\(HistoryStore.thumbsDirectoryName)/\(hash).jpg"
            activeReservation?.add(candidate)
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
        if let source = CGImageSourceCreateWithData(data as CFData, nil),
           let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) {
            let mutableData = NSMutableData()
            if let destination = CGImageDestinationCreateWithData(
                mutableData,
                UTType.png.identifier as CFString,
                1,
                nil
            ) {
                CGImageDestinationAddImage(destination, cgImage, nil)
                if CGImageDestinationFinalize(destination) {
                    return mutableData as Data
                }
            }
        }
        if let bitmap = NSBitmapImageRep(data: data),
           let png = bitmap.representation(using: .png, properties: [:]) {
            return png
        }
        return nil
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
