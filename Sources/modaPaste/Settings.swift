import AppKit
import ModaAppCore
import ModaDesign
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
                ClipboardPreferences(controller: controller, library: controller.library)
            case .general:
                GeneralPreferences(loginItem: controller.loginItem)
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
    @ViewState private var confirmClear = false

    var body: some View {
        let bannerShape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text(tr("打开剪贴板历史", "Open clipboard history"))
                    .font(.system(size: 15, weight: .semibold))
                Text(tr("输入关键词查找内容，按回车粘贴。", "Type to search, then press Return to paste."))
                    .font(.system(size: 12))
                    .foregroundStyle(ModaTheme.quiet)
            }
            Spacer(minLength: 8)
            HStack(spacing: 6) {
                KeyCap(text: "⌥")
                KeyCap(text: "⌘")
                KeyCap(text: "V")
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("⌥⌘V")
        }
        .padding(.horizontal, 18)
        .frame(minHeight: 74)
        .background(ModaTheme.selectedFill, in: bannerShape)
        .overlay(bannerShape.strokeBorder(ModaTheme.selectedBorder, lineWidth: 0.75))

        ModaSettingsSection(tr("剪贴板行为", "Clipboard Behavior")) {
            ModaSettingRow(
                tr("粘贴到原应用", "Paste into the previous app"),
                "doc.on.clipboard",
                detail: controller.pasteAccess
                    ? nil
                    : tr("允许 modaPaste 将所选内容粘贴回刚才使用的应用。",
                         "Allow modaPaste to paste into the app you were using.")
            ) {
                if controller.pasteAccess {
                    Label(tr("已允许", "Allowed"), systemImage: "checkmark.circle.fill")
                        .foregroundStyle(ModaTheme.success)
                } else {
                    Button(tr("允许访问…", "Allow access…"), action: controller.requestPasteAccess)
                        .buttonStyle(ActionStyle(prominent: true))
                }
                IconAction(title: tr("重新检测", "Check again"), symbol: "arrow.clockwise", action: controller.refreshPasteAccess)
            }
            ModaSettingsDivider()
            ModaSettingRow(tr("暂停记录", "Pause recording"), "pause.circle") {
                Toggle(tr("暂停记录", "Pause recording"), isOn: $library.isPaused)
                    .labelsHidden()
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
}

private struct GeneralPreferences: View {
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
        .onAppear { loginItem.refresh() }
    }
}
