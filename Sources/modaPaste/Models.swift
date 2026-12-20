import AppKit
import Carbon.HIToolbox
import Foundation
import ModaAppCore
import ModaHotKey

enum PasteHotKeyAction: String, CaseIterable, HotKeyAction {
    case togglePanel

    static let defaultTogglePanelCombo = KeyCombo(
        code: UInt32(kVK_ANSI_V),
        modifiers: UInt32(optionKey | cmdKey),
        name: "V"
    )

    static let storageKey = "modaPaste.shortcuts"
    static let signature: OSType = 0x4D50_5354

    var title: String {
        switch self {
        case .togglePanel:
            tr("打开剪贴板历史", "Open clipboard history")
        }
    }

    var defaultCombo: KeyCombo? {
        switch self {
        case .togglePanel:
            Self.defaultTogglePanelCombo
        }
    }

    @MainActor
    static func makeCenter(
        defaults: UserDefaults = .standard,
        backend: (any HotKeyRegistrationBackend)? = nil
    ) -> HotKeyCenter<PasteHotKeyAction> {
        HotKeyCenter(
            defaults: defaults,
            storageKey: storageKey,
            signature: signature,
            locale: .shared,
            backend: backend
        )
    }
}

enum ClipboardKind: String, CaseIterable, Codable, Hashable, Identifiable, Sendable {
    case text
    case link
    case image
    case file
    case color

    var id: Self { self }

    var symbol: String {
        switch self {
        case .text: "text.alignleft"
        case .link: "link"
        case .image: "photo"
        case .file: "doc"
        case .color: "paintpalette"
        }
    }

    var title: String {
        switch self {
        case .text: tr("文本", "Text")
        case .link: tr("链接", "Links")
        case .image: tr("图片", "Images")
        case .file: tr("文件", "Files")
        case .color: tr("颜色", "Colors")
        }
    }
}

enum PasteFilter: String, CaseIterable, Identifiable, Sendable {
    case all
    case pinned
    case text
    case links
    case images

    var id: Self { self }

    var title: String {
        switch self {
        case .all: tr("全部", "All")
        case .pinned: tr("置顶", "Pinned")
        case .text: tr("文本", "Text")
        case .links: tr("链接", "Links")
        case .images: tr("图片", "Images")
        }
    }
}

struct PasteItem: Identifiable, Codable, Hashable, Sendable {
    let id: UUID
    var kind: ClipboardKind
    var contentHash: String
    var text: String
    var richBlobPath: String?
    var imageBlobPath: String?
    var thumbBlobPath: String?
    var filePaths: [String]
    var colorHex: String?
    var sourceBundleID: String?
    var sourceApp: String?
    var charCount: Int
    var pixelWidth: Int?
    var pixelHeight: Int?
    var isPinned: Bool
    var createdAt: Date
    var lastUsedAt: Date

    init(
        id: UUID = UUID(),
        kind: ClipboardKind,
        contentHash: String? = nil,
        text: String,
        richBlobPath: String? = nil,
        imageBlobPath: String? = nil,
        thumbBlobPath: String? = nil,
        filePaths: [String] = [],
        colorHex: String? = nil,
        sourceBundleID: String? = nil,
        sourceApp: String? = nil,
        charCount: Int? = nil,
        pixelWidth: Int? = nil,
        pixelHeight: Int? = nil,
        isPinned: Bool = false,
        createdAt: Date = .now,
        lastUsedAt: Date? = nil
    ) {
        self.id = id
        self.kind = kind
        self.text = text
        self.richBlobPath = richBlobPath
        self.imageBlobPath = imageBlobPath
        self.thumbBlobPath = thumbBlobPath
        self.filePaths = filePaths
        self.colorHex = colorHex ?? (kind == .color ? ClipboardClassifier.parseColorHex(text) : nil)
        self.sourceBundleID = sourceBundleID
        self.sourceApp = sourceApp
        self.charCount = charCount ?? text.count
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.isPinned = isPinned
        self.createdAt = createdAt
        self.lastUsedAt = lastUsedAt ?? createdAt

        if let contentHash, !contentHash.isEmpty {
            self.contentHash = contentHash
        } else {
            switch kind {
            case .file:
                self.contentHash = ClipboardClassifier.sha256Hex(kind: .file, filePaths: filePaths)
            case .image:
                self.contentHash = ClipboardClassifier.sha256Hex(kind: .image, text: imageBlobPath ?? id.uuidString)
            case .text, .link, .color:
                self.contentHash = ClipboardClassifier.sha256Hex(kind: kind, text: text)
            }
        }
    }

