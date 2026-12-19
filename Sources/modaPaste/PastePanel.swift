import AppKit
import SwiftUI

struct PastePanelView: View {
    @ObservedObject var controller: PasteController
    @ObservedObject var library: ClipboardLibrary

    private var results: [PasteItem] {
        library.filtered(query: controller.query, filter: controller.filter)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            search
            filters
            Divider()
            if results.isEmpty {
                emptyState
            } else {
                ScrollView {
                    LazyVStack(spacing: 7) {
                        ForEach(results) { item in
                            PasteRow(item: item, controller: controller, library: library)
                        }
                    }
                    .padding(12)
                }
            }
            footer
        }
        .frame(width: 430, height: 600)
        .background(Theme.canvas)
        .foregroundStyle(Theme.ink)
        .preferredColorScheme(.light)
        .onExitCommand { controller.closePanel() }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(nsImage: Theme.appIcon)
                .resizable()
                .frame(width: 30, height: 30)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                BrandName(size: 18)
                Text(tr("随时找回刚刚复制的内容", "Everything you copied, right here"))
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.quiet)
            }
            Spacer()
            Button(action: controller.showSettings) {
                Image(systemName: "gearshape")
                    .font(.system(size: 15, weight: .medium))
                    .frame(width: 30, height: 30)
            }
            .buttonStyle(.plain)
            .foregroundStyle(Theme.quiet)
            .help(tr("设置", "Settings"))
        }
        .padding(.horizontal, 16)
        .padding(.top, 16)
        .padding(.bottom, 12)
    }

    private var search: some View {
        HStack(spacing: 9) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(Theme.quiet)
            TextField(tr("搜索历史记录", "Search your history"), text: $controller.query)
                .textFieldStyle(.plain)
                .font(.system(size: 15))
                .onSubmit { pasteFirstResult() }
            if !controller.query.isEmpty {
                Button { controller.query = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain)
                    .foregroundStyle(Theme.quiet.opacity(0.7))
            }
            Keycap(text: "⌥⌘V")
        }
        .padding(.horizontal, 12)
        .frame(height: 46)
        .background(.white, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Theme.well, lineWidth: 1))
        .padding(.horizontal, 14)
    }

    private var filters: some View {
        HStack(spacing: 5) {
            ForEach(PasteFilter.allCases) { filter in
                let selected = controller.filter == filter
                Button { controller.filter = filter } label: {
                    Text(filter.title)
                        .font(.system(size: 12, weight: selected ? .semibold : .medium))
                        .foregroundStyle(selected ? Theme.ink : Theme.quiet)
                        .padding(.horizontal, 10)
                        .frame(height: 28)
                        .background(selected ? .white : .clear, in: Capsule())
                        .overlay { if selected { Capsule().stroke(Theme.well, lineWidth: 1) } }
                }
                .buttonStyle(.plain)
            }
            Spacer()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: controller.query.isEmpty ? "tray" : "magnifyingglass")
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(Theme.accent)
            Text(controller.query.isEmpty ? tr("还没有复制内容", "Nothing copied yet") : tr("没有找到匹配内容", "No matches found"))
                .font(.system(size: 15, weight: .semibold))
            Text(controller.query.isEmpty
                 ? tr("复制一段文字、链接或图片，它会自动出现在这里。", "Copy text, a link or an image and it will appear here.")
                 : tr("换个关键词，或者切换一个分类。", "Try another search or switch the filter."))
                .font(.system(size: 12))
                .foregroundStyle(Theme.quiet)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(32)
    }

    private var footer: some View {
        HStack {
            Image(systemName: library.isPaused ? "pause.circle" : "checkmark.circle")
                .foregroundStyle(library.isPaused ? Theme.quiet : Theme.success)
            Text(library.isPaused
                 ? tr("记录已暂停", "Recording paused")
                 : tr("记录中 · \(library.items.count) 条", "Recording · \(library.items.count) items"))
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Theme.quiet)
            Spacer()
            Button(library.isPaused ? tr("继续记录", "Resume") : tr("暂停记录", "Pause")) {
                library.isPaused.toggle()
            }
            .buttonStyle(.plain)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(Theme.link)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
        .background(.white.opacity(0.46))
    }

    private func pasteFirstResult() {
        if let item = results.first { controller.paste(item) }
    }
}

private struct PasteRow: View {
    let item: PasteItem
    @ObservedObject var controller: PasteController
    @ObservedObject var library: ClipboardLibrary

    var body: some View {
        HStack(spacing: 10) {
            Button { controller.paste(item) } label: {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: item.kind.symbol)
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(item.kind == .link ? Theme.link : Theme.accent)
                        .frame(width: 30, height: 30)
                        .background(item.kind == .link ? Theme.link.opacity(0.10) : Theme.accentSoft,
                                    in: RoundedRectangle(cornerRadius: 8))
                    VStack(alignment: .leading, spacing: 4) {
                        if item.kind == .image, let data = item.imageData, let image = NSImage(data: data) {
                            Image(nsImage: image)
                                .resizable()
                                .aspectRatio(contentMode: .fit)
                                .frame(maxWidth: 210, maxHeight: 74, alignment: .leading)
                                .clipShape(RoundedRectangle(cornerRadius: 6))
                        } else {
                            Text(item.preview)
                                .font(.system(size: 13, weight: .medium))
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                        }
                        HStack(spacing: 5) {
                            Text(item.sourceApp ?? tr("未知来源", "Unknown source"))
                            Text("·")
                            Text(Self.timeFormatter.localizedString(for: item.createdAt, relativeTo: .now))
                        }
                        .font(.system(size: 10))
                        .foregroundStyle(Theme.quiet)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(tr("粘贴到当前 App", "Paste into the active app"))

            Button { library.togglePin(item) } label: {
                Image(systemName: item.isPinned ? "pin.fill" : "pin")
                    .font(.system(size: 12, weight: .medium))
                    .frame(width: 25, height: 25)
            }
            .buttonStyle(.plain)
            .foregroundStyle(item.isPinned ? Theme.accent : Theme.quiet)
            .help(item.isPinned ? tr("取消置顶", "Unpin") : tr("置顶", "Pin"))
        }
        .padding(10)
        .background(.white.opacity(0.68), in: RoundedRectangle(cornerRadius: 12))
        .contextMenu {
            Button(tr("粘贴", "Paste")) { controller.paste(item) }
            Button(item.isPinned ? tr("取消置顶", "Unpin") : tr("置顶", "Pin")) { library.togglePin(item) }
            Divider()
            Button(tr("删除", "Delete"), role: .destructive) { library.remove(item) }
        }
    }

    private static let timeFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .short
        return formatter
    }()
}
