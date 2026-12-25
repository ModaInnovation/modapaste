import AppKit
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import modaPaste

private func makeTempDir(_ prefix: String) -> URL {
    FileManager.default.temporaryDirectory
        .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
}

private func makePNGData(width: Int, height: Int, color: NSColor = .systemIndigo) -> Data {
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: width,
        pixelsHigh: height,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    )!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    color.setFill()
    NSRect(x: 0, y: 0, width: width, height: height).fill()
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

private func makeTIFFData(width: Int, height: Int, color: NSColor = .systemTeal) -> Data {
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: width,
        pixelsHigh: height,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    )!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    color.setFill()
    NSRect(x: 0, y: 0, width: width, height: height).fill()
    NSGraphicsContext.restoreGraphicsState()
    return rep.tiffRepresentation!
}

@Suite("SQLite & Blob Storage")
struct StorageTests {
    @Test("Directory uses 0o700 permissions and supports CRUD, dedup, FTS5 search, trim, and blob cleanup")
    func sqliteCrudFtsTrimAndBlobCleanup() throws {
        let dir = makeTempDir("modapaste-store")
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = try HistoryStore(directoryURL: dir, inMemory: false)
        let attrs = try FileManager.default.attributesOfItem(atPath: dir.path)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue
        #expect(perms == 0o700)

        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let first = PasteItem(
            kind: .text,
            text: "Swift SQLite FTS5 indexing",
            sourceBundleID: "com.apple.Terminal",
            sourceApp: "Terminal",
            createdAt: t0,
            lastUsedAt: t0
        )
        #expect(first.contentHash.count == 64)
        let storedFirst = store.upsert(first)
        #expect(storedFirst.id == first.id)

        // Duplicate content_hash merges into existing record and updates lastUsedAt.
        let t1 = t0.addingTimeInterval(60)
        let duplicate = PasteItem(
            kind: .text,
            text: "Swift SQLite FTS5 indexing",
            sourceBundleID: "com.apple.dt.Xcode",
            sourceApp: "Xcode",
            createdAt: t1,
            lastUsedAt: t1
        )
        let merged = store.upsert(duplicate)
        #expect(merged.id == first.id)
        #expect(merged.lastUsedAt == t1)
        #expect(merged.sourceBundleID == "com.apple.dt.Xcode")
        #expect(store.loadAll().count == 1)

        // FTS5 search finds indexed ASCII tokens directly.
        let ftsHits = store.searchFTS(query: "sqlite fts")
        #expect(ftsHits == [first.id])

        // Substring search handles CJK cleanly.
        let cjkItem = PasteItem(
            kind: .text,
            text: "欢迎使用剪贴板历史工具",
            sourceApp: "Notes",
            createdAt: t0.addingTimeInterval(10),
            lastUsedAt: t0.addingTimeInterval(10)
        )
        store.upsert(cjkItem)
        let cjkResults = store.search(query: "贴板", filter: .all)
        #expect(cjkResults.map(\.id) == [cjkItem.id])

        // Image blob lifecycle: write, verify, trim, and verify unreferenced blob deletion.
        let png = makePNGData(width: 400, height: 240)
        let artifacts = try #require(ClipboardIngestWorker.processAndStoreImage(rawData: png, isPNG: true, into: store))
        #expect(artifacts.pixelWidth == 400)
        #expect(artifacts.pixelHeight == 240)
        let thumbRel = try #require(artifacts.thumbBlobPath)
        let imageURL = try #require(store.blobURL(for: artifacts.imageBlobPath))
        let thumbURL = try #require(store.blobURL(for: thumbRel))
        #expect(FileManager.default.fileExists(atPath: imageURL.path))
        #expect(FileManager.default.fileExists(atPath: thumbURL.path))

        // Verify thumbnail max side <= 164px.
        let thumbSource = try #require(CGImageSourceCreateWithURL(thumbURL as CFURL, nil))
        let thumbProps = try #require(CGImageSourceCopyPropertiesAtIndex(thumbSource, 0, nil) as? [CFString: Any])
        let thumbW = try #require(thumbProps[kCGImagePropertyPixelWidth] as? Int)
        let thumbH = try #require(thumbProps[kCGImagePropertyPixelHeight] as? Int)
        #expect(max(thumbW, thumbH) <= 164)

        let imageItem = PasteItem(
            kind: .image,
            contentHash: artifacts.contentHash,
            text: "",
            imageBlobPath: artifacts.imageBlobPath,
            thumbBlobPath: thumbRel,
            pixelWidth: artifacts.pixelWidth,
            pixelHeight: artifacts.pixelHeight,
            createdAt: t0.addingTimeInterval(5),
            lastUsedAt: t0.addingTimeInterval(5)
        )
        store.upsert(imageItem)

        // Pin the older text item; trimming to capacity 2 should keep pinned + newest unpinned (cjkItem), dropping imageItem + its blobs.
        store.setPinned(id: first.id, isPinned: true)
        let removedBlobs = store.trim(capacity: 2)
        #expect(removedBlobs.contains(artifacts.imageBlobPath))
        #expect(removedBlobs.contains(thumbRel))
        #expect(!FileManager.default.fileExists(atPath: imageURL.path))
        #expect(!FileManager.default.fileExists(atPath: thumbURL.path))
        #expect(store.loadAll().map(\.id) == [first.id, cjkItem.id])

        // Orphan cleanup removes stray files.
        let orphanURL = store.blobsDirectoryURL.appendingPathComponent("orphan.png")
        try Data("orphan".utf8).write(to: orphanURL)
        #expect(store.cleanupOrphanedBlobs() == 1)
        #expect(!FileManager.default.fileExists(atPath: orphanURL.path))

        // clearAll removes everything.
        store.clearAll()
        #expect(store.loadAll().isEmpty)
    }

