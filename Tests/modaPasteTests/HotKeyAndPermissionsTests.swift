import AppKit
import Carbon.HIToolbox
import Foundation
import ModaAppCore
import ModaHotKey
import ModaPermissions
import Testing
@testable import modaPaste

@MainActor
private final class MockHotKeyBackend: HotKeyRegistrationBackend {
    var handlerInstalled = false
    var registrationFails = false
    var registeredCombos: [UInt64: KeyCombo] = [:]
    var nextTokenID: UInt64 = 1
    var onHotKey: (@MainActor (UInt32) -> Void)?

    func installHandler(onHotKey: @escaping @MainActor (UInt32) -> Void) -> OSStatus {
        handlerInstalled = true
        self.onHotKey = onHotKey
        return noErr
    }

    func removeHandler() {
        handlerInstalled = false
        registeredCombos.removeAll()
        onHotKey = nil
    }

    func isReservedBySystem(_ combo: KeyCombo) -> Bool {
        false
    }

    func register(_ combo: KeyCombo) -> Result<HotKeyRegistrationToken, HotKeyFailureReason> {
        if registrationFails { return .failure(.registrationFailed(-1)) }
        let token = HotKeyRegistrationToken(rawValue: nextTokenID)
        nextTokenID += 1
        registeredCombos[token.rawValue] = combo
        return .success(token)
    }

    func unregister(_ token: HotKeyRegistrationToken) {
        registeredCombos.removeValue(forKey: token.rawValue)
    }
}

