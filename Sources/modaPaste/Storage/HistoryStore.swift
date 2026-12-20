import Foundation
import os
import SQLite3

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

final class HistoryStore: @unchecked Sendable {
    static let defaultDirectoryName = "modaPaste"
    static let databaseFileName = "history.sqlite"
    static let blobsDirectoryName = "blobs"
    static let thumbsDirectoryName = "thumbs"

    let baseDirectoryURL: URL
    let blobsDirectoryURL: URL
    let thumbsDirectoryURL: URL
    let databaseURL: URL?
    let isInMemory: Bool

    private let lock = OSAllocatedUnfairLock()
    private var db: OpaquePointer?

    static func defaultBaseDirectoryURL(fileManager: FileManager = .default) -> URL {
        let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return appSupport.appendingPathComponent(defaultDirectoryName, isDirectory: true)
    }

    static func defaultStore() -> HistoryStore {
        let url = defaultBaseDirectoryURL()
        do {
            return try HistoryStore(directoryURL: url, inMemory: false)
        } catch {
            // Fallback to in-memory store if Application Support is unavailable in restricted contexts.
            return try! HistoryStore(
                directoryURL: FileManager.default.temporaryDirectory
                    .appendingPathComponent("modapaste-fallback-\(UUID().uuidString)", isDirectory: true),
                inMemory: true
            )
        }
    }

    init(directoryURL: URL, inMemory: Bool = false) throws {
        self.baseDirectoryURL = directoryURL.standardizedFileURL
        self.blobsDirectoryURL = self.baseDirectoryURL.appendingPathComponent(Self.blobsDirectoryName, isDirectory: true)
        self.thumbsDirectoryURL = self.baseDirectoryURL.appendingPathComponent(Self.thumbsDirectoryName, isDirectory: true)
        self.isInMemory = inMemory
        self.databaseURL = inMemory ? nil : self.baseDirectoryURL.appendingPathComponent(Self.databaseFileName)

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

        try configureAndMigrateSchema()
    }

    deinit {
        close()
    }

