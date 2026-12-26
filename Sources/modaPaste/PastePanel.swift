import AppKit
import ModaAppCore
import ModaDesign
import ModaHotKey
import SwiftUI

/// Tracks actual pointer movement so keyboard-triggered scrolling does not
/// steal selection via synthetic `onHover(true)` callbacks.
@MainActor
final class PointerMovementTracker {
    private var lastLocation: CGPoint?
    private var monitor: Any?
    private var lastMoveTimestamp: TimeInterval = 0
    private let nowProvider: () -> TimeInterval
    private let mouseLocationProvider: () -> CGPoint

    init(
        nowProvider: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        mouseLocationProvider: @escaping () -> CGPoint = { NSEvent.mouseLocation }
    ) {
        self.nowProvider = nowProvider
        self.mouseLocationProvider = mouseLocationProvider
    }

    deinit {
        if let monitor {
            NSEvent.removeMonitor(monitor)
        }
    }

    func start() {
        guard monitor == nil else { return }
        lastLocation = mouseLocationProvider()
        monitor = NSEvent.addLocalMonitorForEvents(matching: .mouseMoved) { [weak self] event in
            guard let self else { return event }
            self.recordPointerLocation(self.mouseLocationProvider())
            return event
        }
    }

    func stop() {
        if let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
    }

    func recordPointerLocation(_ current: CGPoint) {
        if let prev = lastLocation {
            if abs(current.x - prev.x) > 1.0 || abs(current.y - prev.y) > 1.0 {
                lastLocation = current
                lastMoveTimestamp = nowProvider()
            }
        } else {
            lastLocation = current
        }
    }

    func suppressHover() {
        lastMoveTimestamp = 0
        lastLocation = mouseLocationProvider()
    }

    var movedRecently: Bool {
        guard lastMoveTimestamp > 0 else { return false }
        return (nowProvider() - lastMoveTimestamp) < 0.25
    }
}

struct PastePanelView: View {
    let controller: PasteController
    let library: ClipboardLibrary
    let pasteStack: PasteStack
    let hotKeys: HotKeyCenter<PasteHotKeyAction>
    @FocusState private var searching: Bool
    @ViewState private var pointerTracker = PointerMovementTracker()

