import AppKit
import Combine
import Foundation

@MainActor
final class ClipboardLibrary: ObservableObject {
    @Published private(set) var items: [PasteItem] = []
    @Published var isPaused: Bool {
        didSet {
            defaults.set(isPaused, forKey: Keys.paused)
        }
    }
    @Published var persistsHistory: Bool {
        didSet {
            defaults.set(persistsHistory, forKey: Keys.persistsHistory)
            if persistsHistory {
                store.replaceAll(with: items)
            } else {
                defaults.removeObject(forKey: Keys.history)
                let removed = store.clearAll()
                thumbnailCache.evict(paths: removed)
            }
        }
    }
    @Published var capacity: Int {
        didSet {
            let clamped = min(max(capacity, 20), 500)
            if capacity != clamped {
                capacity = clamped
                return
            }
            defaults.set(capacity, forKey: Keys.capacity)
            trim()
        }
    }
    @Published var filterSensitiveContent: Bool {
        didSet {
            defaults.set(filterSensitiveContent, forKey: Keys.filterSensitiveContent)
        }
    }
    @Published var ignoredBundleIDs: [String] {
        didSet {
            let normalized = Self.normalizeBundleIDs(ignoredBundleIDs)
            if normalized != ignoredBundleIDs {
                ignoredBundleIDs = normalized
                return
            }
            defaults.set(ignoredBundleIDs, forKey: Keys.ignoredBundleIDs)
        }
    }

    private enum Keys {
        static let history = LegacyHistoryMigrator.legacyHistoryKey
        static let paused = "modaPaste.paused"
        static let persistsHistory = "modaPaste.persistsHistory"
        static let capacity = "modaPaste.capacity"
        static let filterSensitiveContent = "modaPaste.filterSensitiveContent"
        static let ignoredBundleIDs = "modaPaste.ignoredBundleIDs"
    }

    let store: HistoryStore
    let ingestWorker: ClipboardIngestWorker
    let thumbnailCache: ThumbnailCache

    private let defaults: UserDefaults
    private let pasteboard: NSPasteboard
    private var poller: Timer?
    private var lastChangeCount: Int

    init(
        defaults: UserDefaults = .standard,
        store: HistoryStore? = nil,
        pasteboard: NSPasteboard = .general
    ) {
        self.defaults = defaults
        self.store = store ?? HistoryStore.defaultStore()
        self.ingestWorker = ClipboardIngestWorker(store: self.store)
        self.thumbnailCache = ThumbnailCache()
        self.pasteboard = pasteboard
        self.lastChangeCount = pasteboard.changeCount

        isPaused = defaults.bool(forKey: Keys.paused)
        persistsHistory = defaults.object(forKey: Keys.persistsHistory) as? Bool ?? true
        capacity = min(max(defaults.object(forKey: Keys.capacity) as? Int ?? 200, 20), 500)
        filterSensitiveContent = defaults.object(forKey: Keys.filterSensitiveContent) as? Bool ?? true
        ignoredBundleIDs = Self.normalizeBundleIDs(defaults.stringArray(forKey: Keys.ignoredBundleIDs) ?? [])

        if persistsHistory {
            LegacyHistoryMigrator.migrateIfNeeded(from: defaults, into: self.store)
            items = self.store.loadAll()
            trim()
        }
    }

    var pollerTolerance: TimeInterval? {
        poller?.tolerance
    }

