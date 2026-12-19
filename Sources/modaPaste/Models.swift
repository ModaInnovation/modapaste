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

enum ClipboardKind: String, CaseIterable, Codable, Hashable, Identifiable {
    case text
    case link
    case image

    var id: Self { self }

    var symbol: String {
        switch self {
        case .text: "text.alignleft"
        case .link: "link"
        case .image: "photo"
        }
    }

    var title: String {
        switch self {
        case .text: tr("文本", "Text")
        case .link: tr("链接", "Links")
        case .image: tr("图片", "Images")
        }
    }
}

enum PasteFilter: String, CaseIterable, Identifiable {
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

struct PasteItem: Identifiable, Codable, Hashable {
    let id: UUID
    var kind: ClipboardKind
    var text: String
    var imageData: Data?
    var createdAt: Date
    var isPinned: Bool
    var sourceApp: String?

    init(id: UUID = UUID(), kind: ClipboardKind, text: String, imageData: Data? = nil,
         createdAt: Date = .now, isPinned: Bool = false, sourceApp: String? = nil) {
        self.id = id
        self.kind = kind
        self.text = text
        self.imageData = imageData
        self.createdAt = createdAt
        self.isPinned = isPinned
        self.sourceApp = sourceApp
    }

    var title: String {
        switch kind {
        case .image: tr("图片", "Image")
        case .link, .text: text.isEmpty ? tr("空白内容", "Blank content") : text
        }
    }

    var preview: String {
        switch kind {
        case .image: return tr("图片内容", "Image content")
        case .link, .text:
            let value = text.replacingOccurrences(of: "\n", with: " ")
                .replacingOccurrences(of: "\t", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return value.isEmpty ? tr("空白内容", "Blank content") : value
        }
    }

    var searchableText: String {
        [text, sourceApp ?? "", kind.title].joined(separator: " ").lowercased()
    }

    var fingerprint: String {
        if kind == .image, let imageData {
            return kind.rawValue + imageData.base64EncodedString()
        }
        return kind.rawValue + text
    }

    static func from(pasteboard: NSPasteboard, sourceApp: String?) -> PasteItem? {
        if let value = pasteboard.string(forType: .string), !value.isEmpty {
            let kind: ClipboardKind = URL(string: value)?.scheme != nil ? .link : .text
            return PasteItem(kind: kind, text: value, sourceApp: sourceApp)
        }

        guard let image = NSImage(pasteboard: pasteboard), let tiff = image.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: tiff),
              let png = bitmap.representation(using: .png, properties: [:]) else { return nil }
        return PasteItem(kind: .image, text: "", imageData: png, sourceApp: sourceApp)
    }

    func write(to pasteboard: NSPasteboard) {
        pasteboard.clearContents()
        switch kind {
        case .text, .link:
            pasteboard.setString(text, forType: .string)
        case .image:
            if let imageData {
                pasteboard.setData(imageData, forType: .png)
            }
        }
    }

    func matches(_ query: String) -> Bool {
        query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || searchableText.localizedCaseInsensitiveContains(query.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}
