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
}