    @Test("In-memory SQLite mode works and supports full CRUD")
    func inMemoryStoreWorks() throws {
        let dir = makeTempDir("modapaste-mem")
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = try HistoryStore(directoryURL: dir, inMemory: true)
        #expect(store.isInMemory)
        #expect(store.databaseURL == nil)

        let item = PasteItem(kind: .text, text: "hello memory")
        store.upsert(item)
        #expect(store.loadAll().count == 1)
        store.remove(id: item.id)
        #expect(store.loadAll().isEmpty)
    }

    @Test("One-time lossless migration moves UserDefaults history into SQLite + blobs and removes legacy key")
    func legacyUserDefaultsMigration() throws {
        struct LegacyEntry: Codable {
            let id: UUID
            let kind: String
            let text: String
            let imageData: Data?
            let createdAt: Date
            let isPinned: Bool
            let sourceApp: String?
        }

        let suiteName = "modaPaste.tests.migration.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let dir = makeTempDir("modapaste-migration")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try HistoryStore(directoryURL: dir, inMemory: false)

        let png = makePNGData(width: 240, height: 120)
        let now = Date(timeIntervalSince1970: 1_700_100_000)
        let legacy: [LegacyEntry] = [
            LegacyEntry(id: UUID(), kind: "text", text: "Migrated note", imageData: nil, createdAt: now, isPinned: true, sourceApp: "Notes"),
            LegacyEntry(id: UUID(), kind: "link", text: "https://modainnovation.com", imageData: nil, createdAt: now.addingTimeInterval(-10), isPinned: false, sourceApp: "Safari"),
            LegacyEntry(id: UUID(), kind: "image", text: "", imageData: png, createdAt: now.addingTimeInterval(-20), isPinned: false, sourceApp: "Preview"),
        ]
        let encoded = try JSONEncoder().encode(legacy)
        defaults.set(encoded, forKey: LegacyHistoryMigrator.legacyHistoryKey)

        let result = LegacyHistoryMigrator.migrateIfNeeded(from: defaults, into: store)
        #expect(result.migratedCount == 3)
        #expect(result.skippedCount == 0)
        #expect(result.didRemoveLegacyKey)
        #expect(defaults.data(forKey: LegacyHistoryMigrator.legacyHistoryKey) == nil)

        let loaded = store.loadAll()
        #expect(loaded.count == 3)
        #expect(loaded[0].text == "Migrated note" && loaded[0].isPinned)
        #expect(loaded[1].kind == .link && loaded[1].text == "https://modainnovation.com")
        #expect(loaded[2].kind == .image)
        let imgPath = try #require(loaded[2].imageBlobPath)
        let thumbPath = try #require(loaded[2].thumbBlobPath)
        #expect(FileManager.default.fileExists(atPath: store.blobURL(for: imgPath)!.path))
        #expect(FileManager.default.fileExists(atPath: store.blobURL(for: thumbPath)!.path))
        #expect(loaded[2].pixelWidth == 240)
        #expect(loaded[2].pixelHeight == 120)
    }

    @Test("TIFF ingestion converts to PNG blob and generates JPEG thumbnail off main actor")
    func tiffIngestionConvertsToPNG() async throws {
        let dir = makeTempDir("modapaste-ingest")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try HistoryStore(directoryURL: dir, inMemory: false)
        let worker = ClipboardIngestWorker(store: store)

        let tiff = makeTIFFData(width: 300, height: 150)
        let payload = CapturedPasteboardPayload(
            content: .image(data: tiff, isPNG: false),
            sourceApp: "Preview",
            sourceBundleID: "com.apple.Preview",
            capturedAt: .now
        )

        let item = try #require(await worker.ingest(payload))
        #expect(item.kind == .image)
        #expect(item.contentHash.count == 64)
        #expect(item.pixelWidth == 300)
        #expect(item.pixelHeight == 150)
        let pngURL = try #require(item.imageBlobPath.flatMap(store.blobURL(for:)))
        let saved = try Data(contentsOf: pngURL)
        #expect(Array(saved.prefix(8)) == [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
    }
}

