import AppKit
import ModaDesign

struct ShelfTrigger {
    private var anchor: CGPoint?
    private var direction = CGVector.zero
    private var reversals = 0
    private var started: TimeInterval = 0

    mutating func moved(to point: CGPoint, at time: TimeInterval, screen: CGRect) -> Bool {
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

    static func frame(near point: CGPoint, size: CGSize, visibleFrame: CGRect) -> CGRect {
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
            guard shelf?.automatic == true, let initialCount, board.changeCount != initialCount,
                  board.availableType(from: ShelfItem.dragTypes) != nil else { return }
            moved(to: NSEvent.mouseLocation)
        case .leftMouseUp:
            endDrag()
        default: break
        }
    }

    func moved(to point: CGPoint) {
        guard monitor != nil, shelf?.automatic == true,
              let screen = ModaFloatingPanel.activeScreen(for: point), presentedScreen != screen,
              trigger.moved(to: point, at: ProcessInfo.processInfo.systemUptime, screen: screen.frame) else { return }
        presentedScreen = screen
        trigger = ShelfTrigger()
        shelf?.show(near: point, automatic: true)
    }

    func endDrag() {
        if presentedScreen != nil { shelf?.finishAutomaticPresentation() }
        initialCount = nil
        initialWindow = kCGNullWindowID
        initialBundleID = nil
        presentedScreen = nil
        trigger = ShelfTrigger()
    }
}
