import AppKit
import ModaAppCore
import ModaDesign
import ModaHotKey
import SwiftUI

private extension PasteFilter {
    var symbol: String {
        switch self {
        case .all: "clock"
        case .pinned: "pin"
        case .text: ClipboardKind.text.symbol
        case .links: ClipboardKind.link.symbol
        case .images: ClipboardKind.image.symbol
        }
    }
}

struct PastePanelView: View {
    @ObservedObject var controller: PasteController
    @ObservedObject var library: ClipboardLibrary
    @ObservedObject var hotKeys: HotKeyCenter<PasteHotKeyAction>
    @FocusState private var searching: Bool
    @ViewState private var selection: UUID?

    private var matches: [PasteItem] {
        library.filtered(query: controller.query, filter: controller.filter)
    }

    private func selectedIndex(in results: [PasteItem]) -> Int? {
        selection.flatMap { id in results.firstIndex { $0.id == id } } ?? results.indices.first
    }

    var body: some View {
        let results = matches
        let selectedID = selectedIndex(in: results).map { results[$0].id }
        VStack(spacing: 0) {
            header
            search
            filters
            Divider()
            ScrollViewReader { scroll in
                Group {
                    if results.isEmpty {
                        emptyState
                    } else {
                        ScrollView {
                            LazyVStack(spacing: 2) {
                                ForEach(results) { item in
                                    PasteRow(item: item, selected: item.id == selectedID,
                                             controller: controller, library: library)
                                }
                            }
                            .padding(.horizontal, 8)
                        }
                        .contentMargins(.vertical, 8, for: .scrollContent)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.clear)
                .onChange(of: selectedID) {
                    if let selectedID { scroll.scrollTo(selectedID) }
                }
                .onChange(of: controller.query) { reset(scroll, results) }
                .onChange(of: controller.filter) { reset(scroll, results) }
                .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { note in
                    guard note.object is PastePanel else { return }
                    reset(scroll, results)
                }
            }
            Divider()
            footer(count: results.count)
        }
        .background {
            ZStack {
                ModaVisualEffectView(
                    material: .popover,
                    blendingMode: .behindWindow,
                    state: .active,
                    cornerRadius: 19
                )
                ModaTheme.canvas.opacity(0.55)
            }
        }
        .foregroundStyle(ModaTheme.ink)
        .tint(ModaTheme.accent)
        .clipShape(RoundedRectangle(cornerRadius: 19, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 19, style: .continuous)
                .strokeBorder(ModaTheme.line, lineWidth: 1)
        )
        .onAppear { searching = true }
        .onKeyPress(keys: [.upArrow, .downArrow]) { key in
            // 中文输入法组词时，方向键交给候选框。
            let editor = NSApp.keyWindow?.firstResponder as? NSTextView
            guard searching, editor?.hasMarkedText() != true, let index = selectedIndex(in: results),
                  key.modifiers.intersection([.shift, .option, .command, .control]).isEmpty else { return .ignored }
            let next = index + (key.key == .downArrow ? 1 : -1)
            if results.indices.contains(next) { selection = results[next].id }
            return .handled
        }
        .onExitCommand { controller.closePanel() }
    }

    private func reset(_ scroll: ScrollViewProxy, _ results: [PasteItem]) {
        selection = nil
        searching = true
        if let first = results.first { scroll.scrollTo(first.id) }
    }

    private var header: some View {
        HStack(spacing: 10) {
            PasteBrand()
            Spacer()
            let pauseAction = library.isPaused ? tr("继续记录", "Resume recording") : tr("暂停记录", "Pause recording")
            Button { library.isPaused.toggle() } label: {
                HStack(spacing: 6) {
                    Circle().fill(library.isPaused ? ModaTheme.warning : ModaTheme.success).frame(width: 7, height: 7)
                    Text(library.isPaused ? tr("已暂停", "Paused") : tr("记录中", "Recording"))
                    Image(systemName: library.isPaused ? "play.fill" : "pause.fill").font(.system(size: 10))
                }
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(library.isPaused ? ModaTheme.warning : ModaTheme.quiet)
                .padding(.horizontal, 10).frame(height: 26)
                .background(library.isPaused ? ModaTheme.warning.opacity(0.09) : ModaTheme.well, in: Capsule())
            }
            .buttonStyle(.plain).help(pauseAction).accessibilityLabel(pauseAction)
            IconAction(title: tr("设置", "Settings"), symbol: "gearshape", action: controller.showSettings)
                .keyboardShortcut(",")
        }
        .padding(.horizontal, 15).frame(height: 56)
    }

    private var search: some View {
        HStack(spacing: 9) {
            Image(systemName: "magnifyingglass").foregroundStyle(searching ? ModaTheme.accent : ModaTheme.quiet)
            TextField(tr("搜索内容或来源应用", "Search by content or app"), text: $controller.query)
                .textFieldStyle(.plain).focused($searching)
                .onSubmit {
                    // 文本框可能复用上次渲染的提交回调，回车时再读取选中项。
                    let results = matches
                    if let index = selectedIndex(in: results) {
                        let plainTextOnly = NSApp.currentEvent?.modifierFlags.contains(.shift) ?? false
                        controller.paste(results[index], plainTextOnly: plainTextOnly)
                    }
                }
            if !controller.query.isEmpty {
                IconAction(title: tr("清除搜索", "Clear search"), symbol: "xmark.circle.fill") {
                    controller.query = ""
                }
            }
        }
        .font(.system(size: 15))
        .padding(.horizontal, 12).frame(height: 40)
        .background(ModaTheme.card, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(searching ? ModaTheme.accent.opacity(0.48) : ModaTheme.line)
        )
        .padding(.horizontal, 15)
    }

    private var filters: some View {
        HStack(spacing: 2) {
            ForEach(PasteFilter.allCases) { filter in
                Segment(title: filter.title, symbol: filter.symbol, selected: controller.filter == filter) {
                    controller.filter = filter
                    searching = true
                }
            }
        }
        .padding(3).background(ModaTheme.well, in: Capsule())
        .padding(.horizontal, 15).padding(.vertical, 12)
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            if !controller.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Image(systemName: "magnifyingglass")
                Text(tr("没有匹配的记录", "No matching items")).font(.headline)
                Button(tr("清除搜索", "Clear search")) { controller.query = "" }.buttonStyle(ActionStyle())
            } else if controller.filter != .all {
                Image(systemName: controller.filter.symbol)
                if controller.filter == .pinned {
                    Text(tr("还没有置顶的记录", "No pinned items yet")).font(.headline)
                    Text(tr("点击记录右侧的图钉，将常用内容放在这里。", "Click the pin beside an item to keep it here."))
                } else {
                    Text(tr("暂无\(controller.filter.title)记录", "No items in \(controller.filter.title)")).font(.headline)
                }
                Button(tr("查看全部", "Show all")) { controller.filter = .all }.buttonStyle(ActionStyle())
            } else if library.isPaused {
                Image(systemName: "pause.circle")
                Text(tr("记录已暂停", "Recording paused")).font(.headline)
                Button(tr("继续记录", "Resume recording")) { library.isPaused = false }.buttonStyle(ActionStyle())
            } else {
                Image(nsImage: PasteAssets.appIcon).resizable().frame(width: 74, height: 74).accessibilityHidden(true)
                Text(tr("还没有剪贴板记录", "No clipboard history yet")).font(.headline)
                if let combo = hotKeys.bindings[.togglePanel] {
                    Text(tr("复制文本、链接、文件或图片后，按 \(combo.display) 在这里查看。",
                            "Copy text, a link, a file or an image, then press \(combo.display) to see it here."))
                } else {
                    Text(tr("复制文本、链接、文件或图片后，点击菜单栏图标在这里查看。",
                            "Copy text, a link, a file or an image, then click the menu bar icon to see it here."))
                }
            }
        }
        .imageScale(.large).font(.system(size: 13)).foregroundStyle(ModaTheme.quiet)
        .multilineTextAlignment(.center).padding(24)
    }

    private func footer(count: Int) -> some View {
        HStack(spacing: 5) {
            Text(tr("\(count) 条记录", count == 1 ? "1 item" : "\(count) items")).monospacedDigit()
            Spacer()
            if count > 1 {
                KeyCap(text: "↑", compact: true)
                KeyCap(text: "↓", compact: true)
                Text(tr("选择", "Select")).padding(.trailing, 9)
            }
            if count > 0 {
                KeyCap(text: "↩", compact: true)
                Text(tr("粘贴", "Paste"))
            }
        }
        .font(.system(size: 12)).foregroundStyle(ModaTheme.quiet)
        .padding(.horizontal, 17).frame(height: 39)
    }
}

