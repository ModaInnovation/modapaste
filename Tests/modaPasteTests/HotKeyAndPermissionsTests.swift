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
