import AppKit
import Carbon.HIToolbox
import ModaAppCore
import ModaDesign
import ModaDiagnostics
import ModaHotKey
import ModaPermissions
import ModaUpdate
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class PastePanel: ModaFloatingPanel {
    static let splitSize = CGSize(width: 720, height: 480)
    static let compactSize = CGSize(width: 400, height: 480)
    static let listWidth: CGFloat = 340
    static let panelCornerRadius: CGFloat = 14

    var keyEventHandler: ((NSEvent) -> Bool)?
    private var keyMonitor: Any?
    private var isTrackingMenu = false

    init<Content: View>(contentSize: CGSize, @ViewBuilder content: () -> Content) {
        super.init(
            contentSize: contentSize,
            cornerRadius: Self.panelCornerRadius,
            style: .adaptive(material: .popover),
            allowsKeyFocus: true,
            dismissOnResignKey: true,
            dismissOnOutsideClick: true,
            content: content
        )
        let center = NotificationCenter.default
        center.addObserver(
            self,
            selector: #selector(menuDidBeginTracking),
            name: NSMenu.didBeginTrackingNotification,
            object: nil
        )
        center.addObserver(
            self,
            selector: #selector(menuDidEndTracking),
            name: NSMenu.didEndTrackingNotification,
            object: nil
        )
    }

    deinit {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
        }
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func menuDidBeginTracking() {
        isTrackingMenu = true
        dismissOnResignKey = false
        dismissOnOutsideClick = false
    }

    @objc private func menuDidEndTracking() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.isTrackingMenu = false
            self.dismissOnResignKey = true
            self.dismissOnOutsideClick = true
            if self.isVisible {
                self.makeKey()
            }
        }
    }

    override func resignKey() {
        guard !isTrackingMenu else {
            return
        }
        super.resignKey()
    }

    /// 应用在面板打开时并不处于激活状态，编辑快捷键由面板直接交给当前输入框。
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if super.performKeyEquivalent(with: event) { return true }
        let modifiers = event.modifierFlags.intersection(PasteKeyCommandResolver.relevantModifierMask)
        let key = event.charactersIgnoringModifiers?.lowercased()
        let action: Selector
        switch (modifiers, key) {
        case ([.command], "x"): action = #selector(NSText.cut(_:))
        case ([.command], "c"): action = #selector(NSText.copy(_:))
        case ([.command], "v"): action = #selector(NSText.paste(_:))
        case ([.command], "a"): action = #selector(NSText.selectAll(_:))
        case ([.command], "z"): action = Selector(("undo:"))
        case ([.command, .shift], "z"): action = Selector(("redo:"))
        case ([.command], "w"):
            dismiss()
            return true
        case ([.command], "q"):
            // 面板浮在其他应用之上，⌘Q 不应悄悄退出 modaPaste 并停止记录。
            return true
        default:
            return false
        }
        firstResponder?.tryToPerform(action, with: self)
        return true
    }

    func presentPanel() {
        show(makeKey: true)
        startKeyMonitorIfNeeded()
    }

    override func orderOut(_ sender: Any?) {
        stopKeyMonitor()
        super.orderOut(sender)
    }

    override func close() {
        stopKeyMonitor()
        super.close()
    }

    private func startKeyMonitorIfNeeded() {
        stopKeyMonitor()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.isVisible, self.isKeyWindow, event.window === self, !self.isTrackingMenu else {
                return event
            }
            if self.keyEventHandler?(event) == true {
                return nil
            }
            return event
        }
    }

    private func stopKeyMonitor() {
        if let keyMonitor {
            NSEvent.removeMonitor(keyMonitor)
            self.keyMonitor = nil
        }
    }
}

struct ToastNotificationPayload: Equatable {
    let symbol: String?
    let message: String
    let tone: ModaBannerTone
    let actionTitle: String?
    let duration: TimeInterval
}

@MainActor
final class PasteController: NSObject, ObservableObject, NSApplicationDelegate {
    let library: ClipboardLibrary
    let hotKeys: HotKeyCenter<PasteHotKeyAction>
    let loginItem = LoginItemController()
    let diagnostics: DiagnosticCenter
    let permissionMonitor: PermissionMonitor