    var body: some View {
        ZStack {
            VStack(spacing: 0) {
                PastePanelSearchBar(controller: controller, searching: $searching)
                dividerLine
                PastePanelPausedBanner(library: library, searching: $searching)
                PastePanelStackBar(controller: controller, pasteStack: pasteStack)
                HStack(spacing: 0) {
                    PastePanelListColumn(
                        controller: controller,
                        library: library,
                        hotKeys: hotKeys,
                        pointerTracker: pointerTracker,
                        searching: $searching
                    )
                    PastePanelPreviewColumn(controller: controller, library: library)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                PastePanelPermissionStrip(controller: controller)
                dividerLine
                PastePanelFooter(controller: controller)
            }

            PastePanelQuickLookHost(controller: controller, library: library)
        }
        .background(ModaTheme.canvas.opacity(0.28))
        .foregroundStyle(ModaTheme.textPrimary)
        .tint(ModaTheme.accentFill)
        .onAppear {
            controller.syncQuickLookState()
            searching = !controller.isQuickLookPresented
            pointerTracker.start()
            controller.syncSelection(in: controller.currentMatches())
        }
        .onDisappear {
            pointerTracker.stop()
        }
        .onReceive(controller.$searchFocusRequestTick) { _ in
            if !controller.isQuickLookPresented {
                searching = true
            }
        }
        .onReceive(controller.$quickLookItemID) { id in
            searching = (id == nil)
        }
        .onReceive(controller.$query) { _ in
            pointerTracker.suppressHover()
            searching = !controller.isQuickLookPresented
        }
        .onReceive(controller.$filter) { _ in
            pointerTracker.suppressHover()
            searching = !controller.isQuickLookPresented
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { note in
            guard note.object is PastePanel else { return }
            controller.syncQuickLookState()
            pointerTracker.start()
            searching = !controller.isQuickLookPresented
            controller.syncSelection(in: controller.currentMatches())
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { note in
            guard note.object is PastePanel else { return }
            pointerTracker.stop()
        }
    }

    private var dividerLine: some View {
        Rectangle()
            .fill(ModaTheme.separator)
            .frame(height: 1)
    }
}

// MARK: - Observation-scoped panel regions

private struct PastePanelSearchBar: View {
    let controller: PasteController
    var searching: FocusState<Bool>.Binding
    @State private var query = ""
    @State private var filter: PasteFilter = .all
    @State private var showPreview = true

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(searching.wrappedValue ? ModaTheme.accentText : ModaTheme.textSecondary)
                .accessibilityHidden(true)

            TextField(tr("搜索内容或来源应用…", "Search content or app…"), text: Binding(
                get: { query },
                set: { newValue in
                    query = newValue
                    controller.query = newValue
                }
            ))
            .textFieldStyle(.plain)
            .font(.system(size: 14.5))
            .focused(searching)
            .accessibilityLabel(tr("搜索剪贴板历史", "Search clipboard history"))

            if !query.isEmpty {
                IconAction(title: tr("清除搜索", "Clear search"), symbol: "xmark.circle.fill") {
                    query = ""
                    controller.query = ""
                    searching.wrappedValue = true
                }
            }

            filterMenu

            IconAction(
                title: showPreview
                    ? tr("隐藏预览栏", "Hide preview pane")
                    : tr("显示预览栏", "Show preview pane"),
                symbol: "sidebar.right",
                active: showPreview
            ) {
                controller.togglePreview()
                searching.wrappedValue = true
            }

            IconAction(
                title: tr("设置 (⌘,)", "Settings (⌘,)"),
                symbol: "gearshape",
                action: controller.showSettings
            )
        }
        .padding(.horizontal, 12)
        .frame(height: 44)
        .onAppear {
            query = controller.query
            filter = controller.filter
            showPreview = controller.showPreview
        }
        .onReceive(controller.$query) { query = $0 }
        .onReceive(controller.$filter) { filter = $0 }
        .onReceive(controller.$showPreview) { showPreview = $0 }
    }

    private var filterMenu: some View {
        Menu {
            ForEach(PasteFilter.allCases) { item in
                Button {
                    controller.filter = item
                    searching.wrappedValue = true
                } label: {
                    Label {
                        Text(item.title)
                    } icon: {
                        Image(systemName: filter == item ? "checkmark" : item.symbol)
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: filter.symbol)
                    .font(.system(size: 11, weight: .medium))
                Text(filter.title)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(ModaTheme.textTertiary)
            }
            .foregroundStyle(filter == .all ? ModaTheme.textSecondary : ModaTheme.accentText)
            .padding(.horizontal, 8)
            .frame(height: 24)
            .background(
                filter == .all ? ModaTheme.surfaceWell : ModaTheme.selectedFill,
                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(
                        filter == .all ? ModaTheme.separator : ModaTheme.selectedBorder,
                        lineWidth: 0.75
                    )
            )
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(tr("筛选类型 (Tab / ⇧Tab)", "Filter type (Tab / ⇧Tab)"))
        .accessibilityLabel(tr("筛选类型：\(filter.title)", "Filter: \(filter.title)"))
    }
}

private struct PastePanelPausedBanner: View {
    let library: ClipboardLibrary
    var searching: FocusState<Bool>.Binding
    @State private var isPaused = false
    @State private var pauseMessage = ""

    var body: some View {
        Group {
            if isPaused {
                Button {
                    library.resumeRecording()
                    searching.wrappedValue = true
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "pause.circle.fill")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(ModaBannerTone.warning.accentColor)
                        Text(pauseMessage)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(ModaBannerTone.warning.accentColor)
                            .lineLimit(1)
                        Spacer(minLength: 0)
                        Image(systemName: "play.fill")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(ModaBannerTone.warning.accentColor)
                    }
                    .padding(.horizontal, 12)
                    .frame(height: 28)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(ModaBannerTone.warning.backgroundTint)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(pauseMessage)
                Rectangle()
                    .fill(ModaTheme.separator)
                    .frame(height: 1)
            }
        }
        .onAppear { refresh() }
        .onReceive(library.$isPaused) { _ in refresh() }
        .onReceive(library.$pausedUntil) { _ in refresh() }
    }

    private func refresh() {
        isPaused = library.isPaused
        if let minutes = library.remainingPauseMinutes() {
            pauseMessage = tr("已暂停记录（剩余 \(minutes) 分钟）· 点击恢复",
                              "Recording paused (\(minutes) min left) · Click to resume")
        } else {
            pauseMessage = tr("已暂停记录 · 点击恢复", "Recording paused · Click to resume")
        }
    }
}

private struct PastePanelStackBar: View {
    let controller: PasteController
    @ObservedObject var pasteStack: PasteStack

    var body: some View {
        if pasteStack.isActive || !pasteStack.isEmpty {
            HStack(spacing: 6) {
                Image(systemName: "square.stack.3d.up.fill").font(.system(size: 11.5, weight: .semibold)).foregroundStyle(ModaTheme.accentText)
                Text(tr("粘贴栈", "Paste Stack")).font(.system(size: 11.5, weight: .semibold)).foregroundStyle(ModaTheme.textPrimary)
                Text(verbatim: "\(pasteStack.count)").font(.system(size: 10.5, weight: .semibold)).monospacedDigit().foregroundStyle(ModaTheme.accentText)
                    .padding(.horizontal, 5).frame(height: 16).background(ModaTheme.selectedFill, in: Capsule())
                Button { pasteStack.order = pasteStack.order.toggled() } label: {
                    Text(verbatim: pasteStack.order.shortLabel).font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(ModaTheme.textSecondary).padding(.horizontal, 5).frame(height: 17)
                        .background(ModaTheme.surfaceWell, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 4, style: .continuous).strokeBorder(ModaTheme.separator, lineWidth: 0.5))
                }
                .buttonStyle(.plain).help(tr("切换 FIFO / LIFO 顺序", "Toggle FIFO / LIFO order"))
                Text(pasteStack.nextItem.map(\.listDisplayTitle) ?? tr("复制内容将自动加入", "Copies queue automatically"))
                    .font(.system(size: 11)).foregroundStyle(ModaTheme.textTertiary).lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 4)
                if !pasteStack.isEmpty {
                    Button(tr("粘贴", "Paste")) { controller.pasteNextFromStack() }
                        .buttonStyle(.plain).font(.system(size: 11, weight: .semibold)).foregroundStyle(ModaTheme.accentText)
                    IconAction(title: tr("跳过下一项", "Skip next"), symbol: "forward.end") { _ = pasteStack.skipNext() }
                    IconAction(title: tr("清空粘贴栈", "Clear stack"), symbol: "trash") { pasteStack.clear() }
                }
                IconAction(title: tr("关闭并清空粘贴栈", "Cancel Paste Stack"), symbol: "xmark") { pasteStack.cancel() }
            }
            .padding(.horizontal, 12).frame(height: 30).background(ModaTheme.selectedFill.opacity(0.45))
            Rectangle()
                .fill(ModaTheme.separator)
                .frame(height: 1)
        }
    }
}

private struct PastePanelListColumn: View {
    let controller: PasteController
    let library: ClipboardLibrary
    let hotKeys: HotKeyCenter<PasteHotKeyAction>
    let pointerTracker: PointerMovementTracker
    var searching: FocusState<Bool>.Binding

