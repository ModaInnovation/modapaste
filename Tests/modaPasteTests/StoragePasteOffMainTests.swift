import AppKit
import Foundation
import ModaHotKey
import Testing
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

@Suite("Storage, paste, and startup off MainActor")
struct StoragePasteOffMainTests {
    @Test("Blob file I/O does not block concurrent SQLite queries")
    func blobIODoesNotBlockSQLiteQueries() throws {
        let dir = makeTempDir("modapaste-blob-lock")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try HistoryStore(directoryURL: dir, inMemory: false)
        store.upsert(PasteItem(kind: .text, text: "query-seed"))
        let rel = "blobs/hold.bin"
        try store.writeBlob(data: Data(repeating: 0x11, count: 64 * 1024), relativePath: rel)

        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        store.blobIOProbe = {
            entered.signal()
            release.wait()
        }

        DispatchQueue.global(qos: .userInitiated).async {
            _ = store.readBlob(relativePath: rel)
        }
        entered.wait()

        let start = CFAbsoluteTimeGetCurrent()
        #expect(store.itemCount() == 1)
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000
        release.signal()
        store.blobIOProbe = nil

        #expect(elapsedMs < 50)
        print("AFTER concurrent itemCount while blob I/O held: \(String(format: "%.3f", elapsedMs)) ms")
    }

