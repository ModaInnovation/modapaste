import AppKit
import ModaAppCore
import ModaDesign
import Quartz
import SwiftUI

final class ShelfPanel: ModaFloatingPanel {
    weak var shelf: DropShelf?

    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown && !allowsKeyFocus {
            allowsKeyFocus = true
            makeKey()
        }
        if event.type == .keyDown, shelf?.handleKey(event) == true { return }
        super.sendEvent(event)
    }
}

/// 同一次按下在超过拖动阈值后只启动原生拖放，否则按原来的单击动作处理。
struct ShelfDragArea: NSViewRepresentable {
    let click: (NSEvent.ModifierFlags) -> Void
    let drag: (NSView, NSEvent) -> Void

    func makeNSView(context: Context) -> Area { Area() }
    func updateNSView(_ view: Area, context: Context) { view.actions = self }

    final class Area: NSView {
        var actions: ShelfDragArea?

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? {
            if NSApp.currentEvent?.type == .rightMouseDown { return nil }
            return super.hitTest(point)
        }

        override func mouseDown(with event: NSEvent) {
            guard let window, let actions else { return }
            let start = event.locationInWindow
            while let next = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
                let point = next.locationInWindow
                if next.type == .leftMouseUp {
                    if bounds.contains(convert(point, from: nil)) { actions.click(event.modifierFlags) }
                    return
                }
                if hypot(start.x - point.x, start.y - point.y) >= 4 {
                    actions.drag(self, event)
                    return
                }
            }
        }
    }
}

struct ShelfView: View {
    @ObservedObject var shelf: DropShelf
    private static let dragInset: CGFloat = 8

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 5) {
                Image(systemName: "tray.full").foregroundStyle(ModaTheme.accentText)
                Text(tr("暂存架", "Drop Shelf")).fontWeight(.semibold)
                if !shelf.items.isEmpty {
                    Text(verbatim: "\(shelf.items.count)").monospacedDigit().foregroundStyle(ModaTheme.textSecondary)
                }
                Spacer()
                IconAction(title: shelf.locked ? tr("解锁", "Unlock") : tr("锁定并保留拖出的内容", "Lock and keep dragged items"),
                           symbol: shelf.locked ? "lock.fill" : "lock.open", active: shelf.locked) {
                    shelf.locked.toggle()
                }
                IconAction(title: tr("收起（Esc）", "Hide (Esc)"), symbol: "xmark") { shelf.hide() }
            }
            .padding(.horizontal, 12).frame(height: 42)
            .contentShape(Rectangle())
            .gesture(WindowDragGesture())

            if shelf.items.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "square.and.arrow.down").font(.system(size: 24))
                    Text(tr("拖入文件、图片、文本或链接", "Drop files, images, text or links"))
                }
                .foregroundStyle(shelf.targeted ? ModaTheme.accentText : ModaTheme.textSecondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(ModaTheme.surfaceWell, in: RoundedRectangle(cornerRadius: 9))
                .padding(.horizontal, 10).padding(.bottom, 10)
            } else {
                ScrollViewReader { reader in
                    ScrollView {
                        LazyVStack(spacing: 2) {
                            ForEach(shelf.items) { entry in
                                ShelfRow(shelf: shelf, entry: entry)
                            }
                        }
                    }
                    .padding(.horizontal, Self.dragInset)
                    .onChange(of: shelf.selection) { _, ids in
                        if let id = ids.first, ids.count == 1 { reader.scrollTo(id) }
                    }
                    .onChange(of: shelf.items.count) { old, new in
                        if new > old, let id = shelf.items.last?.id { reader.scrollTo(id) }
                    }
                }
                Divider()
                controls
            }
        }
        .font(.system(size: 13))
        .foregroundStyle(ModaTheme.textPrimary)
        .background(ModaTheme.canvas.opacity(0.58))
        .overlay(alignment: .leading) { dragHandle.frame(width: Self.dragInset) }
        .overlay(alignment: .trailing) { dragHandle.frame(width: Self.dragInset) }
        .overlay(alignment: .bottom) { dragHandle.frame(height: Self.dragInset) }
        .overlay {
            if shelf.targeted {
                RoundedRectangle(cornerRadius: PastePanel.panelCornerRadius)
                    .strokeBorder(ModaTheme.accentFill, lineWidth: 2).allowsHitTesting(false)
            }
        }
    }

    private var dragHandle: some View {
        Color.clear.contentShape(Rectangle()).gesture(WindowDragGesture())
    }

    private var controls: some View {
        HStack(spacing: 2) {
            Label(tr("拖出全部", "Drag all"), systemImage: "hand.draw")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(ModaTheme.accentText)
                .padding(.horizontal, 8).frame(height: 28)
                .background(ModaTheme.selectedFill, in: RoundedRectangle(cornerRadius: 7))
                .overlay {
                    ShelfDragArea(click: { _ in shelf.selectAll() }) { view, event in
                        shelf.beginDrag(shelf.items, fromShelf: true, view: view, event: event)
                    }
                }
            Spacer()
            IconAction(title: tr("预览（空格）", "Preview (Space)"), symbol: "eye", action: shelf.togglePreview)
            IconAction(title: tr("复制（⌘C）", "Copy (⌘C)"), symbol: "doc.on.doc", action: shelf.copySelection)
            IconAction(title: tr("加入粘贴栈（回车）", "Add to Paste Stack (Return)"),
                       symbol: "square.stack.3d.up", action: shelf.enqueue)
            IconAction(title: tr("分享", "Share"), symbol: "square.and.arrow.up", action: shelf.share)
            IconAction(title: tr("清空暂存架（⌘⌫）", "Clear Drop Shelf (⌘⌫)"), symbol: "trash", action: shelf.clear)
        }
        .padding(.horizontal, 10).frame(height: 45)
    }
}

