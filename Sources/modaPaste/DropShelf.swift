import AppKit
import Carbon.HIToolbox
import ModaAppCore
import ModaDesign
import SwiftUI

@MainActor
final class DropShelf: NSObject, ObservableObject, NSWindowDelegate, NSDraggingDestination, NSDraggingSource {
    let monitor = ShelfDragMonitor()
    private weak var controller: PasteController?
    private(set) var panel: ShelfPanel?
    private var preview: ShelfPanel?
    private var automaticPresentation = false
    private var pendingDismissal: DispatchWorkItem?
    private var generation = 0
    private var drag: (items: [ShelfItem], fromShelf: Bool)?
    private var focusTarget: NSRunningApplication?
    private var incomingBundleID: String?
    private var anchor: UUID?
    @Published private(set) var items: [ShelfItem] = []
    @Published private(set) var selection: Set<UUID> = []
    @Published var locked = false
    @Published private(set) var targeted = false

    init(controller: PasteController) {
        self.controller = controller
        super.init()
        NotificationCenter.default.addObserver(
            self, selector: #selector(restoreDropFocus), name: NSApplication.didBecomeActiveNotification, object: nil
        )
    }

    var selected: [ShelfItem] {
        selection.isEmpty ? items : items.filter { selection.contains($0.id) }
    }

    var triggerMode: ShelfTriggerMode { controller?.shelfTriggerMode ?? .manual }

    func updateMonitoring() {
        // 手动打开时也要记录拖动起点，关闭自动呼出只影响手势触发。
        if triggerMode != .manual || panel != nil { monitor.start(self) } else { monitor.stop() }
    }

    func show(near point: CGPoint = NSEvent.mouseLocation, automatic: Bool = false) {
        guard let screen = ModaFloatingPanel.activeScreen(for: point) else { return }
        pendingDismissal?.cancel()
        if panel == nil {
            let panel = ShelfPanel(contentSize: size, cornerRadius: PastePanel.panelCornerRadius,
                                   dismissOnResignKey: false, dismissOnOutsideClick: false) {
                ShelfView(shelf: self).appLocale().modaAppearance()
            }
            panel.delegate = self
            panel.registerForDraggedTypes(ShelfItem.dragTypes)
            panel.alphaValue = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency ? 1 : 0.96
            panel.shelf = self
            self.panel = panel
            updateMonitoring()
        }
        guard let panel else { return }
        panel.allowsKeyFocus = !automatic || panel.isKeyWindow
        automaticPresentation = automatic && (!panel.isVisible || automaticPresentation)
        let keepPosition = automatic && panel.isVisible && panel.screen == screen && (locked || triggerMode == .onDrag)
        if !keepPosition {
            let frame = ShelfTrigger.frame(near: point, size: size, visibleFrame: screen.visibleFrame,
                                           mode: automatic ? triggerMode : .manual)
            panel.setFrame(frame, display: true)
        }
        panel.show(makeKey: !automatic)
    }

    private var size: CGSize {
        CGSize(width: 314, height: items.isEmpty ? 148 : 88 + 40 * CGFloat(min(6, items.count)))
    }

    private func resize() {
        guard let panel, panel.isVisible, let screen = panel.screen else { return }
        let origin = CGPoint(x: panel.frame.minX, y: panel.frame.maxY - size.height)
        panel.setFrame(ModaPanelPlacement.clamp(origin, size: size, in: screen.visibleFrame), display: true)
    }

    func hide() {
        pendingDismissal?.cancel()
        pendingDismissal = nil
        preview?.dismiss()
        preview = nil
        panel?.close()
        panel = nil
        focusTarget = nil
        incomingBundleID = nil
        if triggerMode == .manual { monitor.stop() }
        targeted = false
        automaticPresentation = false
    }

    func reset() {
        clear()
        hide()
        locked = false
    }

