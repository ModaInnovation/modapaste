import AppKit
import Carbon.HIToolbox
import ModaAppCore
import ModaDesign
import ModaDiagnostics
import ModaHotKey
import ModaPermissions
import ModaUpdate
import SwiftUI

final class PastePanel: NSPanel {
    static let preferredSize = CGSize(width: 456, height: 594)
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

@MainActor
final class PasteController: NSObject, ObservableObject, NSApplicationDelegate {
    let library: ClipboardLibrary
    let hotKeys: HotKeyCenter<PasteHotKeyAction>
    let loginItem = LoginItemController()
    let diagnostics: DiagnosticCenter
    @Published var query = ""
    @Published var filter: PasteFilter = .all
    @Published var settingsPage: SettingsPage = .clipboard
    @Published private(set) var pasteAccess: Bool

    var pasteAccessStatus: ModaPermissionStatus {
        ModaPermissionStatus(granted: pasteAccess)
    }

    private let postEventPreflight: () -> Bool
    private let postEventRequest: () -> Bool
    private let openSettingsURL: (URL) -> Bool
    private let pasteCommandSender: () -> String?
    private var status: NSStatusItem?
    private var panel: PastePanel?
    private var settings: ModaSettingsWindow?
    private var targetApp: NSRunningApplication?

    init(
        library: ClipboardLibrary? = nil,
        hotKeys: HotKeyCenter<PasteHotKeyAction>? = nil,
        diagnostics: DiagnosticCenter = .shared,
        postEventPreflight: @escaping () -> Bool = PostEventAccess.preflight,
        postEventRequest: @escaping () -> Bool = PostEventAccess.request,
        openSettingsURL: @escaping (URL) -> Bool = { NSWorkspace.shared.open($0) },
        pasteCommandSender: @escaping () -> String? = PasteController.sendPasteCommand
    ) {
        self.library = library ?? ClipboardLibrary()
        self.hotKeys = hotKeys ?? PasteHotKeyAction.makeCenter()
        self.diagnostics = diagnostics
        self.postEventPreflight = postEventPreflight
        self.postEventRequest = postEventRequest
        self.openSettingsURL = openSettingsURL
        self.pasteCommandSender = pasteCommandSender
        self.pasteAccess = postEventPreflight()
        super.init()
        configureDiagnostics()
    }

    func diagnosticContributor() -> PasteDiagnosticContributor {
        PasteDiagnosticContributor(
            library: library,
            hotKeys: hotKeys,
            pasteAccess: pasteAccess
        )
    }

    private func configureDiagnostics() {
        hotKeys.onFailure = { [weak diagnostics] action, _, reason in
            var fields: [String: String] = [
                "reason": PasteDiagnostics.failureReasonCode(reason),
            ]
            if let action {
                fields["action"] = action.rawValue
            }
            diagnostics?.error(category: "hotkey", event: "registration_failed", fields: fields)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let launch = AppLaunch.current()
        guard launch.claimInstance(onReopenFailure: { [weak self] error in
            self?.diagnostics.recordError(error, category: "launch", event: "reopen_failed")
        }) else { exit(0) }

        diagnostics.info(category: "app", event: "launched")
        NSApp.setActivationPolicy(.accessory)
        makeStatusItem()
        library.start()
        UpdateCenter.shared.onEvent = diagnostics.updateEventHandler()
        UpdateCenter.shared.start()
        hotKeys.perform = { [weak self] action in
            switch action {
            case .togglePanel:
                self?.togglePanel()
            }
        }
        hotKeys.start()

        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(refreshSystemLocale),
                           name: NSLocale.currentLocaleDidChangeNotification, object: nil)
        center.addObserver(self, selector: #selector(updateWindowTitle),
                           name: ModaLocale.changedNotification, object: nil)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showSettings()
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        library.stop()
        library.cleanupSessionStorage()
        hotKeys.stop()
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func refreshSystemLocale() {
        _ = ModaLocale.shared.refresh()
        updateWindowTitle()
    }

    @objc private func updateWindowTitle() {
        settings?.title = tr("modaPaste 设置", "modaPaste Settings")
    }

    private func makeStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = PasteAssets.menuBarIcon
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
        loginItem.refresh()
        if settings == nil {
            settings = ModaSettingsWindow(
                title: tr("modaPaste 设置", "modaPaste Settings"),
                tabCount: SettingsPage.allCases.count,
                onSelectTabIndex: { [weak self] index in
                    guard let self, SettingsPage.allCases.indices.contains(index) else { return }
                    self.settingsPage = SettingsPage.allCases[index]
                },
                onDidBecomeKey: { [weak self] in
                    self?.refreshPasteAccess()
                    self?.loginItem.refresh()
                },
                onWillClose: { [weak self] in
                    self?.hotKeys.cancelRecording()
                }
            ) {
                SettingsView(controller: self).appLocale().modaAppearance()
            }
        }
        settings?.present()
    }

    @objc private func checkUpdates() {
        openSettings(.updates)
        UpdateCenter.shared.check()
    }

    @objc private func togglePaused() {
        library.isPaused.toggle()
    }

    func paste(_ item: PasteItem, plainTextOnly: Bool = false) {
        library.copy(item, plainTextOnly: plainTextOnly)
        closePanel()
        guard let targetApp else { return }
        refreshPasteAccess()
        guard pasteAccess else {
            diagnostics.warning(
                category: "paste",
                event: "auto_paste_permission_denied",
                fields: ["kind": item.kind.rawValue]
            )
            _ = requestPasteAccess()
            return
        }
        let activated = targetApp.activate(options: [])
        if !activated {
            diagnostics.warning(
                category: "paste",
                event: "auto_paste_activate_failed",
                fields: ["kind": item.kind.rawValue]
            )
        }
        let kind = item.kind
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            self?.performAutoPasteCommand(kind: kind)
        }
    }

    func performAutoPasteCommand(kind: ClipboardKind) {
        if let failureReason = pasteCommandSender() {
            diagnostics.error(
                category: "paste",
                event: "auto_paste_failed",
                fields: [
                    "kind": kind.rawValue,
                    "reason": failureReason,
                ]
            )
        }
    }

    func refreshPasteAccess() {
        pasteAccess = postEventPreflight()
    }

    @discardableResult
    func requestPasteAccess() -> Bool {
        let granted = PostEventAccess.requestOrOpenSettings(
            preflight: postEventPreflight,
            request: postEventRequest,
            opener: openSettingsURL
        )
        pasteAccess = granted
        return granted
    }

    @objc private func quit() { NSApp.terminate(nil) }

    private func makePanel() -> PastePanel? {
        let host = NSHostingView(
            rootView: PastePanelView(controller: self, library: library, hotKeys: hotKeys)
                .appLocale()
                .modaAppearance()
        )
        host.sizingOptions = []
        let panel = PastePanel(contentRect: CGRect(origin: .zero, size: PastePanel.preferredSize),
                               styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.contentView = host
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

    nonisolated private static func sendPasteCommand() -> String? {
        guard let source = CGEventSource(stateID: .hidSystemState) else {
            return "event_source_unavailable"
        }
        guard let keyDown = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: false) else {
            return "key_event_creation_failed"
        }
        keyDown.flags = .maskCommand
        keyUp.flags = .maskCommand
        keyDown.post(tap: .cghidEventTap)
        keyUp.post(tap: .cghidEventTap)
        return nil
    }
}