    @MainActor
    @Test("Paste blob loading stays off MainActor and rapid pastes keep the latest item")
    func pasteBlobLoadOffMainAndRapidPasteOrdering() async throws {
        let dir = makeTempDir("modapaste-paste-off-main")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try HistoryStore(directoryURL: dir, inMemory: false)
        let suite = "modaPaste.tests.pasteOffMain.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }

        let library = ClipboardLibrary(defaults: defaults, store: store, pasteboard: pb)
        await library.waitForStartupLoad()

        let firstPNG = makePNGData(width: 80, height: 40, color: .systemRed)
        let secondPNG = makePNGData(width: 96, height: 48, color: .systemBlue)
        let firstArtifacts = try #require(ClipboardIngestWorker.processAndStoreImage(rawData: firstPNG, isPNG: true, into: store))
        let secondArtifacts = try #require(ClipboardIngestWorker.processAndStoreImage(rawData: secondPNG, isPNG: true, into: store))
        let first = PasteItem(
            kind: .image,
            contentHash: firstArtifacts.contentHash,
            text: "",
            imageBlobPath: firstArtifacts.imageBlobPath,
            thumbBlobPath: firstArtifacts.thumbBlobPath
        )
        let second = PasteItem(
            kind: .image,
            contentHash: secondArtifacts.contentHash,
            text: "",
            imageBlobPath: secondArtifacts.imageBlobPath,
            thumbBlobPath: secondArtifacts.thumbBlobPath
        )
        library.add(first)
        library.add(second)
        await library.waitForPendingStoreWork()

        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        store.blobIOProbe = {
            entered.signal()
            release.wait()
        }

        let loadTask = Task { @MainActor in
            await library.loadPastePayload(for: first)
        }
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                entered.wait()
                continuation.resume()
            }
        }

        let mainActorStart = CFAbsoluteTimeGetCurrent()
        #expect(library.items.count == 2)
        let mainActorMs = (CFAbsoluteTimeGetCurrent() - mainActorStart) * 1000
        release.signal()
        store.blobIOProbe = nil
        let payload = await loadTask.value
        #expect(payload.imageData?.isEmpty == false)
        #expect(mainActorMs < 50)
        print("AFTER MainActor work while paste blob load held: \(String(format: "%.3f", mainActorMs)) ms")

        let large = Data(repeating: 0xAB, count: 20 * 1024 * 1024)
        let largeRel = "blobs/paste-large.bin"
        try store.writeBlob(data: large, relativePath: largeRel)
        let largeItem = PasteItem(kind: .image, text: "", imageBlobPath: largeRel)
        let pasteStart = CFAbsoluteTimeGetCurrent()
        let largePayload = await library.loadPastePayload(for: largeItem)
        let loadMs = (CFAbsoluteTimeGetCurrent() - pasteStart) * 1000
        let commitStart = CFAbsoluteTimeGetCurrent()
        #expect(library.commitCopy(largeItem, payload: largePayload))
        let commitMs = (CFAbsoluteTimeGetCurrent() - commitStart) * 1000
        print("AFTER 20MB paste blob load (off MainActor): \(String(format: "%.3f", loadMs)) ms")
        print("AFTER 20MB pasteboard commit on MainActor: \(String(format: "%.3f", commitMs)) ms")

        let controller = PasteController(
            library: library,
            hotKeys: PasteHotKeyAction.makeCenter(defaults: defaults, backend: RapidPasteHotKeyBackend()),
            defaults: defaults,
            postEventPreflight: { false },
            toastPresenter: { _, _ in }
        )

        async let firstPaste: Void = controller.executePaste(first, targetPID: nil, activateTarget: { true })
        async let secondPaste: Void = controller.executePaste(second, targetPID: nil, activateTarget: { true })
        _ = await (firstPaste, secondPaste)
        #expect(pb.data(forType: .png) == secondPNG || pb.data(forType: .png) == store.readBlob(relativePath: second.imageBlobPath!))
    }

    @MainActor
    @Test("persistsHistory toggle migrates blobs and rows off MainActor")
    func persistsHistoryToggleMigration() async throws {
        let persistentDir = makeTempDir("modapaste-toggle-persist")
        let sessionDir = makeTempDir("modapaste-toggle-session")
        defer {
            try? FileManager.default.removeItem(at: persistentDir)
            try? FileManager.default.removeItem(at: sessionDir)
        }
        let persistentStore = try HistoryStore(directoryURL: persistentDir, inMemory: false)
        let sessionStore = try HistoryStore(directoryURL: sessionDir, inMemory: true, isEphemeralDirectory: true)
        let suite = "modaPaste.tests.toggleMigrate.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }

        let library = ClipboardLibrary(
            defaults: defaults,
            store: persistentStore,
            sessionStore: sessionStore,
            pasteboard: pb
        )
        await library.waitForStartupLoad()

        let png = makePNGData(width: 64, height: 32, color: .systemTeal)
        pb.clearContents()
        pb.setData(png, forType: .png)
        let imageItem = try #require(await library.captureFromPasteboard(pb, frontmostApp: nil))
        let imgRel = try #require(imageItem.imageBlobPath)

        library.persistsHistory = false
        #expect(library.items.contains(where: { $0.contentHash == imageItem.contentHash }))
        await library.waitForPendingStoreWork()
        #expect(persistentStore.loadAll().isEmpty)
        #expect(FileManager.default.fileExists(atPath: sessionStore.blobURL(for: imgRel)!.path))
        #expect(await library.copy(imageItem))

        library.persistsHistory = true
        await library.waitForPendingStoreWork()
        #expect(persistentStore.loadAll().contains(where: { $0.contentHash == imageItem.contentHash }))
        #expect(FileManager.default.fileExists(atPath: persistentStore.blobURL(for: imgRel)!.path))
    }

    @MainActor
    @Test("Startup loadAll publishes asynchronously and keeps items copied during load")
    func startupAsyncLoadPreservesItemsAddedDuringLoad() async throws {
        let dir = makeTempDir("modapaste-startup-load")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try HistoryStore(directoryURL: dir, inMemory: false)
        store.upsert(PasteItem(kind: .text, text: "persisted-before-launch"))

        let suite = "modaPaste.tests.startupLoad.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        store.loadAllProbe = {
            entered.signal()
            release.wait()
        }

        let initStart = CFAbsoluteTimeGetCurrent()
        let library = ClipboardLibrary(defaults: defaults, store: store)
        let initMs = (CFAbsoluteTimeGetCurrent() - initStart) * 1000
        print("AFTER ClipboardLibrary init MainActor time: \(String(format: "%.3f", initMs)) ms")
        #expect(initMs < 50)

        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                entered.wait()
                continuation.resume()
            }
        }
        library.add(PasteItem(kind: .text, text: "copied-during-startup"))
        #expect(library.items.map(\.text) == ["copied-during-startup"])
        release.signal()
        store.loadAllProbe = nil
        await library.waitForStartupLoad()
        await library.waitForPendingStoreWork()

        let texts = Set(library.items.map(\.text))
        #expect(texts.contains("persisted-before-launch"))
        #expect(texts.contains("copied-during-startup"))
        #expect(library.isHistoryLoaded)
    }

    @MainActor
    @Test("Upsert failures are reported instead of silently dropped")
    func upsertFailureIsReported() async throws {
        let dir = makeTempDir("modapaste-upsert-fail")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try HistoryStore(directoryURL: dir, inMemory: false)
        let suite = "modaPaste.tests.upsertFail.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let library = ClipboardLibrary(defaults: defaults, store: store)
        await library.waitForStartupLoad()
        store.close()

        var reported: [String] = []
        library.onPersistenceFailure = { reported.append($0) }
        library.add(PasteItem(kind: .text, text: "cannot-persist"))
        await library.waitForPendingStoreWork()

        #expect(library.items.map(\.text) == ["cannot-persist"])
        #expect(library.lastPersistenceError != nil)
        #expect(!reported.isEmpty)
        #expect(store.loadAll().isEmpty)
    }
}

@MainActor
private final class RapidPasteHotKeyBackend: HotKeyRegistrationBackend {
    func installHandler(onHotKey: @escaping @MainActor (UInt32) -> Void) -> OSStatus { noErr }
    func removeHandler() {}
    func isReservedBySystem(_ combo: KeyCombo) -> Bool { false }
    func register(_ combo: KeyCombo) -> Result<HotKeyRegistrationToken, HotKeyFailureReason> {
        .success(HotKeyRegistrationToken(rawValue: 1))
    }
    func unregister(_ token: HotKeyRegistrationToken) {}
}
