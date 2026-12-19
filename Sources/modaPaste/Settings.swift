import AppKit
import SwiftUI

final class SettingsWindow: NSWindow {
    init(controller: PasteController) {
        let size = CGSize(width: 590, height: 456)
        super.init(contentRect: CGRect(origin: .zero, size: size),
                   styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView],
                   backing: .buffered, defer: false)
        title = tr("modaPaste 设置", "modaPaste Settings")
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        titlebarSeparatorStyle = .none
        toolbarStyle = .unified
        toolbar = NSToolbar(identifier: "modaPaste.settings")
        isMovableByWindowBackground = true
        isReleasedWhenClosed = false
        appearance = NSAppearance(named: .aqua)
        backgroundColor = NSColor(Theme.canvas)
        let host = NSHostingView(rootView: SettingsView(controller: controller))
        host.safeAreaRegions = []
        host.sizingOptions = []
        contentView = host
        center()
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.intersection([.command, .control, .shift, .option]) == .command,
           event.charactersIgnoringModifiers == "w" {
            performClose(nil)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

enum SettingsPage {
    case clipboard, updates
}

private struct SettingsView: View {
    @ObservedObject var controller: PasteController
    @ObservedObject private var updates = UpdateCenter.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Brand()
                Spacer()
                HStack(spacing: 2) {
                    Segment(title: tr("剪贴板", "Clipboard"), symbol: "clipboard",
                            selected: controller.settingsPage == .clipboard) {
                        controller.settingsPage = .clipboard
                    }
                    Segment(title: tr("更新", "Updates"), symbol: "arrow.triangle.2.circlepath",
                            selected: controller.settingsPage == .updates) {
                        controller.settingsPage = .updates
                    }
                    .overlay(alignment: .topTrailing) {
                        if updates.availableVersion != nil {
                            Circle().fill(Theme.tint).frame(width: 6, height: 6).padding(5)
                        }
                    }
                }
                .padding(3).frame(width: 232).background(Theme.well, in: Capsule())
            }
            .padding(.leading, 90).padding(.trailing, 21).padding(.bottom, 8).frame(height: 62)
            ScrollView {
                Group {
                    switch controller.settingsPage {
                    case .clipboard: ClipboardPreferences(controller: controller, library: controller.library)
                    case .updates: UpdatePreferences()
                    }
                }
                .padding(.horizontal, 20).padding(.bottom, 18)
            }
            .scrollBounceBehavior(.basedOnSize).id(controller.settingsPage)
            .transition(reduceMotion ? .identity : .opacity)
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: controller.settingsPage)
        .environment(\.locale, Locale(identifier: AppLocale.shared.language.rawValue))
        .background(Theme.canvas).foregroundStyle(Theme.ink).tint(Theme.tint)
        .preferredColorScheme(.light).ignoresSafeArea()
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { note in
            if note.object is SettingsWindow { controller.refreshPasteAccess() }
        }
    }
}

private struct ClipboardPreferences: View {
    @ObservedObject var controller: PasteController
    @ObservedObject var library: ClipboardLibrary

    var body: some View {
        VStack(spacing: 12) {
            HStack(spacing: 16) {
                VStack(alignment: .leading, spacing: 5) {
                    Text(tr("打开剪贴板历史", "Open clipboard history"))
                        .font(.system(size: 16, weight: .semibold))
                    Text(tr("输入关键词查找内容，按回车粘贴。", "Type to search, then press Return to paste."))
                        .font(.system(size: 12)).foregroundStyle(Theme.quiet)
                }
                Spacer(minLength: 0)
                HStack(spacing: 6) {
                    KeyCap(text: "⌥")
                    KeyCap(text: "⌘")
                    KeyCap(text: "V")
                }
                .accessibilityElement(children: .ignore).accessibilityLabel("⌥⌘V")
            }
            .padding(.horizontal, 20).frame(height: 84)
            .background(Theme.tint.opacity(0.065), in: RoundedRectangle(cornerRadius: 15))

            VStack(spacing: 0) {
                SettingRow(tr("粘贴到原应用", "Paste into the previous app"), "doc.on.clipboard",
                           detail: controller.pasteAccess ? nil : tr("允许 modaPaste 将所选内容粘贴回刚才使用的应用。",
                                                                    "Allow modaPaste to paste into the app you were using.")) {
                    if controller.pasteAccess {
                        Label(tr("已允许", "Allowed"), systemImage: "checkmark.circle.fill")
                            .foregroundStyle(Theme.success)
                    } else {
                        Button(tr("允许访问…", "Allow access…"), action: controller.requestPasteAccess)
                            .buttonStyle(ActionStyle(prominent: true))
                    }
                }
                Divider()
                SettingRow(tr("暂停记录", "Pause recording"), "pause.circle") {
                    Toggle(tr("暂停记录", "Pause recording"), isOn: $library.isPaused).labelsHidden()
                }
                Divider()
                SettingRow(tr("退出后保留历史记录", "Keep history between launches"), "internaldrive",
                           detail: tr("仅保存在这台 Mac 上，图片以 PNG 格式保存。", "Stored on this Mac only. Images are saved as PNG.")) {
                    Toggle(tr("退出后保留历史记录", "Keep history between launches"), isOn: $library.persistsHistory).labelsHidden()
                }
                Divider()
                SettingRow(tr("历史记录上限", "History limit"), "clock") {
                    Picker(tr("历史记录上限", "History limit"), selection: $library.capacity) {
                        ForEach([50, 100, 200, 500], id: \.self) { count in
                            Text(tr("\(count) 条", "\(count) items")).tag(count)
                        }
                    }
                    .labelsHidden().frame(width: 120)
                }
                Divider()
                SettingRow(tr("清理未置顶的记录", "Clear unpinned items"), "trash") {
                    Button(tr("清理", "Clear"), action: library.clearUnpinned)
                        .buttonStyle(ActionStyle()).disabled(library.items.allSatisfy(\.isPinned))
                }
            }.padding(.horizontal, 9)
        }
    }
}

struct SettingRow<Control: View>: View {
    let title: String
    let symbol: String
    let detail: String?
    let control: Control

    init(_ title: String, _ symbol: String, detail: String? = nil, @ViewBuilder control: () -> Control) {
        self.title = title
        self.symbol = symbol
        self.detail = detail
        self.control = control()
    }

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: symbol).font(.system(size: 16, weight: .medium)).foregroundStyle(Theme.quiet)
                .frame(width: 23).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 14, weight: .medium))
                if let detail {
                    Text(detail).font(.system(size: 12)).foregroundStyle(Theme.quiet)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 4)
            control
        }
        .padding(.vertical, 8).frame(minHeight: 50)
        .toggleStyle(.switch).controlSize(.regular)
    }
}
