import AppKit
import Carbon.HIToolbox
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

    @Test("卡片和列表中连续删除 A、C，键盘目标始终落在高亮项上", arguments: [PanelPlacementPreference.bottom, .center])
    func deleteSelection(placement: PanelPlacementPreference) async throws {
        try await withController { controller, _, _ in
            controller.panelPlacement = placement
            let rows = ["A", "B", "C"].enumerated().map { index, text in
                PasteItem(kind: .text, text: text, createdAt: Date(timeIntervalSince1970: Double(3 - index)))
            }
            for row in rows { controller.library.add(row) }
            await controller.waitForPendingSearch()
            let results = controller.currentMatches()
            try #require(results.map(\.text) == ["A", "B", "C"])
            controller.clickHistory(results[0], modifiers: .command)
            controller.clickHistory(results[2], modifiers: .command)
            #expect(controller.dragSelection == [rows[0].id, rows[2].id])

            @MainActor func delete() async {
                #expect(controller.handleKeyCommand(keyCode: UInt16(kVK_Delete), modifiers: .command, hasMarkedText: false))
                await controller.waitForPendingSearch()
            }
            await delete()
            #expect(controller.currentMatches().map(\.text) == ["B", "C"])
            #expect(controller.dragSelection == [rows[2].id])
            #expect(controller.selectedID == rows[2].id)
            #expect(controller.selectedItem(in: controller.currentMatches())?.id == rows[2].id)
            await delete()
            #expect(controller.library.items.map(\.text) == ["B"])
            #expect(controller.dragSelection.isEmpty && controller.selectedID == rows[1].id)

            controller.togglePin(rows[1])
            await controller.waitForPendingSearch()
            controller.clickHistory(rows[1], modifiers: .command)
            await delete()
            #expect(controller.library.items.first?.isPinned == true)
        }
    }

    @Test("跨应用拖放按起点过滤，抬起、取消和后续拖动不会串用来源")
    func dropOrigin() async throws {
        _ = NSApplication.shared
        try await withController { controller, board, _ in
            let shelf = controller.dropShelf
            let ignored = "com.modainnovation.modashot"
            let allowed = "com.example.Drawing"
            controller.library.addIgnoredBundleID(ignored)
            let drag = ExternalDrag()
            defer { drag.draggingPasteboard.releaseGlobally() }
            let png = try #require(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="))
            drag.draggingPasteboard.setData(png, forType: .png)
            let before = board.changeCount
            shelf.monitor.beginDrag(window: kCGNullWindowID, frontmostBundleID: ignored)
            #expect(shelf.draggingEntered(drag) == .copy)
            shelf.monitor.endDrag()
            #expect(!shelf.performDragOperation(drag))
            shelf.draggingEnded(drag)
            #expect(shelf.items.isEmpty && controller.pasteStack.isEmpty && board.changeCount == before)

            shelf.monitor.beginDrag(window: kCGNullWindowID, frontmostBundleID: ignored)
            _ = shelf.draggingEntered(drag)
            shelf.draggingExited(drag)
            shelf.draggingEnded(drag)
            #expect(shelf.monitor.sourceBundleID == nil)

            shelf.monitor.beginDrag(window: kCGNullWindowID, frontmostBundleID: allowed)
            _ = shelf.draggingEntered(drag)
            #expect(shelf.performDragOperation(drag))
            shelf.draggingEnded(drag)
            #expect(shelf.items.map(\.item.sourceBundleID) == [allowed])
            shelf.copySelection()
            shelf.enqueue()
            #expect(board.data(forType: .png) == png && controller.pasteStack.count == 1)

            drag.draggingPasteboard.setString(ignored, forType: PrivacyPolicy.sourcePasteboardType)
            shelf.monitor.beginDrag(window: kCGNullWindowID, frontmostBundleID: allowed)
            _ = shelf.draggingEntered(drag)
            #expect(!shelf.performDragOperation(drag))
            shelf.draggingEnded(drag)
            #expect(shelf.items.count == 1)
        }
    }

    @Test("旧版自动显示沿用手势，关闭时保持手动，新选择可以跨启动保存")
    func triggerSettings() async throws {
        let suite = "modaPaste.tests.shelf.mode.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(ShelfTriggerMode.load(from: defaults) == .gesture)
        defaults.set(true, forKey: "modaPaste.autoShowDropShelf")
        #expect(ShelfTriggerMode.load(from: defaults) == .gesture)
        defaults.set(false, forKey: "modaPaste.autoShowDropShelf")
        #expect(ShelfTriggerMode.load(from: defaults) == .manual)
        try await withController { controller, _, _ in
            let app = PasteController(library: controller.library, defaults: defaults, postEventPreflight: { false })
            defer { app.dropShelf.monitor.stop() }
            #expect(app.shelfTriggerMode == .manual)
            for mode in ShelfTriggerMode.allCases {
                app.shelfTriggerMode = mode
                #expect(ShelfTriggerMode.load(from: defaults) == mode)
                #expect(app.dropShelf.triggerMode == mode)
            }
        }
    }

    @Test("直接显示在首次拖动时触发并避开指针，手动模式在边缘也不弹出")
    func immediateTrigger() {
        let screen = CGRect(x: -1440, y: 200, width: 1440, height: 900)
        var trigger = ShelfTrigger()
        let size = CGSize(width: 314, height: 148)
        for point in [CGPoint(x: -800, y: 600), CGPoint(x: -1, y: 205), CGPoint(x: -1439, y: 1099)] {
            let immediate = trigger.moved(to: point, at: 0, screen: screen, mode: .onDrag)
            let manual = trigger.moved(to: point, at: 0, screen: screen, mode: .manual)
            #expect(immediate && !manual)
            let frame = ShelfTrigger.frame(near: point, size: size, visibleFrame: screen, mode: .onDrag)
            #expect(screen.contains(frame) && !frame.contains(point))
        }
    }

    @Test("跨屏边缘、连续摇动和普通单向移动")
    func trigger() {
        let screen = CGRect(x: -1440, y: 200, width: 1440, height: 900)
        var trigger = ShelfTrigger()
        func move(_ point: CGPoint, _ time: TimeInterval) -> Bool {
            trigger.moved(to: point, at: time, screen: screen, mode: .gesture)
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
            let frame = ShelfTrigger.frame(near: point, size: CGSize(width: 314, height: 200),
                                           visibleFrame: visible, mode: .gesture)
            #expect(visible.contains(frame))
        }
    }

    @Test("文件倒序送达时普通项仍在原位，暂存架和粘贴栈按拖入顺序排列")
    func promisedFileOrder() async throws {
        try await withController { controller, _, directory in
            let files = try ["A", "B"].map { name in
                let url = directory.appendingPathComponent(name)
                try Data(name.utf8).write(to: url)
                return try ShelfItem.file(url, bundleID: nil)
            }
            let text = ShelfItem.text("中间项", bundleID: nil)
            let batch = ShelfDropBatch([nil, text, nil])
            #expect(batch.finish(files[1], at: 2, names: ["B"]) == nil)
            let result = try #require(batch.finish(files[0], at: 0, names: ["A"]))
            let ids = [files[0].id, text.id, files[1].id]
            #expect(controller.dropShelf.append(result))
            #expect(controller.dropShelf.items.map(\.id) == ids)
            controller.dropShelf.enqueue()
            #expect(controller.pasteStack.items.map(\.id) == ids)

            let legacy = ShelfDropBatch([nil, nil])
            #expect(legacy.finish(files[1], at: 0, names: ["A", "B"]) == nil)
            #expect(legacy.finish(nil, at: 1, names: []) == nil)
            let remaining = try #require(legacy.finish(files[0], at: 0, names: ["A", "B"]))
            #expect(remaining.map(\.id) == files.map(\.id))
            #expect(legacy.failed)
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

private final class ExternalDrag: NSObject, NSDraggingInfo {
    let draggingPasteboard = NSPasteboard.withUniqueName()
    let draggingSource: Any? = nil
    let draggingSourceOperationMask: NSDragOperation = .copy
    let draggingDestinationWindow: NSWindow? = nil
    let draggingLocation = NSPoint.zero
    let draggedImageLocation = NSPoint.zero
    let draggedImage: NSImage? = nil
    let draggingSequenceNumber = 1
    var draggingFormation: NSDraggingFormation = .default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    let springLoadingHighlight: NSSpringLoadingHighlight = .none
    func resetSpringLoading() {}
    func slideDraggedImage(to screenPoint: NSPoint) {}
    func enumerateDraggingItems(
        options: NSDraggingItemEnumerationOptions = [], for view: NSView?, classes classArray: [AnyClass],
        searchOptions: [NSPasteboard.ReadingOptionKey: Any] = [:],
        using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void
    ) {}
}
