import Foundation
import os
import SQLite3

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

final class BlobReservation: @unchecked Sendable {
    private let store: HistoryStore
    private let state = OSAllocatedUnfairLock<[String]>(initialState: [])

    init(store: HistoryStore, paths: [String] = []) {
        self.store = store
        let valid = paths.filter { !$0.isEmpty }
        if !valid.isEmpty {
            store.reserveBlobPaths(valid)
            state.withLock { $0.append(contentsOf: valid) }
        }
    }

    func add(_ relativePath: String) {
        guard !relativePath.isEmpty else { return }
        store.reserveBlobPaths([relativePath])
        state.withLock { $0.append(relativePath) }
    }

    func release() {
        let paths = state.withLock { current -> [String] in
            defer { current.removeAll() }
            return current
        }
        if !paths.isEmpty {
            store.releaseBlobPaths(paths)
        }
    }

    deinit {
        release()
    }
}

final class HistoryStore: @unchecked Sendable {
    static let defaultDirectoryName = "modaPaste"
    static let databaseFileName = "history.sqlite"
    static let blobsDirectoryName = "blobs"
    static let thumbsDirectoryName = "thumbs"
    static let sessionDirectoryPrefix = "modaPaste-session-"

    private static let activeSessionDirectories = OSAllocatedUnfairLock<Set<String>>(initialState: [])

    let baseDirectoryURL: URL
    let blobsDirectoryURL: URL
    let thumbsDirectoryURL: URL
    let databaseURL: URL?
    let isInMemory: Bool
    let isEphemeralDirectory: Bool

    private let lock = OSAllocatedUnfairLock()
    private let blobLock = OSAllocatedUnfairLock()
    private var db: OpaquePointer?
    private var inFlightBlobReservations: [String: Int] = [:]
    /// Test seam: invoked at the start of blob file I/O, outside the SQLite lock.
    var blobIOProbe: (() -> Void)?
    /// Test seam: invoked at the start of `loadAll`, outside the SQLite lock.
    var loadAllProbe: (() -> Void)?

    static func defaultBaseDirectoryURL(fileManager: FileManager = .default) -> URL {
        let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport.appendingPathComponent(defaultDirectoryName, isDirectory: true)
    }

    static func defaultStore() -> HistoryStore {
        let url = defaultBaseDirectoryURL()
        if let store = try? HistoryStore(directoryURL: url, inMemory: false) {
            return store
        }
        let fallbackURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("modapaste-fallback-\(UUID().uuidString)", isDirectory: true)
        if let store = try? HistoryStore(directoryURL: fallbackURL, inMemory: true, isEphemeralDirectory: true) {
            return store
        }
        return HistoryStore(unopenedFallbackDirectory: fallbackURL)
    }

    static func makeSessionStore() -> HistoryStore {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(sessionDirectoryPrefix)\(UUID().uuidString)", isDirectory: true)
        if let store = try? HistoryStore(directoryURL: url, inMemory: true, isEphemeralDirectory: true) {
            return store
        }
        return HistoryStore(unopenedFallbackDirectory: url)
    }