@Suite("modaPaste HotKey & Permissions")
struct HotKeyAndPermissionsTests {
    @MainActor
    @Test("暂存架与历史混合入栈，切换前台应用后连续按 ⌘V 按序粘贴")
    func shelfCommandV() async throws {
        let suite = "modaPaste.tests.shelf.commandV.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let store = try HistoryStore(directoryURL: directory, inMemory: true)
        let board = NSPasteboard.withUniqueName()
        defer {
            board.releaseGlobally()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let library = ClipboardLibrary(defaults: defaults, store: store, pasteboard: board)
        await library.waitForStartupLoad()
        let backend = MockHotKeyBackend()
        var pid: pid_t = 7777
        var values: [String] = []
        let controller = PasteController(
            library: library, defaults: defaults, postEventPreflight: { true },
            pasteCommandSender: { target in
                #expect(target == 8888)
                values.append(board.string(forType: .string) ?? "")
                library.pollOnce()
                return nil
            },
            stackCommandVBackend: backend, toastPresenter: { _, _ in }, frontmostPIDProvider: { pid }
        )
        let stack = controller.pasteStack
        stack.onStatusChange = { [weak controller] in controller?.updateStackCommandV() }
        stack.order = .lifo
        let shelf = controller.dropShelf
        #expect(shelf.append([.text("Alpha", bundleID: nil), .text("Beta", bundleID: nil)]))
        shelf.enqueue()
        shelf.clear()
        library.add(PasteItem(kind: .text, text: "Gamma"), notifyCapture: true)
        pid = 8888
        controller.updateStackCommandV()
        let press = try #require(backend.onHotKey)
        for _ in 0..<3 { press(StackCommandV.combo.id) }
        await controller.waitForPendingPaste()
        #expect(values == ["Gamma", "Beta", "Alpha"])
        #expect(stack.isEmpty && !backend.handlerInstalled)
        #expect(library.items.map(\.text) == ["Gamma"] && library.pendingIngestCount == 0)
        await library.waitForPendingStoreWork()
    }

    @MainActor
    @Test("Command-V targets the foreground app, serializes rapid presses and releases on an empty stack")
    func stackCommandV() async throws {
        let suite = "modaPaste.tests.commandV.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let store = try HistoryStore(directoryURL: directory, inMemory: true)
        let board = NSPasteboard.withUniqueName()
        defer {
            board.releaseGlobally()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let library = ClipboardLibrary(defaults: defaults, store: store, pasteboard: board)
        await library.waitForStartupLoad()
        let backend = MockHotKeyBackend()
        var granted = false
        var pid: pid_t = 7777
        var reads: [Task<String, Never>] = []
        let controller = PasteController(
            library: library, defaults: defaults, postEventPreflight: { granted },
            pasteCommandSender: { destination in
                #expect(destination == pid)
                if reads.count == 1 {
                    // 模拟其他剪贴板工具在编辑器之前读取第二项。
                    _ = board.string(forType: .string)
                }
                // 收到按键的编辑器可能在下一次布局后才读取剪贴板。
                reads.append(Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(85))
                    return board.string(forType: .string) ?? ""
                })
                return nil
            },
            stackCommandVBackend: backend, toastPresenter: { _, _ in },
            frontmostPIDProvider: { pid }
        )
        let stack = controller.pasteStack
        stack.onStatusChange = { [weak controller] in controller?.updateStackCommandV() }
        stack.activate()
        #expect(!backend.handlerInstalled)
        for text in ["A", "B", "C"] {
            library.add(PasteItem(kind: .text, text: text), notifyCapture: true)
        }
        #expect(!backend.handlerInstalled)
        granted = true
        backend.registrationFails = true
        controller.updateStackCommandV()
        #expect(!backend.handlerInstalled && controller.stackCommandV.targetPID == nil)
        backend.registrationFails = false
        controller.updateStackCommandV()
        #expect(backend.registeredCombos.values.map(\.display) == ["⌘V"])

        let press = try #require(backend.onHotKey)
        press(StackCommandV.combo.id)
        pid = 8888
        await controller.waitForPendingPaste()
        #expect(reads.isEmpty && stack.count == 3)
        #expect(controller.stackCommandV.targetPID == pid)
        let currentPress = try #require(backend.onHotKey)
        for _ in 0..<3 { currentPress(StackCommandV.combo.id) }
        await controller.waitForPendingPaste()
        var received: [String] = []
        for read in reads { received.append(await read.value) }
        #expect(received == ["A", "B", "C"])
        #expect(!stack.isActive && !backend.handlerInstalled && backend.registeredCombos.isEmpty)

        stack.order = .lifo
        stack.enqueue(PasteItem(kind: .text, text: "D"))
        stack.enqueue(PasteItem(kind: .text, text: "E"))
        backend.onHotKey?(StackCommandV.combo.id)
        await controller.waitForPendingPaste()
        let latest = await reads.last?.value
        #expect(latest == "E" && stack.nextItem?.text == "D")
        pid = ProcessInfo.processInfo.processIdentifier
        controller.updateStackCommandV()
        #expect(!backend.handlerInstalled)
        pid = 7777
        controller.updateStackCommandV()
        backend.onHotKey?(StackCommandV.combo.id)
        controller.handleSystemSuspend()
        await controller.waitForPendingPaste()
        #expect(!backend.handlerInstalled && reads.count == 4)
    }