private struct ShelfRow: View {
    @ObservedObject var shelf: DropShelf
    let entry: ShelfItem
    @ViewState private var thumbnail: NSImage?
    private var selected: Bool { shelf.selection.contains(entry.id) }

    var body: some View {
        HStack(spacing: 4) {
            HStack(spacing: 9) {
                Group {
                    if let thumbnail {
                        Image(nsImage: thumbnail).resizable().scaledToFit()
                    } else {
                        Image(systemName: entry.item.kind.symbol).foregroundStyle(ModaTheme.accentText)
                    }
                }
                .frame(width: 28, height: 28)
                Text(verbatim: entry.item.listDisplayTitle)
                    .lineLimit(1).truncationMode(.middle)
                    .fontWeight(selected ? .medium : .regular)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if selected { Image(systemName: "checkmark").foregroundStyle(ModaTheme.accentText) }
            }
            .frame(height: 38)
            .overlay {
                ShelfDragArea(click: { shelf.select(entry.id, modifiers: $0) }) { view, event in
                    shelf.beginDrag(selected ? shelf.selected : [entry], fromShelf: true, view: view, event: event)
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(selected ? [.isSelected, .isButton] : .isButton)
            .accessibilityAction { shelf.select(entry.id) }
            IconAction(title: tr("移除", "Remove"), symbol: "minus.circle") { shelf.remove([entry.id]) }
        }
        .padding(.leading, 8).padding(.trailing, 3)
        .background(selected ? ModaTheme.selectedFill : ModaTheme.surfaceElevated.opacity(0.65),
                    in: RoundedRectangle(cornerRadius: 8))
        .task(id: entry.id) {
            guard entry.url != nil else { return }
            thumbnail = await Task.detached(priority: .userInitiated) { [entry] in entry.thumbnail() }.value
        }
    }
}

struct ShelfPreview: View {
    @ObservedObject var shelf: DropShelf

    var body: some View {
        if let entry = shelf.selected.first {
            if let url = entry.url {
                FilePreview(url: url)
            } else {
                ScrollView {
                    Text(verbatim: entry.item.text).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading).padding()
                }
            }
        }
    }

    private struct FilePreview: NSViewRepresentable {
        let url: URL
        func makeNSView(context: Context) -> QLPreviewView { QLPreviewView(frame: .zero, style: .normal)! }
        func updateNSView(_ view: QLPreviewView, context: Context) { view.previewItem = url as NSURL }
    }
}

extension ShelfItem {
    @MainActor
    func dragPreview() -> NSImage {
        if let image = thumbnail() { return image }
        let label = Label(item.listDisplayTitle, systemImage: item.kind.symbol)
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(ModaTheme.textPrimary)
            .lineLimit(1)
            .frame(maxWidth: 190, alignment: .leading)
            .padding(10)
            .background(ModaTheme.surfaceElevated, in: RoundedRectangle(cornerRadius: 9))
        let renderer = ImageRenderer(content: label)
        renderer.scale = NSScreen.main?.backingScaleFactor ?? 2
        return renderer.nsImage ?? NSImage(size: NSSize(width: 32, height: 32))
    }
}
