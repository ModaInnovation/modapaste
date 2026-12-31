import AppKit
import ModaAppCore
import ModaDesign

enum ShelfTriggerMode: String, CaseIterable {
    case onDrag, gesture, manual

    static let storageKey = "modaPaste.shelfTriggerMode"

    static func load(from defaults: UserDefaults) -> Self {
        if let value = defaults.string(forKey: storageKey), let mode = Self(rawValue: value) {
            return mode
        }
        // 旧版开启自动显示时，仍需摇动鼠标或靠近屏幕边缘。
        let automatic = defaults.object(forKey: "modaPaste.autoShowDropShelf") as? Bool
        return automatic == false ? .manual : .gesture
    }

    var title: String {
        switch self {
        case .onDrag: tr("拖动即显示", "When dragging")
        case .gesture: tr("摇动或靠边", "Shake or screen edge")
        case .manual: tr("仅手动", "Manual only")
        }
    }

    var detail: String {
        switch self {
        case .onDrag: tr("拖起内容时，暂存架出现在指针旁。", "The shelf appears beside the pointer when you start dragging an item.")
        case .gesture: tr("拖动时摇一摇鼠标或靠近屏幕边缘。", "Shake the pointer or drag to a screen edge.")
        case .manual: tr("从菜单栏选择「打开暂存架」。", "Choose Open Drop Shelf from the menu bar.")
        }
    }
}

struct ShelfTrigger {
    private var anchor: CGPoint?
    private var direction = CGVector.zero
    private var reversals = 0
    private var started: TimeInterval = 0

    mutating func moved(to point: CGPoint, at time: TimeInterval, screen: CGRect, mode: ShelfTriggerMode) -> Bool {
        guard mode == .gesture else { return mode == .onDrag }
        if !screen.insetBy(dx: 20, dy: 20).contains(point) { return true }
        guard let anchor, time - started < 0.75 else {
            self.anchor = point
            direction = .zero
            reversals = 0
            started = time
            return false
        }
        let vector = CGVector(dx: point.x - anchor.x, dy: point.y - anchor.y)
        let distance = hypot(vector.dx, vector.dy)
        guard distance >= 30 else { return false }
        self.anchor = point
        let unit = CGVector(dx: vector.dx / distance, dy: vector.dy / distance)
        if unit.dx * direction.dx + unit.dy * direction.dy < -0.65 {
            reversals += 1
        }
        direction = unit
        return reversals >= 2
    }

    static func frame(near point: CGPoint, size: CGSize, visibleFrame: CGRect, mode: ShelfTriggerMode) -> CGRect {
        if mode == .onDrag {
            return ModaPanelPlacement.cursorFrame(size: size, cursor: point, offset: CGPoint(x: 24, y: -24), in: visibleFrame)
        }
        let origin = CGPoint(x: point.x - size.width / 2, y: point.y - size.height / 2)
        return ModaPanelPlacement.clamp(origin, size: size, in: visibleFrame)
    }
}

/// 只跟踪本次按下后新建的拖放剪贴板。普通选区和窗口移动会留下旧的拖放数据。
@MainActor
final class ShelfDragMonitor {
    private var monitor: Any?
    private let board = NSPasteboard(name: .drag)
    private var initialCount: Int?
    private var pendingDragCheck: DispatchWorkItem?
    private var initialWindow: CGWindowID = kCGNullWindowID
    private var initialBundleID: String?
    private var trigger = ShelfTrigger()
    private var presentedScreen: NSScreen?
    private weak var shelf: DropShelf?

    // 按下时的窗口可能是非激活浮窗。只在拖入时查询这个窗口的所属进程。
    var sourceBundleID: String? {
        guard initialWindow != kCGNullWindowID,
              let windows = CGWindowListCopyWindowInfo(.optionIncludingWindow, initialWindow) as? [[String: Any]],
              let pid = windows.first?[kCGWindowOwnerPID as String] as? pid_t,
              let source = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier else {
            return initialBundleID
        }
        return source
    }

    func start(_ shelf: DropShelf) {
        guard monitor == nil else { return }
        self.shelf = shelf
        monitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]) {
            [weak self] event in
            self?.handle(event)
        }
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        endDrag()
    }

    func beginDrag(window: CGWindowID, frontmostBundleID: String?) {
        endDrag()
        initialWindow = window
        initialBundleID = frontmostBundleID
        initialCount = board.changeCount
    }

    private func handle(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown:
            let window = event.cgEvent?.getIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent) ?? 0
            beginDrag(window: CGWindowID(exactly: window) ?? kCGNullWindowID,
                      frontmostBundleID: NSWorkspace.shared.frontmostApplication?.bundleIdentifier)
        case .leftMouseDragged:
            guard let shelf, shelf.triggerMode != .manual, initialCount != nil else { return }
            if hasDraggedContent {
                moved(to: NSEvent.mouseLocation)
            } else if shelf.triggerMode == .onDrag {
                checkAfterDragStarts()
            }
        case .leftMouseUp:
            endDrag()
        default: break
        }
    }

    private var hasDraggedContent: Bool {
        guard let initialCount, board.changeCount != initialCount else { return false }
        return board.availableType(from: ShelfItem.dragTypes) != nil
    }

    // 首次移动可能早于来源应用写入拖放数据，停住指针时也要能显示。
    private func checkAfterDragStarts() {
        guard pendingDragCheck == nil else { return }
        let check = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingDragCheck = nil
            guard self.shelf?.triggerMode == .onDrag, NSEvent.pressedMouseButtons & 1 != 0,
                  self.hasDraggedContent else { return }
            self.moved(to: NSEvent.mouseLocation)
        }
        pendingDragCheck = check
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08, execute: check)
    }

    func moved(to point: CGPoint) {
        guard monitor != nil, let shelf,
              let screen = ModaFloatingPanel.activeScreen(for: point), presentedScreen != screen,
              trigger.moved(to: point, at: ProcessInfo.processInfo.systemUptime, screen: screen.frame,
                            mode: shelf.triggerMode) else { return }
        presentedScreen = screen
        trigger = ShelfTrigger()
        shelf.show(near: point, automatic: true)
    }

    func endDrag() {
        pendingDragCheck?.cancel()
        pendingDragCheck = nil
        if presentedScreen != nil { shelf?.finishAutomaticPresentation() }
        initialCount = nil
        initialWindow = kCGNullWindowID
        initialBundleID = nil
        presentedScreen = nil
        trigger = ShelfTrigger()
    }
}
