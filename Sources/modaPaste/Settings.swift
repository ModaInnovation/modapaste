import AppKit
import ModaAppCore
import ModaDesign
import ModaDiagnostics
import ModaHotKey
import ModaPermissions
import ModaUpdate
import SwiftUI

enum SettingsPage: String, CaseIterable, Hashable {
    case clipboard
    case general
    case updates

    var title: String {
        switch self {
        case .clipboard: tr("剪贴板", "Clipboard")
        case .general: tr("通用")
        case .updates: tr("更新")
        }
    }

    var symbol: String {
        switch self {
        case .clipboard: "clipboard"
        case .general: "gearshape"
        case .updates: "arrow.triangle.2.circlepath"
        }
    }

    var group: ModaSettingsNavGroup {
        switch self {
        case .clipboard: .primary
        case .general, .updates: .system
        }
    }
}

struct SettingsView: View {
    @ObservedObject var controller: PasteController
    @ObservedObject private var updates = UpdateCenter.shared

    private var navItems: [ModaSettingsNavItem<SettingsPage>] {
        SettingsPage.allCases.map { page in
            ModaSettingsNavItem(
                id: page,
                title: page.title,
                symbol: page.symbol,
                group: page.group,
                hasBadge: page == .updates && updates.availableVersion != nil
            )
        }
    }

    var body: some View {
        ModaSettingsContainer(
            productSuffix: "Paste",
            appIcon: PasteAssets.appIcon,
            items: navItems,
            selection: $controller.settingsPage,
            pageTitle: controller.settingsPage.title
        ) {
            switch controller.settingsPage {
            case .clipboard:
                ClipboardPreferences(
                    controller: controller,
                    library: controller.library,
                    hotKeys: controller.hotKeys
                )
            case .general:
                GeneralPreferences(controller: controller, loginItem: controller.loginItem)
            case .updates:
                ModaUpdateView(
                    productSuffix: "Paste",
                    appIcon: PasteAssets.appIcon,
                    repositoryURL: URL(string: "https://github.com/ModaInnovation/modapaste")!,
                    releasesURL: URL(string: "https://github.com/ModaInnovation/modapaste/releases")!
                )
            }
        }
    }
}

private struct ClipboardPreferences: View {
    @ObservedObject var controller: PasteController
    @ObservedObject var library: ClipboardLibrary
    @ObservedObject var hotKeys: HotKeyCenter<PasteHotKeyAction>
    @ViewState private var confirmClear = false
    @ViewState private var pendingCapacity: Int?
    @ViewState private var showProtectedApps = false