    @State private var matches: [PasteSearchMatch] = []
    @State private var selectedID: UUID?
    @State private var showPreview = true
    @State private var query = ""
    @State private var filter: PasteFilter = .all
    @State private var isPaused = false

    var body: some View {
        PastePanelListHost(
            matches: matches,
            selectedID: selectedID,
            query: query,
            filter: filter,
            isPaused: isPaused,
            controller: controller,
            library: library,
            hotKeys: hotKeys,
            pointerTracker: pointerTracker,
            searching: searching
        )
        .frame(width: showPreview ? PastePanel.listWidth : nil)
        .frame(maxWidth: showPreview ? PastePanel.listWidth : .infinity, maxHeight: .infinity)
        .onAppear { syncFromController() }
        .onReceive(controller.$displayedMatches) { matches = $0 }
        .onReceive(controller.$selectedID) { selectedID = $0 }
        .onReceive(controller.$showPreview) { showPreview = $0 }
        .onReceive(controller.$query) { query = $0 }
        .onReceive(controller.$filter) { filter = $0 }
        .onReceive(library.$isPaused) { isPaused = $0 }
        .onReceive(controller.$displayedMatchesRevision) { _ in
            controller.syncSelection(in: controller.currentMatches())
        }
    }

    private func syncFromController() {
        matches = controller.displayedMatches
        selectedID = controller.selectedID
        showPreview = controller.showPreview
        query = controller.query
        filter = controller.filter
        isPaused = library.isPaused
    }
}

private struct PastePanelPreviewColumn: View {
    let controller: PasteController
    let library: ClipboardLibrary
    @State private var showPreview = true
    @State private var selectedItem: PasteItem?

