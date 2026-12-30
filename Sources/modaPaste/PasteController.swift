import AppKit
import Carbon.HIToolbox
import Combine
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
    /// 焦点暂时交给预览窗口，期间面板不因失去焦点而收起，也不抢回焦点。
    var isPreviewing = false {
        didSet { dismissOnResignKey = !isPreviewing }
    }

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
            self.dismissOnResignKey = !self.isPreviewing
            self.dismissOnOutsideClick = true
            if self.isVisible, !self.isPreviewing {
                self.makeKey()
            }
        }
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
        endSearch()
        startKeyMonitorIfNeeded()
    }

    var isSearching: Bool {
        (firstResponder as? NSTextView)?.isFieldEditor == true
    }

    /// 同步切换焦点，让触发搜索的那次按键直接进入输入框，中文输入法也能收到首个字母。
    func beginSearch() {
        guard !isSearching, let field = contentView.flatMap(Self.searchField(in:)) else { return }
        makeFirstResponder(field)
        field.currentEditor()?.selectedRange = NSRange(location: field.stringValue.utf16.count, length: 0)
    }

    func endSearch() {
        makeFirstResponder(nil)
    }

    private static func searchField(in view: NSView) -> NSTextField? {
        if let field = view as? NSTextField, field.isEditable { return field }
        return view.subviews.lazy.compactMap(searchField(in:)).first
    }

    /// 普通鼠标滚轮只有纵向滚动，在横向卡片上转成左右滚动。
    override func sendEvent(_ event: NSEvent) {
        if event.type == .scrollWheel, !event.hasPreciseScrollingDeltas, event.scrollingDeltaX == 0,
           let scrollView = contentView?.hitTest(event.locationInWindow)?.enclosingScrollView,
           let document = scrollView.documentView,
           document.frame.width > scrollView.contentSize.width,
           document.frame.height <= scrollView.contentSize.height,
           let copy = event.cgEvent?.copy() {
            for (vertical, horizontal) in [
                (CGEventField.scrollWheelEventDeltaAxis1, CGEventField.scrollWheelEventDeltaAxis2),
                (.scrollWheelEventPointDeltaAxis1, .scrollWheelEventPointDeltaAxis2),
                (.scrollWheelEventFixedPtDeltaAxis1, .scrollWheelEventFixedPtDeltaAxis2),
            ] {
                let value = event.cgEvent?.getIntegerValueField(vertical) ?? 0
                copy.setIntegerValueField(horizontal, value: value)
                copy.setIntegerValueField(vertical, value: 0)
            }
            if let horizontal = NSEvent(cgEvent: copy) {
                scrollView.scrollWheel(with: horizontal)
                return
            }
        }
        super.sendEvent(event)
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
    let pasteStack = PasteStack()
    lazy var dropShelf = DropShelf(controller: self)
    @Published var automaticShelf: Bool {
        didSet {
            defaults.set(automaticShelf, forKey: DropShelf.automaticKey)
            if automaticShelf { dropShelf.monitor.start(dropShelf) } else { dropShelf.monitor.stop() }
        }
    }
    let stackCommandV: StackCommandV
    let hotKeys: HotKeyCenter<PasteHotKeyAction>
    let loginItem = LoginItemController()
    let diagnostics: DiagnosticCenter
    let permissionMonitor: PermissionMonitor

    @Published var query = "" {
        didSet {
            guard oldValue != query else { return }
            let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
            scheduleSearch(immediate: trimmed.isEmpty)
        }
    }
    @Published var filter: PasteFilter = .all {
        didSet {
            guard oldValue != filter else { return }
            scheduleSearch(immediate: true)
        }
    }
    @Published private(set) var displayedMatches: [PasteSearchMatch] = [] {
        didSet { displayedMatchesRevision &+= 1 }
    }
    @Published private(set) var displayedMatchesRevision: UInt64 = 0
    @Published var selectedID: UUID?
    @Published private(set) var dragSelection: Set<UUID> = []
    @Published private(set) var quickLookItemID: UUID? {
        didSet {
            guard (oldValue == nil) != (quickLookItemID == nil) else { return }
            updateQuickLookPanel()
        }
    }
    @Published var settingsPage: SettingsPage = .clipboard
    @Published var permissionBannerDismissed = false
    @Published private(set) var pasteAccess: Bool

    var isQuickLookPresented: Bool { quickLookItemID != nil }
    @Published var panelPlacement: PanelPlacementPreference {
        didSet {
            defaults.set(panelPlacement.rawValue, forKey: PanelPlacementPreference.storageKey)
        }
    }
    @Published var stackOverlayPlacement: PasteStackOverlayPlacement {
        didSet {
            defaults.set(stackOverlayPlacement.rawValue, forKey: PasteStackOverlayPlacement.storageKey)
            repositionStackOverlay()
        }
    }
    @Published var showPreview: Bool {
        didSet {
            defaults.set(showPreview, forKey: Self.showPreviewKey)
            if let panel, panel.isVisible, !usesShelf {
                resizePanel(panel, animated: !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
            }
        }
    }
    @Published private(set) var lastKeyboardNavigationTick: Int = 0
    @Published private(set) var panelShownTick: Int = 0
    @Published private(set) var searchScrollTick: Int = 0

    var pasteAccessStatus: ModaPermissionStatus {
        permissionMonitor.status(for: .postEvent)
    }

    var usesShelf: Bool { panelPlacement == .bottom }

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
    private let pasteCommandSender: (pid_t?) -> String?
    private let toastPresenter: (ToastNotificationPayload, (@MainActor () -> Void)?) -> Void
    private let frontmostPIDProvider: () -> pid_t?
    private let livePasteTargetProvider: (() -> (pid: pid_t, activate: () -> Bool)?)?
    private let sleepNanoseconds: @Sendable (UInt64) async -> Void
    private let isUnitTesting: Bool

    private var status: NSStatusItem?
    private var panel: PastePanel?
    private(set) var stackOverlay: ModaFloatingPanel?
    private var quickLookPanel: PastePanel?
    private var settings: ModaSettingsWindow?
    private var onboardingWindow: NSWindow?
    private var targetApp: NSRunningApplication?
    private var lastExternalApp: NSRunningApplication?
    private var lastExternalAppAttribution: AppAttribution?
    private var pendingAutoPasteTask: Task<Void, Never>?
    private var pendingPasteTask: Task<Void, Never>?
    private var pasteGeneration: UInt64 = 0
    private var searchCancellables: Set<AnyCancellable> = []
    private var searchTask: Task<Void, Never>?
    private var searchGeneration: UInt64 = 0
    private var appliedSearchQuery = ""
    private var appliedSearchFilter: PasteFilter = .all
    private var pendingRevealFallback: Int?
    private var lastInvocationSource: PanelInvocationSource = .hotkey
    /// Typing debounce. Clear-query and filter changes bypass this delay.
    var searchDebounceNanoseconds: UInt64 = 100_000_000

    init(
        library: ClipboardLibrary? = nil,
        hotKeys: HotKeyCenter<PasteHotKeyAction>? = nil,
        diagnostics: DiagnosticCenter = .shared,
        defaults: UserDefaults = .standard,
        postEventPreflight: @escaping () -> Bool = PostEventAccess.preflight,
        postEventRequest: @escaping () -> Bool = PostEventAccess.request,
        openSettingsURL: @escaping (URL) -> Bool = { NSWorkspace.shared.open($0) },
        pasteCommandSender: @escaping (pid_t?) -> String? = PasteController.sendPasteCommand,
        stackCommandVBackend: any HotKeyRegistrationBackend = CarbonHotKeyBackend(),
        toastPresenter: ((ToastNotificationPayload, (@MainActor () -> Void)?) -> Void)? = nil,
        frontmostPIDProvider: @escaping () -> pid_t? = { NSWorkspace.shared.frontmostApplication?.processIdentifier },
        livePasteTargetProvider: (() -> (pid: pid_t, activate: () -> Bool)?)? = nil,
        sleepNanoseconds: @escaping @Sendable (UInt64) async -> Void = { try? await Task.sleep(nanoseconds: $0) }
    ) {
        self.defaults = defaults
        self.automaticShelf = defaults.object(forKey: DropShelf.automaticKey) as? Bool ?? true
        self.library = library ?? ClipboardLibrary(defaults: defaults)
        self.hotKeys = hotKeys ?? PasteHotKeyAction.makeCenter(defaults: defaults)
        self.diagnostics = diagnostics
        self.postEventPreflight = postEventPreflight
        self.postEventRequest = postEventRequest
        self.openSettingsURL = openSettingsURL
        self.pasteCommandSender = pasteCommandSender
        self.stackCommandV = StackCommandV(backend: stackCommandVBackend)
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
        self.livePasteTargetProvider = livePasteTargetProvider
        self.sleepNanoseconds = sleepNanoseconds
        self.isUnitTesting = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil

        let initialGranted = postEventPreflight()
        self.pasteAccess = initialGranted

        if let stored = defaults.string(forKey: PanelPlacementPreference.storageKey),
           let parsed = PanelPlacementPreference(rawValue: stored) {
            self.panelPlacement = parsed
        } else {
            self.panelPlacement = .bottom
        }
        self.stackOverlayPlacement = defaults.string(forKey: PasteStackOverlayPlacement.storageKey)
            .flatMap(PasteStackOverlayPlacement.init(rawValue:)) ?? .bottomRight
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
            self?.updateStackCommandV()
            if newStatus.isGranted {
                self?.permissionBannerDismissed = false
                if previous == .waitingForGrant { self?.pasteAccessGrantedWhileWaiting() }
            }
        }
        configureDiagnostics()
        self.library.onItemCaptured = { [weak self] item in
            self?.handleCapturedItemForPasteStack(item)
        }
        self.library.onSystemSuspend = { [weak self] in
            self?.handleSystemSuspend()
        }
        self.library.onItemsPruned = { [weak self] keptIDs in
            self?.pasteStack.prune(keeping: keptIDs)
            self?.syncQuickLookState()
        }
        self.library.onClearedAll = { [weak self] in
            self?.pasteStack.prune(keeping: [])
            if self?.pasteStack.isEmpty == true { self?.pasteStack.reset() }
            self?.dismissQuickLook()
        }
        self.library.onPersistenceFailure = { [weak self] message in
            self?.diagnostics.error(
                category: "storage",
                event: "persistence_failed",
                fields: ["reason": message]
            )
            self?.showWarningToast(tr("无法保存剪贴板历史", "Could not save clipboard history."))
        }
        self.library.$items
            .dropFirst()
            .sink { [weak self] _ in
                self?.scheduleSearch(immediate: true)
            }
            .store(in: &searchCancellables)
        self.library.$persistsHistory
            .dropFirst()
            .sink { [weak self] _ in
                self?.scheduleSearch(immediate: true)
            }
            .store(in: &searchCancellables)
        NotificationCenter.default.publisher(for: ModaLocale.changedNotification)
            .sink { [weak self] _ in
                self?.scheduleSearch(immediate: true)
            }
            .store(in: &searchCancellables)
        scheduleSearch(immediate: true)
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
        Task.detached(priority: .utility) { ShelfFolder.cleanAbandonedFolders() }
        if automaticShelf { dropShelf.monitor.start(dropShelf) }
        observePasteStack()
        buildMainMenu()
        library.start()
        Task { @MainActor [weak self] in
            await self?.library.waitForStartupLoad()
            self?.presentOnboardingIfNeeded()
        }
        if !isUnitTesting {
            _ = makePanel()
        }
        UpdateCenter.shared.onEvent = diagnostics.updateEventHandler()
        UpdateCenter.shared.start()
        hotKeys.perform = { [weak self] action in
            guard let self else { return }
            switch action {
            case .togglePanel:
                self.togglePanel(source: .hotkey)
            case .togglePasteStack:
                self.handleTogglePasteStackHotKey()
            case .pasteNextFromStack:
                self.pasteNextFromStack()
            }
        }
        hotKeys.start()

        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(refreshSystemLocale),
                           name: NSLocale.currentLocaleDidChangeNotification, object: nil)
        center.addObserver(self, selector: #selector(updateWindowTitle),
                           name: ModaLocale.changedNotification, object: nil)
        center.addObserver(self, selector: #selector(repositionStackOverlay),
                           name: NSApplication.didChangeScreenParametersNotification, object: nil)

        if let frontmost = NSWorkspace.shared.frontmostApplication, frontmost != .current {
            lastExternalApp = frontmost
            lastExternalAppAttribution = AppAttribution(frontmost)
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(applicationDidActivate(_:)),
            name: NSWorkspace.didActivateApplicationNotification, object: nil
        )
    }

    @objc private func applicationDidActivate(_ notification: Notification) {
        guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
        updateStackCommandV()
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
        dropShelf.monitor.stop()
        dropShelf.reset()
        pasteStack.reset()
        dismissQuickLook()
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
        // 菜单只在右键时生成。图标被 modaBar 隐藏或使用旁白时收不到右键，通过这个操作直接打开。
        // 辅助功能读取的是按钮的 cell，设在按钮上无效。名称由 modaBar 识别，改动时两边同步。
        item.button?.cell?.setAccessibilityCustomActions([
            NSAccessibilityCustomAction(name: tr("显示菜单", "Show menu")) { [weak self] in
                MainActor.assumeIsolated { self?.showStatusMenu() }
                return true
            },
        ])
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
        add(tr("打开暂存架", "Open Drop Shelf"), "tray.full", #selector(showDropShelf))
        menu.addItem(.separator())

        if pasteStack.isActive || !pasteStack.isEmpty {
            if !pasteStack.isEmpty {
                add(tr("从粘贴栈粘贴下一项（剩余 \(pasteStack.count)）", "Paste next from stack (\(pasteStack.count) left)"),
                    "square.stack.3d.up", #selector(pasteNextFromStackAction))
                add(tr("跳过下一项", "Skip next in stack"), "forward.end", #selector(skipNextInStackAction))
                add(tr("清空粘贴栈", "Clear Paste Stack"), "trash", #selector(clearPasteStackAction))
            }
            add(tr("退出粘贴栈", "Cancel Paste Stack"), "xmark.circle", #selector(cancelPasteStackAction))
        } else {
            add(tr("开启粘贴栈", "Start Paste Stack"), "square.stack.3d.up", #selector(startPasteStackAction))
        }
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
            showStatusMenu()
        } else {
            togglePanel(source: .menuBar)
        }
    }

    private func showStatusMenu() {
        guard let button = status?.button else { return }
        closePanel()
        let point = CGPoint(x: button.bounds.midX, y: button.bounds.minY - 4)
        makeStatusMenu().popUp(positioning: nil, at: point, in: button)
    }

    @objc private func showPanelFromMenu() {
        showPanel(source: .menuBar)
    }

    @objc func showDropShelf() { dropShelf.show() }

    func showShelfMessage(_ message: String, warning: Bool = false) {
        if warning { showWarningToast(message) }
        else { showBriefToast("doc.on.clipboard", message, tone: .info) }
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
        quickLookItemID = nil
        dragSelection.removeAll()
        scheduleSearch(immediate: true)
        selectedID = currentMatches().first?.id ?? library.items.first?.id
        panelShownTick &+= 1
        position(panel, source: source)
        panel.presentPanel()
        updateStackCommandV()
        repositionStackOverlay()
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
        dismissQuickLook()
        panel?.dismiss()
    }

    func currentMatches() -> [PasteItem] {
        displayedMatches.map(\.item)
    }

    func waitForPendingSearch() async {
        while let task = searchTask {
            let generation = searchGeneration
            await task.value
            if generation == searchGeneration {
                return
            }
        }
    }

    private func scheduleSearch(immediate: Bool) {
        searchGeneration &+= 1
        let generation = searchGeneration
        searchTask?.cancel()
        let query = self.query
        let filter = self.filter
        let debounce = searchDebounceNanoseconds
        searchTask = Task { @MainActor [weak self] in
            guard let self else { return }
            if !immediate {
                try? await Task.sleep(nanoseconds: debounce)
                guard !Task.isCancelled, generation == self.searchGeneration else { return }
            }
            let matches = await self.library.searchMatchesOffMain(query: query, filter: filter)
            guard !Task.isCancelled, generation == self.searchGeneration else { return }
            self.applySearchResults(matches, query: query, filter: filter)
        }
    }

    private func applySearchResults(_ matches: [PasteSearchMatch], query: String, filter: PasteFilter) {
        displayedMatches = matches
        let results = matches.map(\.item)
        let queryOrFilterChanged = query != appliedSearchQuery || filter != appliedSearchFilter
        appliedSearchQuery = query
        appliedSearchFilter = filter
        if queryOrFilterChanged {
            dragSelection.removeAll()
            selectedID = results.first?.id
            pendingRevealFallback = nil
            searchScrollTick &+= 1
        } else if let fallback = pendingRevealFallback {
            pendingRevealFallback = nil
            if !results.contains(where: { $0.id == selectedID }) {
                selectedID = results.isEmpty ? nil : results[min(fallback, results.count - 1)].id
            }
            lastKeyboardNavigationTick &+= 1
        } else {
            syncSelection(in: results)
        }
        syncQuickLookState()
        if !dragSelection.isEmpty { dragSelection.formIntersection(results.map(\.id)) }
    }

    func historySelection(for item: PasteItem) -> [PasteItem] {
        guard dragSelection.contains(item.id) else { return [item] }
        return currentMatches().filter { dragSelection.contains($0.id) }
    }

    func clickHistory(_ item: PasteItem, modifiers: NSEvent.ModifierFlags) {
        let results = currentMatches()
        if modifiers.contains(.shift), let start = selectedIndex(in: results),
           let end = results.firstIndex(where: { $0.id == item.id }) {
            dragSelection = Set(results[min(start, end)...max(start, end)].map(\.id))
        } else if modifiers.contains(.command) {
            dragSelection.formSymmetricDifference([item.id])
            selectedID = results.first { dragSelection.contains($0.id) }?.id ?? item.id
        } else {
            paste(item)
        }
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
        syncQuickLookState()
        if let selectedID, results.contains(where: { $0.id == selectedID }) {
            return
        }
        selectedID = results.first?.id
    }

    func syncQuickLookState() {
        guard let quickLookItemID else { return }
        if !library.items.contains(where: { $0.id == quickLookItemID }) {
            self.quickLookItemID = nil
        }
    }

    private func activeActionItem(in results: [PasteItem]) -> PasteItem? {
        if let quickLookItemID {
            if let match = library.items.first(where: { $0.id == quickLookItemID }) {
                return match
            }
            dismissQuickLook()
        }
        return selectedItem(in: results)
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
            isSearching: panel?.isSearching ?? false,
            isRepeat: event.isARepeat
        ) || beginSearchIfTyping(event)
    }

    /// 只切换焦点，按键本身仍交给输入框处理。
    private func beginSearchIfTyping(_ event: NSEvent) -> Bool {
        if !isQuickLookPresented, PasteKeyCommandResolver.startsSearch(
            keyCode: event.keyCode,
            characters: event.charactersIgnoringModifiers,
            modifiers: event.modifierFlags,
            hasQuery: !query.isEmpty
        ) {
            panel?.beginSearch()
        }
        return false
    }

    @discardableResult
    func handleKeyCommand(
        keyCode: UInt16,
        modifiers: NSEvent.ModifierFlags,
        hasMarkedText: Bool,
        searchFieldHasTextSelection: Bool = false,
        isSearching: Bool = false,
        isRepeat: Bool = false
    ) -> Bool {
        syncQuickLookState()
        let results = currentMatches()
        let currentIndex = selectedIndex(in: results)
        guard let action = PasteKeyCommandResolver.resolve(
            keyCode: keyCode,
            modifiers: modifiers,
            hasMarkedText: hasMarkedText,
            hasQuery: !query.isEmpty,
            itemCount: results.count,
            selectedIndex: currentIndex,
            searchFieldHasTextSelection: searchFieldHasTextSelection,
            isQuickLookPresented: isQuickLookPresented,
            isSearching: isSearching,
            isShelf: usesShelf,
            togglePasteStackCombo: hotKeys.bindings[.togglePasteStack],
            pasteNextFromStackCombo: hotKeys.bindings[.pasteNextFromStack]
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
            dragSelection.removeAll()
            selectedID = results[nextIndex].id
            panel?.endSearch()
            if isQuickLookPresented {
                quickLookItemID = results[nextIndex].id
            }
            lastKeyboardNavigationTick &+= 1
        case .pasteSelected(let plainTextOnly):
            guard let item = activeActionItem(in: results) else { return false }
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
        case .toggleQuickLook:
            guard let item = selectedItem(in: results) else { return false }
            toggleQuickLook(for: item)
        case .dismissQuickLook:
            dismissQuickLook()
        case .transformSelected(let transform):
            guard let item = activeActionItem(in: results) else { return false }
            dismissQuickLook()
            pasteTransformed(item, transform: transform)
        case .enqueuePasteStackSelected:
            guard let item = activeActionItem(in: results) else { return false }
            enqueueToPasteStack(item)
        case .pasteNextFromStack:
            pasteNextFromStack()
        case .cycleFilter(let forward):
            filter = filter.cycled(forward: forward)
        case .clearQuery:
            clearSearch()
        case .closePanel:
            closePanel()
        case .openSettings:
            showSettings()
        }
        return true
    }

    func clearSearch() {
        query = ""
        panel?.endSearch()
    }

    func togglePin(_ item: PasteItem) {
        let index = currentMatches().firstIndex { $0.id == item.id }
        pendingRevealFallback = index
        library.togglePin(item)
        selectedID = item.id
        lastKeyboardNavigationTick &+= 1
    }

    /// 删除无法撤销，置顶记录需要先取消置顶。
    func delete(_ item: PasteItem) {
        guard !item.isPinned else {
            showWarningToast(tr("已置顶，请先取消置顶再删除", "Unpin this item before deleting it."))
            return
        }
        let index = currentMatches().firstIndex { $0.id == item.id }
        if quickLookItemID == item.id {
            dismissQuickLook()
        }
        pendingRevealFallback = index
        library.remove(item)
    }

    func toggleQuickLook(for item: PasteItem) {
        if quickLookItemID == item.id {
            dismissQuickLook()
        } else {
            selectedID = item.id
            quickLookItemID = item.id
        }
    }

    func dismissQuickLook() {
        guard quickLookItemID != nil else { return }
        quickLookItemID = nil
    }

    func handleSystemSuspend() {
        pasteStack.reset()
        dropShelf.reset()
        dismissQuickLook()
    }

    func handleCapturedItemForPasteStack(_ item: PasteItem) {
        guard pasteStack.isActive else { return }
        let resolved = library.itemWithFullText(item)
        guard PasteStack.allowsEnqueue(
            resolved,
            filterSensitiveContent: library.filterSensitiveContent,
            ignoreSecrets: library.ignoreSecrets,
            customIgnoredBundleIDs: Set(library.ignoredBundleIDs)
        ) else { return }
        pasteStack.enqueueCapturedIfActive(resolved.summarized(), filterSensitiveContent: library.filterSensitiveContent,
                                           ignoreSecrets: false, customIgnoredBundleIDs: Set(library.ignoredBundleIDs))
    }

    func handleTogglePasteStackHotKey() {
        if panel?.isVisible == true, let item = selectedItem(in: currentMatches()) {
            enqueueToPasteStack(library.itemWithFullText(item)); return
        }
        if pasteStack.isActive {
            pasteStack.cancel()
            showBriefToast("xmark.circle", tr("已关闭并清空粘贴栈", "Paste Stack cleared"), tone: .info)
        } else {
            pasteStack.activate()
        }
    }

    func enqueueToPasteStack(_ item: PasteItem) {
        let resolved = library.itemWithFullText(item)
        guard PasteStack.allowsEnqueue(
            resolved,
            filterSensitiveContent: library.filterSensitiveContent,
            ignoreSecrets: library.ignoreSecrets,
            customIgnoredBundleIDs: Set(library.ignoredBundleIDs)
        ), pasteStack.enqueue(resolved.summarized(), filterSensitiveContent: library.filterSensitiveContent,
                              ignoreSecrets: false, customIgnoredBundleIDs: Set(library.ignoredBundleIDs)) else {
            showWarningToast(tr("隐私或敏感内容无法加入粘贴栈", "Sensitive or excluded items cannot be added to Paste Stack"))
            return
        }
    }

    private func resolveLivePasteTarget() -> (pid: pid_t?, activate: () -> Bool) {
        if panel?.isVisible == true {
            return (targetApp?.processIdentifier, { [weak targetApp] in targetApp?.activate(options: []) ?? false })
        }
        if let livePasteTargetProvider {
            if let live = livePasteTargetProvider() {
                return (live.pid, live.activate)
            }
            return (nil, { false })
        }
        let resolved = Self.pasteTarget(
            frontmost: NSWorkspace.shared.frontmostApplication,
            current: .current,
            lastExternal: lastExternalApp,
            ownWindowVisible: hasVisibleWindow
        )
        return (resolved?.processIdentifier, { resolved?.activate(options: []) ?? false })
    }

    func pasteNextFromStack() {
        let target = resolveLivePasteTarget()
        executePasteNextFromStack(targetPID: target.pid, activateTarget: target.activate)
    }

    func updateStackCommandV() {
        guard pasteStack.isActive, !pasteStack.isEmpty, panel?.isVisible != true,
              let pid = frontmostPIDProvider(), pid != ProcessInfo.processInfo.processIdentifier,
              postEventPreflight() else {
            stackCommandV.stop()
            return
        }
        stackCommandV.update(target: pid) { [weak self] target in
            await self?.pasteStackItemIntoFrontmostApp(target) ?? false
        }
    }

    private func pasteStackItemIntoFrontmostApp(_ target: pid_t) async -> Bool {
        guard let entry = pasteStack.nextEntry else { return false }
        let payload = entry.shelf == nil ? await library.loadPastePayload(for: entry.item) : nil
        guard !Task.isCancelled, pasteStack.nextEntry?.id == entry.id else { return false }
        // 加载图片或文件期间可能已经切换应用。保留队首，等用户再次按键。
        guard frontmostPIDProvider() == target, postEventPreflight() else {
            updateStackCommandV()
            return false
        }
        let read = pasteStack.count > 1 ? StackPasteRead() : nil
        let copied: Bool
        if let shelf = entry.shelf {
            copied = library.copyShelf([shelf], stackRead: read)
        } else if let payload {
            copied = library.commitCopy(entry.item, payload: payload, stackRead: read)
        } else { return false }
        guard copied else {
            showCopyFailedToast()
            return false
        }
        guard performAutoPasteCommand(kind: entry.item.kind, targetPID: target) else {
            stackCommandV.stop()
            return false
        }
        pasteStack.dequeueNext()
        await read?.waitForRead()
        return true
    }

    func executePasteNextFromStack(targetPID: pid_t?, activateTarget: @escaping () -> Bool) {
        if let shelf = pasteStack.nextEntry?.shelf {
            pendingPasteTask?.cancel()
            _ = beginPasteRequest()
            guard library.copyShelf([shelf]) else { showCopyFailedToast(); return }
            pasteStack.dequeueNext()
            closePanel()
            deliverPreparedClipboard(kind: shelf.item.kind, targetPID: targetPID, activateTarget: activateTarget)
            return
        }
        guard let item = pasteStack.dequeueNext() else {
            showBriefToast("square.stack.3d.up", tr("粘贴栈为空", "Paste Stack is empty"), tone: .info); return
        }
        startPaste(item, targetPID: targetPID, activateTarget: activateTarget)
    }

    func pasteTransformed(_ item: PasteItem, transform: ClipboardTransformKind) {
        executeTransformedPaste(item, transform: transform, targetPID: targetApp?.processIdentifier, activateTarget: { [weak targetApp] in targetApp?.activate(options: []) ?? false })
    }

    func executeTransformedPaste(_ item: PasteItem, transform: ClipboardTransformKind, targetPID: pid_t?, activateTarget: @escaping () -> Bool) {
        let resolved = library.itemWithFullText(item)
        switch ClipboardTransforms.apply(transform, to: resolved) {
        case .failure(.invalidJSON):
            showWarningToast(tr("不是有效的 JSON，未修改剪贴板", "Invalid JSON — clipboard unchanged"))
        case .failure(.unsupportedItemKind):
            showWarningToast(tr("当前记录类型不支持此转换", "This transform is only available for text items."))
        case .success(let outcome):
            guard library.writeRawString(outcome.text) else { showCopyFailedToast(); return }
            closePanel()
            let msg: String = switch transform {
            case .formatJSON: tr("已格式化 JSON 并复制 · 按 ⌘V 粘贴", "Formatted JSON copied · Press ⌘V to paste")
            case .stripANSI: tr("已去除 ANSI 转义并复制 · 按 ⌘V 粘贴", "Stripped ANSI copied · Press ⌘V to paste")
            case .redactSecrets:
                outcome.detailCount > 0
                    ? tr("已脱敏 \(outcome.detailCount) 处敏感内容并复制 · 按 ⌘V 粘贴", "Redacted \(outcome.detailCount) secret(s) & copied · Press ⌘V to paste")
                    : tr("未检测到敏感内容，已复制 · 按 ⌘V 粘贴", "No secrets found; copied · Press ⌘V to paste")
            }
            deliverPreparedClipboard(kind: .text, targetPID: targetPID, activateTarget: activateTarget, manualToastMessage: msg)
        }
    }

    private func showBriefToast(_ symbol: String, _ message: String, tone: ModaBannerTone, duration: TimeInterval = 1.2) {
        toastPresenter(ToastNotificationPayload(symbol: symbol, message: message, tone: tone, actionTitle: nil, duration: duration), nil)
    }

    func observePasteStack() {
        pasteStack.onStatusChange = { [weak self] in
            guard let self else { return }
            self.updateStackCommandV()
            self.updateStatusItemStackBadge(count: self.pasteStack.count, isActive: self.pasteStack.isActive)
            guard self.pasteStack.isActive else {
                self.stackOverlay?.dismiss()
                self.stackOverlay = nil
                return
            }
            if self.stackOverlay == nil {
                self.stackOverlay = PasteStackOverlay.makePanel(
                    stack: self.pasteStack, hotKeys: self.hotKeys, commandV: self.stackCommandV
                )
            }
            self.repositionStackOverlay()
        }
    }

    @objc private func repositionStackOverlay() {
        guard let overlay = stackOverlay else { return }
        let currentScreen = overlay.isVisible ? overlay.screen : nil
        guard let screen = currentScreen ?? ModaFloatingPanel.activeScreen() else { return }
        let frame = stackOverlayPlacement.frame(
            in: screen.visibleFrame,
            size: PasteStackOverlay.size(count: pasteStack.count),
            avoiding: panel?.isVisible == true ? panel?.frame : nil
        )
        if overlay.frame != frame { overlay.setFrame(frame, display: true) }
        if !overlay.isVisible { overlay.show(makeKey: false) }
    }

    private func updateStatusItemStackBadge(count: Int, isActive: Bool) {
        guard let item = status, let button = item.button else { return }
        if count > 0 {
            item.length = NSStatusItem.variableLength
            button.title = " \(count)"
            button.imagePosition = .imageLeading
            button.toolTip = tr("modaPaste · 粘贴栈 \(count) 项", "modaPaste · Paste Stack (\(count))")
        } else {
            item.length = NSStatusItem.squareLength
            button.title = ""
            button.imagePosition = .imageOnly
            button.toolTip = isActive
                ? tr("modaPaste · 粘贴栈等待中", "modaPaste · Paste Stack active")
                : "modaPaste"
        }
    }

    @objc private func startPasteStackAction() { pasteStack.activate() }
    @objc private func cancelPasteStackAction() { pasteStack.cancel() }
    @objc private func clearPasteStackAction() { pasteStack.clear() }
    @objc private func skipNextInStackAction() { _ = pasteStack.skipNext() }
    @objc private func pasteNextFromStackAction() { pasteNextFromStack() }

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
        startCopyOnly(item, plainTextOnly: plainTextOnly)
    }

    func copyOnlyAsync(_ item: PasteItem, plainTextOnly: Bool = false) async {
        let generation = beginPasteRequest()
        let payload = await library.loadPastePayload(for: item, plainTextOnly: plainTextOnly)
        guard !Task.isCancelled, generation == pasteGeneration else { return }
        let copied = library.commitCopy(item, plainTextOnly: plainTextOnly, payload: payload)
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

    private func startCopyOnly(_ item: PasteItem, plainTextOnly: Bool) {
        pendingPasteTask?.cancel()
        pendingPasteTask = Task { @MainActor [weak self] in
            await self?.copyOnlyAsync(item, plainTextOnly: plainTextOnly)
        }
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
        startPaste(item, plainTextOnly: plainTextOnly, targetPID: pid, activateTarget: activate)
    }

    func executePaste(
        _ item: PasteItem,
        plainTextOnly: Bool = false,
        targetPID: pid_t?,
        activateTarget: @escaping () -> Bool
    ) async {
        let generation = beginPasteRequest()
        let payload = await library.loadPastePayload(for: item, plainTextOnly: plainTextOnly)
        guard !Task.isCancelled, generation == pasteGeneration else { return }
        let copied = library.commitCopy(item, plainTextOnly: plainTextOnly, payload: payload)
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
        deliverPreparedClipboard(kind: item.kind, targetPID: targetPID, activateTarget: activateTarget)
    }

    func waitForPendingPaste() async {
        await stackCommandV.waitForPendingPaste()
        await pendingPasteTask?.value
        await pendingAutoPasteTask?.value
    }

    private func startPaste(
        _ item: PasteItem,
        plainTextOnly: Bool = false,
        targetPID: pid_t?,
        activateTarget: @escaping () -> Bool
    ) {
        pendingPasteTask?.cancel()
        pendingPasteTask = Task { @MainActor [weak self] in
            await self?.executePaste(
                item,
                plainTextOnly: plainTextOnly,
                targetPID: targetPID,
                activateTarget: activateTarget
            )
        }
    }

    private func beginPasteRequest() -> UInt64 {
        pasteGeneration &+= 1
        pendingAutoPasteTask?.cancel()
        return pasteGeneration
    }

    private func deliverPreparedClipboard(
        kind: ClipboardKind,
        targetPID: pid_t?,
        activateTarget: @escaping () -> Bool,
        manualToastMessage: String? = nil
    ) {
        guard let targetPID else {
            toastPresenter(ToastNotificationPayload(symbol: "doc.on.clipboard", message: manualToastMessage ?? tr("已复制到剪贴板 · 按 ⌘V 粘贴", "Copied to clipboard · Press ⌘V to paste"), tone: .info, actionTitle: nil, duration: manualToastMessage == nil ? 1.4 : 1.6), nil)
            return
        }
        refreshPasteAccess()
        guard pasteAccess else {
            diagnostics.warning(
                category: "paste",
                event: "auto_paste_permission_denied",
                fields: ["kind": kind.rawValue]
            )
            toastPresenter(
                ToastNotificationPayload(
                    symbol: "doc.on.clipboard",
                    message: manualToastMessage ?? tr("已复制到剪贴板 · 按 ⌘V 粘贴", "Copied to clipboard · Press ⌘V to paste"),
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
                fields: ["kind": kind.rawValue]
            )
            if let manualToastMessage {
                showBriefToast("doc.on.clipboard", manualToastMessage, tone: .info, duration: 1.6)
            } else {
                showCopiedManualPasteToast()
            }
            return
        }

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
                if let manualToastMessage {
                    self.showBriefToast("doc.on.clipboard", manualToastMessage, tone: .info, duration: 1.6)
                } else {
                    self.showCopiedManualPasteToast()
                }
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
                if let manualToastMessage {
                    self.showBriefToast("doc.on.clipboard", manualToastMessage, tone: .info, duration: 1.6)
                } else {
                    self.showCopiedManualPasteToast()
                }
                return
            }
            self.performAutoPasteCommand(kind: kind, targetPID: targetPID, manualToastMessage: manualToastMessage)
        }
    }

    @discardableResult
    func performAutoPasteCommand(kind: ClipboardKind, targetPID: pid_t? = nil, manualToastMessage: String? = nil) -> Bool {
        // 栈快捷键注册期间，所有自动粘贴都直送已确认的目标，避免再次触发全局 ⌘V。
        let destination = stackCommandV.targetPID == nil ? nil : targetPID
        if let failureReason = pasteCommandSender(destination) {
            diagnostics.error(
                category: "paste",
                event: "auto_paste_failed",
                fields: [
                    "kind": kind.rawValue,
                    "reason": failureReason,
                ]
            )
            if let manualToastMessage {
                showBriefToast("doc.on.clipboard", manualToastMessage, tone: .info, duration: 1.6)
            } else {
                showCopiedManualPasteToast()
            }
            return false
        }
        return true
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
            PastePanelView(controller: self, library: library, pasteStack: pasteStack, hotKeys: hotKeys)
                .appLocale()
                .modaAppearance()
        }
        panel.keyEventHandler = { [weak self] event in
            self?.handleKeyEvent(event) ?? false
        }
        panel.onDismiss = { [weak self] in
            self?.dismissQuickLook()
            self?.updateStackCommandV()
            self?.repositionStackOverlay()
        }
        self.panel = panel
        return panel
    }

    /// 预览使用独立窗口，底部面板高度有限，放在面板内看不清大图。
    private func updateQuickLookPanel() {
        guard quickLookItemID != nil else {
            if let panel, panel.isVisible { panel.makeKey() }
            panel?.isPreviewing = false
            quickLookPanel?.dismiss()
            return
        }
        guard let panel, panel.isVisible,
              let screen = ModaFloatingPanel.activeScreen(for: CGPoint(x: panel.frame.midX, y: panel.frame.midY))
        else { return }
        let preview = quickLookPanel ?? makeQuickLookPanel()
        quickLookPanel = preview
        preview.setFrame(
            PanelPlacementCalculator.quickLookFrame(
                visibleFrame: screen.visibleFrame,
                shelf: usesShelf ? panel.frame : nil
            ),
            display: true
        )
        panel.isPreviewing = true
        preview.presentPanel()
    }

    private func makeQuickLookPanel() -> PastePanel {
        let preview = PastePanel(contentSize: PanelPlacementCalculator.quickLookMaxSize) {
            PastePanelQuickLookHost(controller: self, library: library)
                .appLocale()
                .modaAppearance()
        }
        preview.keyEventHandler = { [weak self] event in
            self?.handleKeyEvent(event) ?? false
        }
        // 点回面板只收起预览；切到其他应用时连同面板一起收起。
        preview.onDismiss = { [weak self] in
            guard let self, self.quickLookItemID != nil else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if self.panel?.isKeyWindow == true {
                    self.dismissQuickLook()
                } else {
                    self.closePanel()
                }
            }
        }
        return preview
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

    nonisolated private static func sendPasteCommand(to targetPID: pid_t?) -> String? {
        guard let source = CGEventSource(stateID: .hidSystemState) else {
            return "event_source_unavailable"
        }
        guard let keyDown = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: false) else {
            return "key_event_creation_failed"
        }
        keyDown.flags = .maskCommand
        keyUp.flags = .maskCommand
        if let targetPID {
            keyDown.postToPid(targetPID)
            keyUp.postToPid(targetPID)
        } else {
            keyDown.post(tap: .cghidEventTap)
            keyUp.post(tap: .cghidEventTap)
        }
        return nil
    }
}
