import AppKit
import UniformTypeIdentifiers

/// 只有此对象创建的目录可被清理。暂存架、拖动会话、剪贴板和粘贴栈各自持有引用。
final class ShelfFolder: Sendable {
    private static let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("com.modainnovation.modapaste.DropShelf", isDirectory: true)
    let url = root.appendingPathComponent(UUID().uuidString, isDirectory: true)

    init() throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    deinit {
        let directory = url
        DispatchQueue.global(qos: .utility).async {
            try? FileManager.default.removeItem(at: directory)
        }
    }

    // Finder 等接收方可能在回调成功之后才打开文件。
    func allowDeferredRead() {
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 300) { [self] in
            withExtendedLifetime(self) {}
        }
    }

    static func cleanAbandonedFolders() {
        let directories = try? FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.creationDateKey]
        )
        for directory in directories ?? [] where UUID(uuidString: directory.lastPathComponent) != nil {
            guard let date = try? directory.resourceValues(forKeys: [.creationDateKey]).creationDate,
                  date.timeIntervalSinceNow < -86_400 else { continue }
            try? FileManager.default.removeItem(at: directory)
        }
    }
}

struct ShelfItem: Identifiable, Sendable {
    let item: PasteItem
    let url: URL?
    let folder: ShelfFolder?
    var id: UUID { item.id }

    var isAvailable: Bool {
        guard let url else { return true }
        return FileManager.default.fileExists(atPath: url.path)
    }

    static func file(_ source: URL, bundleID: String?, in folder: ShelfFolder? = nil) throws -> Self {
        guard source.isFileURL, FileManager.default.fileExists(atPath: source.path) else {
            throw CocoaError(.fileNoSuchFile)
        }
        var owner = folder
        var url = source
        if folder == nil && PasteboardReader.isTemporaryFileURL(source) {
            let copy = try ShelfFolder()
            url = copy.url.appendingPathComponent(source.lastPathComponent)
            try FileManager.default.copyItem(at: source, to: url)
            owner = copy
        }
        let item = PasteItem(kind: .file, text: url.path, filePaths: [url.path], sourceBundleID: bundleID)
        return Self(item: item, url: url, folder: owner)
    }

    static func image(_ data: Data, bundleID: String?) throws -> Self {
        let png = PasteboardReader.usablePNGData(data) ?? ClipboardIngestWorker.convertToPNG(data: data)
        guard let png, ClipboardIngestWorker.isValidImageData(png) else { throw CocoaError(.fileReadCorruptFile) }
        let folder = try ShelfFolder()
        let url = folder.url.appendingPathComponent("Image-\(folder.url.lastPathComponent.prefix(8)).png")
        try png.write(to: url, options: .atomic)
        let size = ImageDownsampler.sourcePixelSize(at: url)
        let item = PasteItem(kind: .image, text: "", sourceBundleID: bundleID,
                             pixelWidth: size?.width, pixelHeight: size?.height)
        return Self(item: item, url: url, folder: folder)
    }

    static func text(_ value: String, bundleID: String?) -> Self {
        let kind = ClipboardClassifier.classifyText(value).kind
        return Self(item: PasteItem(kind: kind, text: value, sourceBundleID: bundleID), url: nil, folder: nil)
    }

    @MainActor
    static func history(_ source: PasteItem, library: ClipboardLibrary) throws -> [Self] {
        switch source.kind {
        case .file:
            return try source.filePaths.map { try file(URL(fileURLWithPath: $0), bundleID: source.sourceBundleID) }
        case .image:
            guard let path = source.imageBlobPath, let url = library.resolvedBlobURL(for: path) else {
                throw CocoaError(.fileNoSuchFile)
            }
            return [try image(Data(contentsOf: url, options: .mappedIfSafe), bundleID: source.sourceBundleID)]
        default:
            let full = library.itemWithFullText(source)
            guard full.hasResidentFullText else { throw CocoaError(.fileReadUnknown) }
            return [text(full.text, bundleID: source.sourceBundleID)]
        }
    }

    static let imageTypes: [NSPasteboard.PasteboardType] = [
        .png, .tiff, .init(UTType.jpeg.identifier), .init(UTType.heic.identifier), .init(UTType.gif.identifier)
    ]
    static let dragTypes = [.fileURL, .URL, .string] + imageTypes
        + NSFilePromiseReceiver.readableDraggedTypes.map { NSPasteboard.PasteboardType($0) }

    static func read(_ value: NSPasteboardItem, bundleID: String?) throws -> Self {
        if let path = value.string(forType: .fileURL), let url = URL(string: path),
           url.isFileURL, FileManager.default.fileExists(atPath: url.path) {
            return try file(url, bundleID: bundleID)
        }
        if let type = value.availableType(from: imageTypes), let data = value.data(forType: type),
           data.count <= ClipboardIngestWorker.maxImageByteCount {
            return try image(data, bundleID: bundleID)
        }
        guard !value.types.contains(.fileURL),
              let text = value.string(forType: .URL) ?? value.string(forType: .string),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              text.utf8.count <= ClipboardIngestWorker.maxTextByteCount else { throw CocoaError(.fileReadUnknown) }
        return Self.text(text, bundleID: bundleID)
    }

    /// 图片同时提供像素和独立文件 URL，支持图像编辑器和 Finder 的多文件拖放。
    func writer(includeImageURL: Bool = true) throws -> NSPasteboardWriting {
        guard isAvailable else { throw CocoaError(.fileNoSuchFile) }
        let writer = NSPasteboardItem()
        if let url {
            if item.kind == .file { return url as NSURL }
            let data = try Data(contentsOf: url, options: .mappedIfSafe)
            writer.setData(data, forType: .png)
            if includeImageURL { writer.setString(url.absoluteString, forType: .fileURL) }
        } else {
            writer.setString(item.text, forType: .string)
            if let link = item.linkURL { writer.setString(link.absoluteString, forType: .URL) }
        }
        return writer
    }

    var shareValue: Any {
        if let url { return url }
        if let link = item.linkURL { return link }
        return item.text
    }

    func thumbnail() -> NSImage? {
        guard let url else { return nil }
        if PasteboardReader.isImageFileURL(url),
           let image = ImageDownsampler.downsampleImage(at: url, maxPixelSize: 128, scale: 2) {
            return image
        }
        return NSWorkspace.shared.icon(forFile: url.path)
    }
}
