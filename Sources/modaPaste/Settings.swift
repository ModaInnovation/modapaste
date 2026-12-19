import AppKit
import ServiceManagement
import SwiftUI

final class SettingsWindow: NSWindow {
    init(controller: PasteController) {
        let host = NSHostingView(rootView: SettingsView(controller: controller, library: controller.library))
        super.init(contentRect: CGRect(origin: .zero, size: CGSize(width: 580, height: 520)),
                   styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView],
                   backing: .buffered, defer: false)
        title = tr("modaPaste 设置", "modaPaste Settings")
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        titlebarSeparatorStyle = .none
        toolbarStyle = .unified
        isMovableByWindowBackground = true
        isReleasedWhenClosed = false
        appearance = NSAppearance(named: .aqua)
        backgroundColor = NSColor(Theme.canvas)
        contentView = host
        center()
    }
}

struct SettingsView: View {
    @ObservedObject var controller: PasteController
    @ObservedObject var library: ClipboardLibrary

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(nsImage: Theme.appIcon)
                    .resizable()
                    .frame(width: 34, height: 34)
                    .clipShape(RoundedRectangle(cornerRadius: 9))
                VStack(alignment: .leading, spacing: 2) {
                    BrandName(size: 20)
                    Text(tr("把复制过的内容留在手边。", "Keep what you copied close."))
                        .font(.system(size: 12))
                        .foregroundStyle(Theme.quiet)
                }
                Spacer()
                Button(tr("完成", "Done")) { controller.closeSettings() }
                    .buttonStyle(.borderedProminent)
                    .tint(Theme.accent)
            }
            .padding(.horizontal, 24)
            .padding(.top, 20)
            .padding(.bottom, 18)

            ScrollView {
                VStack(spacing: 14) {
                    section(tr("记录", "Recording"), symbol: "rectangle.stack") {
                        SettingToggle(title: tr("自动保存剪贴板历史", "Automatically save clipboard history"),
                                      subtitle: tr("内容保留在这台 Mac 上。", "History stays on this Mac."),
                                      isOn: $library.persistsHistory)
                        Divider()
                        SettingToggle(title: tr("暂停记录", "Pause recording"),
                                      subtitle: tr("需要临时复制敏感内容时使用。", "Use this when copying something sensitive."),
                                      isOn: $library.isPaused)
                    }

                    section(tr("粘贴权限", "Paste permission"), symbol: "hand.raised") {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(tr("允许粘贴回当前 App", "Paste into the active app"))
                                    .font(.system(size: 13, weight: .medium))
                                Text(tr("选择记录后，modaPaste 会把内容送回刚才使用的 App。",
                                        "After you choose an item, modaPaste sends it back to the app you were using."))
                                    .font(.system(size: 11))
                                    .foregroundStyle(Theme.quiet)
                            }
                            Spacer()
                            if controller.pasteAccess {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(Theme.success)
                            } else {
                                Button(tr("允许访问…", "Allow access…")) { controller.requestPasteAccess() }
                                    .buttonStyle(.bordered)
                            }
                        }
                    }

                    section(tr("历史记录", "History"), symbol: "clock") {
                        HStack {
                            Label(tr("最多保存", "Keep up to"), systemImage: "list.number")
                            Spacer()
                            Picker("", selection: $library.capacity) {
                                ForEach([50, 100, 200, 500], id: \.self) { count in
                                    Text(tr("\(count) 条", "\(count) items")).tag(count)
                                }
                            }
                            .labelsHidden()
                            .frame(width: 120)
                        }
                        Divider()
                        HStack {
                            Label(tr("清理未置顶内容", "Clear unpinned items"), systemImage: "trash")
                            Spacer()
                            Button(tr("清理", "Clear")) { library.clearUnpinned() }
                                .buttonStyle(.bordered)
                        }
                    }

                    section(tr("快捷键", "Shortcut"), symbol: "keyboard") {
                        HStack {
                            Text(tr("打开历史记录", "Open history"))
                            Spacer()
                            Keycap(text: "⌥⌘V")
                        }
                        Text(tr("在任意 App 中按下快捷键，再按回车即可粘贴第一条结果。",
                                "Press the shortcut in any app, then press Return to paste the first result."))
                            .font(.system(size: 12))
                            .foregroundStyle(Theme.quiet)
                    }

                    section(tr("软件更新", "Software updates"), symbol: "arrow.triangle.2.circlepath") {
                        UpdatePreferences()
                    }

                    HStack(spacing: 8) {
                        Image(systemName: "info.circle")
                        Text(tr("图片以 PNG 形式保存在本机。关闭自动保存后，应用退出时会清空历史记录。",
                                "Images are stored locally as PNG. Turn off automatic saving to clear history when the app quits."))
                    }
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.quiet)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.horizontal, 24)
                .padding(.bottom, 24)
            }
        }
        .background(Theme.canvas)
        .foregroundStyle(Theme.ink)
        .preferredColorScheme(.light)
    }

    private func section<Content: View>(_ title: String, symbol: String,
                                        @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Label(title, systemImage: symbol)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Theme.accent)
                .padding(.bottom, 8)
            VStack(spacing: 12) { content() }
                .padding(15)
                .background(.white.opacity(0.82), in: RoundedRectangle(cornerRadius: 14))
                .overlay(RoundedRectangle(cornerRadius: 14).stroke(Theme.well, lineWidth: 1))
        }
    }
}

private struct SettingToggle: View {
    let title: String
    let subtitle: String
    @Binding var isOn: Bool

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13, weight: .medium))
                Text(subtitle).font(.system(size: 11)).foregroundStyle(Theme.quiet)
            }
            Spacer()
            Toggle("", isOn: $isOn).labelsHidden()
        }
    }
}