    var body: some View {
        ModaSettingsSection(tr("快捷键", "Shortcuts")) {
            ModaHotKeyRow(
                action: .togglePanel,
                symbol: "keyboard",
                detail: tr("全局呼出剪贴板历史，输入关键词查找，按回车粘贴。",
                           "Open from anywhere, type to search, Return to paste."),
                center: hotKeys,
                allowClear: true,
                showsInlineError: true
            )
            ModaSettingsDivider()
            ModaHotKeyRow(
                action: .togglePasteStack,
                symbol: "square.stack.3d.up",
                detail: tr("开启粘贴栈自动入队；面板打开时将选中项加入队列。",
                           "Toggle Paste Stack queuing; adds selected item when panel is open."),
                center: hotKeys,
                allowClear: true,
                showsInlineError: true
            )
            ModaSettingsDivider()
            ModaHotKeyRow(
                action: .pasteNextFromStack,
                symbol: "arrow.down.doc",
                detail: tr("开启自动粘贴后，栈内有内容时也可在其他应用按 ⌘V 逐项粘贴。",
                           "With auto-paste enabled, press ⌘V in other apps to paste queued items one by one."),
                center: hotKeys,
                allowClear: true,
                showsInlineError: true
            )
            if PasteHotKeyAction.allCases.contains(where: { hotKeys.bindings[$0] != $0.defaultCombo }) {
                ModaSettingsDivider()
                ModaSettingRow(
                    tr("恢复默认快捷键", "Reset default shortcuts"),
                    "arrow.counterclockwise",
                    detail: tr("恢复为 \(PasteHotKeyAction.defaultTogglePanelCombo.display)、\(PasteHotKeyAction.defaultTogglePasteStackCombo.display) 与 \(PasteHotKeyAction.defaultPasteNextFromStackCombo.display)。",
                               "Restore \(PasteHotKeyAction.defaultTogglePanelCombo.display), \(PasteHotKeyAction.defaultTogglePasteStackCombo.display), and \(PasteHotKeyAction.defaultPasteNextFromStackCombo.display).")
                ) {
                    Button(tr("恢复默认", "Reset")) {
                        _ = hotKeys.reset()
                    }
                    .buttonStyle(ActionStyle())
                }
            }
        }

        ModaSettingsSection(tr("暂存架", "Drop Shelf")) {
            ModaSettingRow(
                tr("拖动时自动显示", "Show automatically while dragging"), "tray.full",
                detail: tr("拖着内容摇动鼠标或靠近屏幕边缘。也可从菜单栏打开暂存架。",
                           "Shake the pointer or approach a screen edge while dragging. You can also open the shelf from the menu bar.")
            ) {
                Toggle(tr("拖动时自动显示", "Show automatically while dragging"), isOn: $controller.automaticShelf)
                    .labelsHidden()
            }
        }

        ModaSettingsSection(tr("剪贴板行为", "Clipboard Behavior")) {
            ModaSettingRow(
                tr("面板位置", "Panel placement"),
                "macwindow.on.rectangle",
                detail: controller.usesShelf
                    ? tr("以卡片横排显示，快捷键和菜单栏图标都在底部打开。",
                         "Shows items as a row of cards, from both the shortcut and the menu bar icon.")
                    : tr("仅用于快捷键；点菜单栏图标时始终在图标下方。",
                         "Applies to the shortcut. The menu bar icon always opens it below itself.")
            ) {
                ModaMenuPicker(tr("面板位置", "Panel placement"), selection: $controller.panelPlacement, options: Array(PanelPlacementPreference.allCases)) { $0.title }
            }
            ModaSettingsDivider()
            ModaSettingRow(tr("粘贴栈浮窗位置", "Paste Stack position"), "square.stack.3d.up") {
                ModaMenuPicker(
                    tr("粘贴栈浮窗位置", "Paste Stack position"),
                    selection: $controller.stackOverlayPlacement,
                    options: PasteStackOverlayPlacement.allCases
                ) { $0.title }
            }
            ModaSettingsDivider()
            if !controller.usesShelf {
                ModaSettingRow(
                    tr("显示预览栏", "Show preview pane"),
                    "sidebar.right",
                    detail: tr("在面板右侧实时预览选中项的完整内容与详情。",
                               "Shows the full content of the selected item on the right.")
                ) {
                    Toggle(tr("显示预览栏", "Show preview pane"), isOn: $controller.showPreview)
                        .labelsHidden()
                }
                ModaSettingsDivider()
            }
            ModaPermissionRow(
                tr("自动粘贴到原应用", "Auto-paste into the previous app"),
                kind: .postEvent,
                monitor: controller.permissionMonitor,
                symbol: "doc.on.clipboard",
                detail: controller.pasteAccess
                    ? nil
                    : PostEventAccess.guidance(appName: "modaPaste"),
                actionTitle: tr("前往授权", "Grant Access"),
                prominentAction: true,
                onAction: { _ = controller.requestPasteAccess() }
            )
            ModaSettingsDivider()
            let pauseDetail: String? = library.remainingPauseMinutes().map {
                tr("定时暂停中，将在约 \($0) 分钟后自动恢复。",
                   "Paused temporarily; auto-resumes in about \($0) min.")
            }
            ModaSettingRow(tr("暂停记录", "Pause recording"), "pause.circle", detail: pauseDetail) {
                Toggle(tr("暂停记录", "Pause recording"), isOn: $library.isPaused)
                    .labelsHidden()
            }
        }
        .onAppear { controller.refreshPasteAccess() }

        ModaSettingsSection(tr("隐私与忽略应用", "Privacy & Ignored Apps")) {
            ModaSettingRow(
                tr("过滤密码管理器与隐藏内容", "Filter password managers and concealed content"),
                "hand.raised",
                detail: tr("自动跳过密码管理器及系统标记为隐藏、临时的剪贴板内容。",
                           "Skips password managers and concealed or transient items.")
            ) {
                Toggle(
                    tr("过滤密码管理器与隐藏内容", "Filter password managers and concealed content"),
                    isOn: $library.filterSensitiveContent
                )
                .labelsHidden()
            }
            ModaSettingsDivider()
            ModaSettingRow(
                tr("忽略 API 密钥与私密凭证", "Ignore API keys and private credentials"),
                "key.slash",
                detail: tr("自动跳过 PEM 私钥、主流 API 密钥与 JWT 令牌。",
                           "Skips PEM private keys, common API keys, and JWT tokens.")
            ) {
                Toggle(
                    tr("忽略 API 密钥与私密凭证", "Ignore API keys and private credentials"),
                    isOn: $library.ignoreSecrets
                )
                .labelsHidden()
            }
            ModaSettingsDivider()
            ModaSettingRow(
                tr("默认保护的隐私应用", "Protected privacy apps"),
                "lock.shield",
                detail: library.filterSensitiveContent
                    ? tr("默认拦截 \(PrivacyPolicy.defaultProtectedApps.count) 款常见密码管理器与钥匙串应用。",
                         "\(PrivacyPolicy.defaultProtectedApps.count) password managers and keychain apps are blocked by default.")
                    : tr("过滤已关闭，当前不会拦截这些应用。",
                         "Filtering is off, so these apps are not blocked.")
            ) {
                Button(showProtectedApps ? tr("收起", "Hide") : tr("查看", "View")) {
                    showProtectedApps.toggle()
                }
                .buttonStyle(ActionStyle(size: .small))
            }
            if showProtectedApps {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(PrivacyPolicy.defaultProtectedApps) { app in
                        HStack(spacing: 8) {
                            Text(verbatim: app.displayName)
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(ModaTheme.textPrimary)
                            Spacer(minLength: 8)
                            Text(verbatim: app.bundleID)
                                .font(.system(size: 11.5, design: .monospaced))
                                .foregroundStyle(ModaTheme.textTertiary)
                                .lineLimit(1)
                        }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(ModaTheme.surfaceWell, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(ModaTheme.separator, lineWidth: 0.5)
                )
                .padding(.leading, ModaSettingsLayout.iconLeadingInset)
                .padding(.bottom, 12)
            }
            ModaSettingsDivider()
            ModaSettingRow(
                tr("自定义忽略应用", "Custom ignored apps"),
                "nosign",
                detail: library.ignoredBundleIDs.isEmpty
                    ? tr("添加后，来自这些应用的复制内容不会被记录。",
                         "Copies from added apps will not be recorded.")
                    : nil
            ) {
                Button(tr("添加应用…", "Add App…")) {
                    chooseIgnoredApp()
                }
                .buttonStyle(ActionStyle(size: .small))
            }
            if !library.ignoredBundleIDs.isEmpty {
                VStack(spacing: 0) {
                    ForEach(Array(library.ignoredBundleIDs.enumerated()), id: \.element) { index, bundleID in
                        if index > 0 {
                            ModaSettingsDivider()
                        }
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: PrivacyPolicy.displayName(forBundleID: bundleID))
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundStyle(ModaTheme.textPrimary)
                                Text(verbatim: bundleID)
                                    .font(.system(size: 11.5, design: .monospaced))
                                    .foregroundStyle(ModaTheme.textTertiary)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 8)
                            IconAction(
                                title: tr("移除忽略应用", "Remove ignored app"),
                                symbol: "minus.circle"
                            ) {
                                library.removeIgnoredBundleID(bundleID)
                            }
                        }
                        .padding(.leading, ModaSettingsLayout.iconLeadingInset)
                        .padding(.vertical, 8)
                    }
                }
                .padding(.bottom, 4)
            }
        }

        ModaSettingsSection(tr("历史与存储", "History & Storage")) {
            ModaSettingRow(
                tr("退出后保留历史记录", "Keep history between launches"),
                "internaldrive",
                detail: tr("仅保存在这台 Mac 上；关闭后，退出时会清空全部记录。",
                           "Stored on this Mac only. When off, everything is erased on quit.")
            ) {
                Toggle(tr("退出后保留历史记录", "Keep history between launches"), isOn: $library.persistsHistory)
                    .labelsHidden()
            }
            ModaSettingsDivider()
            ModaSettingRow(tr("历史记录上限", "History limit"), "clock") {
                ModaMenuPicker(tr("历史记录上限", "History limit"), selection: capacitySelection, options: [50, 100, 200, 500]) { tr("\($0) 条", "\($0) items") }
            }
            ModaSettingsDivider()
            ModaSettingRow(tr("清理未置顶的记录", "Clear unpinned items"), "trash") {
                Button(tr("清理", "Clear")) { confirmClear = true }
                    .buttonStyle(ActionStyle(destructive: true))
                    .disabled(library.items.allSatisfy(\.isPinned))
            }
        }
        .confirmationDialog(
            tr("清理未置顶的记录？", "Clear unpinned items?"),
            isPresented: $confirmClear,
            titleVisibility: .visible
        ) {
            Button(tr("清理", "Clear"), role: .destructive) { library.clearUnpinned() }
            Button(tr("取消"), role: .cancel) {}
        } message: {
            Text(tr("已置顶的记录将会保留。", "Pinned items will be kept."))
        }
        .confirmationDialog(
            tr("降低历史记录上限？", "Lower the history limit?"),
            isPresented: Binding(get: { pendingCapacity != nil }, set: { if !$0 { pendingCapacity = nil } }),
            titleVisibility: .visible,
            presenting: pendingCapacity
        ) { newCapacity in
            Button(tr("降低并删除", "Lower and Delete"), role: .destructive) { library.capacity = newCapacity }
            Button(tr("取消"), role: .cancel) {}
        } message: { newCapacity in
            let count = library.overflowCount(forCapacity: newCapacity)
            Text(tr("最早的 \(count) 条未置顶记录将被删除，无法恢复。",
                    count == 1 ? "The oldest unpinned item will be permanently deleted."
                        : "The oldest \(count) unpinned items will be permanently deleted."))
        }
    }

    private var capacitySelection: Binding<Int> {
        Binding(get: { library.capacity }, set: { newCapacity in
            if library.overflowCount(forCapacity: newCapacity) > 0 {
                pendingCapacity = newCapacity
            } else {
                library.capacity = newCapacity
            }
        })
    }

    private func chooseIgnoredApp() {
        let panel = NSOpenPanel()
        panel.title = tr("选择要忽略的应用", "Choose an app to ignore")
        panel.prompt = tr("添加", "Add")
        panel.allowedContentTypes = [.applicationBundle]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        guard panel.runModal() == .OK else { return }
        for url in panel.urls {
            if let bundleID = Bundle(url: url)?.bundleIdentifier {
                library.addIgnoredBundleID(bundleID)
            }
        }
    }
}