@Suite("Privacy, Classification & Pinning Invariants")
struct PrivacyAndClassificationTests {
    @Test("Concealed, transient, auto-generated types and password manager bundle IDs are blocked by default")
    func privacyBlockingRules() {
        for type in PrivacyPolicy.blockedPasteboardTypes {
            #expect(PrivacyPolicy.shouldBlock(
                pasteboardTypes: [type, NSPasteboard.PasteboardType.string.rawValue],
                sourceBundleID: "com.apple.TextEdit",
                filterSensitiveContent: true,
                customIgnoredBundleIDs: []
            ))
            #expect(!PrivacyPolicy.shouldBlock(
                pasteboardTypes: [type, NSPasteboard.PasteboardType.string.rawValue],
                sourceBundleID: "com.apple.TextEdit",
                filterSensitiveContent: false,
                customIgnoredBundleIDs: []
            ))
        }

        for app in PrivacyPolicy.defaultProtectedApps {
            #expect(PrivacyPolicy.shouldBlock(
                pasteboardTypes: [NSPasteboard.PasteboardType.string.rawValue],
                sourceBundleID: app.bundleID,
                filterSensitiveContent: true,
                customIgnoredBundleIDs: []
            ))
        }

        // Custom ignored bundle ID is always blocked even if default filter is turned off.
        #expect(PrivacyPolicy.shouldBlock(
            pasteboardTypes: [NSPasteboard.PasteboardType.string.rawValue],
            sourceBundleID: "com.example.SecretApp",
            filterSensitiveContent: false,
            customIgnoredBundleIDs: ["com.example.SecretApp"]
        ))
    }

    @MainActor
    @Test("Pasteboard reader prioritizes Finder files over string, respects privacy source, and captures rich text")
    func pasteboardPriorityAndPrivacyIntegration() async throws {
        let dir = makeTempDir("modapaste-pb")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try HistoryStore(directoryURL: dir, inMemory: false)
        let suiteName = "modaPaste.tests.pb.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let library = ClipboardLibrary(defaults: defaults, store: store)
        #expect(library.filterSensitiveContent)

        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }

        // Concealed copy is skipped.
        pb.clearContents()
        pb.setString("secret-password", forType: .string)
        pb.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
        let blocked = await library.captureFromPasteboard(pb, frontmostApp: nil)
        #expect(blocked == nil)

        // Password manager source header is skipped.
        pb.clearContents()
        pb.setString("onepassword-secret", forType: .string)
        pb.setString("com.1password.1password", forType: PrivacyPolicy.sourcePasteboardType)
        let blockedSource = await library.captureFromPasteboard(pb, frontmostApp: nil)
        #expect(blockedSource == nil)

        // Finder file URL takes priority over filename string.
        let sampleFile = dir.appendingPathComponent("report.pdf")
        try Data("pdf".utf8).write(to: sampleFile)
        pb.clearContents()
        pb.writeObjects([sampleFile as NSURL])
        pb.setString("report.pdf", forType: .string)
        let capturedFile = try #require(await library.captureFromPasteboard(pb, frontmostApp: nil))
        #expect(capturedFile.kind == .file)
        #expect(capturedFile.filePaths == [sampleFile.path])

        // Writing file item back to pasteboard restores file URLs.
        pb.clearContents()
        capturedFile.write(to: pb, blobURLResolver: store.blobURL(for:))
        let restoredURLs = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
        #expect(restoredURLs?.map(\.standardizedFileURL) == [sampleFile.standardizedFileURL])

        // Rich RTF text captures blob and supports plainTextOnly write.
        let attr = NSAttributedString(string: "Hello Rich World", attributes: [.font: NSFont.boldSystemFont(ofSize: 14)])
        let rtfData = try attr.data(from: NSRange(location: 0, length: attr.length), documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf])
        pb.clearContents()
        pb.setString("Hello Rich World", forType: .string)
        pb.setData(rtfData, forType: .rtf)
        let richItem = try #require(await library.captureFromPasteboard(pb, frontmostApp: nil))
        #expect(richItem.kind == .text)
        #expect(richItem.richBlobPath != nil)

        pb.clearContents()
        richItem.write(to: pb, blobURLResolver: store.blobURL(for:), plainTextOnly: false)
        #expect(pb.data(forType: .rtf) != nil)

        pb.clearContents()
        richItem.write(to: pb, blobURLResolver: store.blobURL(for:), plainTextOnly: true)
        #expect(pb.data(forType: .rtf) == nil)
        #expect(pb.string(forType: .string) == "Hello Rich World")
    }

    @Test("Strict link and color classification rules")
    func strictLinkAndColorClassification() {
        #expect(ClipboardClassifier.classifyText("https://modainnovation.com/docs").kind == .link)
        #expect(ClipboardClassifier.classifyText("http://example.com").kind == .link)
        #expect(ClipboardClassifier.classifyText("ftp://files.example.com/a.zip").kind == .link)
        #expect(ClipboardClassifier.classifyText("mailto:hello@modainnovation.com").kind == .link)

        // Rejected pseudo-URLs.
        #expect(ClipboardClassifier.classifyText("localhost:3000").kind == .text)
        #expect(ClipboardClassifier.classifyText("key:value").kind == .text)
        #expect(ClipboardClassifier.classifyText("color:red").kind == .text)
        #expect(ClipboardClassifier.classifyText("https://example.com\nsecond line").kind == .text)
        #expect(ClipboardClassifier.classifyText("https://").kind == .text)

        // Color classification.
        let hex3 = ClipboardClassifier.classifyText("#abc")
        #expect(hex3.kind == .color && hex3.colorHex == "#AABBCC")

        let hex6 = ClipboardClassifier.classifyText("#515add")
        #expect(hex6.kind == .color && hex6.colorHex == "#515ADD")
        #expect(ClipboardClassifier.nsColor(fromHex: hex6.colorHex!) != nil)

        let hex8 = ClipboardClassifier.classifyText("#515ADD80")
        #expect(hex8.kind == .color && hex8.colorHex == "#515ADD80")

        let rgb = ClipboardClassifier.classifyText("rgb(81, 90, 221)")
        #expect(rgb.kind == .color && rgb.colorHex == "#515ADD")

        let hsl = ClipboardClassifier.classifyText("hsl(0, 100%, 50%)")
        #expect(hsl.kind == .color && hsl.colorHex == "#FF0000")

        #expect(ClipboardClassifier.classifyText("rgb(999, 0, 0)").kind == .text)
    }

    @MainActor
    @Test("Global pinning invariant keeps (is_pinned DESC, last_used_at DESC) on add, touch, and unpin")
    func pinningSortInvariant() throws {
        let dir = makeTempDir("modapaste-pin")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try HistoryStore(directoryURL: dir, inMemory: true)
        let suiteName = "modaPaste.tests.pin.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let library = ClipboardLibrary(defaults: defaults, store: store)
        let base = Date(timeIntervalSince1970: 1_700_200_000)

        let a = PasteItem(kind: .text, text: "A", createdAt: base.addingTimeInterval(10), lastUsedAt: base.addingTimeInterval(10))
        let b = PasteItem(kind: .text, text: "B", createdAt: base.addingTimeInterval(20), lastUsedAt: base.addingTimeInterval(20))
        let c = PasteItem(kind: .text, text: "C", createdAt: base.addingTimeInterval(30), lastUsedAt: base.addingTimeInterval(30))

        library.add(a)
        library.add(b)
        library.add(c)
        #expect(library.items.map(\.text) == ["C", "B", "A"])

        // Pin A -> moves above C and B.
        library.togglePin(a)
        #expect(library.items.map(\.text) == ["A", "C", "B"])

        // Adding a newer unpinned item D keeps D BELOW pinned A.
        let d = PasteItem(kind: .text, text: "D", createdAt: base.addingTimeInterval(40), lastUsedAt: base.addingTimeInterval(40))
        library.add(d)
        #expect(library.items.map(\.text) == ["A", "D", "C", "B"])

        // Touching unpinned B moves B to top of unpinned section, STILL below pinned A.
        library.touch(b, at: base.addingTimeInterval(50))
        #expect(library.items.map(\.text) == ["A", "B", "D", "C"])

        // Unpinning A immediately drops it back to its chronological lastUsedAt (10s) position (bottom)!
        let pinnedA = library.items.first { $0.id == a.id }!
        library.togglePin(pinnedA)
        #expect(library.items.map(\.text) == ["B", "D", "C", "A"])

        // Verify persisted SQLite ordering matches exactly.
        #expect(store.loadAll().map(\.text) == ["B", "D", "C", "A"])

        // Verify poller tolerance is configured for App Nap.
        library.start()
        defer { library.stop() }
        #expect(library.pollerTolerance == 0.15)
    }

    @MainActor
    @Test("persistsHistory == false isolates blobs in session store and preserves in-memory image when toggled off")
    func nonPersistentHistoryIsolatesAndPreservesSessionImages() async throws {
        let persistentDir = makeTempDir("modapaste-persist-off")
        let sessionDir = makeTempDir("modapaste-session-off")
        defer {
            try? FileManager.default.removeItem(at: persistentDir)
            try? FileManager.default.removeItem(at: sessionDir)
        }

        let persistentStore = try HistoryStore(directoryURL: persistentDir, inMemory: false)
        let sessionStore = try HistoryStore(directoryURL: sessionDir, inMemory: true, isEphemeralDirectory: true)
        let suiteName = "modaPaste.tests.persistOff.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }

        let library = ClipboardLibrary(
            defaults: defaults,
            store: persistentStore,
            sessionStore: sessionStore,
            pasteboard: pb
        )

        // Start with persistsHistory == true and capture an image.
        let png = makePNGData(width: 120, height: 80, color: .systemBlue)
        pb.clearContents()
        pb.setData(png, forType: .png)
        let imageItem = try #require(await library.captureFromPasteboard(pb, frontmostApp: nil))
        let imgRel = try #require(imageItem.imageBlobPath)
        #expect(FileManager.default.fileExists(atPath: persistentStore.blobURL(for: imgRel)!.path))

        // Switch persistsHistory -> false: persistent DB/blobs cleared, session blob migrated & still readable.
        library.persistsHistory = false
        #expect(persistentStore.loadAll().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: persistentStore.blobURL(for: imgRel)!.path))
        #expect(FileManager.default.fileExists(atPath: sessionStore.blobURL(for: imgRel)!.path))

        pb.clearContents()
        #expect(library.copy(imageItem))
        #expect(pb.data(forType: .png) != nil)
        let loadedThumb = await library.thumbnailCache.loadThumbnail(for: imageItem, store: library.activeStore)
        #expect(loadedThumb != nil)

        // Capturing a new image while persistsHistory == false must NEVER write into persistentDir.
        let png2 = makePNGData(width: 100, height: 60, color: .systemGreen)
        pb.clearContents()
        pb.setData(png2, forType: .png)
        let imageItem2 = try #require(await library.captureFromPasteboard(pb, frontmostApp: nil))
        let imgRel2 = try #require(imageItem2.imageBlobPath)
        #expect(!FileManager.default.fileExists(atPath: persistentStore.blobURL(for: imgRel2)!.path))
        #expect(FileManager.default.fileExists(atPath: sessionStore.blobURL(for: imgRel2)!.path))

        // Removing item2 deletes its session blob immediately.
        library.remove(imageItem2)
        #expect(!FileManager.default.fileExists(atPath: sessionStore.blobURL(for: imgRel2)!.path))

        // Cleanup removes ephemeral session directory.
        library.cleanupSessionStorage()
        #expect(!FileManager.default.fileExists(atPath: sessionDir.path))
    }

    @Test("In-memory store and failed image migration never delete legacy UserDefaults key")
    func legacyMigrationSafetyGuards() throws {
        struct LegacyEntry: Codable {
            let id: UUID
            let kind: String
            let text: String
            let imageData: Data?
            let createdAt: Date
            let isPinned: Bool
            let sourceApp: String?
        }

        let suiteName = "modaPaste.tests.migGuard.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let dir = makeTempDir("modapaste-mig-guard")
        defer { try? FileManager.default.removeItem(at: dir) }

        let legacy: [LegacyEntry] = [
            LegacyEntry(id: UUID(), kind: "text", text: "keep me", imageData: nil, createdAt: .now, isPinned: false, sourceApp: "Notes"),
        ]
        defaults.set(try JSONEncoder().encode(legacy), forKey: LegacyHistoryMigrator.legacyHistoryKey)

        // :memory: store must refuse migration and keep legacy key intact.
        let memStore = try HistoryStore(directoryURL: dir, inMemory: true)
        let memResult = LegacyHistoryMigrator.migrateIfNeeded(from: defaults, into: memStore)
        #expect(memResult.migratedCount == 0)
        #expect(!memResult.didRemoveLegacyKey)
        #expect(defaults.data(forKey: LegacyHistoryMigrator.legacyHistoryKey) != nil)

        // Corrupt image bytes must fail migration and keep legacy key intact.
        let diskStore = try HistoryStore(directoryURL: dir.appendingPathComponent("disk", isDirectory: true), inMemory: false)
        let corruptLegacy: [LegacyEntry] = [
            LegacyEntry(id: UUID(), kind: "image", text: "", imageData: Data("corrupt-png".utf8), createdAt: .now, isPinned: false, sourceApp: "Preview"),
        ]
        defaults.set(try JSONEncoder().encode(corruptLegacy), forKey: LegacyHistoryMigrator.legacyHistoryKey)
        let corruptResult = LegacyHistoryMigrator.migrateIfNeeded(from: defaults, into: diskStore)
        #expect(corruptResult.failedCount == 1)
        #expect(!corruptResult.didRemoveLegacyKey)
        #expect(defaults.data(forKey: LegacyHistoryMigrator.legacyHistoryKey) != nil)

        // Corrupt PNG passed directly to processAndStoreImage is rejected without writing to disk.
        #expect(ClipboardIngestWorker.processAndStoreImage(rawData: Data("not-png".utf8), isPNG: true, into: diskStore) == nil)
        let blobFiles = (try? FileManager.default.contentsOfDirectory(at: diskStore.blobsDirectoryURL, includingPropertiesForKeys: nil)) ?? []
        #expect(blobFiles.isEmpty)
    }

    @MainActor
    @Test("Resuming recording does not backfill content copied while paused")
    func resumeDoesNotBackfillPausedCopy() async throws {
        let dir = makeTempDir("modapaste-pause")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try HistoryStore(directoryURL: dir, inMemory: true)
        let suiteName = "modaPaste.tests.pause.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }

        let library = ClipboardLibrary(defaults: defaults, store: store, pasteboard: pb)
        library.isPaused = true

        // Copy secret while paused.
        pb.clearContents()
        pb.setString("SECRET_DURING_PAUSE", forType: .string)
        library.pollOnce()
        try await Task.sleep(for: .milliseconds(40))
        #expect(library.items.isEmpty)

        // Resume recording and poll: secret must NOT be backfilled!
        library.isPaused = false
        library.pollOnce()
        try await Task.sleep(for: .milliseconds(40))
        #expect(library.items.isEmpty)
    }

    @MainActor
    @Test("Temp file-url with valid PNG captures as image, Finder source stays file, and multi-item concealed blocks")
    func tempFileURLImageVsFinderAndMultiItemPrivacy() async throws {
        let dir = makeTempDir("modapaste-tempimg")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try HistoryStore(directoryURL: dir, inMemory: false)
        let suiteName = "modaPaste.tests.tempimg.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let library = ClipboardLibrary(defaults: defaults, store: store)
        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }

        // Single temp-dir image URL + valid PNG from non-Finder app -> .image.
        let tempPNG = FileManager.default.temporaryDirectory
            .appendingPathComponent("modapaste-temp-image-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: tempPNG) }
        let png = makePNGData(width: 90, height: 60)
        try png.write(to: tempPNG)

        pb.clearContents()
        pb.writeObjects([tempPNG as NSURL])
        pb.setData(png, forType: .png)
        pb.setString("com.apple.Safari", forType: PrivacyPolicy.sourcePasteboardType)
        let asImage = try #require(await library.captureFromPasteboard(pb, frontmostApp: nil))
        #expect(asImage.kind == .image)
        #expect(asImage.sourceBundleID == "com.apple.Safari")
        #expect(asImage.sourceApp?.contains("Safari") == true)

        // Same URL + PNG from Finder -> .file.
        pb.clearContents()
        pb.writeObjects([tempPNG as NSURL])
        pb.setData(png, forType: .png)
        pb.setString("com.apple.finder", forType: PrivacyPolicy.sourcePasteboardType)
        let asFile = try #require(await library.captureFromPasteboard(pb, frontmostApp: nil))
        #expect(asFile.kind == .file)

        // Multi-item pasteboard where second item carries ConcealedType -> blocked.
        let item1 = NSPasteboardItem()
        item1.setString("visible", forType: .string)
        let item2 = NSPasteboardItem()
        item2.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
        pb.clearContents()
        pb.writeObjects([item1, item2])
        #expect(await library.captureFromPasteboard(pb, frontmostApp: nil) == nil)
    }

    @Test("Missing image or file blobs do not clear existing pasteboard contents")
    func missingBlobsPreserveClipboard() throws {
        let dir = makeTempDir("modapaste-missing-blob")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try HistoryStore(directoryURL: dir, inMemory: true)

        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }

        pb.clearContents()
        pb.setString("KEEP_CURRENT_CLIPBOARD", forType: .string)

        let missingImage = PasteItem(
            kind: .image,
            contentHash: String(repeating: "a", count: 64),
            text: "",
            imageBlobPath: "blobs/does-not-exist.png"
        )
        #expect(!missingImage.write(to: pb, blobURLResolver: store.blobURL(for:)))
        #expect(pb.string(forType: .string) == "KEEP_CURRENT_CLIPBOARD")

        let missingFile = PasteItem(
            kind: .file,
            text: "gone.pdf",
            filePaths: [dir.appendingPathComponent("gone.pdf").path]
        )
        #expect(!missingFile.write(to: pb, blobURLResolver: store.blobURL(for:)))
        #expect(pb.string(forType: .string) == "KEEP_CURRENT_CLIPBOARD")
    }

    @Test("FTS5 search strips NUL and control characters without crashing or truncating")
    func ftsStripsNullAndControlCharacters() throws {
        let dir = makeTempDir("modapaste-fts-nul")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try HistoryStore(directoryURL: dir, inMemory: true)

        let item = PasteItem(kind: .text, text: "AlphaBetaToken")
        store.upsert(item)

        #expect(HistoryStore.ftsMatchExpression(for: "\0\0\0") == nil)
        let hits = store.searchFTS(query: "Alpha\0Beta")
        #expect(hits == [item.id])
        let results = store.search(query: "Alpha\0\u{07}Beta", filter: .all)
        #expect(results.map(\.id) == [item.id])
    }

    @MainActor
    private func makeHarness(_ prefix: String, inMemory: Bool = false) throws -> (ClipboardLibrary, HistoryStore, NSPasteboard, URL, () -> Void) {
        let dir = makeTempDir(prefix)
        let store = try HistoryStore(directoryURL: dir, inMemory: inMemory)
        let suite = "modaPaste.tests.\(prefix).\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let pb = NSPasteboard.withUniqueName()
        let library = ClipboardLibrary(defaults: defaults, store: store, pasteboard: pb)
        return (library, store, pb, dir, {
            pb.releaseGlobally()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: dir)
        })
    }

    @MainActor
    @Test("Spreadsheet and rich text accompanying preview images prioritize text while pure image apps keep image")
    func spreadsheetTextVsImageClassification() async throws {
        let (library, store, pb, _, cleanup) = try makeHarness("classify-prio")
        defer { cleanup() }
        let (tiff, png) = (makeTIFFData(width: 80, height: 40), makePNGData(width: 80, height: 40))

        // Excel tabular text + RTF + TIFF preview -> captures .text and supports plainTextOnly paste.
        let attr = NSAttributedString(string: "Q4\t1200\nQ1\t1500")
        let rtf = try attr.data(from: NSRange(location: 0, length: attr.length), documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf])
        pb.clearContents()
        pb.setString("Q4\t1200\nQ1\t1500", forType: .string)
        pb.setString("Q4\t1200\nQ1\t1500", forType: .tabularText)
        pb.setData(rtf, forType: .rtf)
        pb.setData(tiff, forType: .tiff)
        pb.setString("com.microsoft.Excel", forType: PrivacyPolicy.sourcePasteboardType)
        let excelItem = try #require(await library.captureFromPasteboard(pb, frontmostApp: nil))
        #expect(excelItem.kind == .text && excelItem.text == "Q4\t1200\nQ1\t1500" && excelItem.richBlobPath != nil)
        pb.clearContents()
        #expect(excelItem.write(to: pb, blobURLResolver: store.blobURL(for:), plainTextOnly: true))
        #expect(pb.data(forType: .rtf) == nil && pb.string(forType: .string) == "Q4\t1200\nQ1\t1500")

        // Pure image app, bare image URL, and inline \u{FFFC} attachment all preserve .image.
        for (text, source) in [
            ("annotated-diagram", "com.apple.Preview"),
            ("https://example.com/photo.png?w=800", "com.apple.Safari"),
            ("\u{FFFC}\n", "com.apple.mail"),
        ] {
            pb.clearContents()
            pb.setString(text, forType: .string)
            pb.setData(png, forType: .png)
            pb.setString(source, forType: PrivacyPolicy.sourcePasteboardType)
            #expect((await library.captureFromPasteboard(pb, frontmostApp: nil))?.kind == .image)
        }

        // Corrupt PNG with valid TIFF fallback decodes off main actor and falls back to TIFF.
        pb.clearContents()
        pb.setData(Data("not-a-valid-png".utf8), forType: .png)
        pb.setData(tiff, forType: .tiff)
        let fallbackImg = try #require(await library.captureFromPasteboard(pb, frontmostApp: nil))
        #expect(fallbackImg.kind == .image && fallbackImg.pixelWidth == 80 && fallbackImg.pixelHeight == 40)
    }

    @MainActor
    @Test("Whitespace-only text and oversized text or image payloads are rejected")
    func whitespaceAndSizeCaps() async throws {
        let (library, store, pb, _, cleanup) = try makeHarness("caps")
        defer { cleanup() }
        let worker = ClipboardIngestWorker(store: store)

        pb.clearContents()
        pb.setString("   \n\t\r\n  ", forType: .string)
        #expect(await library.captureFromPasteboard(pb, frontmostApp: nil) == nil)
        #expect(await worker.ingest(.init(content: .text("  \t\n ", richData: nil, richExtension: nil), sourceApp: "Notes", sourceBundleID: "com.apple.Notes", capturedAt: .now)) == nil)

        // Oversized text (>1 MB) rejected even with preview TIFF; oversized image (>20 MB) rejected in reader & worker.
        pb.clearContents()
        pb.setString(String(repeating: "a", count: ClipboardIngestWorker.maxTextByteCount + 1), forType: .string)
        pb.setData(makeTIFFData(width: 40, height: 40), forType: .tiff)
        #expect(await library.captureFromPasteboard(pb, frontmostApp: nil) == nil)

        let oversizedImage = Data(count: ClipboardIngestWorker.maxImageByteCount + 1)
        #expect(ClipboardIngestWorker.processAndStoreImage(rawData: oversizedImage, isPNG: true, into: store) == nil)
        pb.clearContents()
        pb.setData(oversizedImage, forType: .png)
        #expect(await library.captureFromPasteboard(pb, frontmostApp: nil) == nil)
    }

    @MainActor
    @Test("Clearing history increments mutationGeneration so in-flight poll ingests cannot resurrect items or leak blobs")
    func mutationGenerationPreventsResurrection() async throws {
        let (library, store, pb, _, cleanup) = try makeHarness("mutgen")
        defer { cleanup() }
        func dirCount(_ url: URL) -> Int {
            ((try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)) ?? []).count
        }

        pb.clearContents()
        pb.setData(makePNGData(width: 160, height: 120, color: .systemPurple), forType: .png)
        let gen0 = library.mutationGeneration
        library.pollOnce()
        library.clearAll()
        await library.waitForPendingIngests()
        #expect(library.mutationGeneration == gen0 + 1 && library.items.isEmpty && store.loadAll().isEmpty)
        #expect(dirCount(store.blobsDirectoryURL) == 0 && dirCount(store.thumbsDirectoryURL) == 0)

        let pinned = PasteItem(kind: .text, text: "Keep pinned", isPinned: true)
        library.add(pinned)
        pb.clearContents()
        pb.setData(makePNGData(width: 120, height: 90, color: .systemOrange), forType: .png)
        let gen1 = library.mutationGeneration
        library.pollOnce()
        library.clearUnpinned()
        await library.waitForPendingIngests()
        #expect(library.mutationGeneration == gen1 + 1 && library.items.map(\.id) == [pinned.id])
        #expect(dirCount(store.blobsDirectoryURL) == 0 && dirCount(store.thumbsDirectoryURL) == 0)
    }

    @MainActor
    @Test("SQLite enables secure_delete, truncates WAL on clears and non-persistent switch, and sweeps stale session dirs")
    func secureDeleteWALTruncateAndStaleSessionSweep() throws {
        let (library, store, _, dir, cleanup) = try makeHarness("secure")
        defer { cleanup() }
        #expect(store.isSecureDeleteEnabled())

        let walURL = dir.appendingPathComponent("\(HistoryStore.databaseFileName)-wal")
        func walSize() -> Int { ((try? FileManager.default.attributesOfItem(atPath: walURL.path)[.size] as? NSNumber)?.intValue) ?? 0 }

        library.add(PasteItem(kind: .text, text: "p-" + String(repeating: "p", count: 4096), isPinned: true))
        library.add(PasteItem(kind: .text, text: "t-" + String(repeating: "t", count: 8192)))
        #expect(walSize() > 0)
        library.clearUnpinned()
        #expect(walSize() == 0)

        library.add(PasteItem(kind: .text, text: "c-" + String(repeating: "c", count: 8192)))
        #expect(walSize() > 0)
        library.clearAll()
        #expect(walSize() == 0)

        library.add(PasteItem(kind: .text, text: "x-" + String(repeating: "x", count: 8192)))
        #expect(walSize() > 0)
        library.persistsHistory = false
        #expect(walSize() == 0)

        let sweepRoot = makeTempDir("sweep-root")
        defer { try? FileManager.default.removeItem(at: sweepRoot) }
        let staleDir = sweepRoot.appendingPathComponent("\(HistoryStore.sessionDirectoryPrefix)stale-1", isDirectory: true)
        let excludedDir = sweepRoot.appendingPathComponent("\(HistoryStore.sessionDirectoryPrefix)excluded-1", isDirectory: true)
        let unrelatedDir = sweepRoot.appendingPathComponent("unrelated-dir", isDirectory: true)
        for url in [staleDir, excludedDir, unrelatedDir] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
        let activeSession = try HistoryStore(directoryURL: sweepRoot.appendingPathComponent("\(HistoryStore.sessionDirectoryPrefix)active-1", isDirectory: true), inMemory: true, isEphemeralDirectory: true)
        defer { activeSession.close() }

        #expect(HistoryStore.sweepStaleSessionDirectories(in: sweepRoot, excluding: [excludedDir]) == 1)
        #expect(!FileManager.default.fileExists(atPath: staleDir.path))
        for kept in [excludedDir, activeSession.baseDirectoryURL, unrelatedDir] { #expect(FileManager.default.fileExists(atPath: kept.path)) }
    }

    @MainActor
    @Test("Expanded defaultProtectedApps blocks new password managers and secret filter blocks high-confidence credentials")
    func expandedProtectedAppsAndSecretFilter() async throws {
        for bundleID in [
            "com.1password.1password-nightly", "com.markmcguill.strongbox", "me.proton.pass.electron",
            "com.nordsec.nordpass", "com.yubico.yubioath", "com.markmcguill.strongbox.pro",
            "me.proton.pass.catalyst", "com.yubico.authenticator",
        ] {
            #expect(PrivacyPolicy.shouldBlock(pasteboardTypes: [NSPasteboard.PasteboardType.string.rawValue], sourceBundleID: bundleID, filterSensitiveContent: true, customIgnoredBundleIDs: []))
        }
        for secret in [
            "-----BEGIN RSA PRIVATE KEY-----\nMIIE\n-----END RSA PRIVATE KEY-----",
            "-----BEGIN OPENSSH PRIVATE KEY-----\nabc\n-----END OPENSSH PRIVATE KEY-----",
            "sk-1234567890abcdefghijklmnop", "sk-ant-api03-abcdefghijklmnopqrstuvwx",
            "ghp_1234567890abcdefghijklmnop", "github_pat_1234567890abcdefghijklmnop",
            "AKIAIOSFODNN7EXAMPLE", "AIzaSyDaGmWKa4JsXZ-HjGw7ISLn_3namBGewQe",
            "hf_1234567890abcdefghijklmnop", "npm_1234567890abcdefghijklmnop",
            "xoxb-1234567890-abcdef123456", "xoxp-1234567890-abcdef123456", "xoxa-1234567890-abcdef123456",
            "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.SflKxwRJSMeKKF2QT4fwpMeJf36POk6yJV_adQssw5c",
        ] { #expect(PrivacyPolicy.containsHighConfidenceSecret(secret)) }
        for sample in [
            "-----BEGIN PUBLIC KEY-----\nMIIBIjAN\n-----END PUBLIC KEY-----",
            "sk-spinner-rotating-plane", "sk-123", "Normal clipboard note about project deadlines.",
        ] { #expect(!PrivacyPolicy.containsHighConfidenceSecret(sample)) }

        let (library, _, pb, _, cleanup) = try makeHarness("secrets", inMemory: true)
        defer { cleanup() }
        let token = "ghp_1234567890abcdefghijklmnop"
        pb.clearContents()
        pb.setString(token, forType: .string)
        #expect(library.ignoreSecrets)
        #expect((await library.captureFromPasteboard(pb, frontmostApp: nil)) == nil)
        library.ignoreSecrets = false
        #expect((await library.captureFromPasteboard(pb, frontmostApp: nil))?.text == token)
    }
}
