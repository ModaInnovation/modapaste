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
    @ViewState private var showProtectedApps = false

    var body: some View {
        ModaSettingsSection(tr("快捷键", "Shortcut")) {
            ModaHotKeyRow(
                action: .togglePanel,
                symbol: "keyboard",
                detail: tr("全局呼出剪贴板历史，输入关键词查找，按回车粘贴。",
                           "Open clipboard history anywhere, type to search, then press Return to paste."),
                center: hotKeys,
                allowClear: true,
                showsInlineError: true
            )
            if hotKeys.bindings[.togglePanel] != PasteHotKeyAction.defaultTogglePanelCombo {
                ModaSettingsDivider()
                ModaSettingRow(
                    tr("恢复默认快捷键", "Reset default shortcut"),
                    "arrow.counterclockwise",
                    detail: tr("恢复为 \(PasteHotKeyAction.defaultTogglePanelCombo.display)。",
                               "Restore to \(PasteHotKeyAction.defaultTogglePanelCombo.display).")
                ) {
                    Button(tr("恢复默认", "Reset")) {
                        _ = hotKeys.reset()
                    }
                    .buttonStyle(ActionStyle())
                }
            }
        }

        ModaSettingsSection(tr("剪贴板行为", "Clipboard Behavior")) {
            ModaPermissionRow(
                tr("粘贴到原应用", "Paste into the previous app"),
                symbol: "doc.on.clipboard",
                detail: controller.pasteAccess
                    ? nil
                    : PostEventAccess.guidance(appName: "modaPaste"),
                status: controller.pasteAccessStatus,
                actionTitle: tr("前往授权", "Grant Access"),
                prominentAction: true,
                onAction: { _ = controller.requestPasteAccess() },
                onRefresh: controller.refreshPasteAccess
            )
            ModaSettingsDivider()
            ModaSettingRow(tr("暂停记录", "Pause recording"), "pause.circle") {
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
                           "Automatically skip password managers and clipboard items marked concealed or transient.")
            ) {
                Toggle(
                    tr("过滤密码管理器与隐藏内容", "Filter password managers and concealed content"),
                    isOn: $library.filterSensitiveContent
                )
                .labelsHidden()
            }
            ModaSettingsDivider()
            ModaSettingRow(
                tr("默认保护的隐私应用", "Protected privacy apps"),
                "lock.shield",
                detail: tr("默认拦截 \(PrivacyPolicy.defaultProtectedApps.count) 款常见密码管理器与钥匙串应用。",
                           "\(PrivacyPolicy.defaultProtectedApps.count) password managers and keychain apps are blocked by default.")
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
                .padding(.horizontal, 16)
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
                        .padding(.trailing, 14)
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
                detail: tr("仅保存在这台 Mac 上，图片以 PNG 格式保存。",
                           "Stored on this Mac only. Images are saved as PNG.")
            ) {
                Toggle(tr("退出后保留历史记录", "Keep history between launches"), isOn: $library.persistsHistory)
                    .labelsHidden()
            }
            ModaSettingsDivider()
            ModaSettingRow(tr("历史记录上限", "History limit"), "clock") {
                Picker(tr("历史记录上限", "History limit"), selection: $library.capacity) {
                    ForEach([50, 100, 200, 500], id: \.self) { count in
                        Text(tr("\(count) 条", "\(count) items")).tag(count)
                    }
                }
                .labelsHidden()
                .fixedSize()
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
    @Bindable private var appLocale = ModaLocale.shared

    var body: some View {
        ModaSettingsSection(tr("启动")) {
            ModaSettingRow(
                tr("登录时启动"),
                "power",
                detail: loginItem.requiresApproval ? tr("请在系统设置中批准登录项。") : nil
            ) {
                if loginItem.requiresApproval {
                    Button(tr("前往批准"), action: loginItem.openSystemSettings)
                        .buttonStyle(.link)
                        .foregroundStyle(ModaTheme.accent)
                }
                Toggle(
                    tr("登录时启动"),
                    isOn: Binding(get: { loginItem.isEnabled }, set: loginItem.setEnabled)
                )
                .labelsHidden()
            }
            if let error = loginItem.lastError, !error.isEmpty {
                Text("\(tr("请将应用放入「应用程序」后重试。")) \(error)")
                    .font(.system(size: 12))
                    .foregroundStyle(ModaTheme.danger)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 35)
                    .padding(.bottom, 12)
            }
        }

        ModaSettingsSection(tr("界面")) {
            ModaAppearanceRow(symbol: "circle.lefthalf.filled")
            ModaSettingsDivider()
            ModaSettingRow(tr("语言"), "globe") {
                Picker(tr("语言"), selection: $appLocale.preference) {
                    Text(tr("跟随系统")).tag(ModaLanguage.system)
                    Text(verbatim: "简体中文").tag(ModaLanguage.chinese)
                    Text(verbatim: "English").tag(ModaLanguage.english)
                }
                .labelsHidden()
                .fixedSize()
            }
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