private struct GeneralPreferences: View {
    @ObservedObject var controller: PasteController
    @ObservedObject var loginItem: LoginItemController

    var body: some View {
        ModaSettingsSection(tr("启动")) {
            ModaLoginItemRow(controller: loginItem, symbol: "power")
        }

        ModaSettingsSection(tr("界面")) {
            ModaAppearanceRow(symbol: "circle.lefthalf.filled")
            ModaSettingsDivider()
            ModaLanguageRow(symbol: "globe")
        }

        ModaDiagnosticsSection(
            config: PasteDiagnostics.feedbackConfig,
            center: controller.diagnostics,
            extraSectionsProvider: {
                controller.diagnosticContributor().diagnosticSections()
            }
        )
        .onAppear { loginItem.refresh() }
    }
}

struct OnboardingView: View {
    @ObservedObject var controller: PasteController
    let onFinish: () -> Void
    @ViewState private var currentStep = 0

    private var steps: [ModaOnboardingStep] {
        [
            ModaOnboardingStep(
                id: "shortcut",
                title: tr("随时呼出剪贴板历史", "Open clipboard history anywhere"),
                subtitle: tr("按下全局快捷键即可弹出快速检索与预览面板，也可随时在此修改。",
                             "Press the global shortcut to summon the quick search and preview panel. You can change it now."),
                symbol: "keyboard"
            ),
            ModaOnboardingStep(
                id: "permission",
                title: tr("自动粘贴权限（可选）", "Auto-paste permission (optional)"),
                subtitle: tr("授权后按回车可直接粘贴回原应用；跳过也能正常记录并自动复制到剪贴板。",
                             "Grant access to paste directly into the previous app on Return. Skipping still records and copies to the clipboard."),
                symbol: "doc.on.clipboard"
            ),
            ModaOnboardingStep(
                id: "privacy",
                title: tr("隐私保护已默认开启", "Privacy protection is on by default"),
                subtitle: tr("所有历史记录仅保存在这台 Mac 上，敏感内容自动跳过。",
                             "All history stays on this Mac only, and sensitive items are skipped automatically."),
                symbol: "lock.shield"
            ),
        ]
    }

