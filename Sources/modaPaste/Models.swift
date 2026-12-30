import AppKit
import Carbon.HIToolbox
import Foundation
import ModaAppCore
import ModaDesign
import ModaHotKey

enum PasteHotKeyAction: String, CaseIterable, HotKeyAction {
    case togglePanel
    case togglePasteStack
    case pasteNextFromStack

    static let defaultTogglePanelCombo = KeyCombo(
        code: UInt32(kVK_ANSI_V),
        modifiers: UInt32(optionKey | cmdKey),
        name: "V"
    )

    static let defaultTogglePasteStackCombo = KeyCombo(
        code: UInt32(kVK_ANSI_C),
        modifiers: UInt32(optionKey | shiftKey | cmdKey),
        name: "C"
    )

    static let defaultPasteNextFromStackCombo = KeyCombo(
        code: UInt32(kVK_ANSI_V),
        modifiers: UInt32(optionKey | shiftKey | cmdKey),
        name: "V"
    )

    static let storageKey = "modaPaste.shortcuts"
    static let migrationWave3BKey = "modaPaste.shortcuts.migratedWave3B"
    static let signature: OSType = 0x4D50_5354

    var title: String {
        switch self {
        case .togglePanel:
            tr("打开剪贴板历史", "Open clipboard history")
        case .togglePasteStack:
            tr("开关粘贴栈", "Toggle Paste Stack")
        case .pasteNextFromStack:
            tr("从粘贴栈粘贴下一项", "Paste next from stack")
        }
    }

