import Combine
import Foundation
import ModaAppCore

enum PasteStackOrder: String, CaseIterable, Identifiable, Sendable {
    case fifo, lifo
    var id: Self { self }
    var shortLabel: String { self == .fifo ? "FIFO" : "LIFO" }
    var title: String { self == .fifo ? tr("先进先出 (FIFO)", "FIFO (First In)") : tr("后进先出 (LIFO)", "LIFO (Last In)") }
    func toggled() -> PasteStackOrder { self == .fifo ? .lifo : .fifo }
}

@MainActor
final class PasteStack: ObservableObject {
    static let maxItemCount = 100

    // AppKit 调整窗口时会立即布局，须等新值写入后再更新窗口和菜单栏。
    var onStatusChange: (() -> Void)?
    @Published private(set) var isActive = false {
        didSet {
            if isActive != oldValue { onStatusChange?() }
        }
    }
    struct Entry {
        let id = UUID()
        let item: PasteItem
        let shelf: ShelfItem?
    }

    @Published private var queue: [Entry] = [] {
        didSet {
            if queue.count != oldValue.count { onStatusChange?() }
        }
    }
    @Published var order: PasteStackOrder = .fifo

    var items: [PasteItem] { queue.map(\.item) }
    var count: Int { queue.count }
    var isEmpty: Bool { queue.isEmpty }
    var nextEntry: Entry? { order == .fifo ? queue.first : queue.last }
    var nextItem: PasteItem? { nextEntry?.item }

    func upcomingItems(limit: Int) -> [PasteItem] {
        order == .fifo ? queue.prefix(limit).map(\.item) : queue.suffix(limit).reversed().map(\.item)
    }

    static func allowsEnqueue(
        _ item: PasteItem,
        filterSensitiveContent: Bool,
        ignoreSecrets: Bool,
        customIgnoredBundleIDs: Set<String>
    ) -> Bool {
        if PrivacyPolicy.shouldBlock(pasteboardTypes: [], sourceBundleID: item.sourceBundleID,
                                     filterSensitiveContent: filterSensitiveContent,
                                     customIgnoredBundleIDs: customIgnoredBundleIDs) { return false }
        if ignoreSecrets && (item.kind == .text || item.kind == .link) {
            // Callers hydrate summaries before enqueue so secret checks see the full payload.
            if PrivacyPolicy.containsHighConfidenceSecret(item.text) || ModaSecretRedactor.containsSecret(item.text) {
                return false
            }
        }
        return true
    }

    func activate() { isActive = true }
    func cancel() { reset() }
    func reset() { isActive = false; queue.removeAll() }
    func clear() { queue.removeAll() }
    func remove(id: UUID) { queue.removeAll { $0.item.id == id } }
    func prune(keeping validIDs: Set<UUID>) {
        queue.removeAll { $0.shelf == nil && !validIDs.contains($0.item.id) }
    }

    func enqueueShelf(_ selection: [ShelfItem], library: ClipboardLibrary) -> Bool {
        guard !selection.isEmpty, count + selection.count <= Self.maxItemCount,
              selection.allSatisfy({ $0.isAvailable && library.allowsTransfer($0.item) }) else { return false }
        isActive = true
        queue.append(contentsOf: selection.map { Entry(item: $0.item, shelf: $0) })
        return true
    }

    @discardableResult
    func enqueue(_ item: PasteItem, filterSensitiveContent: Bool = true, ignoreSecrets: Bool = true, customIgnoredBundleIDs: Set<String> = []) -> Bool {
        guard Self.allowsEnqueue(item, filterSensitiveContent: filterSensitiveContent, ignoreSecrets: ignoreSecrets, customIgnoredBundleIDs: customIgnoredBundleIDs) else {
            return false
        }
        isActive = true
        if queue.count >= Self.maxItemCount { queue.removeFirst() }
        queue.append(Entry(item: item, shelf: nil))
        return true
    }

    @discardableResult
    func enqueueCapturedIfActive(_ item: PasteItem, filterSensitiveContent: Bool, ignoreSecrets: Bool, customIgnoredBundleIDs: Set<String>) -> Bool {
        guard isActive else { return false }
        return enqueue(item, filterSensitiveContent: filterSensitiveContent, ignoreSecrets: ignoreSecrets, customIgnoredBundleIDs: customIgnoredBundleIDs)
    }

    @discardableResult
    func dequeueNext() -> PasteItem? {
        guard let next = skipNext() else { return nil }
        if isEmpty { isActive = false }
        return next
    }

    @discardableResult
    func skipNext() -> PasteItem? {
        guard !queue.isEmpty else { return nil }
        return (order == .fifo ? queue.removeFirst() : queue.removeLast()).item
    }
}
