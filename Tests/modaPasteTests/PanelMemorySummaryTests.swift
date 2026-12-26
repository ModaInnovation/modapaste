import AppKit
import Foundation
import ImageIO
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

@Suite("Panel observation, preview memory, and summary model")
struct PanelMemorySummaryTests {
    @Test("Ingest updates matches without changing query or filter")
    @MainActor
    func ingestDoesNotChangeSearchChrome() async throws {
        let dir = makeTempDir("modapaste-observe")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try HistoryStore(directoryURL: dir, inMemory: true)
        let suite = "modaPaste.tests.observe.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let library = ClipboardLibrary(defaults: defaults, store: store)
        library.add(PasteItem(kind: .text, text: "alpha note"))
        let controller = PasteController(
            library: library,
            defaults: defaults,
            postEventPreflight: { false },
            toastPresenter: { _, _ in }
        )
        controller.query = ""
        controller.filter = .all
        await controller.waitForPendingSearch()
        let beforeCount = controller.displayedMatches.count

        library.add(PasteItem(kind: .text, text: "bravo note"))
        await library.waitForPendingStoreWork()
        await controller.waitForPendingSearch()

        #expect(controller.query.isEmpty)
        #expect(controller.filter == .all)
        #expect(controller.displayedMatches.count == beforeCount + 1)
        #expect(library.items.contains(where: { $0.preview.contains("bravo") }))
    }

    @Test("Preview downsample keeps decoded pixels within the panel budget")
    func previewDownsamplesLargeImages() throws {
        let dir = makeTempDir("modapaste-downsample")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("large.png")
        try makePNGData(width: 2400, height: 1600).write(to: url)

        let source = try #require(ImageDownsampler.sourcePixelSize(at: url))
        #expect(source.width == 2400 && source.height == 1600)

        let maxPixel = 480
        let cgImage = try #require(ImageDownsampler.downsampleCGImage(at: url, maxPixelSize: maxPixel))
        #expect(max(cgImage.width, cgImage.height) <= maxPixel)
        #expect(cgImage.width < source.width)
        #expect(cgImage.height < source.height)

        let quickLook = try #require(QuickLookPreviewModel.loadImagePreservingColorSpace(from: url, maxPixelSize: maxPixel))
        #expect(max(quickLook.cgImage.width, quickLook.cgImage.height) <= maxPixel)
    }

    @Test("NSCache cost uses pixel dimensions rather than point size")
    func cacheCostUsesPixels() {
        let pixelsWide = 200
        let pixelsHigh = 100
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pixelsWide,
            pixelsHigh: pixelsHigh,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        )!
        let image = NSImage(size: NSSize(width: 100, height: 50))
        image.addRepresentation(rep)