    var defaultCombo: KeyCombo? {
        switch self {
        case .togglePanel:
            Self.defaultTogglePanelCombo
        case .togglePasteStack:
            Self.defaultTogglePasteStackCombo
        case .pasteNextFromStack:
            Self.defaultPasteNextFromStackCombo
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
            backend: backend,
            migrateLoaded: { bindings, store in
                guard !store.bool(forKey: migrationWave3BKey) else { return }
                store.set(true, forKey: migrationWave3BKey)
                let used = Set(bindings.values)
                for action in [PasteHotKeyAction.togglePasteStack, .pasteNextFromStack] {
                    if bindings[action] == nil, let combo = action.defaultCombo, !used.contains(combo) {
                        bindings[action] = combo
                    }
                }
            }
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
    case files
    case colors

    var id: Self { self }

    var symbol: String {
        switch self {
        case .all: "clock"
        case .pinned: "pin"
        case .text: ClipboardKind.text.symbol
        case .links: ClipboardKind.link.symbol
        case .images: ClipboardKind.image.symbol
        case .files: ClipboardKind.file.symbol
        case .colors: ClipboardKind.color.symbol
        }
    }

    var title: String {
        switch self {
        case .all: tr("全部", "All")
        case .pinned: tr("置顶", "Pinned")
        case .text: tr("文本", "Text")
        case .links: tr("链接", "Links")
        case .images: tr("图片", "Images")
        case .files: tr("文件", "Files")
        case .colors: tr("颜色", "Colors")
        }
    }

    func cycled(forward: Bool) -> PasteFilter {
        let all = Self.allCases
        guard let index = all.firstIndex(of: self) else { return .all }
        let delta = forward ? 1 : -1
        let nextIndex = (index + delta + all.count) % all.count
        return all[nextIndex]
    }
}

enum PanelPlacementPreference: String, CaseIterable, Identifiable, Sendable {
    case bottom
    case center
    case cursor
    case menuBar

    static let storageKey = "modaPaste.panelPlacement"

    var id: Self { self }

    var title: String {
        switch self {
        case .bottom: tr("屏幕底部", "Bottom of screen")
        case .center: tr("屏幕居中", "Center of screen")
        case .cursor: tr("跟随光标附近", "Near cursor")
        case .menuBar: tr("锚定菜单栏", "Anchored to menu bar")
        }
    }
}

enum PanelInvocationSource: Equatable, Sendable {
    case hotkey
    case menuBar
}

enum PanelPlacementCalculator {
    static let spotlightTopFraction: CGFloat = 0.22
    static let shelfHeight: CGFloat = 316
    static let quickLookMaxSize = CGSize(width: 960, height: 720)

    static func frame(
        size: CGSize,
        visibleFrame: CGRect,
        invocation: PanelInvocationSource,
        preference: PanelPlacementPreference,
        statusItemFrame: CGRect?,
        cursorLocation: CGPoint,
        padding: CGFloat = 10
    ) -> CGRect {
        let maxWidth = max(200, visibleFrame.width - padding * 2)
        let maxHeight = max(200, visibleFrame.height - padding * 2)
        let clampedSize = CGSize(
            width: min(size.width, maxWidth),
            height: min(size.height, maxHeight)
        )

        // 底部是一种独立布局，从菜单栏图标打开时也保持一致。
        let effectivePreference: PanelPlacementPreference =
            invocation == .menuBar && preference != .bottom ? .menuBar : preference
        switch effectivePreference {
        case .bottom:
            return CGRect(
                x: visibleFrame.minX + padding,
                y: visibleFrame.minY + padding,
                width: maxWidth,
                height: min(shelfHeight, maxHeight)
            )
        case .menuBar:
            if let statusItemFrame {
                return ModaPanelPlacement.anchoredFrame(
                    size: clampedSize,
                    anchor: statusItemFrame,
                    preferredEdge: .minY,
                    spacing: 6,
                    in: visibleFrame,
                    padding: padding
                )
            }
            return spotlightCenteredFrame(size: clampedSize, in: visibleFrame, padding: padding)
        case .cursor:
            return ModaPanelPlacement.cursorFrame(
                size: clampedSize,
                cursor: cursorLocation,
                offset: CGPoint(x: 12, y: -12),
                in: visibleFrame,
                padding: padding
            )
        case .center:
            return spotlightCenteredFrame(size: clampedSize, in: visibleFrame, padding: padding)
        }
    }

    /// 底部面板上方留有足够空间时，预览放在其上方，否则居中显示。
    static func quickLookFrame(visibleFrame: CGRect, shelf: CGRect?, padding: CGFloat = 10) -> CGRect {
        var area = visibleFrame
        if let shelf, visibleFrame.maxY - shelf.maxY >= 320 {
            area.origin.y = shelf.maxY
            area.size.height = visibleFrame.maxY - shelf.maxY
        }
        let size = CGSize(
            width: min(quickLookMaxSize.width, area.width - padding * 2),
            height: min(quickLookMaxSize.height, area.height - padding * 2)
        )
        return ModaPanelPlacement.centeredFrame(size: size, in: area, padding: padding)
    }

    static func spotlightCenteredFrame(
        size: CGSize,
        in visibleFrame: CGRect,
        padding: CGFloat = 10
    ) -> CGRect {
        let desiredTop = visibleFrame.maxY - visibleFrame.height * spotlightTopFraction
        let desiredOriginY = desiredTop - size.height
        let centeredOriginY = visibleFrame.midY - size.height / 2
        let verticalOffset = desiredOriginY - centeredOriginY
        return ModaPanelPlacement.centeredFrame(
            size: size,
            in: visibleFrame,
            verticalOffset: verticalOffset,
            padding: padding
        )
    }
}

enum PasteKeyAction: Equatable, Sendable {
    case moveSelection(Int)
    case pasteSelected(plainTextOnly: Bool)
    case pasteIndex(Int)
    case copySelectedOnly
    case togglePinSelected
    case deleteSelected
    case toggleQuickLook
    case dismissQuickLook
    case transformSelected(ClipboardTransformKind)
    case enqueuePasteStackSelected
    case pasteNextFromStack
    case cycleFilter(forward: Bool)
    case clearQuery
    case closePanel
    case openSettings
}

enum PasteKeyCommandResolver {
    /// 选中状态下直接输入文字即进入搜索；已有搜索词时退格也回到输入框。
    static func startsSearch(
        keyCode: UInt16,
        characters: String?,
        modifiers: NSEvent.ModifierFlags,
        hasQuery: Bool
    ) -> Bool {
        guard modifiers.isDisjoint(with: [.command, .control]) else { return false }
        if keyCode == UInt16(kVK_Delete) { return hasQuery }
        guard let scalar = characters?.unicodeScalars.first else { return false }
        // 0xF700–0xF8FF 是系统为方向键和功能键保留的区段。
        return !CharacterSet.whitespacesAndNewlines.contains(scalar)
            && !CharacterSet.controlCharacters.contains(scalar)
            && !(0xF700...0xF8FF).contains(scalar.value)
    }

    static let relevantModifierMask: NSEvent.ModifierFlags = [.command, .option, .control, .shift]

    static let digitKeyCodes: [UInt16: Int] = [
        UInt16(kVK_ANSI_1): 0,
        UInt16(kVK_ANSI_2): 1,
        UInt16(kVK_ANSI_3): 2,
        UInt16(kVK_ANSI_4): 3,
        UInt16(kVK_ANSI_5): 4,
        UInt16(kVK_ANSI_6): 5,
        UInt16(kVK_ANSI_7): 6,
        UInt16(kVK_ANSI_8): 7,
        UInt16(kVK_ANSI_9): 8,
    ]

    static func resolve(
        keyCode: UInt16,
        modifiers rawModifiers: NSEvent.ModifierFlags,
        hasMarkedText: Bool,
        hasQuery: Bool,
        itemCount: Int,
        selectedIndex: Int?,
        searchFieldHasTextSelection: Bool = false,
        isQuickLookPresented: Bool = false,
        isSearching: Bool = false,
        isShelf: Bool = false,
        togglePasteStackCombo: KeyCombo? = PasteHotKeyAction.defaultTogglePasteStackCombo,
        pasteNextFromStackCombo: KeyCombo? = PasteHotKeyAction.defaultPasteNextFromStackCombo
    ) -> PasteKeyAction? {
        if hasMarkedText {
            return nil
        }

        let modifiers = rawModifiers.intersection(relevantModifierMask)

        if keyCode == UInt16(kVK_Escape), modifiers.isDisjoint(with: [.command, .option, .control]) {
            if isQuickLookPresented {
                return .dismissQuickLook
            }
            return hasQuery ? .clearQuery : .closePanel
        }

        if keyCode == UInt16(kVK_Space), modifiers.isEmpty {
            if isQuickLookPresented {
                return .dismissQuickLook
            }
            return itemCount > 0 && !isSearching ? .toggleQuickLook : nil
        }

        if modifiers == [.command], keyCode == UInt16(kVK_ANSI_Y) {
            if isQuickLookPresented {
                return .dismissQuickLook
            }
            return itemCount > 0 ? .toggleQuickLook : nil
        }

        if let combo = togglePasteStackCombo, combo.code == UInt32(keyCode), combo.modifierFlags == modifiers {
            return itemCount > 0 ? .enqueuePasteStackSelected : nil
        }

        if let combo = pasteNextFromStackCombo, combo.code == UInt32(keyCode), combo.modifierFlags == modifiers {
            return .pasteNextFromStack
        }

        if modifiers == [.command, .shift] {
            switch keyCode {
            case UInt16(kVK_ANSI_J): return itemCount > 0 ? .transformSelected(.formatJSON) : nil
            case UInt16(kVK_ANSI_A): return itemCount > 0 ? .transformSelected(.stripANSI) : nil
            case UInt16(kVK_ANSI_R): return itemCount > 0 ? .transformSelected(.redactSecrets) : nil
            default: break
            }
        }

        // 列表布局中正在输入时，左右键留给输入框移动光标。
        let sideArrows = modifiers.isEmpty && (isShelf || !isSearching)
        let isUp = (keyCode == UInt16(kVK_UpArrow) && modifiers.isEmpty)
            || (keyCode == UInt16(kVK_LeftArrow) && sideArrows)
            || (keyCode == UInt16(kVK_ANSI_P) && modifiers == [.control])
        if isUp {
            guard itemCount > 0 else { return nil }
            let current = selectedIndex ?? 0
            return .moveSelection((current - 1 + itemCount) % itemCount)
        }

        let isDown = (keyCode == UInt16(kVK_DownArrow) && modifiers.isEmpty)
            || (keyCode == UInt16(kVK_RightArrow) && sideArrows)
            || (keyCode == UInt16(kVK_ANSI_N) && modifiers == [.control])
        if isDown {
            guard itemCount > 0 else { return nil }
            let current = selectedIndex ?? -1
            return .moveSelection((current + 1 + itemCount) % itemCount)
        }

        if keyCode == UInt16(kVK_Return) || keyCode == UInt16(kVK_ANSI_KeypadEnter) {
            if modifiers.isEmpty {
                return itemCount > 0 ? .pasteSelected(plainTextOnly: false) : nil
            }
            if modifiers == [.shift] {
                return itemCount > 0 ? .pasteSelected(plainTextOnly: true) : nil
            }
            return nil
        }

        // Isolate background panel shortcuts while Quick Look modal is open (lets ⌘C copy selected preview text).
        if isQuickLookPresented {
            return nil
        }

        if keyCode == UInt16(kVK_Tab) {
            if modifiers.isEmpty {
                return .cycleFilter(forward: true)
            }
            if modifiers == [.shift] {
                return .cycleFilter(forward: false)
            }
            return nil
        }

        if modifiers == [.command], keyCode == UInt16(kVK_ANSI_Comma) {
            return .openSettings
        }

        if modifiers == [.command] {
            if let digitIndex = digitKeyCodes[keyCode] {
                return digitIndex < itemCount ? .pasteIndex(digitIndex) : nil
            }
            if keyCode == UInt16(kVK_ANSI_C) {
                if searchFieldHasTextSelection {
                    return nil
                }
                return itemCount > 0 ? .copySelectedOnly : nil
            }
            if keyCode == UInt16(kVK_ANSI_P) {
                return itemCount > 0 ? .togglePinSelected : nil
            }
            if keyCode == UInt16(kVK_Delete) || keyCode == UInt16(kVK_ForwardDelete) {
                return itemCount > 0 ? .deleteSelected : nil
            }
        }

        return nil
    }
}

enum OnboardingState {
    static let completedKey = "modaPaste.onboardingCompleted"
    static let legacyPreferenceKeys: [String] = [
        "modaPaste.paused",
        "modaPaste.pausedUntil",
        "modaPaste.persistsHistory",
        "modaPaste.capacity",
        "modaPaste.shortcuts",
        "modaPaste.filterSensitiveContent",
        "modaPaste.ignoredBundleIDs",
        "modaPaste.history",
        "modaPaste.panelPlacement",
        "modaPaste.showPreview",
    ]

    static func shouldShow(defaults: UserDefaults, hasExistingHistory: Bool) -> Bool {
        if defaults.bool(forKey: completedKey) {
            return false
        }
        let hasLegacyPreference = legacyPreferenceKeys.contains { defaults.object(forKey: $0) != nil }
        if hasExistingHistory || hasLegacyPreference {
            defaults.set(true, forKey: completedKey)
            return false
        }
        return true
    }

    static func markCompleted(defaults: UserDefaults) {
        defaults.set(true, forKey: completedKey)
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
    /// Cached newline count from the full payload. Nil when only a summary is resident.
    var storedLineCount: Int?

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
        lastUsedAt: Date? = nil,
        storedLineCount: Int? = nil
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
        let resolvedCharCount = self.charCount
        if let storedLineCount {
            self.storedLineCount = storedLineCount
        } else if text.count >= resolvedCharCount {
            self.storedLineCount = Self.countLines(in: text)
        } else {
            self.storedLineCount = nil
        }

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
            // 列表只显示一行，不必处理全文。
            let head = text.drop(while: \.isWhitespace).prefix(300)
            let value = String(head.map { $0.isWhitespace ? " " : $0 })
                .trimmingCharacters(in: .whitespaces)
            return value.isEmpty ? tr("空白内容", "Blank content") : value
        }
    }

    var listDisplayTitle: String {
        switch kind {
        case .image:
            if let dimensions = dimensionsLabel {
                return "\(title) · \(dimensions)"
            }
            return title
        case .color:
            return colorHex ?? preview
        case .file, .link, .text:
            return preview
        }
    }

    var dimensionsLabel: String? {
        guard let pixelWidth, let pixelHeight, pixelWidth > 0, pixelHeight > 0 else {
            return nil
        }
        return "\(pixelWidth) × \(pixelHeight)"
    }

    /// In-memory history rows keep at most this many characters of `plain_text`.
    static let summaryTextLimit = 2_048

    var hasResidentFullText: Bool {
        text.count >= charCount
    }

    var residentTextByteCount: Int {
        text.utf8.count
    }

    func summarized(limit: Int = PasteItem.summaryTextLimit) -> PasteItem {
        guard text.count > limit else { return self }
        var copy = self
        if copy.storedLineCount == nil, copy.hasResidentFullText {
            copy.storedLineCount = Self.countLines(in: text)
        }
        copy.text = String(text.prefix(limit))
        return copy
    }

    func withFullText(_ fullText: String) -> PasteItem {
        var copy = self
        copy.text = fullText
        copy.charCount = fullText.count
        copy.storedLineCount = Self.countLines(in: fullText)
        if kind == .color {
            copy.colorHex = colorHex ?? ClipboardClassifier.parseColorHex(fullText)
        }
        return copy
    }

    static func countLines(in text: String) -> Int {
        guard !text.isEmpty else { return 0 }
        var count = 1
        var previous: UInt8 = 0
        for byte in text.utf8 {
            // CRLF 只算一次换行。
            if byte == 0x0D || (byte == 0x0A && previous != 0x0D) { count += 1 }
            previous = byte
        }
        return count
    }

    var lineCount: Int {
        if let storedLineCount { return storedLineCount }
        return Self.countLines(in: text)
    }

    /// 预览只排版开头部分，超长文本全文排版会卡住主线程数秒。复制和粘贴始终使用全文。
    static let previewTextLimit = 20_000

    var previewText: String {
        String(text.prefix(Self.previewTextLimit))
    }

    var isPreviewTruncated: Bool {
        charCount > Self.previewTextLimit || text.dropFirst(Self.previewTextLimit).isEmpty == false
    }

    var linkURL: URL? {
        guard kind == .link else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return URL(string: trimmed)
    }

    var linkDomainSummary: String? {
        guard let url = linkURL else { return nil }
        if url.scheme?.lowercased() == "mailto" {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.replacingOccurrences(of: "mailto:", with: "", options: [.caseInsensitive, .anchored])
        }
        return url.host
    }

    var looksLikeCode: Bool {
        guard kind == .text else { return false }
        let text = previewText
        let lines = text.components(separatedBy: .newlines)
        if lines.count >= 2 && lines.contains(where: { $0.hasPrefix("    ") || $0.hasPrefix("\t") }) {
            return true
        }
        let codeMarkers = [
            "func ", "import ", "struct ", "class ", "enum ", "let ", "var ",
            "const ", "function ", "return ", "def ", "SELECT ", "FROM ", "WHERE ",
            "curl ", "git ", "swift ", "npm ", "=>", "->", "{", "}", "```",
            "</", "/>", "==", "!=", "&&", "||",
        ]
        var hits = 0
        for marker in codeMarkers where text.contains(marker) {
            hits += 1
            if hits >= 2 { return true }
        }
        return false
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
        guard !trimmed.isEmpty else { return true }
        let haystack = searchableText
        return trimmed.split(whereSeparator: \.isWhitespace).allSatisfy {
            haystack.localizedCaseInsensitiveContains($0)
        }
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
        plainTextOnly: Bool = false,
        payload: PasteBlobPayload? = nil,
        stackRead: StackPasteRead? = nil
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
                if let stackRead { return stackRead.write(existingURLs, to: pasteboard) }
                return pasteboard.writeObjects(existingURLs)
            }
            let plain = payload?.plainText ?? text
            guard !plain.isEmpty else { return false }
            pasteboard.clearContents()
            if let stackRead { return stackRead.write([plain as NSString], to: pasteboard) }
            return pasteboard.setString(plain, forType: .string)

        case .image:
            let data: Data?
            if let payload {
                data = payload.imageData
            } else if let imageBlobPath,
                      let url = blobURLResolver?(imageBlobPath) {
                data = try? Data(contentsOf: url)
            } else {
                data = nil
            }
            guard let data, !data.isEmpty else {
                return false
            }
            pasteboard.clearContents()
            if let stackRead {
                let image = NSPasteboardItem()
                guard image.setData(data, forType: .png) else { return false }
                return stackRead.write([image], to: pasteboard)
            }
            return pasteboard.setData(data, forType: .png)

        case .text, .link, .color:
            let richPayload: (Data, NSPasteboard.PasteboardType)?
            if let payload {
                if let data = payload.richData, let type = payload.richPasteboardType, !data.isEmpty {
                    richPayload = (data, type)
                } else {
                    richPayload = nil
                }
            } else if !plainTextOnly,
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
            let plain = payload?.plainText ?? text
            if let stackRead {
                let item = NSPasteboardItem()
                guard item.setString(plain, forType: .string) else { return false }
                if let (data, type) = richPayload { item.setData(data, forType: type) }
                return stackRead.write([item], to: pasteboard)
            }
            let ok = pasteboard.setString(plain, forType: .string)
            if let (data, type) = richPayload {
                pasteboard.setData(data, forType: type)
            }
            return ok
        }
    }

    /// Reads image/RTF/HTML blobs off the caller thread. Pasteboard writes stay on MainActor.
    nonisolated static func loadPasteBlobs(
        for item: PasteItem,
        blobURLResolver: @escaping @Sendable (String) -> URL?,
        blobReader: (@Sendable (String) -> Data?)? = nil,
        plainTextOnly: Bool
    ) -> PasteBlobPayload {
        func read(_ path: String) -> Data? {
            if let blobReader {
                return blobReader(path)
            }
            guard let url = blobURLResolver(path) else { return nil }
            return try? Data(contentsOf: url)
        }

        switch item.kind {
        case .image:
            guard let path = item.imageBlobPath,
                  let data = read(path),
                  !data.isEmpty else {
                return PasteBlobPayload()
            }
            return PasteBlobPayload(imageData: data)
        case .text, .link, .color:
            guard !plainTextOnly,
                  let path = item.richBlobPath,
                  let data = read(path),
                  !data.isEmpty else {
                return PasteBlobPayload()
            }
            let ext = (blobURLResolver(path)?.pathExtension ?? (path as NSString).pathExtension).lowercased()
            if ext == "rtf" {
                return PasteBlobPayload(richData: data, richPasteboardType: .rtf)
            }
            if ext == "html" {
                return PasteBlobPayload(richData: data, richPasteboardType: .html)
            }
            return PasteBlobPayload()
        case .file:
            return PasteBlobPayload()
        }
    }
}

struct PasteBlobPayload: Sendable {
    var imageData: Data? = nil
    var richData: Data? = nil
    var richPasteboardType: NSPasteboard.PasteboardType? = nil
    var plainText: String? = nil
}