private struct PasteRow: View {
    let item: PasteItem
    let selected: Bool
    let controller: PasteController
    let library: ClipboardLibrary
    @ViewState private var hovered = false
    @ViewState private var thumbnailImage: NSImage?

    private var pinTitle: String { item.isPinned ? tr("取消置顶", "Unpin") : tr("置顶", "Pin") }

    var body: some View {
        HStack(spacing: 6) {
            Button { controller.paste(item) } label: {
                HStack(spacing: 11) {
                    thumbnail
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 7) {
                            Text(verbatim: item.kind == .image || item.kind == .file ? item.title : item.preview)
                                .font(.system(size: 14, weight: .medium))
                                .lineLimit(2).multilineTextAlignment(.leading)
                            if item.kind == .image, let dimensions = item.dimensionsLabel {
                                Text(verbatim: dimensions)
                                    .font(.system(size: 12)).foregroundStyle(ModaTheme.quiet)
                            } else if item.kind == .color, let hex = item.colorHex,
                                      hex.caseInsensitiveCompare(item.preview) != .orderedSame {
                                Text(verbatim: hex)
                                    .font(.system(size: 12, design: .monospaced))
                                    .foregroundStyle(ModaTheme.quiet)
                            }
                        }
                        HStack(spacing: 5) {
                            if let app = item.sourceApp, !app.isEmpty {
                                Text(verbatim: app)
                                Text("·")
                            }
                            Text(item.lastUsedAt, format: .relative(presentation: .named, unitsStyle: .abbreviated))
                        }
                        .lineLimit(1).font(.system(size: 12)).foregroundStyle(ModaTheme.quiet)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 10).padding(.leading, 10)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain).help(tr("粘贴到当前 App", "Paste into the active app"))
            .accessibilityAddTraits(selected ? .isSelected : [])
            IconAction(title: pinTitle, symbol: item.isPinned ? "pin.fill" : "pin", active: item.isPinned) {
                library.togglePin(item)
            }
            .padding(.trailing, 8)
        }
        .background(selected ? ModaTheme.selectedFill : hovered ? ModaTheme.well : Color.clear,
                    in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(selected ? ModaTheme.selectedBorder : .clear)
        )
        .onHover { hovered = $0 }
        .task(id: "\(library.persistsHistory)-\(item.thumbBlobPath ?? item.imageBlobPath ?? item.id.uuidString)") {
            guard item.kind == .image else { return }
            let loaded = await library.thumbnailCache.loadThumbnail(for: item, store: library.activeStore)
            if !Task.isCancelled { thumbnailImage = loaded }
        }
        .contextMenu {
            Button(tr("粘贴", "Paste"), systemImage: "doc.on.clipboard") { controller.paste(item) }
            if item.richBlobPath != nil {
                Button(tr("粘贴纯文本", "Paste Plain Text"), systemImage: "text.alignleft") {
                    controller.paste(item, plainTextOnly: true)
                }
            }
            Button(pinTitle, systemImage: item.isPinned ? "pin.slash" : "pin") { library.togglePin(item) }
            Divider()
            Button(tr("删除", "Delete"), systemImage: "trash", role: .destructive) { library.remove(item) }
        }
    }

    @ViewBuilder private var thumbnail: some View {
        switch item.kind {
        case .image:
            ZStack {
                if let thumbnailImage {
                    Image(nsImage: thumbnailImage).resizable().scaledToFit()
                } else {
                    Image(systemName: item.kind.symbol).foregroundStyle(ModaTheme.quiet)
                }
            }
            .frame(width: 82, height: 54)
            .background(ModaTheme.well)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        case .color:
            let swatch = item.colorHex.flatMap(ClipboardClassifier.nsColor(fromHex:)).map { Color(nsColor: $0) }
            ZStack {
                if let swatch {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(swatch)
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(ModaTheme.line, lineWidth: 1)
                        )
                } else {
                    Image(systemName: item.kind.symbol)
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(selected ? ModaTheme.accent : ModaTheme.quiet)
                        .frame(width: 36, height: 36)
                        .background(ModaTheme.well, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
            }
            .frame(width: 36, height: 36)
        case .file:
            if item.filePaths.count == 1,
               FileManager.default.fileExists(atPath: item.filePaths[0]) {
                Image(nsImage: NSWorkspace.shared.icon(forFile: item.filePaths[0]))
                    .resizable()
                    .scaledToFit()
                    .frame(width: 34, height: 34)
                    .frame(width: 36, height: 36)
            } else {
                Image(systemName: item.filePaths.count > 1 ? "doc.on.doc" : item.kind.symbol)
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(selected ? ModaTheme.accent : ModaTheme.quiet)
                    .frame(width: 36, height: 36)
                    .background(selected ? ModaTheme.selectedFill : ModaTheme.well,
                                in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
        case .link, .text:
            Image(systemName: item.kind.symbol)
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(item.kind == .link || selected ? ModaTheme.accent : ModaTheme.quiet)
                .frame(width: 36, height: 36)
                .background(item.kind == .link || selected ? ModaTheme.selectedFill : ModaTheme.well,
                            in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
    }
}