    func finishAutomaticPresentation() {
        guard automaticPresentation else { return }
        pendingDismissal?.cancel()
        let dismissal = DispatchWorkItem { [weak self] in
            guard let self, self.automaticPresentation, self.items.isEmpty, !self.locked else { return }
            self.hide()
        }
        pendingDismissal = dismissal
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: dismissal)
    }

    func selectAll() { selection = Set(items.map(\.id)) }

    func select(_ id: UUID, modifiers: NSEvent.ModifierFlags = []) {
        if modifiers.contains(.shift), let anchor, let start = items.firstIndex(where: { $0.id == anchor }),
           let end = items.firstIndex(where: { $0.id == id }) {
            selection = Set(items[min(start, end)...max(start, end)].map(\.id))
        } else {
            if modifiers.contains(.command) {
                selection.formSymmetricDifference([id])
            } else {
                selection = [id]
            }
            anchor = id
        }
    }

    func remove(_ ids: Set<UUID>) {
        items.removeAll { ids.contains($0.id) }
        selection.subtract(ids)
        if let anchor, ids.contains(anchor) { self.anchor = nil }
        preview?.dismiss()
        preview = nil
        if items.isEmpty && !locked { hide() } else { resize() }
    }

    func clear() {
        generation &+= 1
        remove(Set(items.map(\.id)))
    }

    @discardableResult
    func append(_ batch: [ShelfItem]) -> Bool {
        guard let library = controller?.library, !batch.isEmpty,
              batch.allSatisfy({ $0.isAvailable && library.allowsTransfer($0.item) }) else { return false }
        items += batch
        selection.removeAll()
        anchor = nil
        automaticPresentation = false
        resize()
        return true
    }

    func copySelection() {
        guard controller?.library.copyShelf(selected) == true else {
            controller?.showShelfMessage(tr("无法复制，请检查文件和隐私设置", "Could not copy. Check files and privacy settings."), warning: true)
            return
        }
        controller?.showShelfMessage(tr("已复制到剪贴板", "Copied to clipboard"))
    }

    func enqueue() {
        guard let controller else { return }
        guard controller.pasteStack.enqueueShelf(selected, library: controller.library) else {
            controller.showShelfMessage(tr("请检查文件、隐私设置或粘贴栈容量", "Check files, privacy settings or stack capacity"), warning: true)
            return
        }
        controller.closePanel()
    }

    func share() {
        guard let view = panel?.contentView, let library = controller?.library,
              selected.allSatisfy({ $0.isAvailable && library.allowsTransfer($0.item) }) else { NSSound.beep(); return }
        let picker = NSSharingServicePicker(items: selected.map(\.shareValue))
        picker.delegate = self
        selected.forEach { $0.folder?.allowDeferredRead() }
        picker.show(relativeTo: view.bounds, of: view, preferredEdge: .minY)
    }

    func togglePreview() {
        if let preview {
            preview.dismiss()
            self.preview = nil
            panel?.makeKey()
            return
        }
        guard let entry = selected.first, entry.isAvailable else { NSSound.beep(); return }
        if selection.isEmpty { select(entry.id) }
        let preview = ShelfPanel(contentSize: CGSize(width: 560, height: 390), dismissOnOutsideClick: true) {
            ShelfPreview(shelf: self).appLocale().modaAppearance()
        }
        preview.shelf = self
        preview.onDismiss = { [weak self] in self?.preview = nil }
        preview.positionCentered(on: panel?.screen)
        self.preview = preview
        preview.show()
    }

    func handleKey(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(PasteKeyCommandResolver.relevantModifierMask)
        if event.isARepeat && ![kVK_DownArrow, kVK_UpArrow].contains(Int(event.keyCode)) { return true }
        switch (Int(event.keyCode), flags) {
        case (kVK_Escape, []), (kVK_ANSI_W, .command):
            if preview != nil { togglePreview() } else { hide() }
        case (kVK_Space, []), (kVK_ANSI_Y, .command): togglePreview()
        case (kVK_ANSI_A, .command): selectAll()
        case (kVK_ANSI_C, .command): copySelection()
        case (kVK_Return, []): enqueue()
        case (kVK_Delete, .command): clear()
        case (kVK_Delete, []) where !selection.isEmpty: remove(selection)
        case (kVK_UpArrow, _), (kVK_DownArrow, _):
            guard !items.isEmpty else { return true }
            let down = Int(event.keyCode) == kVK_DownArrow
            let indices = items.indices.filter { selection.contains(items[$0].id) }
            let index = down ? min(items.count - 1, (indices.last ?? -1) + 1) : max(0, (indices.first ?? items.count) - 1)
            select(items[index].id, modifiers: flags)
        default: return false
        }
        return true
    }

    // MARK: - 接收拖放

    func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard sender.draggingSourceOperationMask.contains(.copy), drag?.fromShelf != true else { return [] }
        focusTarget = NSWorkspace.shared.frontmostApplication
        // 跨应用拖放的 draggingSource 为空，且全局鼠标抬起事件可能先于实际接收。
        incomingBundleID = sender.draggingSource == nil ? monitor.sourceBundleID : Bundle.main.bundleIdentifier
        targeted = true
        return .copy
    }

    func draggingExited(_ sender: NSDraggingInfo?) {
        restoreDropFocus()
        targeted = false
        focusTarget = nil
        incomingBundleID = nil
    }

    func draggingEnded(_ sender: NSDraggingInfo) {
        draggingExited(sender)
        monitor.endDrag()
    }

    // AppKit 可能在拖动悬停时激活接收方，及时将焦点交还给进入暂存架前的应用。
    @objc private func restoreDropFocus() {
        guard NSApp.isActive, let source = focusTarget, source != .current, !source.isTerminated else { return }
        NSApp.yieldActivation(to: source)
        source.activate(from: .current, options: [])
    }

    func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        targeted = false
        if let drag { return !drag.fromShelf && append(drag.items) }
        return receive(sender.draggingPasteboard, sourceBundleID: incomingBundleID)
    }

    func receive(_ board: NSPasteboard, sourceBundleID: String? = nil) -> Bool {
        guard let library = controller?.library else { return false }
        let bundleID = PrivacyPolicy.resolveSourceBundleID(pasteboard: board, frontmostBundleID: sourceBundleID)
        guard !PrivacyPolicy.shouldBlock(pasteboard: board, sourceBundleID: bundleID,
                                          filterSensitiveContent: library.filterSensitiveContent,
                                          customIgnoredBundleIDs: Set(library.ignoredBundleIDs)) else { return false }
        do {
            // 每个拖放项只读一次，让普通内容和异步文件共用原始下标。
            let values = board.readObjects(forClasses: [NSFilePromiseReceiver.self, NSPasteboardItem.self]) ?? []
            var promises: [(index: Int, receiver: NSFilePromiseReceiver)] = []
            let ready = try values.enumerated().map { index, value -> ShelfItem? in
                if let receiver = value as? NSFilePromiseReceiver {
                    promises.append((index, receiver))
                    return nil
                }
                guard let value = value as? NSPasteboardItem else { throw CocoaError(.fileReadUnknown) }
                return try ShelfItem.read(value, bundleID: bundleID)
            }
            let regular = ready.compactMap { $0 }
            guard !promises.isEmpty else { return append(regular) }
            guard regular.allSatisfy({ library.allowsTransfer($0.item) }) else { return false }
            let folder = try ShelfFolder()
            let batch = ShelfDropBatch(ready)
            automaticPresentation = false
            let current = generation
            for (index, promise) in promises {
                promise.receivePromisedFiles(atDestination: folder.url, options: [:], operationQueue: .main) {
                    [weak self] url, error in
                    MainActor.assumeIsolated {
                        guard let self, self.generation == current else { return }
                        let entry = error == nil ? (try? ShelfItem.file(url, bundleID: bundleID, in: folder)) : nil
                        guard let ordered = batch.finish(entry, at: index, names: promise.fileNames) else { return }
                        let accepted = self.append(ordered)
                        if !accepted || batch.failed {
                            self.controller?.showShelfMessage(tr("无法接收文件", "Could not receive file"), warning: true)
                        }
                    }
                }
            }
            return true
        } catch {
            controller?.showShelfMessage(tr("无法读取拖入的内容", "Could not read dropped items"), warning: true)
            return false
        }
    }

    // MARK: - 拖出

    func historyItems(for item: PasteItem) -> [ShelfItem] {
        guard let controller else { return [] }
        do {
            return try controller.historySelection(for: item).flatMap {
                try ShelfItem.history($0, library: controller.library)
            }
        } catch {
            controller.showShelfMessage(tr("请检查文件或隐私设置", "Check files or privacy settings"), warning: true)
            return []
        }
    }

    func beginDrag(_ batch: [ShelfItem], fromShelf: Bool, view: NSView, event: NSEvent) {
        guard let library = controller?.library, !batch.isEmpty else { return }
        guard batch.allSatisfy({ library.allowsTransfer($0.item) }) else {
            controller?.showShelfMessage(tr("隐私或敏感内容无法拖出", "Sensitive or excluded items cannot be dragged"), warning: true)
            return
        }
        let position = view.convert(event.locationInWindow, from: nil)
        do {
            let dragging = try batch.enumerated().map { index, entry in
                let drag = NSDraggingItem(pasteboardWriter: try entry.writer())
                let image = entry.dragPreview()
                let offset = CGFloat(min(index, 4)) * 5
                let frame = CGRect(x: position.x - image.size.width / 2 + offset, y: position.y - image.size.height / 2 + offset,
                                   width: image.size.width, height: image.size.height)
                drag.setDraggingFrame(frame, contents: image)
                return drag
            }
            drag = (batch, fromShelf)
            view.beginDraggingSession(with: dragging, event: event, source: self).draggingFormation = .stack
        } catch {
            controller?.showShelfMessage(tr("文件已失效", "File no longer available"), warning: true)
        }
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        .copy
    }

    func draggingSession(_ session: NSDraggingSession, willBeginAt point: NSPoint) {
        if drag?.fromShelf == false && triggerMode == .onDrag { monitor.moved(to: point) }
    }

    func draggingSession(_ session: NSDraggingSession, movedTo point: NSPoint) {
        if drag?.fromShelf == false { monitor.moved(to: point) }
    }

    func draggingSession(_ session: NSDraggingSession, endedAt point: NSPoint, operation: NSDragOperation) {
        monitor.endDrag()
        guard let drag else { return }
        self.drag = nil
        completeDrag(drag.items, fromShelf: drag.fromShelf, operation: operation)
    }

    func completeDrag(_ batch: [ShelfItem], fromShelf: Bool, operation: NSDragOperation) {
        guard operation.contains(.copy) else { return }
        batch.forEach { $0.folder?.allowDeferredRead() }
        if fromShelf {
            if !locked { remove(Set(batch.map(\.id))) }
        } else {
            controller?.closePanel()
        }
    }
}

extension DropShelf: NSSharingServicePickerDelegate {
    nonisolated func sharingServicePicker(
        _ sharingServicePicker: NSSharingServicePicker, sharingServicesForItems items: [Any],
        proposedSharingServices proposedServices: [NSSharingService]
    ) -> [NSSharingService] {
        guard let airDrop = NSSharingService(named: .sendViaAirDrop), airDrop.canPerform(withItems: items),
              !proposedServices.contains(where: { $0.title == airDrop.title }) else { return proposedServices }
        return [airDrop] + proposedServices
    }
}