        let pixelCost = ImageDownsampler.cacheCost(of: image)
        let pointCost = max(1, Int(image.size.width * image.size.height * 4))
        #expect(pixelCost == pixelsWide * pixelsHigh * 4)
        #expect(pixelCost > pointCost)
        #expect(ImageDownsampler.pixelSize(of: image).width == pixelsWide)
    }

    @Test("Quick Look body model can skip JSON pretty-printing")
    func jsonFormattingIsOptionalForBody() {
        let item = PasteItem(kind: .text, text: "{\"b\":2,\"a\":1}")
        let bodyModel = QuickLookPreviewModel.make(for: item, formatJSON: false)
        if case .json = bodyModel.mode {
            Issue.record("Body evaluation should not require pretty-printed JSON")
        }
        let formatted = QuickLookPreviewModel.make(for: item, formatJSON: true)
        #expect(formatted.kindBadge == "JSON")
        if case .json(let text) = formatted.mode {
            #expect(text.contains("\n"))
        } else {
            Issue.record("Expected formatted JSON after the async path")
        }
    }

    @Test("loadAll keeps summaries and hydrates full text for search, paste, and Quick Look")
    @MainActor
    func summaryLoadAndOnDemandFullText() async throws {
        let dir = makeTempDir("modapaste-summary")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try HistoryStore(directoryURL: dir, inMemory: false)
        let needle = "TAIL_NEEDLE_SUMMARY"
        let full = String(repeating: "summary-body-", count: 400) + needle
        #expect(full.count > PasteItem.summaryTextLimit)
        let item = PasteItem(kind: .text, text: full)
        store.upsert(item)

        let loaded = store.loadAll()
        #expect(loaded.count == 1)
        #expect(loaded[0].text.count <= PasteItem.summaryTextLimit)
        #expect(loaded[0].charCount == full.count)
        #expect(!loaded[0].hasResidentFullText)
        #expect(store.loadPlainText(id: item.id) == full)
        #expect(loaded[0].lineCount == 1 || loaded[0].storedLineCount == nil)

        let suite = "modaPaste.tests.summary.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "modaPaste.persistsHistory")
        let library = ClipboardLibrary(defaults: defaults, store: store)
        await library.waitForStartupLoad()
        #expect(library.items.count == 1)
        #expect(library.items[0].text.count <= PasteItem.summaryTextLimit)
        #expect(!library.items[0].hasResidentFullText)

        let hits = await library.searchMatchesOffMain(query: needle.lowercased(), filter: .all)
        #expect(hits.map(\.item.id) == [item.id])
        #expect(hits[0].item.text.count <= PasteItem.summaryTextLimit)

        let hydrated = library.itemWithFullText(library.items[0])
        #expect(hydrated.text == full)
        let quickLook = QuickLookPreviewModel.make(for: hydrated, formatJSON: false)
        if case .plainText(let preview) = quickLook.mode {
            #expect(preview.contains("summary-body-"))
        } else if case .code(let preview) = quickLook.mode {
            #expect(preview.contains("summary-body-"))
        } else {
            Issue.record("Quick Look should render hydrated text")
        }

        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally() }
        let pasteLibrary = ClipboardLibrary(defaults: defaults, store: store, pasteboard: pb)
        await pasteLibrary.waitForStartupLoad()
        #expect(await pasteLibrary.copy(pasteLibrary.items[0]))
        #expect(pb.string(forType: .string) == full)

        library.togglePin(library.items[0])
        await library.waitForPendingStoreWork()
        #expect(library.items[0].isPinned)
        #expect(store.loadPlainText(id: item.id) == full)

        library.persistsHistory = false
        await library.waitForPendingStoreWork()
        #expect(library.itemWithFullText(library.items[0]).text == full)

        library.remove(library.items[0])
        await library.waitForPendingStoreWork()
        #expect(library.items.isEmpty)
    }

    @Test("Resident summary bytes stay below full history payload size")
    @MainActor
    func summaryResidentMemoryMeasurement() async throws {
        let dir = makeTempDir("modapaste-summary-mem")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try HistoryStore(directoryURL: dir, inMemory: false)
        let payload = String(repeating: "0123456789abcdef", count: 4096) // 64 KiB
        let count = 40
        for index in 0..<count {
            store.upsert(PasteItem(kind: .text, text: "\(index)-" + payload))
        }

        let summaries = store.loadAll()
        let summaryBytes = summaries.reduce(0) { $0 + $1.residentTextByteCount }
        let fullBytes = summaries.reduce(0) { partial, item in
            partial + (store.loadPlainText(id: item.id)?.utf8.count ?? 0)
        }
        #expect(summaries.count == count)
        #expect(summaryBytes < fullBytes)
        #expect(summaryBytes <= count * PasteItem.summaryTextLimit * 4)
        print("SUMMARY_MEMORY items=\(count) summaryBytes=\(summaryBytes) fullBytes=\(fullBytes)")

        let imageURL = dir.appendingPathComponent("preview.png")
        try makePNGData(width: 2400, height: 1600).write(to: imageURL)
        let fullDecode = NSImage(contentsOf: imageURL)
        let downsampled = ImageDownsampler.downsampleImage(at: imageURL, maxPixelSize: 960)
        let fullPixels = fullDecode.map { ImageDownsampler.pixelSize(of: $0) }
        let downPixels = downsampled.map { ImageDownsampler.pixelSize(of: $0) }
        print("PREVIEW_PIXELS full=\(fullPixels?.width ?? 0)x\(fullPixels?.height ?? 0) down=\(downPixels?.width ?? 0)x\(downPixels?.height ?? 0)")
        #expect((downPixels?.width ?? 0) <= 960)
        #expect((fullPixels?.width ?? 0) == 2400)
    }
}