    @MainActor
    @Test("Promised stack items retain rich text, PNG and multiple file URLs")
    func stackClipboardFormats() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        let rich = Data("{\\rtf1 hello}".utf8)
        let text = PasteItem(kind: .text, text: "hello")
        #expect(text.write(to: board, payload: PasteBlobPayload(richData: rich, richPasteboardType: .rtf),
                           stackRead: StackPasteRead()))
        #expect(board.string(forType: .string) == "hello")
        #expect(board.data(forType: .rtf) == rich)
        let image = PasteItem(kind: .image, text: "Image")
        let bytes = Data([137, 80, 78, 71])
        #expect(image.write(to: board, payload: PasteBlobPayload(imageData: bytes), stackRead: StackPasteRead()))
        #expect(board.data(forType: .png) == bytes)
        let files = PasteItem(kind: .file, text: "files", filePaths: ["/Applications", "/System"])
        #expect(files.write(to: board, stackRead: StackPasteRead()))
        let urls = board.readObjects(forClasses: [NSURL.self]) as? [URL]
        #expect(urls?.map(\.lastPathComponent) == ["Applications", "System"])
    }

    @MainActor
    @Test("Default hotkey is Option+Command+V, persists custom binding, clears, and resets")
    func hotKeyDefaultsPersistenceClearAndReset() {
        let suiteName = "modaPaste.tests.hotkeys.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let backend = MockHotKeyBackend()
        let center = PasteHotKeyAction.makeCenter(defaults: defaults, backend: backend)

        #expect(center.bindings[.togglePanel] == PasteHotKeyAction.defaultTogglePanelCombo)
        #expect(center.bindings[.togglePanel]?.display == "⌥⌘V")

        var triggered: [PasteHotKeyAction] = []
        center.perform = { triggered.append($0) }
        center.start()

        #expect(backend.handlerInstalled)
        #expect(backend.registeredCombos.values.contains(PasteHotKeyAction.defaultTogglePanelCombo))

        backend.onHotKey?(PasteHotKeyAction.defaultTogglePanelCombo.id)
        #expect(triggered == [.togglePanel])

        let custom = KeyCombo(
            code: UInt32(kVK_ANSI_P),
            modifiers: UInt32(controlKey | optionKey),
            name: "P"
        )
        #expect(center.assign(custom, to: .togglePanel))
        #expect(center.bindings[.togglePanel] == custom)

        // Reload from the same UserDefaults to verify persistence.
        let reloaded = PasteHotKeyAction.makeCenter(defaults: defaults, backend: MockHotKeyBackend())
        #expect(reloaded.bindings[.togglePanel] == custom)

        // Clear and verify nil binding is persisted.
        #expect(center.assign(nil, to: .togglePanel))
        #expect(center.bindings[.togglePanel] == nil)
        let clearedReload = PasteHotKeyAction.makeCenter(defaults: defaults, backend: MockHotKeyBackend())
        #expect(clearedReload.bindings[.togglePanel] == nil)

        // Reset restores Option+Command+V.
        #expect(center.reset())
        #expect(center.bindings[.togglePanel] == PasteHotKeyAction.defaultTogglePanelCombo)

        center.stop()
        #expect(!backend.handlerInstalled)
    }

    @MainActor
    @Test("PasteController links PostEventAccess status, refresh, request, and Settings fallback")
    func pasteControllerPermissionFlow() throws {
        var granted = false
        var requestCount = 0
        var openedURLs: [URL] = []
        var toasts: [ToastNotificationPayload] = []

        let suiteName = "modaPaste.tests.controller.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("modapaste-perm-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = try HistoryStore(directoryURL: tempDir, inMemory: true)

        let controller = PasteController(
            library: ClipboardLibrary(defaults: defaults, store: store),
            hotKeys: PasteHotKeyAction.makeCenter(defaults: defaults, backend: MockHotKeyBackend()),
            postEventPreflight: { granted },
            postEventRequest: {
                requestCount += 1
                return granted
            },
            openSettingsURL: { url in
                openedURLs.append(url)
                return true
            },
            toastPresenter: { payload, _ in toasts.append(payload) }
        )
        #expect(!controller.permissionMonitor.activateAppOnGrant)

        #expect(!controller.pasteAccess)
        #expect(controller.pasteAccessStatus == .denied)

        // When not granted, requestPasteAccess asks system, opens System Settings,
        // and starts PermissionMonitor polling (.waitingForGrant).
        #expect(!controller.requestPasteAccess())
        #expect(requestCount == 1)
        #expect(openedURLs == [AccessPane.current.settingsURL])
        #expect(!controller.pasteAccess)
        #expect(controller.pasteAccessStatus == .waitingForGrant)
        #expect(controller.permissionMonitor.isPolling)

        // After user enables permission in System Settings, refresh updates status to .granted.
        granted = true
        controller.refreshPasteAccess()
        #expect(controller.pasteAccess)
        #expect(controller.pasteAccessStatus == .granted)
        // 没有可见窗口时只提示，不激活应用。
        #expect(toasts.map(\.tone) == [.success])

        // Once granted, requestPasteAccess short-circuits without opening System Settings again.
        #expect(controller.requestPasteAccess())
        #expect(requestCount == 1)
        #expect(openedURLs.count == 1)
    }
}
