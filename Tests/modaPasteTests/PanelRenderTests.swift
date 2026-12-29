import AppKit
import Foundation
import ModaAppCore
import ModaHotKey
import Testing
@testable import modaPaste

/// Screenshots of the real panel for manual review:
/// `MODAPASTE_RENDER=<directory> swift test --filter PanelRenderTests`
@Suite("Panel rendering", .serialized, .enabled(if: ProcessInfo.processInfo.environment["MODAPASTE_RENDER"] != nil))
struct PanelRenderTests {
    @MainActor
    @Test("Render every placement in light and dark")
    func renderPanels() async throws {
        let output = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["MODAPASTE_RENDER"]))
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        _ = NSApplication.shared
        let previous = ModaAppearancePreference.shared.mode
        defer { ModaAppearancePreference.shared.mode = previous }

        let suite = "modaPaste.tests.render.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let store = try HistoryStore(directoryURL: directory, inMemory: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let library = ClipboardLibrary(defaults: defaults, store: store, pasteboard: .withUniqueName())
        await library.waitForStartupLoad()
        try seed(library, store: store)
        let controller = PasteController(
            library: library,
            hotKeys: PasteHotKeyAction.makeCenter(defaults: defaults),
            defaults: defaults,
            postEventPreflight: { true },
            toastPresenter: { _, _ in }
        )
        await controller.waitForPendingSearch()

        let screen = try #require(NSScreen.main).visibleFrame
        for mode in [ModaAppearanceMode.light, .dark] {
            ModaAppearancePreference.shared.mode = mode
            NSApp.appearance = mode.nsAppearance
            for placement in [PanelPlacementPreference.bottom, .center] {
                controller.panelPlacement = placement
                let frame = PanelPlacementCalculator.frame(
                    size: controller.preferredPanelSize, visibleFrame: screen, invocation: .hotkey,
                    preference: placement, statusItemFrame: nil, cursorLocation: .zero
                )
                let panel = PastePanel(contentSize: frame.size) {
                    PastePanelView(controller: controller, library: library,
                                   pasteStack: controller.pasteStack, hotKeys: controller.hotKeys)
                        .modaAppearance()
                }
                // Moves to the image after the first frame, so a stale preview shows up in the screenshot.
                try await capture(panel, frame: frame, to: output.appendingPathComponent("\(placement.rawValue)-\(mode.rawValue).png")) {
                    controller.selectedID = library.items.first { $0.kind == .image }?.id
                }
            }
            let preview = PastePanel(contentSize: PanelPlacementCalculator.quickLookMaxSize) {
                PastePanelQuickLookHost(controller: controller, library: library).modaAppearance()
            }
            try await capture(preview, frame: PanelPlacementCalculator.quickLookFrame(visibleFrame: screen, shelf: nil),
                              to: output.appendingPathComponent("quicklook-\(mode.rawValue).png")) {
                library.items.first { $0.kind == .image }.map(controller.toggleQuickLook(for:))
            }
            controller.dismissQuickLook()
        }
    }

    @MainActor
    private func capture(_ panel: PastePanel, frame: CGRect, to file: URL, after action: () -> Void) async throws {
        panel.setFrame(frame, display: true)
        // Keep the window out of the way: above the wallpaper, below every normal window, never key.
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopIconWindow)) + 1)
        panel.orderFrontRegardless()
        defer { panel.orderOut(nil) }
        try await Task.sleep(for: .milliseconds(500))
        action()
        try await Task.sleep(for: .milliseconds(700))
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        process.arguments = ["-x", "-o", "-l", String(panel.windowNumber), file.path]
        try process.run()
        process.waitUntilExit()
        #expect(FileManager.default.fileExists(atPath: file.path))
    }

    @MainActor
    private func seed(_ library: ClipboardLibrary, store: HistoryStore) throws {
        let image = NSImage(size: NSSize(width: 480, height: 300), flipped: false) { rect in
            NSGradient(colors: [.systemTeal, .systemIndigo])?.draw(in: rect, angle: 35)
            NSColor.white.withAlphaComponent(0.85).setFill()
            NSBezierPath(ovalIn: NSRect(x: 300, y: 170, width: 70, height: 70)).fill()
            return true
        }
        let png = try #require(image.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:))?
            .representation(using: .png, properties: [:]))
        try store.writeBlob(data: png, relativePath: "blobs/render.png")
        let now = Date()
        let samples: [PasteItem] = [
            PasteItem(kind: .text, text: "The quarterly review moves to Thursday at 10:00. Please bring the updated roadmap and the list of open questions from the design team.", sourceBundleID: "com.apple.Notes", sourceApp: "Notes"),
            PasteItem(kind: .link, text: "https://developer.apple.com/documentation/swiftui/scrollview", sourceBundleID: "com.apple.Safari", sourceApp: "Safari"),
            PasteItem(kind: .image, text: "Image", imageBlobPath: "blobs/render.png", sourceBundleID: "com.apple.Preview", sourceApp: "Preview", pixelWidth: 480, pixelHeight: 300),
            PasteItem(kind: .color, text: "#515ADD", sourceBundleID: "com.apple.finder", sourceApp: "Finder"),
            PasteItem(kind: .text, text: "func greet(_ name: String) -> String {\n    let message = \"Hello, \\(name)\"\n    return message\n}\n\nprint(greet(\"modaPaste\"))", sourceBundleID: "com.apple.Terminal", sourceApp: "Terminal"),
            PasteItem(kind: .file, text: "Applications", filePaths: ["/Applications"], sourceBundleID: "com.apple.finder", sourceApp: "Finder"),
            PasteItem(kind: .text, text: "周四上午十点评审，请带上更新后的路线图和设计团队的待确认问题。", sourceBundleID: "com.apple.mail", sourceApp: "Mail"),
            PasteItem(kind: .text, text: "git switch -c feat/bottom-panel", sourceBundleID: "com.apple.Terminal", sourceApp: "Terminal"),
            PasteItem(kind: .link, text: "https://modainnovation.com/modapaste", sourceBundleID: "com.apple.Safari", sourceApp: "Safari"),
            PasteItem(kind: .text, text: "Tracking number 1Z 999 AA1 01 2345 6784", isPinned: true),
        ]
        for (index, sample) in samples.enumerated().reversed() {
            var item = sample
            item.lastUsedAt = now.addingTimeInterval(-Double(index * index) * 400)
            library.add(item)
        }
    }
}