    @Published var query = ""
    @Published var filter: PasteFilter = .all
    @Published var selectedID: UUID?
    @Published var settingsPage: SettingsPage = .clipboard
    @Published var permissionBannerDismissed = false
    @Published private(set) var pasteAccess: Bool
    @Published var panelPlacement: PanelPlacementPreference {
        didSet {
            defaults.set(panelPlacement.rawValue, forKey: PanelPlacementPreference.storageKey)
        }
    }
    @Published var showPreview: Bool {
        didSet {
            defaults.set(showPreview, forKey: Self.showPreviewKey)
            if let panel, panel.isVisible {
                resizePanel(panel, animated: !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
            }
        }
    }
    @Published private(set) var lastKeyboardNavigationTick: Int = 0
    @Published private(set) var searchFocusRequestTick: Int = 0

    var pasteAccessStatus: ModaPermissionStatus {
        permissionMonitor.status(for: .postEvent)
    }

    var preferredPanelSize: CGSize {
        showPreview ? PastePanel.splitSize : PastePanel.compactSize
    }

    var shouldPresentOnboardingOnLaunch: Bool {
        OnboardingState.shouldShow(
            defaults: defaults,
            hasExistingHistory: !library.items.isEmpty
        )
    }

    private static let showPreviewKey = "modaPaste.showPreview"

    private let defaults: UserDefaults
    private let postEventPreflight: () -> Bool
    private let postEventRequest: () -> Bool
    private let openSettingsURL: (URL) -> Bool
    private let pasteCommandSender: () -> String?
    private let toastPresenter: (ToastNotificationPayload, (@MainActor () -> Void)?) -> Void
    private let frontmostPIDProvider: () -> pid_t?
    private let sleepNanoseconds: @Sendable (UInt64) async -> Void
    private let isUnitTesting: Bool

    private var status: NSStatusItem?
    private var panel: PastePanel?
    private var settings: ModaSettingsWindow?
    private var onboardingWindow: NSWindow?
    private var targetApp: NSRunningApplication?
    private var lastExternalApp: NSRunningApplication?
    private var lastExternalAppAttribution: AppAttribution?
    private var pendingAutoPasteTask: Task<Void, Never>?
    private var lastInvocationSource: PanelInvocationSource = .hotkey

    init(
        library: ClipboardLibrary? = nil,
        hotKeys: HotKeyCenter<PasteHotKeyAction>? = nil,
        diagnostics: DiagnosticCenter = .shared,
        defaults: UserDefaults = .standard,
        postEventPreflight: @escaping () -> Bool = PostEventAccess.preflight,
        postEventRequest: @escaping () -> Bool = PostEventAccess.request,
        openSettingsURL: @escaping (URL) -> Bool = { NSWorkspace.shared.open($0) },
        pasteCommandSender: @escaping () -> String? = PasteController.sendPasteCommand,
        toastPresenter: ((ToastNotificationPayload, (@MainActor () -> Void)?) -> Void)? = nil,
        frontmostPIDProvider: @escaping () -> pid_t? = { NSWorkspace.shared.frontmostApplication?.processIdentifier },
        sleepNanoseconds: @escaping @Sendable (UInt64) async -> Void = { try? await Task.sleep(nanoseconds: $0) }
    ) {
        self.defaults = defaults
        self.library = library ?? ClipboardLibrary(defaults: defaults)
        self.hotKeys = hotKeys ?? PasteHotKeyAction.makeCenter(defaults: defaults)
        self.diagnostics = diagnostics
        self.postEventPreflight = postEventPreflight
        self.postEventRequest = postEventRequest
        self.openSettingsURL = openSettingsURL
        self.pasteCommandSender = pasteCommandSender
        self.toastPresenter = toastPresenter ?? { payload, action in
            ModaHUD.shared.show(
                symbol: payload.symbol,
                message: payload.message,
                tone: payload.tone,
                actionTitle: payload.actionTitle,
                action: action,
                duration: payload.duration
            )
        }
        self.frontmostPIDProvider = frontmostPIDProvider
        self.sleepNanoseconds = sleepNanoseconds
        self.isUnitTesting = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil

        let initialGranted = postEventPreflight()
        self.pasteAccess = initialGranted

        if let stored = defaults.string(forKey: PanelPlacementPreference.storageKey),
           let parsed = PanelPlacementPreference(rawValue: stored) {
            self.panelPlacement = parsed
        } else {
            self.panelPlacement = .center
        }
        self.showPreview = defaults.object(forKey: Self.showPreviewKey) as? Bool ?? true

        self.permissionMonitor = PermissionMonitor(
            kinds: [.postEvent],
            activateAppOnGrant: false,
            checker: { _ in ModaPermissionStatus(granted: postEventPreflight()) },
            requester: { _ in postEventRequest() },
            settingsOpener: { _ in openSettingsURL(AccessPane.current.settingsURL) }
        )

        super.init()

        permissionMonitor.onStatusChanged = { [weak self] kind, previous, newStatus in
            guard kind == .postEvent else { return }
            self?.pasteAccess = newStatus.isGranted
            if newStatus.isGranted {
                self?.permissionBannerDismissed = false
                if previous == .waitingForGrant { self?.pasteAccessGrantedWhileWaiting() }
            }
        }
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
        buildMainMenu()
        library.start()
        UpdateCenter.shared.onEvent = diagnostics.updateEventHandler()
        UpdateCenter.shared.start()
        hotKeys.perform = { [weak self] action in
            switch action {
            case .togglePanel:
                self?.togglePanel(source: .hotkey)
            }
        }
        hotKeys.start()

        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(refreshSystemLocale),
                           name: NSLocale.currentLocaleDidChangeNotification, object: nil)
        center.addObserver(self, selector: #selector(updateWindowTitle),
                           name: ModaLocale.changedNotification, object: nil)

        if let frontmost = NSWorkspace.shared.frontmostApplication, frontmost != .current {
            lastExternalApp = frontmost
            lastExternalAppAttribution = AppAttribution(frontmost)
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(applicationDidActivate(_:)),
            name: NSWorkspace.didActivateApplicationNotification, object: nil
        )

        presentOnboardingIfNeeded()
    }