    func close() {
        lock.withLock {
            if let db {
                sqlite3_close(db)
                self.db = nil
            }
        }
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

    // MARK: - Blob Paths & Disk IO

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
        let parent = targetURL.deletingLastPathComponent()
        try Self.ensurePrivateDirectory(parent)
        if !FileManager.default.fileExists(atPath: targetURL.path) {
            try data.write(to: targetURL, options: [.atomic])
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: targetURL.path)
        }
    }

    // MARK: - CRUD & Queries

    func loadAll() -> [PasteItem] {
        lock.withLock {
            guard let db else { return [] }
            let sql = """
            SELECT id, kind, content_hash, plain_text, rich_blob_path, image_blob_path,
                   thumb_blob_path, file_paths_json, color_hex, source_bundle_id,
                   source_app_name, char_count, pixel_width, pixel_height,
                   is_pinned, created_at, last_used_at
            FROM items
            ORDER BY is_pinned DESC, last_used_at DESC, created_at DESC, id ASC;
            """
            return fetchItems(db: db, sql: sql, bind: nil)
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
            }

            let matchExpr = trimmed.isEmpty ? nil : Self.ftsMatchExpression(for: trimmed)
            let likePattern = trimmed.isEmpty ? nil : "%\(Self.escapeLike(trimmed))%"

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
                SELECT i.id, i.kind, i.content_hash, i.plain_text, i.rich_blob_path, i.image_blob_path,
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
                SELECT i.id, i.kind, i.content_hash, i.plain_text, i.rich_blob_path, i.image_blob_path,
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
                SELECT i.id, i.kind, i.content_hash, i.plain_text, i.rich_blob_path, i.image_blob_path,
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

    @discardableResult
    func upsert(_ item: PasteItem) -> PasteItem {
        lock.withLock {
            guard let db else { return item }
            var result = item
            exec(db: db, sql: "BEGIN IMMEDIATE;")
            if let existing = fetchByContentHash(db: db, contentHash: item.contentHash) {
                var merged = existing
                merged.lastUsedAt = max(existing.lastUsedAt, item.lastUsedAt)
                merged.sourceApp = item.sourceApp ?? existing.sourceApp
                merged.sourceBundleID = item.sourceBundleID ?? existing.sourceBundleID
                merged.richBlobPath = item.richBlobPath ?? existing.richBlobPath
                merged.imageBlobPath = item.imageBlobPath ?? existing.imageBlobPath
                merged.thumbBlobPath = item.thumbBlobPath ?? existing.thumbBlobPath
                merged.pixelWidth = item.pixelWidth ?? existing.pixelWidth
                merged.pixelHeight = item.pixelHeight ?? existing.pixelHeight
                if !item.filePaths.isEmpty { merged.filePaths = item.filePaths }
                merged.colorHex = item.colorHex ?? existing.colorHex
                merged.charCount = item.charCount
                merged.isPinned = existing.isPinned || item.isPinned
                merged.text = item.text
                merged.kind = item.kind
                if updateItem(db: db, item: merged) {
                    replaceFTS(db: db, item: merged)
                    exec(db: db, sql: "COMMIT;")
                    result = merged
                } else {
                    exec(db: db, sql: "ROLLBACK;")
                }
            } else {
                if insertItem(db: db, item: item) {
                    replaceFTS(db: db, item: item)
                    exec(db: db, sql: "COMMIT;")
                    result = item
                } else {
                    exec(db: db, sql: "ROLLBACK;")
                }
            }
            return result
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
        let removedBlobs: [String] = lock.withLock {
            guard let db else { return [] }
            let candidates = blobPaths(db: db, whereSQL: "WHERE id = ?", bind: { stmt in
                sqlite3_bind_text(stmt, 1, id.uuidString, -1, sqliteTransient)
            })
            exec(db: db, sql: "BEGIN IMMEDIATE;")
            deleteByID(db: db, id: id)
            exec(db: db, sql: "COMMIT;")
            let referenced = allReferencedBlobPaths(db: db)
            return candidates.filter { !referenced.contains($0) }
        }
        deleteBlobFiles(relativePaths: removedBlobs)
        return removedBlobs
    }

    @discardableResult
    func clearUnpinned() -> [String] {
        let removedBlobs: [String] = lock.withLock {
            guard let db else { return [] }
            let candidates = blobPaths(db: db, whereSQL: "WHERE is_pinned = 0", bind: nil)
            exec(db: db, sql: "BEGIN IMMEDIATE;")
            exec(db: db, sql: "DELETE FROM items_fts WHERE id IN (SELECT id FROM items WHERE is_pinned = 0);")
            exec(db: db, sql: "DELETE FROM items WHERE is_pinned = 0;")
            exec(db: db, sql: "COMMIT;")
            let referenced = allReferencedBlobPaths(db: db)
            return candidates.filter { !referenced.contains($0) }
        }
        deleteBlobFiles(relativePaths: removedBlobs)
        return removedBlobs
    }

    @discardableResult
    func clearAll() -> [String] {
        let removedBlobs: [String] = lock.withLock {
            guard let db else { return [] }
            let candidates = Array(allReferencedBlobPaths(db: db))
            exec(db: db, sql: "BEGIN IMMEDIATE;")
            exec(db: db, sql: "DELETE FROM items_fts;")
            exec(db: db, sql: "DELETE FROM items;")
            exec(db: db, sql: "COMMIT;")
            return candidates
        }
        deleteBlobFiles(relativePaths: removedBlobs)
        cleanupOrphanedBlobs()
        return removedBlobs
    }

    @discardableResult
    func trim(capacity: Int) -> [String] {
        let removedBlobs: [String] = lock.withLock {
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

            exec(db: db, sql: "BEGIN IMMEDIATE;")
            for rawID in idsToDelete {
                deleteByRawID(db: db, rawID: rawID)
            }
            exec(db: db, sql: "COMMIT;")

            let referenced = allReferencedBlobPaths(db: db)
            return candidateBlobs.filter { !referenced.contains($0) }
        }
        deleteBlobFiles(relativePaths: removedBlobs)
        return removedBlobs
    }

    func replaceAll(with items: [PasteItem]) {
        lock.withLock {
            guard let db else { return }
            exec(db: db, sql: "BEGIN IMMEDIATE;")
            exec(db: db, sql: "DELETE FROM items_fts;")
            exec(db: db, sql: "DELETE FROM items;")
            for item in items {
                if insertItem(db: db, item: item) {
                    replaceFTS(db: db, item: item)
                }
            }
            exec(db: db, sql: "COMMIT;")
        }
    }

    @discardableResult
    func cleanupOrphanedBlobs() -> Int {
        let referenced: Set<String> = lock.withLock {
            guard let db else { return [] }
            return allReferencedBlobPaths(db: db)
        }
        let fm = FileManager.default
        var removedCount = 0
        for subdir in [Self.blobsDirectoryName, Self.thumbsDirectoryName] {
            let dirURL = baseDirectoryURL.appendingPathComponent(subdir, isDirectory: true)
            guard let entries = try? fm.contentsOfDirectory(
                at: dirURL,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) else { continue }
            for entry in entries {
                let rel = "\(subdir)/\(entry.lastPathComponent)"
                if !referenced.contains(rel) {
                    if (try? fm.removeItem(at: entry)) != nil {
                        removedCount += 1
                    }
                }
            }
        }
        return removedCount
    }

    // MARK: - Private SQLite Helpers

    private func configureAndMigrateSchema() throws {
        try lock.withLock {
            guard let db else { return }
            let setupSQL = """
            PRAGMA busy_timeout = 3000;
            PRAGMA foreign_keys = ON;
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
            var errMsg: UnsafeMutablePointer<CChar>?
            let status = sqlite3_exec(db, setupSQL, nil, nil, &errMsg)
            if status != SQLITE_OK {
                let message = errMsg.map { String(cString: $0) } ?? String(cString: sqlite3_errmsg(db))
                sqlite3_free(errMsg)
                throw HistoryStoreError.schemaFailed(code: status, message: message)
            }
        }
    }

    private func exec(db: OpaquePointer, sql: String) {
        sqlite3_exec(db, sql, nil, nil, nil)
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

    private func replaceFTS(db: OpaquePointer, item: PasteItem) {
        let deleteSQL = "DELETE FROM items_fts WHERE id = ?;"
        var delStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, deleteSQL, -1, &delStmt, nil) == SQLITE_OK, let delStmt {
            sqlite3_bind_text(delStmt, 1, item.id.uuidString, -1, sqliteTransient)
            sqlite3_step(delStmt)
            sqlite3_finalize(delStmt)
        }

        let insertSQL = """
        INSERT INTO items_fts (id, plain_text, source_app_name, file_paths_text, color_hex)
        VALUES (?, ?, ?, ?, ?);
        """
        var insStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, insertSQL, -1, &insStmt, nil) == SQLITE_OK, let insStmt {
            let filePathsText = item.filePaths
                .map { URL(fileURLWithPath: $0).lastPathComponent + " " + $0 }
                .joined(separator: " ")
            sqlite3_bind_text(insStmt, 1, item.id.uuidString, -1, sqliteTransient)
            sqlite3_bind_text(insStmt, 2, item.text, -1, sqliteTransient)
            sqlite3_bind_text(insStmt, 3, item.sourceApp ?? "", -1, sqliteTransient)
            sqlite3_bind_text(insStmt, 4, filePathsText, -1, sqliteTransient)
            sqlite3_bind_text(insStmt, 5, item.colorHex ?? "", -1, sqliteTransient)
            sqlite3_step(insStmt)
            sqlite3_finalize(insStmt)
        }
    }

    private func deleteByID(db: OpaquePointer, id: UUID) {
        deleteByRawID(db: db, rawID: id.uuidString)
    }

    private func deleteByRawID(db: OpaquePointer, rawID: String) {
        for sql in ["DELETE FROM items_fts WHERE id = ?;", "DELETE FROM items WHERE id = ?;"] {
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt {
                sqlite3_bind_text(stmt, 1, rawID, -1, sqliteTransient)
                sqlite3_step(stmt)
                sqlite3_finalize(stmt)
            }
        }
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

    private func allReferencedBlobPaths(db: OpaquePointer) -> Set<String> {
        Set(blobPaths(db: db, whereSQL: "", bind: nil))
    }

    private func deleteBlobFiles(relativePaths: [String]) {
        let fm = FileManager.default
        for rel in relativePaths {
            if let url = blobURL(for: rel), fm.fileExists(atPath: url.path) {
                try? fm.removeItem(at: url)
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

    static func ftsMatchExpression(for raw: String) -> String? {
        let tokens = raw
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
    case invalidBlobPath(String)

    var errorDescription: String? {
        switch self {
        case .openFailed(let code, let message):
            return "SQLite open failed (\(code)): \(message)"
        case .schemaFailed(let code, let message):
            return "SQLite schema setup failed (\(code)): \(message)"
        case .invalidBlobPath(let path):
            return "Invalid blob path: \(path)"
        }
    }
}