    func start() {
        guard poller == nil else { return }
        lastChangeCount = pasteboard.changeCount
        let timer = Timer(timeInterval: 0.35, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.captureIfNeeded() }
        }
        timer.tolerance = 0.15
        RunLoop.main.add(timer, forMode: .common)
        poller = timer
    }

    func stop() {
        poller?.invalidate()
        poller = nil
    }

    func filtered(query: String, filter: PasteFilter) -> [PasteItem] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if persistsHistory {
            return store.search(query: trimmed, filter: filter)
        }
        return items.filter { item in
            let passesFilter: Bool
            switch filter {
            case .all: passesFilter = true
            case .pinned: passesFilter = item.isPinned
            case .text: passesFilter = item.kind == .text
            case .links: passesFilter = item.kind == .link
            case .images: passesFilter = item.kind == .image
            }
            return passesFilter && item.matches(trimmed)
        }
    }

    func togglePin(_ item: PasteItem) {
        guard let index = items.firstIndex(where: { $0.id == item.id }) else { return }
        let newState = !items[index].isPinned
        items[index].isPinned = newState
        if persistsHistory {
            store.setPinned(id: item.id, isPinned: newState)
        }
        sortItems()
    }

    func remove(_ item: PasteItem) {
        items.removeAll { $0.id == item.id }
        if persistsHistory {
            let removed = store.remove(id: item.id)
            thumbnailCache.evict(paths: removed)
        } else {
            thumbnailCache.evict(paths: item.blobPaths)
        }
    }

    func clearUnpinned() {
        let removedItems = items.filter { !$0.isPinned }
        items.removeAll { !$0.isPinned }
        if persistsHistory {
            let removed = store.clearUnpinned()
            thumbnailCache.evict(paths: removed)
        } else {
            thumbnailCache.evict(paths: removedItems.flatMap(\.blobPaths))
        }
    }

    func clearAll() {
        items.removeAll()
        if persistsHistory {
            store.clearAll()
        }
        thumbnailCache.evictAll()
    }

    func copy(_ item: PasteItem, plainTextOnly: Bool = false) {
        item.write(
            to: pasteboard,
            blobURLResolver: store.blobURL(for:),
            plainTextOnly: plainTextOnly
        )
        lastChangeCount = pasteboard.changeCount
        touch(item)
    }

    func addIgnoredBundleID(_ bundleID: String) {
        let trimmed = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if !ignoredBundleIDs.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            ignoredBundleIDs.append(trimmed)
        }
    }

    func removeIgnoredBundleID(_ bundleID: String) {
        ignoredBundleIDs.removeAll { $0.caseInsensitiveCompare(bundleID) == .orderedSame }
    }

    @discardableResult
    func captureFromPasteboard(
        _ targetPasteboard: NSPasteboard,
        frontmostApp: NSRunningApplication? = NSWorkspace.shared.frontmostApplication,
        capturedAt: Date = .now
    ) async -> PasteItem? {
        guard let payload = PasteboardReader.readPayload(
            from: targetPasteboard,
            filterSensitiveContent: filterSensitiveContent,
            customIgnoredBundleIDs: Set(ignoredBundleIDs),
            frontmostApp: frontmostApp,
            capturedAt: capturedAt
        ) else {
            return nil
        }
        guard let item = await ingestWorker.ingest(payload) else {
            return nil
        }
        guard !isPaused else { return nil }
        add(item)
        return item
    }

    private func captureIfNeeded() {
        guard !isPaused, pasteboard.changeCount != lastChangeCount else { return }
        lastChangeCount = pasteboard.changeCount
        guard let payload = PasteboardReader.readPayload(
            from: pasteboard,
            filterSensitiveContent: filterSensitiveContent,
            customIgnoredBundleIDs: Set(ignoredBundleIDs)
        ) else {
            return
        }
        let worker = ingestWorker
        Task { [weak self] in
            guard let item = await worker.ingest(payload) else { return }
            guard let self, !self.isPaused else { return }
            self.add(item)
        }
    }

    func add(_ item: PasteItem) {
        guard !item.contentHash.isEmpty else { return }
        let storedItem: PasteItem
        if persistsHistory {
            storedItem = store.upsert(item)
        } else {
            storedItem = item
        }

        if let existing = items.firstIndex(where: { $0.id == storedItem.id || $0.contentHash == storedItem.contentHash }) {
            if persistsHistory {
                items[existing] = storedItem
            } else {
                var updated = items[existing]
                updated.lastUsedAt = max(updated.lastUsedAt, item.lastUsedAt)
                updated.sourceApp = item.sourceApp ?? updated.sourceApp
                updated.sourceBundleID = item.sourceBundleID ?? updated.sourceBundleID
                updated.richBlobPath = item.richBlobPath ?? updated.richBlobPath
                updated.imageBlobPath = item.imageBlobPath ?? updated.imageBlobPath
                updated.thumbBlobPath = item.thumbBlobPath ?? updated.thumbBlobPath
                updated.pixelWidth = item.pixelWidth ?? updated.pixelWidth
                updated.pixelHeight = item.pixelHeight ?? updated.pixelHeight
                if !item.filePaths.isEmpty { updated.filePaths = item.filePaths }
                updated.colorHex = item.colorHex ?? updated.colorHex
                updated.isPinned = updated.isPinned || item.isPinned
                items[existing] = updated
            }
        } else {
            items.append(storedItem)
        }

        sortItems()
        trim()
    }

    func touch(_ item: PasteItem, at date: Date = .now) {
        guard let index = items.firstIndex(where: { $0.id == item.id }) else { return }
        items[index].lastUsedAt = date
        if persistsHistory {
            store.touch(id: item.id, at: date)
        }
        sortItems()
    }

    private func sortItems() {
        items.sort(by: PasteItem.sortComparator)
    }

    private func trim() {
        if persistsHistory {
            let removed = store.trim(capacity: capacity)
            if !removed.isEmpty {
                thumbnailCache.evict(paths: removed)
            }
        }
        guard items.count > capacity else { return }
        sortItems()
        let pinned = items.filter(\.isPinned)
        let recent = items.filter { !$0.isPinned }
        let keepCount = max(0, capacity - pinned.count)
        let dropped = recent.dropFirst(keepCount)
        if !dropped.isEmpty && !persistsHistory {
            thumbnailCache.evict(paths: dropped.flatMap(\.blobPaths))
        }
        items = pinned + recent.prefix(keepCount)
    }

    private static func normalizeBundleIDs(_ raw: [String]) -> [String] {
        var seen: Set<String> = []
        var result: [String] = []
        for entry in raw {
            let trimmed = entry.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let key = trimmed.lowercased()
            if seen.insert(key).inserted {
                result.append(trimmed)
            }
        }
        return result
    }
}