    @objc private func applicationDidActivate(_ notification: Notification) {
        guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
        handleExternalAppSwitch(
            to: AppAttribution(app),
            runningApp: app,
            isCurrentApp: app == .current
        )
    }

    func handleExternalAppSwitch(
        to incoming: AppAttribution?,
        runningApp: NSRunningApplication? = nil,
        isCurrentApp: Bool = false
    ) {
        if let outgoing = lastExternalAppAttribution {
            library.pollOnce(attributedApp: outgoing)
        }
        if isCurrentApp {
            lastExternalAppAttribution = nil
            return
        }
        lastExternalAppAttribution = incoming
        if let runningApp {
            lastExternalApp = runningApp
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showSettings()
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        pendingAutoPasteTask?.cancel()
        library.stop()
        library.cleanupSessionStorage()
        hotKeys.stop()
        permissionMonitor.stopPolling()
        NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    @objc private func refreshSystemLocale() {
        _ = ModaLocale.shared.refresh()
        updateWindowTitle()
    }

    @objc private func updateWindowTitle() {
        settings?.title = tr("modaPaste 设置", "modaPaste Settings")
        onboardingWindow?.title = tr("欢迎使用 modaPaste", "Welcome to modaPaste")
        buildMainMenu()
    }

    private func buildMainMenu() {
        let main = NSMenu()
        let app = NSMenu(title: "modaPaste")
        main.addItem(withTitle: app.title, action: nil, keyEquivalent: "").submenu = app
        app.addItem(withTitle: tr("设置…", "Settings…"), action: #selector(showSettings), keyEquivalent: ",").target = self
        app.addItem(.separator())
        app.addItem(withTitle: tr("退出 modaPaste", "Quit modaPaste"), action: #selector(quit), keyEquivalent: "q").target = self

        let edit = NSMenu(title: tr("编辑", "Edit"))
        main.addItem(withTitle: edit.title, action: nil, keyEquivalent: "").submenu = edit
        for (title, action, key) in [(tr("剪切", "Cut"), #selector(NSText.cut(_:)), "x"),
                                     (tr("复制", "Copy"), #selector(NSText.copy(_:)), "c"),
                                     (tr("粘贴", "Paste"), #selector(NSText.paste(_:)), "v"),
                                     (tr("全选", "Select All"), #selector(NSText.selectAll(_:)), "a")] {
            edit.addItem(withTitle: title, action: action, keyEquivalent: key)
        }

        let window = NSMenu(title: tr("窗口", "Window"))
        main.addItem(withTitle: window.title, action: nil, keyEquivalent: "").submenu = window
        window.addItem(withTitle: tr("关闭", "Close"), action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        NSApp.mainMenu = main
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
        add(tr("打开剪贴板", "Open clipboard"), "clipboard", #selector(showPanelFromMenu))
        menu.addItem(.separator())

        if library.isPaused {
            let resumeTitle: String
            if let minutes = library.remainingPauseMinutes() {
                resumeTitle = tr("继续记录（剩余 \(minutes) 分钟）", "Resume recording (\(minutes) min left)")
            } else {
                resumeTitle = tr("继续记录", "Resume recording")
            }
            add(resumeTitle, "play.circle", #selector(resumeRecording))
        } else {
            add(tr("暂停 15 分钟", "Pause for 15 minutes"), "timer", #selector(pauseFor15Minutes))
            add(tr("暂停直到手动恢复", "Pause until resumed"), "pause.circle", #selector(pauseIndefinitely))
        }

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
            togglePanel(source: .menuBar)
        }
    }

    @objc private func showPanelFromMenu() {
        showPanel(source: .menuBar)
    }

    @objc func showPanel() {
        showPanel(source: .hotkey)
    }

    func showPanel(source: PanelInvocationSource) {
        lastInvocationSource = source
        guard let panel = panel ?? makePanel() else { return }
        targetApp = Self.pasteTarget(
            frontmost: NSWorkspace.shared.frontmostApplication,
            current: .current,
            lastExternal: lastExternalApp,
            ownWindowVisible: hasVisibleWindow
        )
        refreshPasteAccess()
        query = ""
        filter = .all
        selectedID = currentMatches().first?.id
        searchFocusRequestTick &+= 1
        position(panel, source: source)
        panel.presentPanel()
    }

    private var hasVisibleWindow: Bool {
        settings?.isVisible == true || onboardingWindow?.isVisible == true
    }

    /// 关闭设置或保存图片后，modaPaste 可能仍在前台但没有窗口，此时粘贴目标是上一个应用。
    static func pasteTarget<App: Equatable>(
        frontmost: App?,
        current: App,
        lastExternal: App?,
        ownWindowVisible: Bool
    ) -> App? {
        guard frontmost == current else { return frontmost }
        return ownWindowVisible ? nil : lastExternal
    }

    func togglePanel(source: PanelInvocationSource = .hotkey) {
        if panel?.isVisible == true {
            closePanel()
        } else {
            showPanel(source: source)
        }
    }

    func closePanel() {
        panel?.dismiss()
    }

    func currentMatches() -> [PasteItem] {
        library.filtered(query: query, filter: filter)
    }

    func selectedIndex(in results: [PasteItem]) -> Int? {
        if let selectedID, let index = results.firstIndex(where: { $0.id == selectedID }) {
            return index
        }
        return results.isEmpty ? nil : 0
    }

    func selectedItem(in results: [PasteItem]) -> PasteItem? {
        selectedIndex(in: results).map { results[$0] }
    }

    func syncSelection(in results: [PasteItem]) {
        if let selectedID, results.contains(where: { $0.id == selectedID }) {
            return
        }
        selectedID = results.first?.id
    }

    @discardableResult
    func handleKeyEvent(_ event: NSEvent) -> Bool {
        let textView = panel?.firstResponder as? NSTextView
        let hasMarkedText = textView?.hasMarkedText() ?? false
        let hasTextSelection = (textView?.selectedRange().length ?? 0) > 0
        return handleKeyCommand(
            keyCode: event.keyCode,
            modifiers: event.modifierFlags,
            hasMarkedText: hasMarkedText,
            searchFieldHasTextSelection: hasTextSelection,
            isRepeat: event.isARepeat
        )
    }

    @discardableResult
    func handleKeyCommand(
        keyCode: UInt16,
        modifiers: NSEvent.ModifierFlags,
        hasMarkedText: Bool,
        searchFieldHasTextSelection: Bool = false,
        isRepeat: Bool = false
    ) -> Bool {
        let results = currentMatches()
        let currentIndex = selectedIndex(in: results)
        guard let action = PasteKeyCommandResolver.resolve(
            keyCode: keyCode,
            modifiers: modifiers,
            hasMarkedText: hasMarkedText,
            hasQuery: !query.isEmpty,
            itemCount: results.count,
            selectedIndex: currentIndex,
            searchFieldHasTextSelection: searchFieldHasTextSelection
        ) else {
            return false
        }

        // 按住按键只连续移动，避免按住 ⌘⌫ 时连续删除多条记录。
        if isRepeat {
            switch action {
            case .moveSelection, .cycleFilter: break
            default: return true
            }
        }

        switch action {
        case .moveSelection(let nextIndex):
            guard results.indices.contains(nextIndex) else { return false }
            selectedID = results[nextIndex].id
            lastKeyboardNavigationTick &+= 1
        case .pasteSelected(let plainTextOnly):
            guard let item = selectedItem(in: results) else { return false }
            paste(item, plainTextOnly: plainTextOnly)
        case .pasteIndex(let index):
            guard results.indices.contains(index) else { return false }
            paste(results[index])
        case .copySelectedOnly:
            guard let item = selectedItem(in: results) else { return false }
            copyOnly(item)
        case .togglePinSelected:
            guard let item = selectedItem(in: results) else { return false }
            togglePin(item)
        case .deleteSelected:
            guard let item = selectedItem(in: results) else { return false }
            delete(item)
        case .cycleFilter(let forward):
            filter = filter.cycled(forward: forward)
            selectedID = currentMatches().first?.id
        case .clearQuery:
            query = ""
            selectedID = currentMatches().first?.id
        case .closePanel:
            closePanel()
        case .openSettings:
            showSettings()
        }
        return true
    }

    func togglePin(_ item: PasteItem) {
        let index = currentMatches().firstIndex { $0.id == item.id }
        library.togglePin(item)
        selectedID = item.id
        revealSelection(fallbackIndex: index)
    }

    /// 删除无法撤销，置顶记录需要先取消置顶。
    func delete(_ item: PasteItem) {
        guard !item.isPinned else {
            showWarningToast(tr("已置顶，请先取消置顶再删除", "Unpin this item before deleting it."))
            return
        }
        let index = currentMatches().firstIndex { $0.id == item.id }
        library.remove(item)
        revealSelection(fallbackIndex: index)
    }

    /// 选中项仍在列表中时保持选中，否则选中原位置的相邻项，并滚动到可见处。
    private func revealSelection(fallbackIndex: Int?) {
        let results = currentMatches()
        if !results.contains(where: { $0.id == selectedID }) {
            selectedID = results.isEmpty ? nil : results[min(fallbackIndex ?? 0, results.count - 1)].id
        }
        lastKeyboardNavigationTick &+= 1
    }

    func togglePreview() {
        showPreview.toggle()
    }

    @objc func showSettings() {
        openSettings(.clipboard)
    }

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

    func presentOnboardingIfNeeded() {
        guard shouldPresentOnboardingOnLaunch else { return }
        presentOnboarding()
    }

    func presentOnboarding() {
        guard !isUnitTesting else { return }
        closePanel()
        if onboardingWindow == nil {
            let view = OnboardingView(controller: self) { [weak self] in
                self?.completeOnboarding()
            }
            .appLocale()
            .modaAppearance()

            let host = NSHostingView(rootView: view)
            let window = NSWindow(
                contentRect: CGRect(x: 0, y: 0, width: 540, height: 420),
                styleMask: [.titled, .closable, .fullSizeContentView],
                backing: .buffered,
                defer: false
            )
            window.title = tr("欢迎使用 modaPaste", "Welcome to modaPaste")
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            window.isReleasedWhenClosed = false
            window.contentView = host
            window.center()
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(handleOnboardingWindowWillClose(_:)),
                name: NSWindow.willCloseNotification,
                object: window
            )
            onboardingWindow = window
        }
        onboardingWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func handleOnboardingWindowWillClose(_ notification: Notification) {
        guard let closing = notification.object as? NSWindow, closing === onboardingWindow else {
            return
        }
        completeOnboarding()
    }

    func completeOnboarding() {
        let window = onboardingWindow
        onboardingWindow = nil
        if let window {
            NotificationCenter.default.removeObserver(
                self,
                name: NSWindow.willCloseNotification,
                object: window
            )
        }
        hotKeys.cancelRecording()
        OnboardingState.markCompleted(defaults: defaults)
        permissionMonitor.stopPolling()
        window?.orderOut(nil)
    }

    @objc private func checkUpdates() {
        openSettings(.updates)
        UpdateCenter.shared.check()
    }

    @objc private func pauseFor15Minutes() {
        library.pause(for: ClipboardLibrary.timedPause15Minutes)
    }

    @objc private func pauseIndefinitely() {
        library.isPaused = true
    }

    @objc private func resumeRecording() {
        library.resumeRecording()
    }

    private func showCopyFailedToast() {
        showWarningToast(tr("复制失败，请检查内容或文件", "Copy failed. Check the item or file."))
    }

    private func showWarningToast(_ message: String) {
        toastPresenter(
            ToastNotificationPayload(
                symbol: "exclamationmark.triangle.fill",
                message: message,
                tone: .warning,
                actionTitle: nil,
                duration: 1.8
            ),
            nil
        )
    }

    private func showCopiedManualPasteToast() {
        toastPresenter(
            ToastNotificationPayload(
                symbol: "doc.on.clipboard",
                message: tr("已复制到剪贴板 · 按 ⌘V 粘贴", "Copied to clipboard · Press ⌘V to paste"),
                tone: .info,
                actionTitle: nil,
                duration: 1.4
            ),
            nil
        )
    }

    func copyOnly(_ item: PasteItem, plainTextOnly: Bool = false) {
        let copied = library.copy(item, plainTextOnly: plainTextOnly)
        closePanel()
        guard copied else {
            diagnostics.warning(
                category: "paste",
                event: "copy_failed",
                fields: ["kind": item.kind.rawValue]
            )
            showCopyFailedToast()
            return
        }
        toastPresenter(
            ToastNotificationPayload(
                symbol: "doc.on.clipboard.fill",
                message: tr("已复制到剪贴板", "Copied to clipboard"),
                tone: .success,
                actionTitle: nil,
                duration: 1.2
            ),
            nil
        )
    }

    func copyRawString(_ string: String, message: String) {
        guard library.writeRawString(string) else {
            showCopyFailedToast()
            return
        }
        toastPresenter(
            ToastNotificationPayload(
                symbol: "doc.on.clipboard.fill",
                message: message,
                tone: .success,
                actionTitle: nil,
                duration: 1.2
            ),
            nil
        )
    }

    func openLink(_ item: PasteItem) {
        guard let url = item.linkURL else { return }
        closePanel()
        NSWorkspace.shared.open(url)
    }

    func revealInFinder(_ item: PasteItem) {
        let urls = item.filePaths
            .filter { FileManager.default.fileExists(atPath: $0) }
            .map { URL(fileURLWithPath: $0) }
        closePanel()
        guard !urls.isEmpty else {
            showWarningToast(tr("文件已移动或删除", "The file was moved or deleted."))
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting(urls)
    }

    func saveImage(_ item: PasteItem) {
        closePanel()
        guard item.kind == .image,
              let path = item.imageBlobPath,
              let sourceURL = library.activeStore.blobURL(for: path),
              FileManager.default.fileExists(atPath: sourceURL.path) else {
            showWarningToast(tr("图片保存失败", "The image could not be saved."))
            return
        }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.nameFieldStringValue = "modaPaste-\(Int(item.createdAt.timeIntervalSince1970)).png"
        panel.canCreateDirectories = true
        let previousApp = targetApp
        NSApp.activate(ignoringOtherApps: true)
        defer { previousApp?.activate(options: []) }
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        let fm = FileManager.default
        let tempURL = destination.deletingLastPathComponent()
            .appendingPathComponent(".modapaste-save-\(UUID().uuidString).png")
        do {
            try fm.copyItem(at: sourceURL, to: tempURL)
            if fm.fileExists(atPath: destination.path) {
                _ = try fm.replaceItemAt(destination, withItemAt: tempURL)
            } else {
                try fm.moveItem(at: tempURL, to: destination)
            }
        } catch {
            try? fm.removeItem(at: tempURL)
            showWarningToast(tr("图片保存失败", "The image could not be saved."))
            diagnostics.error(
                category: "paste",
                event: "save_image_failed",
                fields: ["reason": error.localizedDescription]
            )
        }
    }

    func paste(_ item: PasteItem, plainTextOnly: Bool = false) {
        let pid = targetApp?.processIdentifier
        let activate: () -> Bool = { [weak targetApp] in
            targetApp?.activate(options: []) ?? false
        }
        executePaste(item, plainTextOnly: plainTextOnly, targetPID: pid, activateTarget: activate)
    }

    func executePaste(
        _ item: PasteItem,
        plainTextOnly: Bool = false,
        targetPID: pid_t?,
        activateTarget: @escaping () -> Bool
    ) {
        let copied = library.copy(item, plainTextOnly: plainTextOnly)
        closePanel()
        guard copied else {
            diagnostics.warning(
                category: "paste",
                event: "copy_failed",
                fields: ["kind": item.kind.rawValue]
            )
            showCopyFailedToast()
            return
        }
        guard let targetPID else {
            showCopiedManualPasteToast()
            return
        }
        refreshPasteAccess()
        guard pasteAccess else {
            diagnostics.warning(
                category: "paste",
                event: "auto_paste_permission_denied",
                fields: ["kind": item.kind.rawValue]
            )
            toastPresenter(
                ToastNotificationPayload(
                    symbol: "doc.on.clipboard",
                    message: tr("已复制到剪贴板 · 按 ⌘V 粘贴", "Copied to clipboard · Press ⌘V to paste"),
                    tone: .info,
                    actionTitle: tr("前往授权", "Grant Access"),
                    duration: 3
                ),
                { [weak self] in
                    _ = self?.requestPasteAccess()
                }
            )
            return
        }

        let activated = activateTarget()
        if !activated {
            diagnostics.warning(
                category: "paste",
                event: "auto_paste_activate_failed",
                fields: ["kind": item.kind.rawValue]
            )
            showCopiedManualPasteToast()
            return
        }

        let kind = item.kind
        pendingAutoPasteTask?.cancel()
        pendingAutoPasteTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let maxAttempts = 15 // 15 * 10ms = 150ms
            let pollInterval: UInt64 = 10_000_000
            let settleDelay: UInt64 = 20_000_000

            var focused = false
            for _ in 0..<maxAttempts {
                if Task.isCancelled { return }
                if self.frontmostPIDProvider() == targetPID {
                    focused = true
                    break
                }
                await self.sleepNanoseconds(pollInterval)
            }
            if Task.isCancelled { return }
            guard focused else {
                self.diagnostics.warning(
                    category: "paste",
                    event: "auto_paste_focus_timeout",
                    fields: ["kind": kind.rawValue]
                )
                self.showCopiedManualPasteToast()
                return
            }
            await self.sleepNanoseconds(settleDelay)
            if Task.isCancelled { return }
            guard self.frontmostPIDProvider() == targetPID else {
                self.diagnostics.warning(
                    category: "paste",
                    event: "auto_paste_focus_lost",
                    fields: ["kind": kind.rawValue]
                )
                self.showCopiedManualPasteToast()
                return
            }
            self.performAutoPasteCommand(kind: kind)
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
            showCopiedManualPasteToast()
        }
    }

    func refreshPasteAccess() {
        let granted = postEventPreflight()
        pasteAccess = granted
        _ = permissionMonitor.refresh(.postEvent)
    }

    @discardableResult
    func requestPasteAccess() -> Bool {
        let granted = PostEventAccess.requestOrOpenSettings(
            preflight: postEventPreflight,
            request: postEventRequest,
            opener: openSettingsURL
        )
        pasteAccess = granted
        if !granted {
            permissionMonitor.startPolling(for: .postEvent)
        } else {
            _ = permissionMonitor.refresh(.postEvent)
        }
        return granted
    }

    /// 只有存在可见窗口时才回到前台，否则会抢走焦点并让下一次粘贴失去目标应用。
    private func pasteAccessGrantedWhileWaiting() {
        guard !hasVisibleWindow else {
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        toastPresenter(
            ToastNotificationPayload(
                symbol: "checkmark.circle.fill",
                message: tr("自动粘贴已开启", "Auto-paste is on"),
                tone: .success,
                actionTitle: nil,
                duration: 1.8
            ),
            nil
        )
    }

    @objc private func quit() { NSApp.terminate(nil) }

    private func makePanel() -> PastePanel? {
        let panel = PastePanel(contentSize: preferredPanelSize) {
            PastePanelView(controller: self, library: library, hotKeys: hotKeys)
                .appLocale()
                .modaAppearance()
        }
        panel.keyEventHandler = { [weak self] event in
            self?.handleKeyEvent(event) ?? false
        }
        self.panel = panel
        return panel
    }

    private func statusButtonScreenFrame() -> CGRect? {
        guard let button = status?.button, let window = button.window else { return nil }
        let frame = window.convertToScreen(button.frame)
        // 图标被菜单栏整理工具隐藏时会移出屏幕，不能再作为锚点。
        let center = CGPoint(x: frame.midX, y: frame.midY)
        return NSScreen.screens.contains { $0.frame.contains(center) } ? frame : nil
    }

    private func position(_ panel: PastePanel, source: PanelInvocationSource) {
        let buttonFrame = statusButtonScreenFrame()
        let cursor = NSEvent.mouseLocation
        let targetScreen: NSScreen?
        if source == .menuBar || panelPlacement == .menuBar, let buttonFrame {
            targetScreen = ModaFloatingPanel.activeScreen(for: CGPoint(x: buttonFrame.midX, y: buttonFrame.midY))
        } else {
            targetScreen = ModaFloatingPanel.activeScreen(for: cursor)
        }
        guard let screen = targetScreen else { return }
        let nextFrame = PanelPlacementCalculator.frame(
            size: preferredPanelSize,
            visibleFrame: screen.visibleFrame,
            invocation: source,
            preference: panelPlacement,
            statusItemFrame: buttonFrame,
            cursorLocation: cursor
        )
        panel.setFrame(nextFrame, display: true)
    }

    private func resizePanel(_ panel: PastePanel, animated: Bool) {
        let current = panel.frame
        let targetSize = preferredPanelSize
        let screen = ModaFloatingPanel.activeScreen(for: CGPoint(x: current.midX, y: current.midY))
        let visible = screen?.visibleFrame ?? current
        let desiredOrigin = CGPoint(
            x: current.minX,
            y: current.maxY - targetSize.height
        )
        let clamped = ModaPanelPlacement.clamp(desiredOrigin, size: targetSize, in: visible, padding: 10)
        panel.setFrame(clamped, display: true, animate: animated)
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