    var body: some View {
        ModaOnboardingFlow(
            productSuffix: "Paste",
            appIcon: PasteAssets.appIcon,
            steps: steps,
            currentStep: $currentStep,
            onSkip: onFinish,
            onComplete: onFinish
        ) { index in
            switch index {
            case 0:
                shortcutStep
            case 1:
                permissionStep
            default:
                privacyStep
            }
        }
        .frame(width: 540, height: 420)
        .onAppear {
            controller.refreshPasteAccess()
        }
        .onDisappear {
            controller.hotKeys.cancelRecording()
            controller.permissionMonitor.stopPolling()
        }
    }

    private var shortcutStep: some View {
        VStack(alignment: .leading, spacing: 12) {
            ModaSettingsCard {
                ModaHotKeyRow(
                    action: .togglePanel,
                    symbol: "keyboard",
                    detail: tr("默认使用 ⌥⌘V 呼出，支持现场录制自定义快捷键。",
                               "Defaults to ⌥⌘V. Click to record a custom shortcut right away."),
                    center: controller.hotKeys,
                    allowClear: true,
                    showsInlineError: true
                )
            }
            Text(tr("提示：打开面板后可用 ↑/↓ 选择、↩ 粘贴、⇧↩ 纯文本、⌘P 置顶、⌘1–⌘9 直达。",
                    "Tip: Inside the panel, use ↑/↓ to select, ↩ to paste, ⇧↩ for plain text, ⌘P to pin, and ⌘1–⌘9 for quick paste."))
                .font(ModaTypography.caption)
                .foregroundStyle(ModaTheme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var permissionStep: some View {
        VStack(alignment: .leading, spacing: 12) {
            ModaSettingsCard {
                ModaPermissionRow(
                    tr("自动粘贴到原应用", "Auto-paste into the previous app"),
                    kind: .postEvent,
                    monitor: controller.permissionMonitor,
                    symbol: "hand.raised",
                    detail: controller.pasteAccess
                        ? tr("已就绪，选择记录后将自动粘贴回上一个应用。",
                             "Ready. Selecting an item will paste it back into the previous app.")
                        : tr("未授权时仍可正常复制，随后按 ⌘V 粘贴。",
                             "Without permission, items are still copied so you can press ⌘V."),
                    actionTitle: tr("前往授权", "Grant Access"),
                    prominentAction: true,
                    onAction: { _ = controller.requestPasteAccess() }
                )
            }
            Text(tr("你可以现在跳过，之后随时在「设置 → 剪贴板」中开启。",
                    "You can skip this now and enable it anytime in Settings → Clipboard."))
                .font(ModaTypography.caption)
                .foregroundStyle(ModaTheme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var privacyStep: some View {
        ModaSettingsCard(paddingHorizontal: 14, paddingVertical: 12) {
            VStack(alignment: .leading, spacing: 10) {
                Label(
                    tr("自动跳过 \(PrivacyPolicy.defaultProtectedApps.count) 款常见密码管理器与钥匙串应用。",
                       "Automatically skips \(PrivacyPolicy.defaultProtectedApps.count) password managers and keychain apps."),
                    systemImage: "checkmark.shield"
                )
                .font(ModaTypography.body)
                Label(
                    tr("自动忽略系统标记为隐藏或临时的剪贴板内容。",
                       "Automatically ignores clipboard items marked concealed or transient."),
                    systemImage: "eye.slash"
                )
                .font(ModaTypography.body)
                Label(
                    tr("可在设置中随时添加自定义忽略应用或暂停记录。",
                       "Add custom ignored apps or pause recording anytime in Settings."),
                    systemImage: "slider.horizontal.3"
                )
                .font(ModaTypography.body)
            }
            .foregroundStyle(ModaTheme.textPrimary)
        }
    }
}
