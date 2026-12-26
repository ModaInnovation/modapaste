import AppKit
import Combine
import Foundation
import ModaAppCore

@MainActor
final class ClipboardLibrary: ObservableObject {
    static let timedPause15Minutes: TimeInterval = 15 * 60

    @Published private(set) var items: [PasteItem] = [] {
        didSet {
            libraryVersion &+= 1
        }
    }
    @Published private(set) var pausedUntil: Date?
    @Published var isPaused: Bool {
        didSet {
            guard !isUpdatingPauseState else { return }
            if isPaused {
                pausedUntil = nil
                defaults.set(true, forKey: Keys.paused)
                defaults.removeObject(forKey: Keys.pausedUntil)
                cancelPauseTimer()
            } else {
                pausedUntil = nil
                defaults.set(false, forKey: Keys.paused)
                defaults.removeObject(forKey: Keys.pausedUntil)
                cancelPauseTimer()
                lastChangeCount = pasteboard.changeCount
            }
        }
    }
    @Published var persistsHistory: Bool {
        didSet {
            guard oldValue != persistsHistory else { return }
            defaults.set(persistsHistory, forKey: Keys.persistsHistory)
            if persistsHistory {
                let blobPaths = items.flatMap(\.blobPaths)
                sessionStore.copyBlobs(relativePaths: blobPaths, to: store)
                if store.replaceAll(with: items) {
                    sessionStore.clearAll()
                }
            } else {
                mutationGeneration &+= 1
                let blobPaths = items.flatMap(\.blobPaths)
                store.copyBlobs(relativePaths: blobPaths, to: sessionStore)
                defaults.removeObject(forKey: Keys.history)
                store.clearAll()
            }
            libraryVersion &+= 1
            invalidateSearchCache()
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
    @Published var ignoreSecrets: Bool {
        didSet {
            defaults.set(ignoreSecrets, forKey: Keys.ignoreSecrets)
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
        static let pausedUntil = "modaPaste.pausedUntil"
        static let persistsHistory = "modaPaste.persistsHistory"
        static let capacity = "modaPaste.capacity"
        static let filterSensitiveContent = "modaPaste.filterSensitiveContent"
        static let ignoreSecrets = "modaPaste.ignoreSecrets"
        static let ignoredBundleIDs = "modaPaste.ignoredBundleIDs"
    }

    private enum SystemSuspensionReason: Hashable, Sendable {
        case systemSleep
        case screenSleep
        case screenLocked
    }

    private static let screenIsLockedNotification = Notification.Name("com.apple.screenIsLocked")
    private static let screenIsUnlockedNotification = Notification.Name("com.apple.screenIsUnlocked")

    private struct SearchCacheKey: Equatable, Sendable {
        let query: String
        let filter: PasteFilter
        let version: Int
        let persistsHistory: Bool
        let fuzzyLimit: Int
        let language: ModaLanguage
    }

    private struct SearchSnapshot: Sendable {
        let key: SearchCacheKey
        let items: [PasteItem]
        let store: HistoryStore
    }

    let store: HistoryStore
    let sessionStore: HistoryStore
    let ingestWorker: ClipboardIngestWorker
    let thumbnailCache: ThumbnailCache
    let appIconCache: AppIconCache

    var fuzzySearchLimit: Int = FuzzySearch.maxInMemoryItemCount {
        didSet { invalidateSearchCache() }
    }
    var onItemCaptured: ((PasteItem) -> Void)?
    var onSystemSuspend: (() -> Void)?
    var onItemsPruned: ((Set<UUID>) -> Void)?
    var onClearedAll: (() -> Void)?

    var activeStore: HistoryStore {
        persistsHistory ? store : sessionStore
    }

    var currentLastChangeCount: Int {
        lastChangeCount
    }

    var pendingIngestCount: Int {
        inFlightIngestTasks.count
    }

    var isPollerActive: Bool {
        poller != nil
    }

    private let defaults: UserDefaults
    private let pasteboard: NSPasteboard
    private let workspaceNotificationCenter: NotificationCenter
    private let distributedNotificationCenter: NotificationCenter
    private let now: () -> Date
    private var poller: Timer?
    private var pauseTimer: Timer?
    private var systemObservers: [(NotificationCenter, NSObjectProtocol)] = []
    private var inFlightIngestTasks: [UUID: Task<Void, Never>] = [:]
    private var suspensionReasons: Set<SystemSuspensionReason> = []
    private var isMonitoring = false
    private var didRunStartupMaintenance = false
    private var isUpdatingPauseState = false
    private var lastChangeCount: Int
    /// Change counts whose pasteboard payload is currently being ingested.
    private var inFlightPollChangeCounts: Set<Int> = []
    /// Test seam: remaining poll cycles that should treat the pasteboard read as a transient failure.
    var simulatedPollReadFailures = 0
    /// Test seam: remaining poll ingest attempts that should fail before commit.
    var simulatedPollIngestFailures = 0
    private var libraryVersion: Int = 0
    private(set) var mutationGeneration: UInt64 = 0
    private var cachedSearchKey: SearchCacheKey?
    private var cachedSearchMatches: [PasteSearchMatch] = []
    private var latestOffMainSearchID: UInt64 = 0
    /// Number of uncached search computations. Cache hits do not increment this.
    private(set) var searchComputeCount = 0

    init(
        defaults: UserDefaults = .standard,
        store: HistoryStore? = nil,
        sessionStore: HistoryStore? = nil,
        pasteboard: NSPasteboard = .general,
        workspaceNotificationCenter: NotificationCenter = NSWorkspace.shared.notificationCenter,
        distributedNotificationCenter: NotificationCenter = DistributedNotificationCenter.default(),
        now: @escaping () -> Date = Date.init
    ) {
        self.defaults = defaults
        self.store = store ?? HistoryStore.defaultStore()
        self.sessionStore = sessionStore ?? HistoryStore.makeSessionStore()
        self.ingestWorker = ClipboardIngestWorker(store: self.store)
        self.thumbnailCache = ThumbnailCache()
        self.appIconCache = AppIconCache()
        self.pasteboard = pasteboard
        self.workspaceNotificationCenter = workspaceNotificationCenter
        self.distributedNotificationCenter = distributedNotificationCenter
        self.now = now
        self.lastChangeCount = pasteboard.changeCount

        let storedPaused = defaults.bool(forKey: Keys.paused)
        let storedUntil = (defaults.object(forKey: Keys.pausedUntil) as? TimeInterval)
            .map(Date.init(timeIntervalSince1970:))
        if storedPaused, let storedUntil, storedUntil <= now() {
            isUpdatingPauseState = true
            isPaused = false
            pausedUntil = nil
            isUpdatingPauseState = false
            defaults.set(false, forKey: Keys.paused)
            defaults.removeObject(forKey: Keys.pausedUntil)
        } else {
            isUpdatingPauseState = true
            isPaused = storedPaused
            pausedUntil = storedPaused ? storedUntil : nil
            isUpdatingPauseState = false
        }
        persistsHistory = defaults.object(forKey: Keys.persistsHistory) as? Bool ?? true
        capacity = min(max(defaults.object(forKey: Keys.capacity) as? Int ?? 200, 20), 500)
        filterSensitiveContent = defaults.object(forKey: Keys.filterSensitiveContent) as? Bool ?? true
        ignoreSecrets = defaults.object(forKey: Keys.ignoreSecrets) as? Bool ?? true
        ignoredBundleIDs = Self.normalizeBundleIDs(defaults.stringArray(forKey: Keys.ignoredBundleIDs) ?? [])

        if let deadline = pausedUntil {
            schedulePauseTimer(until: deadline)
        }

        if persistsHistory {
            LegacyHistoryMigrator.migrateIfNeeded(from: defaults, into: self.store)
            items = self.store.loadAll()
            trim()
        }
    }

    deinit {
        poller?.invalidate()
        pauseTimer?.invalidate()
        for (center, observer) in systemObservers { center.removeObserver(observer) }
    }

    var pollerTolerance: TimeInterval? {
        poller?.tolerance
    }

    func start() {
        guard !isMonitoring else { return }
        isMonitoring = true
        lastChangeCount = pasteboard.changeCount
        registerSystemStateObservers()
        if suspensionReasons.isEmpty {
            startPollerTimer()
        }
        runStartupMaintenanceIfNeeded()
    }

    func stop() {
        isMonitoring = false
        mutationGeneration &+= 1
        suspensionReasons.removeAll()
        invalidatePollerTimer()
        cancelPauseTimer()
        removeSystemStateObservers()
        for task in inFlightIngestTasks.values {
            task.cancel()
        }
    }

    func waitForPendingIngests() async {
        while let tasks = inFlightIngestTasks.isEmpty ? nil : Array(inFlightIngestTasks.values) {
            for task in tasks { await task.value }
        }
    }

    private func startPollerTimer() {
        guard poller == nil else { return }
        let timer = Timer(timeInterval: 0.35, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.pollOnce() }
        }
        timer.tolerance = 0.15
        RunLoop.main.add(timer, forMode: .common)
        poller = timer
    }

    private func invalidatePollerTimer() {
        poller?.invalidate()
        poller = nil
    }

    private func runStartupMaintenanceIfNeeded() {
        guard !didRunStartupMaintenance else { return }
        didRunStartupMaintenance = true
        let (persistentStore, activeSessionURL) = (store, sessionStore.baseDirectoryURL)
        Task.detached(priority: .utility) {
            _ = persistentStore.cleanupOrphanedBlobs()
            _ = HistoryStore.sweepStaleSessionDirectories(excluding: [activeSessionURL])
        }
    }

    private func observe(_ center: NotificationCenter, _ name: Notification.Name, _ action: @escaping @MainActor () -> Void) {
        let token = center.addObserver(forName: name, object: nil, queue: nil) { _ in
            if Thread.isMainThread {
                MainActor.assumeIsolated(action)
            } else {
                DispatchQueue.main.async { MainActor.assumeIsolated(action) }
            }
        }
        systemObservers.append((center, token))
    }

    private func registerSystemStateObservers() {
        guard systemObservers.isEmpty else { return }
        let ws = workspaceNotificationCenter
        observe(ws, NSWorkspace.willSleepNotification) { [weak self] in self?.suspendPolling(reason: .systemSleep) }
        observe(ws, NSWorkspace.screensDidSleepNotification) { [weak self] in self?.suspendPolling(reason: .screenSleep) }
        observe(ws, NSWorkspace.didWakeNotification) { [weak self] in self?.resumePolling(clearing: [.systemSleep]) }
        observe(ws, NSWorkspace.screensDidWakeNotification) { [weak self] in self?.resumePolling(clearing: [.screenSleep, .systemSleep]) }
        observe(distributedNotificationCenter, Self.screenIsLockedNotification) { [weak self] in self?.suspendPolling(reason: .screenLocked) }
        observe(distributedNotificationCenter, Self.screenIsUnlockedNotification) { [weak self] in self?.resumePolling(clearing: [.screenLocked, .screenSleep, .systemSleep]) }
    }

    private func removeSystemStateObservers() {
        for (center, observer) in systemObservers { center.removeObserver(observer) }
        systemObservers.removeAll()
    }

    private func suspendPolling(reason: SystemSuspensionReason) {
        suspensionReasons.insert(reason)
        invalidatePollerTimer()
        onSystemSuspend?()
    }

    private func resumePolling(clearing reasons: Set<SystemSuspensionReason>) {
        suspensionReasons.subtract(reasons)
        if suspensionReasons.isEmpty && isMonitoring {
            startPollerTimer()
            pollOnce()
        }
    }

    func pause(for duration: TimeInterval) {
        let deadline = now().addingTimeInterval(max(1, duration))
        isUpdatingPauseState = true
        pausedUntil = deadline
        isPaused = true
        isUpdatingPauseState = false
        defaults.set(true, forKey: Keys.paused)
        defaults.set(deadline.timeIntervalSince1970, forKey: Keys.pausedUntil)
        schedulePauseTimer(until: deadline)
    }

    func resumeRecording() {
        isPaused = false
    }

    @discardableResult
    func checkTimedPauseExpiration() -> Bool {
        guard isPaused, let deadline = pausedUntil, now() >= deadline else {
            return false
        }
        resumeRecording()
        return true
    }

    func remainingPauseMinutes(at date: Date? = nil) -> Int? {
        guard isPaused, let deadline = pausedUntil else { return nil }
        let remaining = deadline.timeIntervalSince(date ?? now())
        guard remaining > 0 else { return 0 }
        return max(1, Int(ceil(remaining / 60)))
    }

    private func schedulePauseTimer(until deadline: Date) {
        cancelPauseTimer()
        let interval = max(0.05, deadline.timeIntervalSince(now()))
        let timer = Timer(timeInterval: interval, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { _ = self?.checkTimedPauseExpiration() }
        }
        timer.tolerance = min(1.0, interval * 0.05)
        RunLoop.main.add(timer, forMode: .common)
        pauseTimer = timer
    }

    private func cancelPauseTimer() {
        pauseTimer?.invalidate()
        pauseTimer = nil
    }

    func cleanupSessionStorage() {
        sessionStore.clearAll()
        sessionStore.close()
        sessionStore.destroyEphemeralDirectory()
    }

    func filtered(query: String, filter: PasteFilter) -> [PasteItem] {
        searchMatches(query: query, filter: filter).map(\.item)
    }

    func searchMatches(query: String, filter: PasteFilter) -> [PasteSearchMatch] {
        let snapshot = makeSearchSnapshot(query: query, filter: filter)
        if cachedSearchKey == snapshot.key {
            return cachedSearchMatches
        }
        searchComputeCount += 1
        let results = Self.computeSearchMatches(snapshot)
        storeSearchCache(key: snapshot.key, results: results)
        return results
    }

    /// Runs fuzzy / SQL fallback search off the main actor and caches the result.
    func searchMatchesOffMain(query: String, filter: PasteFilter) async -> [PasteSearchMatch] {
        let snapshot = makeSearchSnapshot(query: query, filter: filter)
        if cachedSearchKey == snapshot.key {
            return cachedSearchMatches
        }
        searchComputeCount += 1
        latestOffMainSearchID &+= 1
        let requestID = latestOffMainSearchID
        let results = await Task.detached(priority: .userInitiated) {
            Self.computeSearchMatches(snapshot)
        }.value
        if requestID == latestOffMainSearchID {
            storeSearchCache(key: snapshot.key, results: results)
        }
        return results
    }

    private func makeSearchSnapshot(query: String, filter: PasteFilter) -> SearchSnapshot {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = SearchCacheKey(
            query: trimmed,
            filter: filter,
            version: libraryVersion,
            persistsHistory: persistsHistory,
            fuzzyLimit: fuzzySearchLimit,
            language: ModaLocale.shared.language
        )
        return SearchSnapshot(key: key, items: items, store: activeStore)
    }

    private func storeSearchCache(key: SearchCacheKey, results: [PasteSearchMatch]) {
        cachedSearchKey = key
        cachedSearchMatches = results
    }

    nonisolated private static func computeSearchMatches(_ snapshot: SearchSnapshot) -> [PasteSearchMatch] {
        let trimmed = snapshot.key.query
        if trimmed.isEmpty {
            return snapshot.items
                .filter { FuzzySearch.matchesFilter($0, filter: snapshot.key.filter) }
                .map { PasteSearchMatch(item: $0, score: 0, highlightRanges: [], matchedTitle: $0.listDisplayTitle) }
        }

        let exceedsLimit = snapshot.items.count > snapshot.key.fuzzyLimit
            || (snapshot.key.persistsHistory && snapshot.store.itemCount() > snapshot.key.fuzzyLimit)
        if !exceedsLimit {
            return FuzzySearch.search(
                items: snapshot.items,
                query: trimmed,
                filter: snapshot.key.filter,
                maxInMemoryCount: snapshot.key.fuzzyLimit
            )
        }
        if snapshot.key.persistsHistory {
            return snapshot.store.search(query: trimmed, filter: snapshot.key.filter)
                .map { PasteSearchMatch(item: $0, score: 0, highlightRanges: [], matchedTitle: $0.listDisplayTitle) }
        }
        return snapshot.items
            .filter { FuzzySearch.matchesFilter($0, filter: snapshot.key.filter) && $0.matches(trimmed) }
            .map { PasteSearchMatch(item: $0, score: 0, highlightRanges: [], matchedTitle: $0.listDisplayTitle) }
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
            let remainingRefs = Set(items.flatMap(\.blobPaths))
            let removed = item.blobPaths.filter { !remainingRefs.contains($0) }
            sessionStore.deleteUnreferencedBlobs(relativePaths: removed, keeping: remainingRefs)
            thumbnailCache.evict(paths: removed)
        }
        onItemsPruned?(Set(items.map(\.id)))
    }

    /// 改用新的上限后会被删除的未置顶记录数。
    func overflowCount(forCapacity newCapacity: Int) -> Int {
        let pinned = items.filter(\.isPinned).count
        return max(0, items.count - pinned - max(0, newCapacity - pinned))
    }

    func clearUnpinned() {
        mutationGeneration &+= 1
        let removedItems = items.filter { !$0.isPinned }
        items.removeAll { !$0.isPinned }
        if persistsHistory {
            let removed = store.clearUnpinned()
            thumbnailCache.evict(paths: removed)
        } else {
            let remainingRefs = Set(items.flatMap(\.blobPaths))
            let removed = removedItems.flatMap(\.blobPaths).filter { !remainingRefs.contains($0) }
            sessionStore.deleteUnreferencedBlobs(relativePaths: removed, keeping: remainingRefs)
            thumbnailCache.evict(paths: removed)
        }
        onItemsPruned?(Set(items.map(\.id)))
    }

    func clearAll() {
        mutationGeneration &+= 1
        items.removeAll()
        if persistsHistory {
            store.clearAll()
        } else {
            sessionStore.clearAll()
        }
        thumbnailCache.evictAll()
        onClearedAll?()
    }

    func syncPasteboardChangeCount() {
        lastChangeCount = pasteboard.changeCount
    }

    @discardableResult
    func writeRawString(_ string: String) -> Bool {
        pasteboard.clearContents()
        let wrote = pasteboard.setString(string, forType: .string)
        if wrote {
            syncPasteboardChangeCount()
        }
        return wrote
    }

    @discardableResult
    func copy(_ item: PasteItem, plainTextOnly: Bool = false) -> Bool {
        let wrote = item.write(
            to: pasteboard,
            blobURLResolver: activeStore.blobURL(for:),
            plainTextOnly: plainTextOnly
        )
        guard wrote else { return false }
        syncPasteboardChangeCount()
        touch(item)
        return true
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
        attributedApp: AppAttribution? = nil,
        capturedAt: Date = .now
    ) async -> PasteItem? {
        guard let payload = PasteboardReader.readPayload(
            from: targetPasteboard,
            filterSensitiveContent: filterSensitiveContent,
            ignoreSecrets: ignoreSecrets,
            customIgnoredBundleIDs: Set(ignoredBundleIDs),
            frontmostApp: frontmostApp,
            attributedApp: attributedApp,
            capturedAt: capturedAt
        ) else {
            return nil
        }
        let targetStore = activeStore
        let generation = mutationGeneration
        guard let result = await ingestWorker.ingestReservingBlobs(payload, into: targetStore) else {
            return nil
        }
        let (item, reservation) = result
        defer { reservation.release() }
        guard !Task.isCancelled && !isPaused && mutationGeneration == generation else {
            reservation.release()
            let keepOnTarget: Set<String> = (targetStore === activeStore) ? Set(items.flatMap(\.blobPaths)) : []
            targetStore.deleteUnreferencedBlobs(relativePaths: item.blobPaths, keeping: keepOnTarget)
            return nil
        }
        commitIngestedItem(item, writtenTo: targetStore, reservation: reservation)
        return item
    }

    func pollOnce(attributedApp: AppAttribution? = nil) {
        guard suspensionReasons.isEmpty else { return }
        _ = checkTimedPauseExpiration()
        guard !isPaused else { return }
        let capturedChangeCount = pasteboard.changeCount
        guard capturedChangeCount != lastChangeCount else { return }
        guard !inFlightPollChangeCounts.contains(capturedChangeCount) else { return }

        if simulatedPollReadFailures > 0 {
            simulatedPollReadFailures -= 1
            return
        }

        guard let payload = PasteboardReader.readPayload(
            from: pasteboard,
            filterSensitiveContent: filterSensitiveContent,
            ignoreSecrets: ignoreSecrets,
            customIgnoredBundleIDs: Set(ignoredBundleIDs),
            attributedApp: attributedApp
        ) else {
            // Privacy blocks, empty pasteboards, secrets, and oversized rejects are terminal for this change.
            markPollChangeCountHandled(capturedChangeCount)
            return
        }

        inFlightPollChangeCounts.insert(capturedChangeCount)
        let worker = ingestWorker
        let targetStore = activeStore
        let generation = mutationGeneration
        let taskID = UUID()
        let task = Task { @MainActor [weak self] in
            defer {
                self?.inFlightIngestTasks.removeValue(forKey: taskID)
                self?.inFlightPollChangeCounts.remove(capturedChangeCount)
            }
            if let self, self.simulatedPollIngestFailures > 0 {
                self.simulatedPollIngestFailures -= 1
                return
            }
            guard let result = await worker.ingestReservingBlobs(payload, into: targetStore) else { return }
            let (item, reservation) = result
            defer { reservation.release() }
            guard let self else {
                reservation.release()
                targetStore.deleteUnreferencedBlobs(relativePaths: item.blobPaths)
                return
            }
            guard !Task.isCancelled && !self.isPaused && self.mutationGeneration == generation else {
                reservation.release()
                let keepOnTarget: Set<String> = (targetStore === self.activeStore) ? Set(self.items.flatMap(\.blobPaths)) : []
                targetStore.deleteUnreferencedBlobs(relativePaths: item.blobPaths, keeping: keepOnTarget)
                // The change was observed; retrying would resurrect items after clear/pause/cancel.
                self.markPollChangeCountHandled(capturedChangeCount)
                return
            }
            self.commitIngestedItem(item, writtenTo: targetStore, reservation: reservation)
            self.markPollChangeCountHandled(capturedChangeCount)
        }
        inFlightIngestTasks[taskID] = task
    }

    /// Advance `lastChangeCount` only after this capture is fully handled, without rewinding a later self-copy sync.
    private func markPollChangeCountHandled(_ capturedChangeCount: Int) {
        if lastChangeCount == pasteboard.changeCount && pasteboard.changeCount != capturedChangeCount {
            return
        }
        lastChangeCount = capturedChangeCount
    }

    private func commitIngestedItem(_ item: PasteItem, writtenTo targetStore: HistoryStore, reservation: BlobReservation) {
        let currentStore = activeStore
        if targetStore !== currentStore {
            let migratedReservation = BlobReservation(store: currentStore, paths: item.blobPaths)
            defer { migratedReservation.release() }
            targetStore.copyBlobs(relativePaths: item.blobPaths, to: currentStore)
            add(item, notifyCapture: true)
            reservation.release()
            if targetStore === sessionStore {
                targetStore.deleteUnreferencedBlobs(relativePaths: item.blobPaths)
            }
        } else {
            add(item, notifyCapture: true)
            reservation.release()
        }
    }

    func add(_ item: PasteItem, notifyCapture: Bool = false) {
        guard !item.contentHash.isEmpty else { return }
        let storedItem: PasteItem
        if persistsHistory {
            storedItem = store.upsert(item)
        } else {
            storedItem = item
        }

        var capturedItem = storedItem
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
                capturedItem = updated
            }
        } else {
            items.append(storedItem)
        }

        sortItems()
        trim()
        if notifyCapture {
            onItemCaptured?(capturedItem)
        }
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
            let keptItems = pinned + recent.prefix(keepCount)
            let remainingRefs = Set(keptItems.flatMap(\.blobPaths))
            let removed = dropped.flatMap(\.blobPaths).filter { !remainingRefs.contains($0) }
            sessionStore.deleteUnreferencedBlobs(relativePaths: removed, keeping: remainingRefs)
            thumbnailCache.evict(paths: removed)
        }
        items = pinned + recent.prefix(keepCount)
        onItemsPruned?(Set(items.map(\.id)))
    }

    private func invalidateSearchCache() {
        cachedSearchKey = nil
        cachedSearchMatches = []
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