    @discardableResult
    static func sweepStaleSessionDirectories(
        in directory: URL = FileManager.default.temporaryDirectory,
        excluding excludedURLs: Set<URL> = []
    ) -> Int {
        let keys: Set<URLResourceKey> = [.isSymbolicLinkKey, .isDirectoryKey]
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles]
        ) else { return 0 }
        let excludedKeys = Set(excludedURLs.map(normalizedDirectoryKey))
        let activeKeys = activeSessionDirectories.withLock { $0 }
        var removedCount = 0
        for entry in entries where entry.lastPathComponent.hasPrefix(sessionDirectoryPrefix) {
            guard let values = try? entry.resourceValues(forKeys: keys),
                  values.isSymbolicLink != true,
                  values.isDirectory == true else {
                continue
            }
            let key = normalizedDirectoryKey(entry)
            if !excludedKeys.contains(key), !activeKeys.contains(key), (try? FileManager.default.removeItem(at: entry)) != nil {
                removedCount += 1
            }
        }
        return removedCount
    }

    private static func normalizedDirectoryKey(_ url: URL) -> String {
        url.resolvingSymlinksInPath().standardizedFileURL.path
    }

    private init(unopenedFallbackDirectory: URL) {
        self.baseDirectoryURL = unopenedFallbackDirectory.standardizedFileURL
        self.blobsDirectoryURL = self.baseDirectoryURL.appendingPathComponent(Self.blobsDirectoryName, isDirectory: true)
        self.thumbsDirectoryURL = self.baseDirectoryURL.appendingPathComponent(Self.thumbsDirectoryName, isDirectory: true)
        self.databaseURL = nil
        self.isInMemory = true
        self.isEphemeralDirectory = true
        self.db = nil
        let key = Self.normalizedDirectoryKey(self.baseDirectoryURL)
        Self.activeSessionDirectories.withLock { _ = $0.insert(key) }
    }

    init(directoryURL: URL, inMemory: Bool = false, isEphemeralDirectory: Bool = false) throws {
        self.baseDirectoryURL = directoryURL.standardizedFileURL
        self.blobsDirectoryURL = self.baseDirectoryURL.appendingPathComponent(Self.blobsDirectoryName, isDirectory: true)
        self.thumbsDirectoryURL = self.baseDirectoryURL.appendingPathComponent(Self.thumbsDirectoryName, isDirectory: true)
        self.isInMemory = inMemory
        self.isEphemeralDirectory = isEphemeralDirectory
        self.databaseURL = inMemory ? nil : self.baseDirectoryURL.appendingPathComponent(Self.databaseFileName)

        let registeredKey: String? = isEphemeralDirectory ? Self.normalizedDirectoryKey(self.baseDirectoryURL) : nil
        if let registeredKey {
            Self.activeSessionDirectories.withLock { _ = $0.insert(registeredKey) }
        }
        var initSucceeded = false
        defer {
            if !initSucceeded, let registeredKey {
                Self.activeSessionDirectories.withLock { _ = $0.remove(registeredKey) }
            }
        }

        try Self.ensurePrivateDirectory(self.baseDirectoryURL)
        try Self.ensurePrivateDirectory(self.blobsDirectoryURL)
        try Self.ensurePrivateDirectory(self.thumbsDirectoryURL)

        let path = inMemory ? ":memory:" : self.databaseURL!.path
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        let status = sqlite3_open_v2(path, &handle, flags, nil)
        guard status == SQLITE_OK, let handle else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "unknown error"
            if let handle { sqlite3_close(handle) }
            throw HistoryStoreError.openFailed(code: status, message: message)
        }

        self.db = handle
        if !inMemory, let dbURL = self.databaseURL {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o600],
                ofItemAtPath: dbURL.path
            )
        }

        do {
            try configureAndMigrateSchema()
        } catch {
            close()
            throw error
        }
        initSucceeded = true
    }

    deinit {
        close()
        if isEphemeralDirectory {
            try? FileManager.default.removeItem(at: baseDirectoryURL)
            let key = Self.normalizedDirectoryKey(baseDirectoryURL)
            Self.activeSessionDirectories.withLock { _ = $0.remove(key) }
        }
    }

    func close() {
        lock.withLock {
            if let db {
                sqlite3_close(db)
                self.db = nil
            }
        }
    }

    func destroyEphemeralDirectory() {
        guard isEphemeralDirectory else { return }
        close()
        blobLock.withLock {
            try? FileManager.default.removeItem(at: baseDirectoryURL)
        }
        let key = Self.normalizedDirectoryKey(baseDirectoryURL)
        Self.activeSessionDirectories.withLock { _ = $0.remove(key) }
    }

    static func ensurePrivateDirectory(_ url: URL) throws {
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path) {
            try fm.createDirectory(
                at: url,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        }
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    }

    // MARK: - Blob Paths & Coordinated Disk IO

    func blobURL(for relativePath: String) -> URL? {
        let trimmed = relativePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("/") else { return nil }
        let resolved = baseDirectoryURL.appendingPathComponent(trimmed).standardizedFileURL
        let basePath = baseDirectoryURL.path.hasSuffix("/") ? baseDirectoryURL.path : baseDirectoryURL.path + "/"
        guard resolved.path.hasPrefix(basePath) else { return nil }
        return resolved
    }

    func writeBlob(data: Data, relativePath: String) throws {
        guard let targetURL = blobURL(for: relativePath) else {
            throw HistoryStoreError.invalidBlobPath(relativePath)
        }
        blobIOProbe?()
        try blobLock.withLock {
            let parent = targetURL.deletingLastPathComponent()
            try Self.ensurePrivateDirectory(parent)
            if !FileManager.default.fileExists(atPath: targetURL.path) {
                try data.write(to: targetURL, options: [.atomic])
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: targetURL.path)
            }
        }
    }

    func readBlob(relativePath: String) -> Data? {
        guard let targetURL = blobURL(for: relativePath) else { return nil }
        blobIOProbe?()
        return try? Data(contentsOf: targetURL)
    }

    func copyBlobs(relativePaths: [String], to destination: HistoryStore) {
        guard destination !== self else { return }
        for rel in relativePaths {
            if let data = readBlob(relativePath: rel) {
                try? destination.writeBlob(data: data, relativePath: rel)
            }
        }
    }

    func reserveBlobPaths(_ relativePaths: [String]) {
        lock.withLock {
            for path in relativePaths where !path.isEmpty {
                inFlightBlobReservations[path, default: 0] += 1
            }
        }
    }

    func releaseBlobPaths(_ relativePaths: [String]) {
        lock.withLock {
            for path in relativePaths where !path.isEmpty {
                guard let count = inFlightBlobReservations[path] else { continue }
                if count <= 1 {
                    inFlightBlobReservations.removeValue(forKey: path)
                } else {
                    inFlightBlobReservations[path] = count - 1
                }
            }
        }
    }

    func deleteUnreferencedBlobs(relativePaths: [String], keeping stillReferenced: Set<String> = []) {
        let toDelete = lock.withLock {
            let protected = stillReferenced.union(allProtectedBlobPathsLocked(db: db))
            return relativePaths.filter { !protected.contains($0) }
        }
        deleteBlobFiles(relativePaths: toDelete)
    }

    // MARK: - CRUD & Queries

    func loadAll() -> [PasteItem] {
        loadAllProbe?()
        return lock.withLock {
            guard let db else { return [] }
            let sql = """
            SELECT id, kind, content_hash, \(Self.summaryPlainTextSQL), rich_blob_path, image_blob_path,
                   thumb_blob_path, file_paths_json, color_hex, source_bundle_id,
                   source_app_name, char_count, pixel_width, pixel_height,
                   is_pinned, created_at, last_used_at
            FROM items
            ORDER BY is_pinned DESC, last_used_at DESC, created_at DESC, id ASC;
            """
            return fetchItems(db: db, sql: sql, bind: nil)
        }
    }

    func loadPlainText(id: UUID) -> String? {
        lock.withLock {
            guard let db else { return nil }
            let sql = "SELECT plain_text FROM items WHERE id = ? LIMIT 1;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_text(stmt, 1, id.uuidString, -1, sqliteTransient)
            guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
            return optionalText(stmt, 0) ?? ""
        }
    }

    func loadPlainTexts(ids: [UUID]) -> [UUID: String] {
        guard !ids.isEmpty else { return [:] }
        return lock.withLock {
            guard let db else { return [:] }
            var result: [UUID: String] = [:]
            result.reserveCapacity(ids.count)
            let sql = "SELECT plain_text FROM items WHERE id = ? LIMIT 1;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [:] }
            defer { sqlite3_finalize(stmt) }
            for id in ids {
                sqlite3_reset(stmt)
                sqlite3_clear_bindings(stmt)
                sqlite3_bind_text(stmt, 1, id.uuidString, -1, sqliteTransient)
                if sqlite3_step(stmt) == SQLITE_ROW {
                    result[id] = optionalText(stmt, 0) ?? ""
                }
            }
            return result
        }
    }

    func hydratingFullText(_ items: [PasteItem]) -> [PasteItem] {
        let missingIDs = items.compactMap { $0.hasResidentFullText ? nil : $0.id }
        guard !missingIDs.isEmpty else { return items }
        let texts = loadPlainTexts(ids: missingIDs)
        return items.map { item in
            guard !item.hasResidentFullText, let full = texts[item.id] else { return item }
            return item.withFullText(full)
        }
    }

    func itemCount() -> Int {
        lock.withLock {
            guard let db else { return 0 }
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM items;", -1, &stmt, nil) == SQLITE_OK,
                  let stmt else { return 0 }
            defer { sqlite3_finalize(stmt) }
            return sqlite3_step(stmt) == SQLITE_ROW ? Int(sqlite3_column_int64(stmt, 0)) : 0
        }
    }

    func searchFTS(query: String) -> [UUID] {
        guard let matchExpr = Self.ftsMatchExpression(for: query) else { return [] }
        return lock.withLock {
            guard let db else { return [] }
            let sql = """
            SELECT i.id
            FROM items_fts f
            JOIN items i ON i.id = f.id
            WHERE items_fts MATCH ?
            ORDER BY i.is_pinned DESC, i.last_used_at DESC, i.created_at DESC, i.id ASC;
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
                return []
            }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_text(stmt, 1, matchExpr, -1, sqliteTransient)
            var ids: [UUID] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let cStr = sqlite3_column_text(stmt, 0),
                   let uuid = UUID(uuidString: String(cString: cStr)) {
                    ids.append(uuid)
                }
            }
            return ids
        }
    }

    func search(query: String, filter: PasteFilter) -> [PasteItem] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return lock.withLock {
            guard let db else { return [] }

            var clauses: [String] = []
            switch filter {
            case .all: break
            case .pinned: clauses.append("i.is_pinned = 1")
            case .text: clauses.append("i.kind = 'text'")
            case .links: clauses.append("i.kind = 'link'")
            case .images: clauses.append("i.kind = 'image'")
            case .files: clauses.append("i.kind = 'file'")
            case .colors: clauses.append("i.kind = 'color'")
            }

            let matchExpr = trimmed.isEmpty ? nil : Self.ftsMatchExpression(for: trimmed)
            let cleanedForLike = Self.stripControlCharacters(trimmed)
            let likePattern = cleanedForLike.isEmpty ? nil : "%\(Self.escapeLike(cleanedForLike))%"

            if let matchExpr, let likePattern {
                clauses.append("""
                (i.id IN (SELECT id FROM items_fts WHERE items_fts MATCH ?)
                 OR i.plain_text LIKE ? ESCAPE '\\'
                 OR COALESCE(i.source_app_name, '') LIKE ? ESCAPE '\\'
                 OR COALESCE(i.source_bundle_id, '') LIKE ? ESCAPE '\\'
                 OR COALESCE(i.file_paths_json, '') LIKE ? ESCAPE '\\'
                 OR COALESCE(i.color_hex, '') LIKE ? ESCAPE '\\')
                """)
                let whereSQL = "WHERE " + clauses.joined(separator: " AND ")
                let sql = """
                SELECT i.id, i.kind, i.content_hash, \(Self.summaryPlainTextSQL(column: "i.plain_text")), i.rich_blob_path, i.image_blob_path,
                       i.thumb_blob_path, i.file_paths_json, i.color_hex, i.source_bundle_id,
                       i.source_app_name, i.char_count, i.pixel_width, i.pixel_height,
                       i.is_pinned, i.created_at, i.last_used_at
                FROM items i
                \(whereSQL)
                ORDER BY i.is_pinned DESC, i.last_used_at DESC, i.created_at DESC, i.id ASC;
                """
                return fetchItems(db: db, sql: sql) { stmt in
                    sqlite3_bind_text(stmt, 1, matchExpr, -1, sqliteTransient)
                    for idx in 2...6 {
                        sqlite3_bind_text(stmt, Int32(idx), likePattern, -1, sqliteTransient)
                    }
                }
            } else if let likePattern {
                clauses.append("""
                (i.plain_text LIKE ? ESCAPE '\\'
                 OR COALESCE(i.source_app_name, '') LIKE ? ESCAPE '\\'
                 OR COALESCE(i.source_bundle_id, '') LIKE ? ESCAPE '\\'
                 OR COALESCE(i.file_paths_json, '') LIKE ? ESCAPE '\\'
                 OR COALESCE(i.color_hex, '') LIKE ? ESCAPE '\\')
                """)
                let whereSQL = "WHERE " + clauses.joined(separator: " AND ")
                let sql = """
                SELECT i.id, i.kind, i.content_hash, \(Self.summaryPlainTextSQL(column: "i.plain_text")), i.rich_blob_path, i.image_blob_path,
                       i.thumb_blob_path, i.file_paths_json, i.color_hex, i.source_bundle_id,
                       i.source_app_name, i.char_count, i.pixel_width, i.pixel_height,
                       i.is_pinned, i.created_at, i.last_used_at
                FROM items i
                \(whereSQL)
                ORDER BY i.is_pinned DESC, i.last_used_at DESC, i.created_at DESC, i.id ASC;
                """
                return fetchItems(db: db, sql: sql) { stmt in
                    for idx in 1...5 {
                        sqlite3_bind_text(stmt, Int32(idx), likePattern, -1, sqliteTransient)
                    }
                }
            } else {
                let whereSQL = clauses.isEmpty ? "" : "WHERE " + clauses.joined(separator: " AND ")
                let sql = """
                SELECT i.id, i.kind, i.content_hash, \(Self.summaryPlainTextSQL(column: "i.plain_text")), i.rich_blob_path, i.image_blob_path,
                       i.thumb_blob_path, i.file_paths_json, i.color_hex, i.source_bundle_id,
                       i.source_app_name, i.char_count, i.pixel_width, i.pixel_height,
                       i.is_pinned, i.created_at, i.last_used_at
                FROM items i
                \(whereSQL)
                ORDER BY i.is_pinned DESC, i.last_used_at DESC, i.created_at DESC, i.id ASC;
                """
                return fetchItems(db: db, sql: sql, bind: nil)
            }
        }
    }

    func upsertVerified(_ item: PasteItem) -> Result<PasteItem, HistoryStoreError> {
        lock.withLock {
            guard let db else {
                return .failure(.databaseUnavailable)
            }
            if case .failure(let error) = execChecked(db: db, sql: "BEGIN IMMEDIATE;") {
                return .failure(error)
            }

            let target: PasteItem
            let writeOK: Bool
            let persisted = item.hasResidentFullText ? item : item.withFullText(loadPlainTextLocked(db: db, id: item.id) ?? item.text)
            if let existing = fetchByContentHash(db: db, contentHash: persisted.contentHash) {
                var merged = existing
                merged.lastUsedAt = max(existing.lastUsedAt, persisted.lastUsedAt)
                merged.sourceApp = persisted.sourceApp ?? existing.sourceApp
                merged.sourceBundleID = persisted.sourceBundleID ?? existing.sourceBundleID
                merged.richBlobPath = persisted.richBlobPath ?? existing.richBlobPath
                merged.imageBlobPath = persisted.imageBlobPath ?? existing.imageBlobPath
                merged.thumbBlobPath = persisted.thumbBlobPath ?? existing.thumbBlobPath
                merged.pixelWidth = persisted.pixelWidth ?? existing.pixelWidth
                merged.pixelHeight = persisted.pixelHeight ?? existing.pixelHeight
                if !persisted.filePaths.isEmpty { merged.filePaths = persisted.filePaths }
                merged.colorHex = persisted.colorHex ?? existing.colorHex
                merged.charCount = persisted.charCount
                merged.isPinned = existing.isPinned || persisted.isPinned
                merged.text = persisted.hasResidentFullText ? persisted.text : existing.text
                merged.kind = persisted.kind
                merged.storedLineCount = persisted.storedLineCount ?? existing.storedLineCount
                target = merged
                writeOK = updateItem(db: db, item: merged)
            } else {
                target = persisted
                writeOK = insertItem(db: db, item: persisted)
            }

            guard writeOK, replaceFTS(db: db, item: target) else {
                let code = sqlite3_errcode(db)
                let message = String(cString: sqlite3_errmsg(db))
                _ = execChecked(db: db, sql: "ROLLBACK;")
                return .failure(.transactionFailed(code: code, message: message))
            }

            if case .failure(let error) = execChecked(db: db, sql: "COMMIT;") {
                _ = execChecked(db: db, sql: "ROLLBACK;")
                return .failure(error)
            }
            return .success(target)
        }
    }

    @discardableResult
    func upsert(_ item: PasteItem) -> PasteItem {
        switch upsertVerified(item) {
        case .success(let stored):
            return stored
        case .failure:
            return item
        }
    }

    @discardableResult
    func setPinned(id: UUID, isPinned: Bool) -> Bool {
        lock.withLock {
            guard let db else { return false }
            let sql = "UPDATE items SET is_pinned = ? WHERE id = ?;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return false }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int(stmt, 1, isPinned ? 1 : 0)
            sqlite3_bind_text(stmt, 2, id.uuidString, -1, sqliteTransient)
            return sqlite3_step(stmt) == SQLITE_DONE && sqlite3_changes(db) > 0
        }
    }

    @discardableResult
    func touch(id: UUID, at date: Date) -> Bool {
        lock.withLock {
            guard let db else { return false }
            let sql = "UPDATE items SET last_used_at = ? WHERE id = ?;"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return false }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_double(stmt, 1, date.timeIntervalSince1970)
            sqlite3_bind_text(stmt, 2, id.uuidString, -1, sqliteTransient)
            return sqlite3_step(stmt) == SQLITE_DONE && sqlite3_changes(db) > 0
        }
    }

    @discardableResult
    func remove(id: UUID) -> [String] {
        let toDelete: [String] = lock.withLock {
            guard let db else { return [] }
            let candidates = blobPaths(db: db, whereSQL: "WHERE id = ?", bind: { stmt in
                sqlite3_bind_text(stmt, 1, id.uuidString, -1, sqliteTransient)
            })
            guard case .success = execChecked(db: db, sql: "BEGIN IMMEDIATE;") else { return [] }
            guard deleteByID(db: db, id: id),
                  case .success = execChecked(db: db, sql: "COMMIT;") else {
                _ = execChecked(db: db, sql: "ROLLBACK;")
                return []
            }
            let referenced = allProtectedBlobPathsLocked(db: db)
            return candidates.filter { !referenced.contains($0) }
        }
        deleteBlobFiles(relativePaths: toDelete)
        return toDelete
    }

    @discardableResult
    func clearUnpinned() -> [String] {
        let toDelete: [String] = lock.withLock {
            guard let db else { return [] }
            let candidates = blobPaths(db: db, whereSQL: "WHERE is_pinned = 0", bind: nil)
            guard case .success = execChecked(db: db, sql: "BEGIN IMMEDIATE;") else { return [] }
            guard case .success = execChecked(db: db, sql: "DELETE FROM items_fts WHERE id IN (SELECT id FROM items WHERE is_pinned = 0);"),
                  case .success = execChecked(db: db, sql: "DELETE FROM items WHERE is_pinned = 0;"),
                  case .success = execChecked(db: db, sql: "COMMIT;") else {
                _ = execChecked(db: db, sql: "ROLLBACK;")
                return []
            }
            let referenced = allProtectedBlobPathsLocked(db: db)
            _ = checkpointWALTruncateLocked(db: db)
            return candidates.filter { !referenced.contains($0) }
        }
        deleteBlobFiles(relativePaths: toDelete)
        return toDelete
    }

    @discardableResult
    func clearAll() -> [String] {
        let toDelete: [String] = lock.withLock {
            guard let db else { return [] }
            let candidates = Array(allReferencedBlobPathsLocked(db: db))
            guard case .success = execChecked(db: db, sql: "BEGIN IMMEDIATE;") else { return [] }
            guard case .success = execChecked(db: db, sql: "DELETE FROM items_fts;"),
                  case .success = execChecked(db: db, sql: "DELETE FROM items;"),
                  case .success = execChecked(db: db, sql: "COMMIT;") else {
                _ = execChecked(db: db, sql: "ROLLBACK;")
                return []
            }
            let referenced = allProtectedBlobPathsLocked(db: db)
            _ = checkpointWALTruncateLocked(db: db)
            return candidates.filter { !referenced.contains($0) }
        }
        deleteBlobFiles(relativePaths: toDelete)
        _ = cleanupOrphanedBlobs()
        return toDelete
    }

    func isSecureDeleteEnabled() -> Bool {
        lock.withLock {
            guard let db else { return false }
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "PRAGMA secure_delete;", -1, &stmt, nil) == SQLITE_OK, let stmt else { return false }
            defer { sqlite3_finalize(stmt) }
            return sqlite3_step(stmt) == SQLITE_ROW && sqlite3_column_int(stmt, 0) != 0
        }
    }

    @discardableResult
    func checkpointWALTruncate() -> Bool {
        lock.withLock { db.map(checkpointWALTruncateLocked) ?? false }
    }

    @discardableResult
    func trim(capacity: Int) -> [String] {
        let toDelete: [String] = lock.withLock {
            guard let db else { return [] }
            let pinnedCount = countRows(db: db, whereSQL: "WHERE is_pinned = 1")
            let totalCount = countRows(db: db, whereSQL: "")
            guard totalCount > capacity else { return [] }

            let keepUnpinned = max(0, capacity - pinnedCount)
            let sql = """
            SELECT id, rich_blob_path, image_blob_path, thumb_blob_path
            FROM items
            WHERE is_pinned = 0
            ORDER BY last_used_at DESC, created_at DESC, id ASC
            LIMIT -1 OFFSET ?;
            """
            var idsToDelete: [String] = []
            var candidateBlobs: [String] = []
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt {
                defer { sqlite3_finalize(stmt) }
                sqlite3_bind_int(stmt, 1, Int32(keepUnpinned))
                while sqlite3_step(stmt) == SQLITE_ROW {
                    if let cID = sqlite3_column_text(stmt, 0) {
                        idsToDelete.append(String(cString: cID))
                    }
                    for col in 1...3 {
                        if let cPath = sqlite3_column_text(stmt, Int32(col)) {
                            candidateBlobs.append(String(cString: cPath))
                        }
                    }
                }
            }
            guard !idsToDelete.isEmpty else { return [] }

            guard case .success = execChecked(db: db, sql: "BEGIN IMMEDIATE;") else { return [] }
            var allDeleted = true
            for rawID in idsToDelete {
                if !deleteByRawID(db: db, rawID: rawID) {
                    allDeleted = false
                    break
                }
            }
            guard allDeleted, case .success = execChecked(db: db, sql: "COMMIT;") else {
                _ = execChecked(db: db, sql: "ROLLBACK;")
                return []
            }

            let referenced = allProtectedBlobPathsLocked(db: db)
            return candidateBlobs.filter { !referenced.contains($0) }
        }
        deleteBlobFiles(relativePaths: toDelete)
        return toDelete
    }

    @discardableResult
    func replaceAll(with items: [PasteItem]) -> Bool {
        lock.withLock {
            guard let db else { return false }
            guard case .success = execChecked(db: db, sql: "BEGIN IMMEDIATE;") else { return false }
            guard case .success = execChecked(db: db, sql: "DELETE FROM items_fts;"),
                  case .success = execChecked(db: db, sql: "DELETE FROM items;") else {
                _ = execChecked(db: db, sql: "ROLLBACK;")
                return false
            }
            for item in items {
                let persisted = item.hasResidentFullText ? item : item.withFullText(loadPlainTextLocked(db: db, id: item.id) ?? item.text)
                guard persisted.hasResidentFullText,
                      insertItem(db: db, item: persisted),
                      replaceFTS(db: db, item: persisted) else {
                    _ = execChecked(db: db, sql: "ROLLBACK;")
                    return false
                }
            }
            guard case .success = execChecked(db: db, sql: "COMMIT;") else {
                _ = execChecked(db: db, sql: "ROLLBACK;")
                return false
            }
            return true
        }
    }

    @discardableResult
    func cleanupOrphanedBlobs() -> Int {
        blobIOProbe?()
        var candidates: [(rel: String, url: URL)] = []
        for subdir in [Self.blobsDirectoryName, Self.thumbsDirectoryName] {
            let dirURL = baseDirectoryURL.appendingPathComponent(subdir, isDirectory: true)
            guard let entries = try? FileManager.default.contentsOfDirectory(
                at: dirURL,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) else { continue }
            for entry in entries {
                candidates.append(("\(subdir)/\(entry.lastPathComponent)", entry))
            }
        }
        let listed = candidates
        let referenced = lock.withLock { allProtectedBlobPathsLocked(db: db) }
        return blobLock.withLock {
            var removedCount = 0
            for candidate in listed where !referenced.contains(candidate.rel) {
                let stillProtected = lock.withLock { allProtectedBlobPathsLocked(db: db).contains(candidate.rel) }
                if stillProtected { continue }
                if (try? FileManager.default.removeItem(at: candidate.url)) != nil {
                    removedCount += 1
                }
            }
            return removedCount
        }
    }

    // MARK: - Private SQLite Helpers (must hold `lock`)

    private func allProtectedBlobPathsLocked(db: OpaquePointer?) -> Set<String> {
        var protected = db.map(allReferencedBlobPathsLocked(db:)) ?? []
        protected.formUnion(inFlightBlobReservations.keys)
        return protected
    }

    private func checkpointWALTruncateLocked(db: OpaquePointer) -> Bool {
        guard !isInMemory else { return true }
        var logFrames: Int32 = 0, checkpointedFrames: Int32 = 0
        return sqlite3_wal_checkpoint_v2(db, nil, SQLITE_CHECKPOINT_TRUNCATE, &logFrames, &checkpointedFrames) == SQLITE_OK
    }

    private func configureAndMigrateSchema() throws {
        try lock.withLock {
            guard let db else { return }
            let setupSQL = """
            PRAGMA busy_timeout = 3000;
            PRAGMA foreign_keys = ON;
            PRAGMA secure_delete = ON;
            \(isInMemory ? "" : "PRAGMA journal_mode = WAL;\nPRAGMA synchronous = NORMAL;")
            CREATE TABLE IF NOT EXISTS items (
                id TEXT PRIMARY KEY NOT NULL,
                kind TEXT NOT NULL,
                content_hash TEXT NOT NULL,
                plain_text TEXT NOT NULL DEFAULT '',
                rich_blob_path TEXT,
                image_blob_path TEXT,
                thumb_blob_path TEXT,
                file_paths_json TEXT,
                color_hex TEXT,
                source_bundle_id TEXT,
                source_app_name TEXT,
                char_count INTEGER NOT NULL DEFAULT 0,
                pixel_width INTEGER,
                pixel_height INTEGER,
                is_pinned INTEGER NOT NULL DEFAULT 0,
                created_at REAL NOT NULL,
                last_used_at REAL NOT NULL
            );
            CREATE UNIQUE INDEX IF NOT EXISTS idx_items_content_hash ON items(content_hash);
            CREATE INDEX IF NOT EXISTS idx_items_order ON items(is_pinned DESC, last_used_at DESC);
            CREATE VIRTUAL TABLE IF NOT EXISTS items_fts USING fts5(
                id UNINDEXED,
                plain_text,
                source_app_name,
                file_paths_text,
                color_hex,
                tokenize = 'unicode61'
            );
            """
            if case .failure(let error) = execChecked(db: db, sql: setupSQL) {
                if case .transactionFailed(let code, let message) = error {
                    throw HistoryStoreError.schemaFailed(code: code, message: message)
                }
                throw error
            }
        }
    }

    private func execChecked(db: OpaquePointer, sql: String) -> Result<Void, HistoryStoreError> {
        var errMsg: UnsafeMutablePointer<CChar>?
        let status = sqlite3_exec(db, sql, nil, nil, &errMsg)
        if status != SQLITE_OK {
            let message = errMsg.map { String(cString: $0) } ?? String(cString: sqlite3_errmsg(db))
            sqlite3_free(errMsg)
            return .failure(.transactionFailed(code: status, message: message))
        }
        return .success(())
    }

    private func fetchItems(
        db: OpaquePointer,
        sql: String,
        bind: ((OpaquePointer) -> Void)?
    ) -> [PasteItem] {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return []
        }
        defer { sqlite3_finalize(stmt) }
        bind?(stmt)

        var results: [PasteItem] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let item = decodeItem(from: stmt) {
                results.append(item)
            }
        }
        return results
    }

    private func fetchByContentHash(db: OpaquePointer, contentHash: String) -> PasteItem? {
        let sql = """
        SELECT id, kind, content_hash, plain_text, rich_blob_path, image_blob_path,
               thumb_blob_path, file_paths_json, color_hex, source_bundle_id,
               source_app_name, char_count, pixel_width, pixel_height,
               is_pinned, created_at, last_used_at
        FROM items
        WHERE content_hash = ?
        LIMIT 1;
        """
        return fetchItems(db: db, sql: sql) { stmt in
            sqlite3_bind_text(stmt, 1, contentHash, -1, sqliteTransient)
        }.first
    }

    private func loadPlainTextLocked(db: OpaquePointer, id: UUID) -> String? {
        let sql = "SELECT plain_text FROM items WHERE id = ? LIMIT 1;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, id.uuidString, -1, sqliteTransient)
        guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
        return optionalText(stmt, 0) ?? ""
    }

    private static var summaryPlainTextSQL: String {
        summaryPlainTextSQL(column: "plain_text")
    }

    private static func summaryPlainTextSQL(column: String) -> String {
        let limit = PasteItem.summaryTextLimit
        return "CASE WHEN length(\(column)) <= \(limit) THEN \(column) ELSE substr(\(column), 1, \(limit)) END"
    }

    private func insertItem(db: OpaquePointer, item: PasteItem) -> Bool {
        let sql = """
        INSERT INTO items (
            id, kind, content_hash, plain_text, rich_blob_path, image_blob_path,
            thumb_blob_path, file_paths_json, color_hex, source_bundle_id,
            source_app_name, char_count, pixel_width, pixel_height,
            is_pinned, created_at, last_used_at
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return false }
        defer { sqlite3_finalize(stmt) }
        bindItem(item, to: stmt)
        return sqlite3_step(stmt) == SQLITE_DONE
    }

    private func updateItem(db: OpaquePointer, item: PasteItem) -> Bool {
        let sql = """
        UPDATE items SET
            kind = ?, content_hash = ?, plain_text = ?, rich_blob_path = ?,
            image_blob_path = ?, thumb_blob_path = ?, file_paths_json = ?, color_hex = ?,
            source_bundle_id = ?, source_app_name = ?, char_count = ?, pixel_width = ?,
            pixel_height = ?, is_pinned = ?, created_at = ?, last_used_at = ?
        WHERE id = ?;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return false }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_text(stmt, 1, item.kind.rawValue, -1, sqliteTransient)
        sqlite3_bind_text(stmt, 2, item.contentHash, -1, sqliteTransient)
        sqlite3_bind_text(stmt, 3, item.text, -1, sqliteTransient)
        bindOptionalText(stmt, 4, item.richBlobPath)
        bindOptionalText(stmt, 5, item.imageBlobPath)
        bindOptionalText(stmt, 6, item.thumbBlobPath)
        bindOptionalText(stmt, 7, item.filePathsJSON)
        bindOptionalText(stmt, 8, item.colorHex)
        bindOptionalText(stmt, 9, item.sourceBundleID)
        bindOptionalText(stmt, 10, item.sourceApp)
        sqlite3_bind_int64(stmt, 11, Int64(item.charCount))
        bindOptionalInt(stmt, 12, item.pixelWidth)
        bindOptionalInt(stmt, 13, item.pixelHeight)
        sqlite3_bind_int(stmt, 14, item.isPinned ? 1 : 0)
        sqlite3_bind_double(stmt, 15, item.createdAt.timeIntervalSince1970)
        sqlite3_bind_double(stmt, 16, item.lastUsedAt.timeIntervalSince1970)
        sqlite3_bind_text(stmt, 17, item.id.uuidString, -1, sqliteTransient)
        return sqlite3_step(stmt) == SQLITE_DONE
    }

    private func replaceFTS(db: OpaquePointer, item: PasteItem) -> Bool {
        let deleteSQL = "DELETE FROM items_fts WHERE id = ?;"
        var delStmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, deleteSQL, -1, &delStmt, nil) == SQLITE_OK, let delStmt else {
            return false
        }
        sqlite3_bind_text(delStmt, 1, item.id.uuidString, -1, sqliteTransient)
        let delStatus = sqlite3_step(delStmt)
        sqlite3_finalize(delStmt)
        guard delStatus == SQLITE_DONE else { return false }

        let insertSQL = """
        INSERT INTO items_fts (id, plain_text, source_app_name, file_paths_text, color_hex)
        VALUES (?, ?, ?, ?, ?);
        """
        var insStmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, insertSQL, -1, &insStmt, nil) == SQLITE_OK, let insStmt else {
            return false
        }
        let filePathsText = item.filePaths
            .map { URL(fileURLWithPath: $0).lastPathComponent + " " + $0 }
            .joined(separator: " ")
        sqlite3_bind_text(insStmt, 1, item.id.uuidString, -1, sqliteTransient)
        sqlite3_bind_text(insStmt, 2, Self.stripControlCharacters(item.text), -1, sqliteTransient)
        sqlite3_bind_text(insStmt, 3, Self.stripControlCharacters(item.sourceApp ?? ""), -1, sqliteTransient)
        sqlite3_bind_text(insStmt, 4, Self.stripControlCharacters(filePathsText), -1, sqliteTransient)
        sqlite3_bind_text(insStmt, 5, Self.stripControlCharacters(item.colorHex ?? ""), -1, sqliteTransient)
        let insStatus = sqlite3_step(insStmt)
        sqlite3_finalize(insStmt)
        return insStatus == SQLITE_DONE
    }

    private func deleteByID(db: OpaquePointer, id: UUID) -> Bool {
        deleteByRawID(db: db, rawID: id.uuidString)
    }

    private func deleteByRawID(db: OpaquePointer, rawID: String) -> Bool {
        for sql in ["DELETE FROM items_fts WHERE id = ?;", "DELETE FROM items WHERE id = ?;"] {
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
                return false
            }
            sqlite3_bind_text(stmt, 1, rawID, -1, sqliteTransient)
            let status = sqlite3_step(stmt)
            sqlite3_finalize(stmt)
            if status != SQLITE_DONE {
                return false
            }
        }
        return true
    }

    private func countRows(db: OpaquePointer, whereSQL: String) -> Int {
        let sql = "SELECT COUNT(*) FROM items \(whereSQL);"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return 0 }
        defer { sqlite3_finalize(stmt) }
        return sqlite3_step(stmt) == SQLITE_ROW ? Int(sqlite3_column_int64(stmt, 0)) : 0
    }

    private func blobPaths(db: OpaquePointer, whereSQL: String, bind: ((OpaquePointer) -> Void)?) -> [String] {
        let sql = "SELECT rich_blob_path, image_blob_path, thumb_blob_path FROM items \(whereSQL);"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
        defer { sqlite3_finalize(stmt) }
        bind?(stmt)
        var paths: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            for col in 0...2 {
                if let cPath = sqlite3_column_text(stmt, Int32(col)) {
                    paths.append(String(cString: cPath))
                }
            }
        }
        return paths
    }

    private func allReferencedBlobPathsLocked(db: OpaquePointer) -> Set<String> {
        Set(blobPaths(db: db, whereSQL: "", bind: nil))
    }

    private func deleteBlobFiles(relativePaths: [String]) {
        guard !relativePaths.isEmpty else { return }
        blobIOProbe?()
        blobLock.withLock {
            for rel in relativePaths {
                let stillProtected = lock.withLock { allProtectedBlobPathsLocked(db: db).contains(rel) }
                if stillProtected { continue }
                if let url = blobURL(for: rel), FileManager.default.fileExists(atPath: url.path) {
                    try? FileManager.default.removeItem(at: url)
                }
            }
        }
    }

    private func bindItem(_ item: PasteItem, to stmt: OpaquePointer) {
        sqlite3_bind_text(stmt, 1, item.id.uuidString, -1, sqliteTransient)
        sqlite3_bind_text(stmt, 2, item.kind.rawValue, -1, sqliteTransient)
        sqlite3_bind_text(stmt, 3, item.contentHash, -1, sqliteTransient)
        sqlite3_bind_text(stmt, 4, item.text, -1, sqliteTransient)
        bindOptionalText(stmt, 5, item.richBlobPath)
        bindOptionalText(stmt, 6, item.imageBlobPath)
        bindOptionalText(stmt, 7, item.thumbBlobPath)
        bindOptionalText(stmt, 8, item.filePathsJSON)
        bindOptionalText(stmt, 9, item.colorHex)
        bindOptionalText(stmt, 10, item.sourceBundleID)
        bindOptionalText(stmt, 11, item.sourceApp)
        sqlite3_bind_int64(stmt, 12, Int64(item.charCount))
        bindOptionalInt(stmt, 13, item.pixelWidth)
        bindOptionalInt(stmt, 14, item.pixelHeight)
        sqlite3_bind_int(stmt, 15, item.isPinned ? 1 : 0)
        sqlite3_bind_double(stmt, 16, item.createdAt.timeIntervalSince1970)
        sqlite3_bind_double(stmt, 17, item.lastUsedAt.timeIntervalSince1970)
    }

    private func bindOptionalText(_ stmt: OpaquePointer, _ index: Int32, _ value: String?) {
        if let value {
            sqlite3_bind_text(stmt, index, value, -1, sqliteTransient)
        } else {
            sqlite3_bind_null(stmt, index)
        }
    }

    private func bindOptionalInt(_ stmt: OpaquePointer, _ index: Int32, _ value: Int?) {
        if let value {
            sqlite3_bind_int64(stmt, index, Int64(value))
        } else {
            sqlite3_bind_null(stmt, index)
        }
    }

    private func decodeItem(from stmt: OpaquePointer) -> PasteItem? {
        guard let rawID = optionalText(stmt, 0),
              let id = UUID(uuidString: rawID),
              let rawKind = optionalText(stmt, 1),
              let kind = ClipboardKind(rawValue: rawKind),
              let contentHash = optionalText(stmt, 2) else {
            return nil
        }

        let plainText = optionalText(stmt, 3) ?? ""
        let richBlobPath = optionalText(stmt, 4)
        let imageBlobPath = optionalText(stmt, 5)
        let thumbBlobPath = optionalText(stmt, 6)
        let filePathsJSON = optionalText(stmt, 7)
        let filePaths: [String] = filePathsJSON
            .flatMap { $0.data(using: .utf8) }
            .flatMap { try? JSONDecoder().decode([String].self, from: $0) } ?? []
        let colorHex = optionalText(stmt, 8)
        let sourceBundleID = optionalText(stmt, 9)
        let sourceApp = optionalText(stmt, 10)
        let charCount = Int(sqlite3_column_int64(stmt, 11))
        let pixelWidth = optionalInt(stmt, 12)
        let pixelHeight = optionalInt(stmt, 13)
        let isPinned = sqlite3_column_int(stmt, 14) != 0
        let createdAt = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 15))
        let lastUsedAt = Date(timeIntervalSince1970: sqlite3_column_double(stmt, 16))

        return PasteItem(
            id: id,
            kind: kind,
            contentHash: contentHash,
            text: plainText,
            richBlobPath: richBlobPath,
            imageBlobPath: imageBlobPath,
            thumbBlobPath: thumbBlobPath,
            filePaths: filePaths,
            colorHex: colorHex,
            sourceBundleID: sourceBundleID,
            sourceApp: sourceApp,
            charCount: charCount,
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight,
            isPinned: isPinned,
            createdAt: createdAt,
            lastUsedAt: lastUsedAt
        )
    }

    private func optionalText(_ stmt: OpaquePointer, _ col: Int32) -> String? {
        guard sqlite3_column_type(stmt, col) != SQLITE_NULL,
              let cStr = sqlite3_column_text(stmt, col) else {
            return nil
        }
        return String(cString: cStr)
    }

    private func optionalInt(_ stmt: OpaquePointer, _ col: Int32) -> Int? {
        guard sqlite3_column_type(stmt, col) != SQLITE_NULL else {
            return nil
        }
        return Int(sqlite3_column_int64(stmt, col))
    }

    static func stripControlCharacters(_ raw: String) -> String {
        String(raw.unicodeScalars.filter { scalar in
            if scalar == "\0" { return false }
            if scalar == " " || scalar == "\t" || scalar == "\n" || scalar == "\r" {
                return true
            }
            return !CharacterSet.controlCharacters.contains(scalar)
        })
    }

    static func ftsMatchExpression(for raw: String) -> String? {
        let cleaned = stripControlCharacters(raw)
        let tokens = cleaned
            .split(whereSeparator: { $0.isWhitespace })
            .map { token -> String in
                let escaped = token.replacingOccurrences(of: "\"", with: "\"\"")
                return "\"\(escaped)\"*"
            }
        return tokens.isEmpty ? nil : tokens.joined(separator: " ")
    }

    private static func escapeLike(_ raw: String) -> String {
        raw
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
    }
}

enum HistoryStoreError: LocalizedError {
    case openFailed(code: Int32, message: String)
    case schemaFailed(code: Int32, message: String)
    case transactionFailed(code: Int32, message: String)
    case databaseUnavailable
    case invalidBlobPath(String)

    var errorDescription: String? {
        switch self {
        case .openFailed(let code, let message):
            return "SQLite open failed (\(code)): \(message)"
        case .schemaFailed(let code, let message):
            return "SQLite schema setup failed (\(code)): \(message)"
        case .transactionFailed(let code, let message):
            return "SQLite transaction failed (\(code)): \(message)"
        case .databaseUnavailable:
            return "SQLite database unavailable"
        case .invalidBlobPath(let path):
            return "Invalid blob path: \(path)"
        }
    }
}