    var title: String {
        switch kind {
        case .image:
            return tr("图片", "Image")
        case .file:
            if filePaths.isEmpty {
                return text.isEmpty ? tr("文件", "File") : text
            }
            if filePaths.count == 1 {
                return URL(fileURLWithPath: filePaths[0]).lastPathComponent
            }
            let first = URL(fileURLWithPath: filePaths[0]).lastPathComponent
            return tr("\(first) 等 \(filePaths.count) 个文件", "\(first) +\(filePaths.count - 1) more")
        case .color:
            return colorHex ?? text
        case .link, .text:
            return text.isEmpty ? tr("空白内容", "Blank content") : text
        }
    }

    var preview: String {
        switch kind {
        case .image:
            return tr("图片内容", "Image content")
        case .file:
            return title
        case .color:
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        case .link, .text:
            let value = text.replacingOccurrences(of: "\n", with: " ")
                .replacingOccurrences(of: "\t", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return value.isEmpty ? tr("空白内容", "Blank content") : value
        }
    }

    var dimensionsLabel: String? {
        guard let pixelWidth, let pixelHeight, pixelWidth > 0, pixelHeight > 0 else {
            return nil
        }
        return "\(pixelWidth) × \(pixelHeight)"
    }

    var blobPaths: [String] {
        [richBlobPath, imageBlobPath, thumbBlobPath].compactMap { $0 }
    }

    var filePathsJSON: String? {
        guard !filePaths.isEmpty,
              let data = try? JSONEncoder().encode(filePaths),
              let json = String(data: data, encoding: .utf8) else {
            return nil
        }
        return json
    }

    var searchableText: String {
        let fileNames = filePaths.map { URL(fileURLWithPath: $0).lastPathComponent }.joined(separator: " ")
        return [text, fileNames, colorHex ?? "", sourceApp ?? "", sourceBundleID ?? "", kind.title]
            .joined(separator: " ")
            .lowercased()
    }

    func matches(_ query: String) -> Bool {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty || searchableText.localizedCaseInsensitiveContains(trimmed)
    }

    /// Global sorting invariant: `(is_pinned DESC, last_used_at DESC)` with deterministic tie-breakers.
    static func sortComparator(_ lhs: PasteItem, _ rhs: PasteItem) -> Bool {
        if lhs.isPinned != rhs.isPinned {
            return lhs.isPinned
        }
        if lhs.lastUsedAt != rhs.lastUsedAt {
            return lhs.lastUsedAt > rhs.lastUsedAt
        }
        if lhs.createdAt != rhs.createdAt {
            return lhs.createdAt > rhs.createdAt
        }
        return lhs.id.uuidString < rhs.id.uuidString
    }

    @discardableResult
    func write(
        to pasteboard: NSPasteboard,
        blobURLResolver: ((String) -> URL?)? = nil,
        plainTextOnly: Bool = false
    ) -> Bool {
        switch kind {
        case .file:
            if !filePaths.isEmpty {
                let existingURLs = filePaths
                    .filter { FileManager.default.fileExists(atPath: $0) }
                    .map { URL(fileURLWithPath: $0) as NSURL }
                guard !existingURLs.isEmpty else {
                    return false
                }
                pasteboard.clearContents()
                return pasteboard.writeObjects(existingURLs)
            }
            guard !text.isEmpty else { return false }
            pasteboard.clearContents()
            return pasteboard.setString(text, forType: .string)

        case .image:
            guard let imageBlobPath,
                  let url = blobURLResolver?(imageBlobPath),
                  let data = try? Data(contentsOf: url),
                  !data.isEmpty else {
                return false
            }
            pasteboard.clearContents()
            return pasteboard.setData(data, forType: .png)

        case .text, .link, .color:
            let richPayload: (Data, NSPasteboard.PasteboardType)?
            if !plainTextOnly,
               let richBlobPath,
               let url = blobURLResolver?(richBlobPath),
               let richData = try? Data(contentsOf: url),
               !richData.isEmpty {
                let ext = url.pathExtension.lowercased()
                if ext == "rtf" {
                    richPayload = (richData, .rtf)
                } else if ext == "html" {
                    richPayload = (richData, .html)
                } else {
                    richPayload = nil
                }
            } else {
                richPayload = nil
            }
            pasteboard.clearContents()
            let ok = pasteboard.setString(text, forType: .string)
            if let (data, type) = richPayload {
                pasteboard.setData(data, forType: type)
            }
            return ok
        }
    }
}
