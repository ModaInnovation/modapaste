import AppKit
import Carbon.HIToolbox
import ServiceManagement
import SwiftUI

final class PastePanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

@MainActor
final class PasteController: NSObject, ObservableObject, NSApplicationDelegate, NSWindowDelegate {
    let library = ClipboardLibrary()
    let shortcuts = ShortcutMonitor()
    @Published var query = ""
    @Published var filter: PasteFilter = .all
    @Published private(set) var login = SMAppService.mainApp.status
    @Published private(set) var pasteAccess = CGPreflightPostEventAccess()

    private var status: NSStatusItem?
    private var panel: PastePanel?
    private var settings: SettingsWindow?
    private var targetApp: NSRunningApplication?
    private var statusMenu: NSMenu?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        makeStatusItem()
        library.start()
        UpdateCenter.shared.start()
        shortcuts.perform = { [weak self] in self?.togglePanel() }
        shortcuts.start()
        NotificationCenter.default.addObserver(self, selector: #selector(refreshLanguage),
                                               name: NSLocale.currentLocaleDidChangeNotification, object: nil)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showPanel()
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        library.stop()
        shortcuts.stop()
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func refreshLanguage() {
        if AppLocale.shared.refresh() { rebuildStatusMenu() }
        settings?.title = tr("modaPaste 设置", "modaPaste Settings")
    }

    private func makeStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let image = NSImage(systemSymbolName: "square.on.square", accessibilityDescription: "modaPaste")
        image?.isTemplate = true
        item.button?.image = image
        item.button?.target = self
        item.button?.action = #selector(statusClicked(_:))
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        item.button?.toolTip = "modaPaste"
        status = item
        rebuildStatusMenu()
    }

    private func rebuildStatusMenu() {
        let menu = NSMenu()
        menu.addItem(withTitle: tr("打开剪贴板", "Open clipboard"), action: #selector(showPanel), keyEquivalent: "")
        menu.addItem(withTitle: library.isPaused ? tr("继续记录", "Resume recording") : tr("暂停记录", "Pause recording"),
                     action: #selector(togglePaused), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: tr("检测更新…", "Check for Updates…"), action: #selector(checkUpdates), keyEquivalent: "")
        menu.addItem(withTitle: tr("设置…", "Settings…"), action: #selector(showSettings), keyEquivalent: ",")
        menu.addItem(withTitle: tr("退出 modaPaste", "Quit modaPaste"), action: #selector(quit), keyEquivalent: "q")
        for item in menu.items { item.target = self }
        statusMenu = menu
    }

    @objc private func statusClicked(_ sender: NSStatusBarButton) {
        if NSApp.currentEvent?.type == .rightMouseUp {
            guard let menu = statusMenu else { return }
            let point = CGPoint(x: sender.bounds.midX, y: sender.bounds.minY - 4)
            menu.popUp(positioning: nil, at: point, in: sender)
        } else {
            togglePanel()
        }
    }

    @objc func showPanel() {
        guard let panel = panel ?? makePanel() else { return }
        targetApp = NSWorkspace.shared.frontmostApplication
        if targetApp?.processIdentifier == ProcessInfo.processInfo.processIdentifier { targetApp = nil }
        query = ""
        filter = .all
        position(panel)
        panel.orderFrontRegardless()
        panel.makeKey()
    }

    func togglePanel() {
        if panel?.isVisible == true { closePanel() }
        else { showPanel() }
    }

    func closePanel() {
        panel?.orderOut(nil)
    }

    @objc func showSettings() {
        closePanel()
        refreshPasteAccess()
        if settings == nil {
            settings = SettingsWindow(controller: self)
            settings?.delegate = self
        }
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        settings?.makeKeyAndOrderFront(nil)
    }

    @objc private func checkUpdates() {
        showSettings()
        UpdateCenter.shared.check()
    }

    func closeSettings() {
        settings?.close()
        NSApp.setActivationPolicy(.accessory)
    }

    @objc private func togglePaused() {
        library.isPaused.toggle()
        rebuildStatusMenu()
    }

    func paste(_ item: PasteItem) {
        library.copy(item)
        closePanel()
        guard let targetApp else { return }
        guard pasteAccess else {
            requestPasteAccess()
            return
        }
        targetApp.activate(options: [])
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
            Self.sendPasteCommand()
        }
    }

    func setLogin(_ enabled: Bool) {
        do {
            if enabled { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
        } catch {
            // 在从源码运行时，系统可能还没有可注册的应用包。
        }
        login = SMAppService.mainApp.status
    }

    func refreshPasteAccess() {
        pasteAccess = CGPreflightPostEventAccess()
    }

    func requestPasteAccess() {
        CGRequestPostEventAccess()
        refreshPasteAccess()
    }

    @objc private func quit() { NSApp.terminate(nil) }

    private func makePanel() -> PastePanel? {
        let host = NSHostingView(rootView: PastePanelView(controller: self, library: library))
        let panel = PastePanel(contentRect: CGRect(origin: .zero, size: CGSize(width: 430, height: 600)),
                               styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.contentView = host
        panel.delegate = self
        self.panel = panel
        return panel
    }

    private func position(_ panel: NSPanel) {
        let size = panel.frame.size
        let buttonFrame = status?.button?.window?.convertToScreen(status?.button?.frame ?? .zero)
        var targetScreen = NSScreen.main
        if let buttonFrame {
            for candidate in NSScreen.screens {
                if candidate.frame.contains(CGPoint(x: buttonFrame.midX, y: buttonFrame.midY)) {
                    targetScreen = candidate
                    break
                }
            }
        }
        guard let screen = targetScreen else { return }
        let visible = screen.visibleFrame
        let anchorX = buttonFrame?.midX ?? visible.midX
        var x = anchorX - size.width / 2
        x = min(max(x, visible.minX + 10), visible.maxX - size.width - 10)
        var y = (buttonFrame?.minY ?? visible.maxY) - size.height - 8
        if y < visible.minY + 10 { y = (buttonFrame?.maxY ?? visible.minY) + 8 }
        panel.setFrameOrigin(CGPoint(x: x, y: y))
    }

    func windowWillClose(_ notification: Notification) {
        guard notification.object as AnyObject? === settings else { return }
        NSApp.setActivationPolicy(.accessory)
    }

    private static func sendPasteCommand() {
        guard let source = CGEventSource(stateID: .hidSystemState) else { return }
        let keyDown = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: true)
        let keyUp = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: false)
        keyDown?.flags = .maskCommand
        keyUp?.flags = .maskCommand
        keyDown?.post(tap: .cghidEventTap)
        keyUp?.post(tap: .cghidEventTap)
    }
}
