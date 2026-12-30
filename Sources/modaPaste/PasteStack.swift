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
    @Published private(set) var items: [PasteItem] = [] {
        didSet {
            if items.count != oldValue.count { onStatusChange?() }
        }
    }
    @Published var order: PasteStackOrder = .fifo

    var count: Int { items.count }
    var isEmpty: Bool { items.isEmpty }
    var nextItem: PasteItem? { order == .fifo ? items.first : items.last }

    func upcomingItems(limit: Int) -> [PasteItem] {
        order == .fifo ? Array(items.prefix(limit)) : Array(items.suffix(limit).reversed())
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
    func reset() { isActive = false; items.removeAll() }
    func clear() { items.removeAll() }
    func remove(id: UUID) { items.removeAll { $0.id == id } }
    func prune(keeping validIDs: Set<UUID>) { items.removeAll { !validIDs.contains($0.id) } }

    @discardableResult
    func enqueue(_ item: PasteItem, filterSensitiveContent: Bool = true, ignoreSecrets: Bool = true, customIgnoredBundleIDs: Set<String> = []) -> Bool {
        guard Self.allowsEnqueue(item, filterSensitiveContent: filterSensitiveContent, ignoreSecrets: ignoreSecrets, customIgnoredBundleIDs: customIgnoredBundleIDs) else {
            return false
        }
        isActive = true
        if items.count >= Self.maxItemCount { items.removeFirst() }
        items.append(item)
        return true
    }

    @discardableResult
    func enqueueCapturedIfActive(_ item: PasteItem, filterSensitiveContent: Bool, ignoreSecrets: Bool, customIgnoredBundleIDs: Set<String>) -> Bool {
        guard isActive else { return false }
        return enqueue(item, filterSensitiveContent: filterSensitiveContent, ignoreSecrets: ignoreSecrets, customIgnoredBundleIDs: customIgnoredBundleIDs)
    }

    @discardableResult
    func dequeueNext() -> PasteItem? {
        guard !items.isEmpty else { return nil }
        let next = order == .fifo ? items.removeFirst() : items.removeLast()
        if items.isEmpty { isActive = false }
        return next
    }

    @discardableResult
    func skipNext() -> PasteItem? {
        guard !items.isEmpty else { return nil }
        return order == .fifo ? items.removeFirst() : items.removeLast()
    }
}
