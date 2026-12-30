import AppKit
import Foundation
import Testing
@testable import modaPaste

@MainActor
@Suite("拖放暂存架")
struct DropShelfTests {
    private func withController(_ body: (PasteController, NSPasteboard, URL) async throws -> Void) async throws {
        let suite = "modaPaste.tests.shelf.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let board = NSPasteboard.withUniqueName()
        defer {
            board.releaseGlobally()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let store = try HistoryStore(directoryURL: directory, inMemory: true)
        let library = ClipboardLibrary(defaults: defaults, store: store, pasteboard: board)
        await library.waitForStartupLoad()
        let controller = PasteController(library: library, defaults: defaults, postEventPreflight: { false },
                                         toastPresenter: { _, _ in })
        try await body(controller, board, directory)
        await library.waitForPendingStoreWork()
    }

    @Test("跨屏边缘、连续摇动和普通单向移动")
    func trigger() {
        let screen = CGRect(x: -1440, y: 200, width: 1440, height: 900)
        var trigger = ShelfTrigger()
        func move(_ point: CGPoint, _ time: TimeInterval) -> Bool {
            trigger.moved(to: point, at: time, screen: screen)
        }
        for i in 0...8 {
            let point = CGPoint(x: -950 + i * 45, y: 450)
            #expect(!move(point, Double(i) / 20))
        }
        #expect(!move(CGPoint(x: -735, y: 450), 0.5))
        #expect(move(CGPoint(x: -620, y: 450), 0.65))
        #expect(!move(CGPoint(x: -735, y: 450), 2))
        for point in [CGPoint(x: -1438, y: 550), CGPoint(x: -1, y: 450),
                      CGPoint(x: -760, y: 1098), CGPoint(x: -680, y: 202)] {
            #expect(move(point, 3))
            let visible = screen.insetBy(dx: 0, dy: 30)
            #expect(visible.contains(ShelfTrigger.frame(near: point, size: CGSize(width: 314, height: 200), visibleFrame: visible)))
        }
    }

    @Test("分批接收同名临时文件，复制和拖出各自保留所有权")
    func files() async throws {
        try await withController { controller, board, dir in
            let input = NSPasteboard.withUniqueName()
            defer { input.releaseGlobally() }
            let originals = try ["left", "right"].map { name in
                let folder = dir.appendingPathComponent(name)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let source = folder.appendingPathComponent("sample.txt")
                try Data(name.utf8).write(to: source)
                return source
            }
            let shelf = controller.dropShelf
            let before = board.changeCount
            for url in originals {
                input.clearContents()
                #expect(input.writeObjects([url as NSURL]))
                #expect(shelf.receive(input))
            }
            #expect(board.changeCount == before && controller.library.items.isEmpty)
            let copies = shelf.items.compactMap(\.url)
            #expect(copies.count == 2 && copies != originals && copies[0] != copies[1])
            try FileManager.default.removeItem(at: originals[0])
            #expect(try Data(contentsOf: copies[0]) == Data("left".utf8))
            #expect(try Data(contentsOf: copies[1]) == Data("right".utf8))
            shelf.copySelection()
            let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
            #expect(urls == copies)
            controller.library.pollOnce()
            #expect(controller.library.pendingIngestCount == 0 && controller.library.items.isEmpty)
            let first = Array(shelf.items.prefix(1))
            shelf.completeDrag(first, fromShelf: true, operation: [])
            #expect(shelf.items.count == 2)
            shelf.locked = true
            shelf.completeDrag(first, fromShelf: true, operation: .copy)
            #expect(shelf.items.count == 2)
            shelf.locked = false
            shelf.completeDrag(first, fromShelf: true, operation: .copy)
            #expect(shelf.items.map(\.url) == [copies[1]])
            shelf.clear()
            #expect(try Data(contentsOf: originals[1]) == Data("right".utf8))
            #expect(try Data(contentsOf: copies[1]) == Data("right".utf8))
        }
    }

    @Test("普通目录保留引用，失效路径不能导致部分复制或出栈")
    func references() async throws {
        try await withController { controller, board, dir in
            let shelf = controller.dropShelf
            let url = URL(fileURLWithPath: "/System/Library/Fonts")
            let folder = try ShelfItem.file(url, bundleID: nil)
            #expect(folder.url == url && folder.folder == nil)
            let source = dir.appendingPathComponent("removed.txt")
            try Data("remove".utf8).write(to: source)
            let entry = try ShelfItem.file(source, bundleID: nil)
            #expect(shelf.append([folder, entry]))
            shelf.select(entry.id)
            shelf.enqueue()
            try FileManager.default.removeItem(at: #require(entry.url))
            let before = board.changeCount
            #expect(!controller.library.copyShelf(shelf.items))
            controller.executePasteNextFromStack(targetPID: nil, activateTarget: { false })
            #expect(controller.pasteStack.count == 1 && board.changeCount == before)
            shelf.clear()
            #expect(folder.isAvailable && FileManager.default.fileExists(atPath: source.path))
        }
    }

    @Test("历史多选保持显示顺序，长文本和图片在清空历史与暂存架后仍能依次粘贴")
    func historyStack() async throws {
        try await withController { controller, board, _ in
            let library = controller.library
            let png = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="))
            try library.activeStore.writeBlob(data: png, relativePath: "blobs/demo.png")
            let image = PasteItem(kind: .image, text: "", imageBlobPath: "blobs/demo.png")
            let text = PasteItem(kind: .text, text: String(repeating: "design plan ", count: 400))
            library.add(image)
            library.add(text)
            await library.waitForPendingStoreWork()
            await controller.waitForPendingSearch()
            let results = controller.currentMatches()
            try #require(results.count == 2)
            for item in results.reversed() { controller.clickHistory(item, modifiers: .command) }
            let shelf = controller.dropShelf
            let batch = shelf.historyItems(for: results[0])
            #expect(batch.map(\.item.kind) == results.map(\.kind))
            #expect(shelf.append(batch))
            #expect(controller.pasteStack.enqueue(image))
            shelf.enqueue()
            #expect(controller.pasteStack.count == 3)
            library.remove(image)
            #expect(controller.pasteStack.count == 2)
            shelf.clear()
            library.clearAll()
            await library.waitForPendingStoreWork()
            #expect(controller.pasteStack.count == 2)
            for item in results {
                controller.executePasteNextFromStack(targetPID: nil, activateTarget: { false })
                if item.kind == .image {
                    #expect(board.data(forType: .png) == png)
                } else {
                    #expect(board.string(forType: .string) == text.text)
                }
                library.pollOnce()
                #expect(library.pendingIngestCount == 0)
            }
            #expect(controller.pasteStack.isEmpty && !controller.pasteStack.isActive)
        }
    }

    @Test("过滤私密类型、排除来源和敏感文本，锁屏清空暂存")
    func privacy() async throws {
        try await withController { controller, board, _ in
            let shelf = controller.dropShelf
            let marker = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
            board.setString("Protected", forType: .string)
            board.setString("1", forType: marker)
            #expect(!shelf.receive(board))
            controller.library.addIgnoredBundleID("app.excluded")
            #expect(!shelf.append([.text("Ignored", bundleID: "app.excluded")]))
            #expect(!shelf.append([.text("TOKEN=m8N7b6V5c4X3z2L1k0J9", bundleID: nil)]))
            #expect(shelf.items.isEmpty)
            #expect(shelf.append([.text("https://example.org", bundleID: nil), .text("Title", bundleID: nil)]))
            shelf.enqueue()
            controller.handleSystemSuspend()
            #expect(shelf.items.isEmpty && controller.pasteStack.isEmpty)
        }
    }
}
