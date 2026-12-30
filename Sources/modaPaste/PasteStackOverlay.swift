import AppKit
import ModaAppCore
import ModaDesign
import ModaHotKey
import SwiftUI

enum PasteStackOverlayPlacement: String, CaseIterable {
    case bottomRight, bottomLeft, right, left

    static let storageKey = "modaPaste.stackOverlayPlacement"

    var title: String {
        switch self {
        case .bottomRight: tr("右下角", "Bottom right")
        case .bottomLeft: tr("左下角", "Bottom left")
        case .right: tr("右侧居中", "Center right")
        case .left: tr("左侧居中", "Center left")
        }
    }

    func frame(in visibleFrame: CGRect, size: CGSize, avoiding panel: CGRect? = nil) -> CGRect {
        let margin: CGFloat = 14
        let area = visibleFrame.insetBy(dx: margin, dy: margin)
        let width = min(size.width, area.width)
        let height = min(size.height, area.height)
        let x = self == .left || self == .bottomLeft ? area.minX : area.maxX - width
        let y = self == .left || self == .right ? area.midY - height / 2 : area.minY
        var frame = CGRect(x: x, y: y, width: width, height: height)
        if let panel, frame.intersects(panel) {
            if panel.maxY + margin + height <= area.maxY {
                frame.origin.y = panel.maxY + margin
            } else if panel.minY - margin - height >= area.minY {
                frame.origin.y = panel.minY - margin - height
            }
        }
        return frame
    }
}

struct PasteStackOverlay: View {
    @ObservedObject var stack: PasteStack
    @ObservedObject var hotKeys: HotKeyCenter<PasteHotKeyAction>
    @ObservedObject var commandV: StackCommandV

    static let rowLimit = 5
    private static let rowHeight: CGFloat = 27
    private static let headerHeight: CGFloat = 28
    private static let padding: CGFloat = 8

    static func size(count: Int) -> CGSize {
        let rows = max(1, min(count, rowLimit))
        return CGSize(width: 268, height: headerHeight + rowHeight * CGFloat(rows) + 2 * padding)
    }

    static func makePanel(
        stack: PasteStack, hotKeys: HotKeyCenter<PasteHotKeyAction>, commandV: StackCommandV
    ) -> ModaFloatingPanel {
        let panel = ModaFloatingPanel(
            contentSize: size(count: stack.count),
            cornerRadius: PastePanel.panelCornerRadius,
            style: .adaptive(material: .popover),
            allowsKeyFocus: false,
            dismissOnResignKey: false,
            dismissOnOutsideClick: false
        ) {
            PasteStackOverlay(stack: stack, hotKeys: hotKeys, commandV: commandV)
                .appLocale()
                .modaAppearance()
        }
        panel.ignoresMouseEvents = true
        panel.alphaValue = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency ? 1 : 0.94
        return panel
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "square.stack.3d.up.fill")
                    .foregroundStyle(ModaTheme.accentText)
                Text(tr("粘贴栈", "Paste Stack"))
                Text(verbatim: "\(stack.count)")
                    .monospacedDigit()
                    .foregroundStyle(ModaTheme.accentText)
                Spacer()
                Text(stack.order == .fifo ? tr("按复制顺序", "Oldest first") : tr("倒序粘贴", "Newest first"))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(ModaTheme.textSecondary)
            }
            .font(.system(size: 12, weight: .semibold))
            .padding(.horizontal, 7)
            .frame(height: Self.headerHeight)

            if stack.isEmpty {
                Text(tr("复制多项，再逐项粘贴", "Copy several, paste one by one"))
                    .foregroundStyle(ModaTheme.textSecondary)
                    .padding(.horizontal, 7)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .frame(height: Self.rowHeight)
            } else {
                // 同一条历史记录可以多次入栈，以粘贴顺序区分各行。
                let items = stack.upcomingItems(limit: Self.rowLimit)
                ForEach(items.indices, id: \.self) { index in
                    row(items[index], isNext: index == 0)
                }
            }
        }
        .padding(Self.padding)
        .font(.system(size: 12))
        .foregroundStyle(ModaTheme.textPrimary)
        .lineLimit(1)
    }

    @ViewBuilder
    private var shortcut: some View {
        if commandV.targetPID != nil {
            KeyCap(text: StackCommandV.combo.display, compact: true).fixedSize()
        } else if let combo = hotKeys.bindings[.pasteNextFromStack] {
            KeyCap(text: combo.display, compact: true).fixedSize()
        }
    }

    private func row(_ item: PasteItem, isNext: Bool) -> some View {
        HStack(spacing: 7) {
            Image(systemName: item.kind.symbol)
                .font(.system(size: 11, weight: .medium))
                .frame(width: 14)
                .foregroundStyle(isNext ? ModaTheme.accentText : ModaTheme.textSecondary)
            Text(verbatim: item.listDisplayTitle)
                .fontWeight(isNext ? .semibold : .regular)
                .frame(maxWidth: .infinity, alignment: .leading)
            if isNext { shortcut }
        }
        .padding(.horizontal, 7)
        .frame(height: Self.rowHeight)
        .background(isNext ? ModaTheme.selectedFill : Color.clear, in: RoundedRectangle(cornerRadius: 7))
    }
}
