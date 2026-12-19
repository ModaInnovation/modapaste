import AppKit
import Carbon.HIToolbox
import ServiceManagement
import SwiftUI

final class PastePanel: NSPanel {
    static let preferredSize = CGSize(width: 456, height: 594)
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

@MainActor
final class PasteController: NSObject, ObservableObject, NSApplicationDelegate, NSWindowDelegate {
    let library = ClipboardLibrary()
    let shortcuts = ShortcutMonitor()
    @Published var query = ""
    @Published var filter: PasteFilter = .all
    @Published var settingsPage: SettingsPage = .clipboard
    @Published private(set) var login = SMAppService.mainApp.status
    @Published private(set) var pasteAccess = CGPreflightPostEventAccess()

    private var status: NSStatusItem?
    private var panel: PastePanel?
    private var settings: SettingsWindow?
    private var targetApp: NSRunningApplication?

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
        _ = AppLocale.shared.refresh()
        settings?.title = tr("modaPaste 设置", "modaPaste Settings")
    }

    private func makeStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = Theme.menuBarIcon
        item.button?.target = self
        item.button?.action = #selector(statusClicked(_:))
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        item.button?.toolTip = "modaPaste"
        status = item
    }

    private func makeStatusMenu() -> NSMenu {
        let menu = NSMenu()
        func add(_ title: String, _ symbol: String, _ action: Selector, key: String = "") {
            let item = menu.addItem(withTitle: title, action: action, keyEquivalent: key)
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            item.target = self
        }
        add(tr("打开剪贴板", "Open clipboard"), "clipboard", #selector(showPanel))
        add(library.isPaused ? tr("继续记录", "Resume recording") : tr("暂停记录", "Pause recording"),
            library.isPaused ? "play.circle" : "pause.circle", #selector(togglePaused))
        menu.addItem(.separator())
        add(tr("设置…", "Settings…"), "gearshape", #selector(showSettings), key: ",")
        let update = UpdateCenter.shared.availableVersion.map { tr("更新至 \($0)…", "Update to \($0)…") }
        add(update ?? tr("检测更新…", "Check for Updates…"), "arrow.triangle.2.circlepath", #selector(checkUpdates))
        menu.addItem(.separator())
        add(tr("退出 modaPaste", "Quit modaPaste"), "power", #selector(quit), key: "q")
        return menu
    }

    @objc private func statusClicked(_ sender: NSStatusBarButton) {
        if NSApp.currentEvent?.type == .rightMouseUp {
            closePanel()
            let menu = makeStatusMenu()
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

    @objc func showSettings() { openSettings(.clipboard) }

    private func openSettings(_ page: SettingsPage) {
        closePanel()
        settingsPage = page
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
        openSettings(.updates)
        UpdateCenter.shared.check()
    }

    @objc private func togglePaused() {
        library.isPaused.toggle()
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
        host.sizingOptions = []
        let panel = PastePanel(contentRect: CGRect(origin: .zero, size: PastePanel.preferredSize),
                               styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .floating
        panel.appearance = NSAppearance(named: .aqua)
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
        let size = CGSize(width: min(PastePanel.preferredSize.width, visible.width - 20),
                          height: min(PastePanel.preferredSize.height, visible.height - 20))
        let anchorX = buttonFrame?.midX ?? visible.midX
        var x = anchorX - size.width / 2
        x = min(max(x, visible.minX + 10), visible.maxX - size.width - 10)
        let top = min(buttonFrame?.minY ?? visible.maxY, visible.maxY)
        let y = max(visible.minY + 10, top - size.height - 8)
        panel.setFrame(CGRect(origin: CGPoint(x: x, y: y), size: size), display: true)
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