    var body: some View {
        HStack(spacing: 0) {
            if showPreview {
                Rectangle()
                    .fill(ModaTheme.separator)
                    .frame(width: 1)
                PreviewPane(
                    item: selectedItem,
                    controller: controller,
                    library: library
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onAppear { refresh() }
        .onReceive(controller.$showPreview) { showPreview = $0; refresh() }
        .onReceive(controller.$selectedID) { _ in refresh() }
        .onReceive(controller.$displayedMatches) { _ in refresh() }
    }

    private func refresh() {
        showPreview = controller.showPreview
        let next = controller.selectedItem(in: controller.currentMatches())
        if next?.id != selectedItem?.id
            || next?.contentHash != selectedItem?.contentHash
            || next?.charCount != selectedItem?.charCount {
            selectedItem = next
        }
    }
}

private struct PastePanelListHost: View {
    let matches: [PasteSearchMatch]
    let selectedID: UUID?
    let query: String
    let filter: PasteFilter
    let isPaused: Bool
    let controller: PasteController
    let library: ClipboardLibrary
    let hotKeys: HotKeyCenter<PasteHotKeyAction>
    let pointerTracker: PointerMovementTracker
    var searching: FocusState<Bool>.Binding

    var body: some View {
        if matches.isEmpty {
            emptyState
        } else {
            ScrollViewReader { scroll in
                ScrollView {
                    LazyVStack(spacing: 1) {
                        ForEach(matches.indices, id: \.self) { index in
                            let match = matches[index]
                            let item = match.item
                            PasteRow(
                                item: item,
                                index: index,
                                selected: item.id == selectedID,
                                highlightRanges: match.highlightRanges,
                                matchedTitle: match.matchedTitle,
                                controller: controller,
                                library: library,
                                onSelectFromPointer: {
                                    guard pointerTracker.movedRecently else { return }
                                    if controller.selectedID != item.id {
                                        controller.selectedID = item.id
                                    }
                                },
                                onTogglePin: {
                                    controller.togglePin(item)
                                    searching.wrappedValue = true
                                }
                            )
                            .id(item.id)
                        }
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 6)
                }
                .scrollIndicators(.automatic)
                .onReceive(controller.$lastKeyboardNavigationTick) { _ in
                    pointerTracker.suppressHover()
                    if let selectedID = controller.selectedID {
                        scroll.scrollTo(selectedID)
                    }
                }
                .onReceive(controller.$searchFocusRequestTick) { _ in
                    if let first = matches.first { scroll.scrollTo(first.item.id, anchor: .top) }
                }
                .onReceive(controller.$searchScrollTick) { _ in
                    if let first = matches.first { scroll.scrollTo(first.item.id, anchor: .top) }
                }
            }
        }
    }

    private var emptyState: some View {
        VStack {
            if !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                ModaEmptyState(
                    symbol: "magnifyingglass",
                    title: tr("没有匹配的记录", "No matching items"),
                    actionTitle: tr("清除搜索", "Clear search"),
                    onAction: {
                        controller.query = ""
                        searching.wrappedValue = true
                    }
                )
            } else if filter != .all {
                ModaEmptyState(
                    symbol: filter.symbol,
                    title: filter == .pinned
                        ? tr("还没有置顶的记录", "No pinned items yet")
                        : tr("暂无\(filter.title)记录", "No \(filter.title.lowercased()) yet"),
                    message: filter == .pinned
                        ? tr("按 ⌘P 或点击行右侧图钉固定常用内容。", "Press ⌘P or click the pin icon to keep frequent items here.")
                        : nil,
                    actionTitle: tr("查看全部", "Show all"),
                    onAction: {
                        controller.filter = .all
                        searching.wrappedValue = true
                    }
                )
            } else if isPaused {
                ModaEmptyState(
                    symbol: "pause.circle",
                    title: tr("记录已暂停", "Recording paused"),
                    actionTitle: tr("继续记录", "Resume recording"),
                    onAction: {
                        library.resumeRecording()
                        searching.wrappedValue = true
                    }
                )
            } else {
                let message: String = {
                    if let combo = hotKeys.bindings[.togglePanel] {
                        return tr("复制文本、链接、图片、文件或颜色后，按 \(combo.display) 查看。",
                                  "Copy text, a link, image, file or color, then press \(combo.display).")
                    }
                    return tr("复制文本、链接、图片、文件或颜色后，点击菜单栏图标查看。",
                              "Copy text, a link, image, file or color, then click the menu bar icon.")
                }()
                ModaEmptyState(
                    symbol: "doc.on.clipboard",
                    title: tr("还没有剪贴板记录", "No clipboard history yet"),
                    message: message
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct PastePanelPermissionStrip: View {
    let controller: PasteController
    @State private var pasteAccess = true
    @State private var dismissed = false

    var body: some View {
        VStack(spacing: 0) {
        if !pasteAccess && !dismissed {
            Rectangle()
                .fill(ModaTheme.separator)
                .frame(height: 1)
            HStack(spacing: 6) {
                Image(systemName: "hand.raised.circle")
                    .font(.system(size: 12))
                    .foregroundStyle(ModaTheme.textSecondary)
                    .accessibilityHidden(true)
                Text(tr("未开启自动粘贴（当前仅复制）", "Auto-paste disabled (copy only)"))
                    .font(.system(size: 11.5))
                    .foregroundStyle(ModaTheme.textSecondary)
                    .lineLimit(1)
                Text("·")
                    .font(.system(size: 11.5))
                    .foregroundStyle(ModaTheme.textTertiary)
                Button(tr("前往授权", "Grant Access")) {
                    _ = controller.requestPasteAccess()
                }
                .buttonStyle(.plain)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(ModaTheme.accentText)
                Spacer(minLength: 4)
                Button {
                    controller.permissionBannerDismissed = true
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(ModaTheme.textTertiary)
                        .frame(width: 18, height: 18)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(tr("关闭提示", "Dismiss"))
                .accessibilityLabel(tr("关闭提示", "Dismiss"))
            }
            .padding(.horizontal, 12)
            .frame(height: 28)
            .background(ModaTheme.surfaceWell.opacity(0.65))
        }
        Color.clear
            .frame(width: 0, height: 0)
            .onAppear {
                pasteAccess = controller.pasteAccess
                dismissed = controller.permissionBannerDismissed
            }
            .onReceive(controller.$pasteAccess) { pasteAccess = $0 }
            .onReceive(controller.$permissionBannerDismissed) { dismissed = $0 }
        }
    }
}

private struct PastePanelFooter: View {
    let controller: PasteController
    @State private var showPreview = true
    @State private var count = 0

    var body: some View {
        HStack(spacing: 8) {
            if showPreview {
                HStack(spacing: 10) {
                    shortcutHint("↩", tr("粘贴", "Paste"))
                    shortcutHint("⇧↩", tr("纯文本", "Plain"))
                    shortcutHint("⌘Y", tr("预览", "Quick Look"))
                    shortcutHint("⌘C", tr("复制", "Copy"))
                    shortcutHint("⌘P", tr("置顶", "Pin"))
                }
            } else {
                HStack(spacing: 8) {
                    shortcutHint("↩", tr("粘贴", "Paste"))
                    shortcutHint("⇧↩", tr("纯文本", "Plain"))
                    shortcutHint("⌘C", tr("复制", "Copy"))
                }
            }

            Spacer(minLength: 4)

            Text(tr("\(count) 条", count == 1 ? "1 item" : "\(count) items"))
                .font(.system(size: 11.5))
                .monospacedDigit()
                .foregroundStyle(ModaTheme.textTertiary)
                .lineLimit(1)
        }
        .padding(.horizontal, 12)
        .frame(height: 30)
        .onAppear {
            showPreview = controller.showPreview
            count = controller.displayedMatches.count
        }
        .onReceive(controller.$showPreview) { showPreview = $0 }
        .onReceive(controller.$displayedMatches) { count = $0.count }
    }

    private func shortcutHint(_ keys: String, _ label: String) -> some View {
        HStack(spacing: 3) {
            Text(verbatim: keys)
                .font(.system(size: 10.5, weight: .medium, design: .rounded))
                .foregroundStyle(ModaTheme.textSecondary)
                .padding(.horizontal, 4)
                .frame(minWidth: 18, minHeight: 16)
                .background(ModaTheme.surfaceWell, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
            Text(label)
                .font(.system(size: 11))
                .foregroundStyle(ModaTheme.textTertiary)
                .lineLimit(1)
        }
    }
}

private struct PastePanelQuickLookHost: View {
    let controller: PasteController
    let library: ClipboardLibrary
    @State private var item: PasteItem?

    var body: some View {
        Group {
            if let item {
                QuickLookOverlayView(item: item, controller: controller, library: library)
            }
        }
        .onAppear { refresh() }
        .onReceive(controller.$quickLookItemID) { _ in refresh() }
        .onReceive(controller.$displayedMatches) { _ in refresh() }
        .onReceive(library.$itemsRevision) { _ in
            controller.syncQuickLookState()
            refresh()
        }
    }

    private func refresh() {
        guard let id = controller.quickLookItemID else {
            item = nil
            return
        }
        item = controller.displayedMatches.first(where: { $0.item.id == id })?.item
            ?? library.items.first(where: { $0.id == id })
    }
}

// MARK: - Compact List Row (36-40pt)

private struct PasteRow: View {
    let item: PasteItem
    let index: Int
    let selected: Bool
    let highlightRanges: [Range<String.Index>]
    let matchedTitle: String
    let controller: PasteController
    let library: ClipboardLibrary
    let onSelectFromPointer: () -> Void
    let onTogglePin: () -> Void

    @ViewState private var hovered = false
    @ViewState private var thumbnailImage: NSImage?
    @ViewState private var sourceIcon: NSImage?
    @ViewState private var fileIcon: NSImage?

    private var pinTitle: String {
        item.isPinned ? tr("取消置顶", "Unpin") : tr("置顶", "Pin")
    }

    private var rowTitle: String {
        item.listDisplayTitle
    }

    private var hasValidHighlights: Bool {
        !highlightRanges.isEmpty && matchedTitle == rowTitle
    }

    private var highlightedTitle: AttributedString {
        let title = rowTitle
        var attr = AttributedString(title)
        guard matchedTitle == title else { return attr }
        for range in highlightRanges where range.lowerBound >= title.startIndex && range.upperBound <= title.endIndex {
            if let attrRange = Range(range, in: attr) {
                attr[attrRange].foregroundColor = ModaTheme.accentText
                attr[attrRange].backgroundColor = ModaTheme.accentFill.opacity(0.16)
                attr[attrRange].font = .system(size: 13, weight: .semibold)
            }
        }
        return attr
    }

    private var shortRelativeTime: String {
        let elapsed = max(0, Date().timeIntervalSince(item.lastUsedAt))
        if elapsed < 60 { return tr("刚刚", "now") }
        if elapsed < 3600 {
            let mins = Int(elapsed / 60)
            return tr("\(mins)分钟", "\(mins)m")
        }
        if elapsed < 86400 {
            let hours = Int(elapsed / 3600)
            return tr("\(hours)小时", "\(hours)h")
        }
        let days = Int(elapsed / 86400)
        return tr("\(days)天", "\(days)d")
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        HStack(spacing: 8) {
            leadingVisual
                .frame(width: 28)

            Text(hasValidHighlights ? highlightedTitle : AttributedString(rowTitle))
                .font(.system(size: 13, weight: selected ? .medium : .regular))
                .foregroundStyle(ModaTheme.textPrimary)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 5) {
                if item.isPinned {
                    Button(action: onTogglePin) {
                        Image(systemName: "pin.fill")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(ModaTheme.accentText)
                            .frame(width: 18, height: 18)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(pinTitle)
                    .accessibilityLabel(pinTitle)
                } else if hovered || selected {
                    Button(action: onTogglePin) {
                        Image(systemName: "pin")
                            .font(.system(size: 10))
                            .foregroundStyle(ModaTheme.textTertiary)
                            .frame(width: 18, height: 18)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(pinTitle)
                    .accessibilityLabel(pinTitle)
                }

                Text(verbatim: shortRelativeTime)
                    .font(.system(size: 10.5))
                    .monospacedDigit()
                    .foregroundStyle(ModaTheme.textTertiary)
                    .lineLimit(1)

                if index < 9 {
                    Text(verbatim: "⌘\(index + 1)")
                        .font(.system(size: 10, weight: .medium, design: .rounded))
                        .foregroundStyle(selected ? ModaTheme.accentText : ModaTheme.textTertiary.opacity(0.85))
                        .frame(width: 20, height: 16)
                        .background(
                            selected ? ModaTheme.accentFill.opacity(0.14) : Color.clear,
                            in: RoundedRectangle(cornerRadius: 4, style: .continuous)
                        )
                        .accessibilityHidden(true)
                }
            }
            .layoutPriority(1)
        }
        .padding(.horizontal, 8)
        .frame(height: item.kind == .image ? 40 : 36)
        .background(selected ? ModaTheme.selectedFill : Color.clear, in: shape)
        .contentShape(shape)
        .onTapGesture {
            controller.paste(item)
        }
        .onHover { isHovering in
            hovered = isHovering
            if isHovering {
                onSelectFromPointer()
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { controller.paste(item) }
        .accessibilityHint(tr("点击或按回车粘贴", "Click or press Return to paste"))
        .task(id: "\(library.persistsHistory)-\(item.thumbBlobPath ?? item.imageBlobPath ?? item.id.uuidString)") {
            guard item.kind == .image else { return }
            let loaded = await library.thumbnailCache.loadThumbnail(for: item, store: library.activeStore)
            if !Task.isCancelled { thumbnailImage = loaded }
        }
        .task(id: item.sourceBundleID ?? "") {
            guard let bundleID = item.sourceBundleID, !bundleID.isEmpty else {
                sourceIcon = nil
                return
            }
            if let cached = library.appIconCache.cachedIcon(for: bundleID) {
                sourceIcon = cached
                return
            }
            sourceIcon = nil
            let loaded = await library.appIconCache.loadIcon(for: bundleID)
            if !Task.isCancelled { sourceIcon = loaded }
        }
        .task(id: item.kind == .file ? item.filePaths.first ?? "" : "") {
            guard item.kind == .file, item.filePaths.count == 1, let path = item.filePaths.first else {
                fileIcon = nil
                return
            }
            fileIcon = nil
            let loaded: NSImage? = await Task.detached(priority: .utility) {
                guard FileManager.default.fileExists(atPath: path) else { return nil }
                return NSWorkspace.shared.icon(forFile: path)
            }.value
            if !Task.isCancelled { fileIcon = loaded }
        }
        .contextMenu {
            rowContextMenu
        }
    }

    @ViewBuilder
    private var leadingVisual: some View {
        switch item.kind {
        case .color:
            let swatch = item.colorHex.flatMap(ClipboardClassifier.nsColor(fromHex:)).map { Color(nsColor: $0) }
            if let swatch {
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(swatch)
                    .frame(width: 18, height: 18)
                    .overlay(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .strokeBorder(ModaTheme.separator, lineWidth: 0.75)
                    )
            } else {
                kindSymbolFallback
            }

        case .image:
            ZStack {
                if let thumbnailImage {
                    Image(nsImage: thumbnailImage)
                        .resizable()
                        .scaledToFill()
                } else {
                    Image(systemName: item.kind.symbol)
                        .font(.system(size: 12))
                        .foregroundStyle(ModaTheme.textTertiary)
                }
            }
            .frame(width: 28, height: 28)
            .background(ModaTheme.surfaceWell)
            .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(ModaTheme.separator, lineWidth: 0.5)
            )

        case .file:
            if let sourceIcon {
                Image(nsImage: sourceIcon)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 18, height: 18)
            } else if let fileIcon {
                Image(nsImage: fileIcon)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 18, height: 18)
            } else {
                kindSymbolFallback
            }

        case .link, .text:
            if let sourceIcon {
                Image(nsImage: sourceIcon)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 18, height: 18)
            } else {
                kindSymbolFallback
            }
        }
    }

    private var kindSymbolFallback: some View {
        Image(systemName: item.kind.symbol)
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(selected ? ModaTheme.accentText : ModaTheme.textSecondary)
            .frame(width: 18, height: 18)
    }

    @ViewBuilder
    private var rowContextMenu: some View {
        Button {
            controller.paste(item)
        } label: {
            Label(tr("粘贴 (↩)", "Paste (↩)"), systemImage: "doc.on.clipboard")
        }

        if item.kind == .text || item.kind == .link || item.kind == .color {
            Button {
                controller.paste(item, plainTextOnly: true)
            } label: {
                Label(tr("纯文本粘贴 (⇧↩)", "Paste Plain Text (⇧↩)"), systemImage: "text.alignleft")
            }
        }

        Button {
            controller.copyOnly(item)
        } label: {
            Label(tr("仅复制 (⌘C)", "Copy Only (⌘C)"), systemImage: "doc.on.doc")
        }

        Button {
            controller.toggleQuickLook(for: item)
        } label: {
            Label(tr("快速预览 (⌘Y)", "Quick Look (⌘Y)"), systemImage: "eye")
        }

        let stackShortcut = controller.hotKeys.bindings[.togglePasteStack].map { " (\($0.display))" } ?? ""
        Button {
            controller.enqueueToPasteStack(item)
        } label: {
            Label(tr("加入粘贴栈\(stackShortcut)", "Add to Paste Stack\(stackShortcut)"), systemImage: "square.stack.3d.up")
        }

        if item.kind == .text || item.kind == .link || item.kind == .color {
            Menu { transformMenuItems(for: item, controller: controller) } label: {
                Label(tr("转换并粘贴", "Transform & Paste"), systemImage: "wand.and.stars")
            }
        }

        Button(action: onTogglePin) {
            Label(
                item.isPinned ? tr("取消置顶 (⌘P)", "Unpin (⌘P)") : tr("置顶 (⌘P)", "Pin (⌘P)"),
                systemImage: item.isPinned ? "pin.slash" : "pin"
            )
        }

        if item.kind == .link, item.linkURL != nil {
            Divider()
            Button {
                controller.openLink(item)
            } label: {
                Label(tr("打开链接", "Open Link"), systemImage: "safari")
            }
        } else if item.kind == .file, !item.filePaths.isEmpty {
            Divider()
            Button {
                controller.revealInFinder(item)
            } label: {
                Label(tr("在访达中显示", "Reveal in Finder"), systemImage: "folder")
            }
        } else if item.kind == .image, item.imageBlobPath != nil {
            Divider()
            Button {
                controller.saveImage(item)
            } label: {
                Label(tr("保存图片…", "Save Image…"), systemImage: "square.and.arrow.down")
            }
        }

        Divider()

        Button(role: .destructive) {
            controller.delete(item)
        } label: {
            Label(item.isPinned ? tr("删除（请先取消置顶）", "Delete (unpin first)") : tr("删除 (⌘⌫)", "Delete (⌘⌫)"),
                  systemImage: "trash")
        }
        .disabled(item.isPinned)
    }
}

// MARK: - Right Live Detail Preview Pane

private struct PreviewPane: View {
    let item: PasteItem?
    let controller: PasteController
    let library: ClipboardLibrary

    @ViewState private var fullImage: NSImage?
    @ViewState private var imageByteSize: Int64?
    @ViewState private var loadedImageItemID: UUID?
    @ViewState private var resolvedItem: PasteItem?
    @ViewState private var fileMetadata: [String: (exists: Bool, size: Int64?)] = [:]
    @ViewState private var fileIcons: [String: NSImage] = [:]
    @ViewState private var sourceIcon: NSImage?

    var body: some View {
        Group {
            if let item {
                let displayItem = resolvedItem?.id == item.id ? (resolvedItem ?? item) : item
                VStack(spacing: 0) {
                    previewContent(for: displayItem)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

                    Rectangle()
                        .fill(ModaTheme.separator)
                        .frame(height: 1)

                    metadataBar(for: displayItem)
                }
                .task(id: "\(library.persistsHistory)-\(item.id.uuidString)-\(item.contentHash)-\(item.charCount)") {
                    resolvedItem = nil
                    let hydrated = await library.itemWithFullTextOffMain(item)
                    if !Task.isCancelled { resolvedItem = hydrated }
                }
                .task(id: "\(library.persistsHistory)-\(item.id.uuidString)-\(item.imageBlobPath ?? "")") {
                    fullImage = nil
                    imageByteSize = nil
                    loadedImageItemID = nil
                    fileMetadata = [:]
                    fileIcons = [:]
                    if item.kind == .image {
                        let loaded = await library.thumbnailCache.loadFullImage(for: item, store: library.activeStore)
                        if !Task.isCancelled {
                            fullImage = loaded.image
                            imageByteSize = loaded.byteSize
                            loadedImageItemID = item.id
                        }
                    } else if item.kind == .file {
                        let paths = item.filePaths
                        let loaded = await Task.detached(priority: .utility) { () -> ([String: (exists: Bool, size: Int64?)], [String: NSImage]) in
                            let fm = FileManager.default
                            var meta: [String: (exists: Bool, size: Int64?)] = [:]
                            var icons: [String: NSImage] = [:]
                            for path in paths {
                                let exists = fm.fileExists(atPath: path)
                                var size: Int64?
                                if exists {
                                    // 文件夹自身的字节数不是内容大小，不显示。
                                    if let attrs = try? fm.attributesOfItem(atPath: path),
                                       attrs[.type] as? FileAttributeType != .typeDirectory {
                                        size = (attrs[.size] as? NSNumber)?.int64Value
                                    }
                                    icons[path] = NSWorkspace.shared.icon(forFile: path)
                                }
                                meta[path] = (exists: exists, size: size)
                            }
                            return (meta, icons)
                        }.value
                        if !Task.isCancelled {
                            fileMetadata = loaded.0
                            fileIcons = loaded.1
                        }
                    }
                }
                .task(id: item.sourceBundleID ?? "") {
                    guard let bundleID = item.sourceBundleID, !bundleID.isEmpty else {
                        sourceIcon = nil
                        return
                    }
                    if let cached = library.appIconCache.cachedIcon(for: bundleID) {
                        sourceIcon = cached
                        return
                    }
                    sourceIcon = nil
                    let loaded = await library.appIconCache.loadIcon(for: bundleID)
                    if !Task.isCancelled { sourceIcon = loaded }
                }
            } else {
                ModaEmptyState(
                    symbol: "eye",
                    title: tr("没有可预览的内容", "Nothing to preview")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    @ViewBuilder
    private func previewContent(for item: PasteItem) -> some View {
        switch item.kind {
        case .text:
            textPreview(for: item)
        case .link:
            linkPreview(for: item)
        case .image:
            imagePreview(for: item)
        case .color:
            colorPreview(for: item)
        case .file:
            filePreview(for: item)
        }
    }

    private func textPreview(for item: PasteItem) -> some View {
        let isCode = item.looksLikeCode
        return ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text(verbatim: item.previewText)
                    .font(isCode
                          ? .system(size: 12, design: .monospaced)
                          : .system(size: 13))
                    .foregroundStyle(ModaTheme.textPrimary)
                    .lineSpacing(3)
                    .textSelection(.enabled)
                if item.isPreviewTruncated {
                    Text(tr("仅预览前 \(PasteItem.previewTextLimit) 个字符，粘贴时仍为全文。",
                            "Showing the first \(PasteItem.previewTextLimit) characters. Pasting uses the full text."))
                        .font(.system(size: 11.5))
                        .foregroundStyle(ModaTheme.textSecondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .padding(14)
        }
    }

    private func linkPreview(for item: PasteItem) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 10) {
                    Image(systemName: "globe")
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(ModaTheme.accentText)
                        .frame(width: 34, height: 34)
                        .background(ModaTheme.selectedFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))

                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: item.linkDomainSummary ?? tr("链接", "Link"))
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(ModaTheme.textPrimary)
                            .lineLimit(1)
                        if let scheme = item.linkURL?.scheme?.uppercased() {
                            Text(verbatim: scheme)
                                .font(.system(size: 11, weight: .medium, design: .monospaced))
                                .foregroundStyle(ModaTheme.textTertiary)
                        }
                    }

                    Spacer(minLength: 4)

                    if item.linkURL != nil {
                        Button(tr("打开链接", "Open Link")) {
                            controller.openLink(item)
                        }
                        .buttonStyle(ActionStyle(size: .small))
                    }
                }
                .padding(10)
                .background(ModaTheme.surfaceWell.opacity(0.65), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .strokeBorder(ModaTheme.separator, lineWidth: 0.75)
                )

                Text(verbatim: item.text)
                    .font(.system(size: 12.5, design: .monospaced))
                    .foregroundStyle(ModaTheme.accentText)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .background(ModaTheme.surfaceElevated.opacity(0.45), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(ModaTheme.separator, lineWidth: 0.5)
                    )
            }
            .padding(14)
        }
    }

    private func imagePreview(for item: PasteItem) -> some View {
        let loaded = loadedImageItemID == item.id
        return VStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(ModaTheme.surfaceWell.opacity(0.6))
                if loaded, let fullImage {
                    Image(nsImage: fullImage)
                        .resizable()
                        .scaledToFit()
                        .padding(8)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                } else if !loaded {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    VStack(spacing: 6) {
                        Image(systemName: "photo.badge.exclamationmark")
                            .font(.system(size: 22))
                            .foregroundStyle(ModaTheme.textTertiary)
                        Text(tr("无法加载图片预览", "Unable to load image preview"))
                            .font(.system(size: 12))
                            .foregroundStyle(ModaTheme.textSecondary)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(ModaTheme.separator, lineWidth: 0.75)
            )

            HStack(spacing: 8) {
                if let dimensions = item.dimensionsLabel {
                    Text(verbatim: dimensions)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(ModaTheme.textSecondary)
                }
                if loaded, let imageByteSize {
                    Text("·").foregroundStyle(ModaTheme.textTertiary)
                    Text(verbatim: ByteCountFormatter.string(fromByteCount: imageByteSize, countStyle: .file))
                        .font(.system(size: 11.5))
                        .foregroundStyle(ModaTheme.textSecondary)
                }
                Spacer(minLength: 4)
                if item.imageBlobPath != nil {
                    Button(tr("保存图片…", "Save Image…")) {
                        controller.saveImage(item)
                    }
                    .buttonStyle(ActionStyle(size: .small))
                }
            }
        }
        .padding(14)
    }

    private func colorPreview(for item: PasteItem) -> some View {
        let hex = item.colorHex ?? item.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let color = ClipboardClassifier.nsColor(fromHex: hex).map { Color(nsColor: $0) }
        let formats = ClipboardClassifier.colorFormats(fromHex: hex)

        return ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(color ?? ModaTheme.surfaceWell)
                    .frame(height: 132)
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(ModaTheme.separator, lineWidth: 0.75)
                    )

                if let formats {
                    VStack(spacing: 6) {
                        colorFormatRow("HEX", formats.hex)
                        colorFormatRow("RGB", formats.rgb)
                        colorFormatRow("HSL", formats.hsl)
                    }
                } else {
                    Text(verbatim: item.text)
                        .font(.system(size: 13, design: .monospaced))
                        .textSelection(.enabled)
                }
            }
            .padding(14)
        }
    }

    private func colorFormatRow(_ label: String, _ value: String) -> some View {
        Button {
            controller.copyRawString(value, message: tr("已复制 \(value)", "Copied \(value)"))
        } label: {
            HStack {
                Text(verbatim: label)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(ModaTheme.textTertiary)
                    .frame(width: 36, alignment: .leading)
                Text(verbatim: value)
                    .font(.system(size: 12.5, design: .monospaced))
                    .foregroundStyle(ModaTheme.textPrimary)
                Spacer(minLength: 4)
                Image(systemName: "doc.on.doc")
                    .font(.system(size: 11))
                    .foregroundStyle(ModaTheme.textTertiary)
            }
            .padding(.horizontal, 10)
            .frame(height: 32)
            .background(ModaTheme.surfaceWell.opacity(0.6), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(ModaTheme.separator, lineWidth: 0.5)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(tr("点击复制 \(label)", "Click to copy \(label)"))
    }

    private func filePreview(for item: PasteItem) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(item.filePaths, id: \.self) { path in
                    let meta = fileMetadata[path]
                    let exists = meta?.exists ?? true
                    let url = URL(fileURLWithPath: path)
                    HStack(spacing: 10) {
                        if let icon = fileIcons[path] {
                            Image(nsImage: icon)
                                .resizable()
                                .scaledToFit()
                                .frame(width: 28, height: 28)
                        } else if !exists {
                            Image(systemName: "doc.questionmark")
                                .font(.system(size: 18))
                                .foregroundStyle(ModaTheme.warning)
                                .frame(width: 28, height: 28)
                        } else {
                            Image(systemName: "doc")
                                .font(.system(size: 18))
                                .foregroundStyle(ModaTheme.textTertiary)
                                .frame(width: 28, height: 28)
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: url.lastPathComponent)
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(ModaTheme.textPrimary)
                                .lineLimit(1)
                            Text(verbatim: path)
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(ModaTheme.textTertiary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        Spacer(minLength: 4)
                        if !exists {
                            Text(tr("找不到", "Missing"))
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(ModaTheme.warning)
                        } else if let size = meta?.size {
                            Text(verbatim: ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
                                .font(.system(size: 11))
                                .foregroundStyle(ModaTheme.textSecondary)
                                .monospacedDigit()
                        }
                    }
                    .padding(8)
                    .background(ModaTheme.surfaceWell.opacity(0.6), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(ModaTheme.separator, lineWidth: 0.5)
                    )
                }

                if !item.filePaths.isEmpty {
                    Button(tr("在访达中显示", "Reveal in Finder")) {
                        controller.revealInFinder(item)
                    }
                    .buttonStyle(ActionStyle(size: .small))
                    .padding(.top, 4)
                }
            }
            .padding(14)
        }
    }

    // MARK: - Metadata Bar

    private func metadataBar(for item: PasteItem) -> some View {
        HStack(spacing: 8) {
            HStack(spacing: 5) {
                if let sourceIcon {
                    Image(nsImage: sourceIcon)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 14, height: 14)
                } else {
                    Image(systemName: item.kind.symbol)
                        .font(.system(size: 11))
                        .foregroundStyle(ModaTheme.textTertiary)
                }
                Text(verbatim: item.sourceApp ?? tr("未知来源", "Unknown"))
                    .font(.system(size: 11))
                    .foregroundStyle(ModaTheme.textSecondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 6)

            Text(verbatim: itemMetric(for: item))
                .font(.system(size: 11))
                .foregroundStyle(ModaTheme.textTertiary)
                .monospacedDigit()
                .lineLimit(1)

            Text("·")
                .font(.system(size: 11))
                .foregroundStyle(ModaTheme.textTertiary)

            Text(item.lastUsedAt, format: .dateTime.month().day().hour().minute())
                .font(.system(size: 11))
                .foregroundStyle(ModaTheme.textTertiary)
                .monospacedDigit()
                .lineLimit(1)

            if item.kind == .text || item.kind == .link || item.kind == .color {
                Menu { transformMenuItems(for: item, controller: controller) } label: {
                    Image(systemName: "wand.and.stars").font(.system(size: 11, weight: .medium)).foregroundStyle(ModaTheme.textSecondary).frame(width: 20, height: 20)
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help(tr("转换并粘贴", "Transform & Paste"))
            }

            IconAction(title: tr("快速预览 (⌘Y)", "Quick Look (⌘Y)"), symbol: "eye") { controller.toggleQuickLook(for: item) }
        }
        .padding(.horizontal, 12)
        .frame(height: 30)
    }

    private func itemMetric(for item: PasteItem) -> String {
        switch item.kind {
        case .text, .link:
            let lines = item.lineCount
            return tr("\(item.charCount) 字符 · \(lines) 行", "\(item.charCount) chars · \(lines) ln")
        case .image:
            if let dimensions = item.dimensionsLabel {
                return dimensions
            }
            return tr("图片", "Image")
        case .file:
            let count = item.filePaths.count
            return tr("\(count) 个文件", count == 1 ? "1 file" : "\(count) files")
        case .color:
            return item.colorHex ?? tr("颜色", "Color")
        }
    }
}

@MainActor @ViewBuilder
private func transformMenuItems(for item: PasteItem, controller: PasteController) -> some View {
    ForEach(ClipboardTransformKind.allCases) { kind in
        Button { controller.pasteTransformed(item, transform: kind) } label: {
            Label("\(kind.title) (\(kind.shortcutDisplay))", systemImage: kind.symbol)
        }
    }
}
