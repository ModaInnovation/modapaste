import AppKit

@MainActor
final class ShortcutMonitor {
    var perform: (() -> Void)?
    private var global: Any?
    private var local: Any?

    func start() {
        guard global == nil else { return }
        global = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            if self?.matches(event) == true { self?.perform?() }
        }
        local = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.matches(event) else { return event }
            self.perform?()
            return nil
        }
    }

    func stop() {
        if let global { NSEvent.removeMonitor(global) }
        if let local { NSEvent.removeMonitor(local) }
        global = nil
        local = nil
    }

    private func matches(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard modifiers.contains([.command, .option]),
              !modifiers.contains([.control, .shift]),
              event.charactersIgnoringModifiers?.lowercased() == "v" else { return false }
        return true
    }

}
