import AppKit
import Carbon.HIToolbox
import Foundation
import ModaAppCore
import ModaDesign
import ModaHotKey
import ModaPermissions
import os
import SwiftUI
import Testing
@testable import modaPaste

@MainActor
private final class DummyHotKeyBackend: HotKeyRegistrationBackend {
    func installHandler(onHotKey: @escaping @MainActor (UInt32) -> Void) -> OSStatus { noErr }
    func removeHandler() {}
    func isReservedBySystem(_ combo: KeyCombo) -> Bool { false }
    func register(_ combo: KeyCombo) -> Result<HotKeyRegistrationToken, HotKeyFailureReason> {
        .success(HotKeyRegistrationToken(rawValue: 1))
    }
    func unregister(_ token: HotKeyRegistrationToken) {}
}

private func makeTempStore() throws -> (HistoryStore, URL) {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("modapaste-hud-test-\(UUID().uuidString)", isDirectory: true)
    let store = try HistoryStore(directoryURL: dir, inMemory: true)
    return (store, dir)
}

@Suite("modaPaste HUD, Keyboard, Placement & Flow", .serialized)
struct HUDKeyboardAndFlowTests {
    // MARK: - Keyboard State Machine

    @Test("Keyboard resolver handles navigation, wraparound, IME guard, and all HUD shortcuts")
    func keyboardResolverCoversAllShortcuts() {
        // IME marked text always passes through.
        #expect(
            PasteKeyCommandResolver.resolve(
                keyCode: UInt16(kVK_DownArrow),
                modifiers: [],
                hasMarkedText: true,
                hasQuery: false,
                itemCount: 5,
                selectedIndex: 0
            ) == nil
        )
        #expect(
            PasteKeyCommandResolver.resolve(
                keyCode: UInt16(kVK_Return),
                modifiers: [],
                hasMarkedText: true,
                hasQuery: true,
                itemCount: 5,
                selectedIndex: 0
            ) == nil
        )

        // Wraparound ↑ / ↓ and ⌃P / ⌃N
        #expect(
            PasteKeyCommandResolver.resolve(
                keyCode: UInt16(kVK_UpArrow), modifiers: [], hasMarkedText: false,
                hasQuery: false, itemCount: 3, selectedIndex: 0
            ) == .moveSelection(2)
        )
        #expect(
            PasteKeyCommandResolver.resolve(
                keyCode: UInt16(kVK_DownArrow), modifiers: [], hasMarkedText: false,
                hasQuery: false, itemCount: 3, selectedIndex: 2
            ) == .moveSelection(0)
        )
        #expect(
            PasteKeyCommandResolver.resolve(
                keyCode: UInt16(kVK_ANSI_P), modifiers: [.control], hasMarkedText: false,
                hasQuery: false, itemCount: 3, selectedIndex: 1
            ) == .moveSelection(0)
        )
        #expect(
            PasteKeyCommandResolver.resolve(
                keyCode: UInt16(kVK_ANSI_N), modifiers: [.control], hasMarkedText: false,
                hasQuery: false, itemCount: 3, selectedIndex: 1
            ) == .moveSelection(2)
        )

        // ↩ and ⇧↩
        #expect(
            PasteKeyCommandResolver.resolve(
                keyCode: UInt16(kVK_Return), modifiers: [], hasMarkedText: false,
                hasQuery: false, itemCount: 2, selectedIndex: 0
            ) == .pasteSelected(plainTextOnly: false)
        )
        #expect(
            PasteKeyCommandResolver.resolve(
                keyCode: UInt16(kVK_Return), modifiers: [.shift], hasMarkedText: false,
                hasQuery: false, itemCount: 2, selectedIndex: 0
            ) == .pasteSelected(plainTextOnly: true)
        )

        // ⌘C (copy only vs text selection pass-through)
        #expect(
            PasteKeyCommandResolver.resolve(
                keyCode: UInt16(kVK_ANSI_C), modifiers: [.command], hasMarkedText: false,
                hasQuery: false, itemCount: 2, selectedIndex: 0, searchFieldHasTextSelection: false
            ) == .copySelectedOnly
        )
        #expect(
            PasteKeyCommandResolver.resolve(
                keyCode: UInt16(kVK_ANSI_C), modifiers: [.command], hasMarkedText: false,
                hasQuery: true, itemCount: 2, selectedIndex: 0, searchFieldHasTextSelection: true
            ) == nil
        )

        // ⌘1..⌘9
        #expect(
            PasteKeyCommandResolver.resolve(
                keyCode: UInt16(kVK_ANSI_1), modifiers: [.command], hasMarkedText: false,
                hasQuery: false, itemCount: 9, selectedIndex: 0
            ) == .pasteIndex(0)
        )
        #expect(
            PasteKeyCommandResolver.resolve(
                keyCode: UInt16(kVK_ANSI_9), modifiers: [.command], hasMarkedText: false,
                hasQuery: false, itemCount: 9, selectedIndex: 0
            ) == .pasteIndex(8)
        )
        #expect(
            PasteKeyCommandResolver.resolve(
                keyCode: UInt16(kVK_ANSI_5), modifiers: [.command], hasMarkedText: false,
                hasQuery: false, itemCount: 3, selectedIndex: 0
            ) == nil
        )

        // ⌘P & ⌘⌫
        #expect(
            PasteKeyCommandResolver.resolve(
                keyCode: UInt16(kVK_ANSI_P), modifiers: [.command], hasMarkedText: false,
                hasQuery: false, itemCount: 3, selectedIndex: 1
            ) == .togglePinSelected
        )
        #expect(
            PasteKeyCommandResolver.resolve(
                keyCode: UInt16(kVK_Delete), modifiers: [.command], hasMarkedText: false,
                hasQuery: false, itemCount: 3, selectedIndex: 1
            ) == .deleteSelected
        )

        // Tab / ⇧Tab
        #expect(
            PasteKeyCommandResolver.resolve(
                keyCode: UInt16(kVK_Tab), modifiers: [], hasMarkedText: false,
                hasQuery: false, itemCount: 0, selectedIndex: nil
            ) == .cycleFilter(forward: true)
        )
        #expect(
            PasteKeyCommandResolver.resolve(
                keyCode: UInt16(kVK_Tab), modifiers: [.shift], hasMarkedText: false,
                hasQuery: false, itemCount: 0, selectedIndex: nil
            ) == .cycleFilter(forward: false)
        )

        // Two-stage Esc
        #expect(
            PasteKeyCommandResolver.resolve(
                keyCode: UInt16(kVK_Escape), modifiers: [], hasMarkedText: false,
                hasQuery: true, itemCount: 1, selectedIndex: 0
            ) == .clearQuery
        )
        #expect(
            PasteKeyCommandResolver.resolve(
                keyCode: UInt16(kVK_Escape), modifiers: [], hasMarkedText: false,
                hasQuery: false, itemCount: 1, selectedIndex: 0
            ) == .closePanel
        )
    }

    @MainActor
    @Test("Controller keyboard commands cycle filters, pin, delete, and run two-stage Escape")
    func controllerExecutesKeyboardCommands() async throws {
        let suite = "modaPaste.tests.kb.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let (store, dir) = try makeTempStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let pbName = NSPasteboard.Name("modaPaste.tests.kb.pb.\(UUID().uuidString)")
        let pb = NSPasteboard(name: pbName)
        defer { pb.releaseGlobally() }

        let library = ClipboardLibrary(defaults: defaults, store: store, pasteboard: pb)
        let now = Date()
        let first = PasteItem(kind: .text, text: "Alpha", createdAt: now.addingTimeInterval(-30))
        let second = PasteItem(kind: .text, text: "Beta", createdAt: now.addingTimeInterval(-20))
        let third = PasteItem(kind: .text, text: "Gamma", createdAt: now.addingTimeInterval(-10))
        library.add(first)
        library.add(second)
        library.add(third)

        let controller = PasteController(
            library: library,
            hotKeys: PasteHotKeyAction.makeCenter(defaults: defaults, backend: DummyHotKeyBackend()),
            defaults: defaults,
            postEventPreflight: { false },
            toastPresenter: { _, _ in }
        )
        controller.selectedID = third.id
        await controller.waitForPendingSearch()

        // Move down -> second
        #expect(controller.handleKeyCommand(keyCode: UInt16(kVK_DownArrow), modifiers: [], hasMarkedText: false))
        #expect(controller.selectedID == second.id)

        // Pin second via ⌘P -> stays selected and moves to top
        #expect(controller.handleKeyCommand(keyCode: UInt16(kVK_ANSI_P), modifiers: [.command], hasMarkedText: false))
        await controller.waitForPendingSearch()
        #expect(controller.selectedID == second.id)
        #expect(controller.currentMatches().first?.id == second.id)
        #expect(controller.currentMatches().first?.isPinned == true)

        // Tab cycles through all 7 filters including files & colors
        var seen: [PasteFilter] = [controller.filter]
        for _ in 0..<PasteFilter.allCases.count {
            #expect(controller.handleKeyCommand(keyCode: UInt16(kVK_Tab), modifiers: [], hasMarkedText: false))
            await controller.waitForPendingSearch()
            seen.append(controller.filter)
        }
        #expect(seen.contains(.files))
        #expect(seen.contains(.colors))
        #expect(controller.filter == .all)

        // Two-stage Esc: clears query first, then handles closePanel
        controller.query = "Alpha"
        await controller.waitForPendingSearch()
        #expect(controller.handleKeyCommand(keyCode: UInt16(kVK_Escape), modifiers: [], hasMarkedText: false))
        #expect(controller.query == "")
        await controller.waitForPendingSearch()
        #expect(controller.handleKeyCommand(keyCode: UInt16(kVK_Escape), modifiers: [], hasMarkedText: false))

        // ⌘⌫ keeps a pinned item; once unpinned it is deleted and the next item is selected
        controller.selectedID = second.id
        #expect(controller.handleKeyCommand(keyCode: UInt16(kVK_Delete), modifiers: [.command], hasMarkedText: false))
        #expect(controller.currentMatches().count == 3)
        controller.togglePin(second)
        await controller.waitForPendingSearch()
        #expect(controller.handleKeyCommand(keyCode: UInt16(kVK_Delete), modifiers: [.command], hasMarkedText: false))
        await controller.waitForPendingSearch()
        #expect(controller.currentMatches().count == 2)
        #expect(controller.selectedID == first.id)

        // ⌘C copies only without opening settings
        #expect(controller.handleKeyCommand(keyCode: UInt16(kVK_ANSI_C), modifiers: [.command], hasMarkedText: false))
        await controller.waitForPendingPaste()
        #expect(pb.string(forType: .string) == "Alpha")
    }

    // MARK: - Dual-Mode Placement

    @Test("PanelPlacementCalculator computes Spotlight center, cursor clamping, and menu bar anchor")
    func placementCalculatorHandlesAllModes() {
        let visible = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let size = CGSize(width: 720, height: 480)

        // Hotkey + center: horizontally centered, top edge ~22% below top of visibleFrame
        let centered = PanelPlacementCalculator.frame(
            size: size,
            visibleFrame: visible,
            invocation: .hotkey,
            preference: .center,
            statusItemFrame: CGRect(x: 1200, y: 900, width: 24, height: 24),
            cursorLocation: CGPoint(x: 100, y: 100)
        )
        #expect(abs(centered.midX - visible.midX) < 0.5)
        let topDistanceFraction = (visible.maxY - centered.maxY) / visible.height
        #expect(abs(topDistanceFraction - 0.22) < 0.01)

        // Menu bar invocation always anchors beneath the status item even when pref is .center
        let statusAnchor = CGRect(x: 1380, y: 900, width: 24, height: 24)
        let menuBarAnchored = PanelPlacementCalculator.frame(
            size: size,
            visibleFrame: visible,
            invocation: .menuBar,
            preference: .center,
            statusItemFrame: statusAnchor,
            cursorLocation: CGPoint(x: 200, y: 200),
            padding: 10
        )
        #expect(menuBarAnchored.maxX <= visible.maxX - 10)
        #expect(menuBarAnchored.minX >= visible.minX + 10)
        #expect(menuBarAnchored.maxY <= statusAnchor.minY)

        // Cursor mode near right/bottom edge flips and clamps inside visibleFrame
        let nearCorner = PanelPlacementCalculator.frame(
            size: size,
            visibleFrame: visible,
            invocation: .hotkey,
            preference: .cursor,
            statusItemFrame: nil,
            cursorLocation: CGPoint(x: 1430, y: 20),
            padding: 10
        )
        #expect(nearCorner.maxX <= visible.maxX - 10)
        #expect(nearCorner.minX >= visible.minX + 10)
        #expect(nearCorner.minY >= visible.minY + 10)
        #expect(nearCorner.maxY <= visible.maxY - 10)
    }

    @Test("Bottom shelf spans the screen from both entry points and keeps Quick Look above it")
    func bottomShelfPlacement() {
        let visible = CGRect(x: 1512, y: 230, width: 1128, height: 752)
        for source in [PanelInvocationSource.hotkey, .menuBar] {
            let shelf = PanelPlacementCalculator.frame(
                size: CGSize(width: 720, height: 480), visibleFrame: visible, invocation: source, preference: .bottom,
                statusItemFrame: CGRect(x: 1600, y: 982, width: 24, height: 24), cursorLocation: .zero
            )
            #expect(shelf == CGRect(x: 1522, y: 240, width: 1108, height: 316))
            let preview = PanelPlacementCalculator.quickLookFrame(visibleFrame: visible, shelf: shelf)
            #expect(preview.minY >= shelf.maxY && visible.contains(preview))
        }
        // Too little room above the shelf: use the whole screen instead of a sliver.
        let short = CGRect(x: 0, y: 0, width: 1024, height: 600)
        let preview = PanelPlacementCalculator.quickLookFrame(visibleFrame: short, shelf: CGRect(x: 10, y: 10, width: 1004, height: 316))
        #expect(preview.height == 580 && short.contains(preview))
    }

    @Test("Typing starts a search, side arrows move selection unless the list search field needs them")
    func selectionFirstKeyboardFlow() {
        func starts(_ code: Int, _ text: String?, _ modifiers: NSEvent.ModifierFlags = [], hasQuery: Bool = false) -> Bool {
            PasteKeyCommandResolver.startsSearch(keyCode: UInt16(code), characters: text, modifiers: modifiers, hasQuery: hasQuery)
        }
        #expect(starts(kVK_ANSI_A, "a") && starts(kVK_ANSI_A, "A", [.shift]) && starts(kVK_ANSI_1, "1"))
        #expect(!starts(kVK_ANSI_A, "a", [.command]) && !starts(kVK_ANSI_A, "a", [.control]))
        #expect(!starts(kVK_Space, " ") && !starts(kVK_Tab, "\t") && !starts(kVK_LeftArrow, "\u{F702}") && !starts(kVK_F5, "\u{F708}"))
        #expect(!starts(kVK_Delete, "\u{7F}") && starts(kVK_Delete, "\u{7F}", hasQuery: true))

        func resolve(_ code: Int, searching: Bool, shelf: Bool) -> PasteKeyAction? {
            PasteKeyCommandResolver.resolve(keyCode: UInt16(code), modifiers: [], hasMarkedText: false, hasQuery: searching,
                                            itemCount: 3, selectedIndex: 0, isSearching: searching, isShelf: shelf)
        }
        #expect(resolve(kVK_RightArrow, searching: false, shelf: true) == .moveSelection(1))
        #expect(resolve(kVK_LeftArrow, searching: true, shelf: true) == .moveSelection(2))
        #expect(resolve(kVK_RightArrow, searching: false, shelf: false) == .moveSelection(1))
        #expect(resolve(kVK_RightArrow, searching: true, shelf: false) == nil)
    }

    // MARK: - Onboarding Legacy Auto-Skip

    @Test("Onboarding skips automatically for returning users with history or legacy prefs")
    func onboardingSkipsForLegacyUsers() {
        // Fresh user -> shows onboarding
        let freshSuite = "modaPaste.tests.onboard.fresh.\(UUID().uuidString)"
        let freshDefaults = UserDefaults(suiteName: freshSuite)!
        defer { freshDefaults.removePersistentDomain(forName: freshSuite) }
        #expect(OnboardingState.shouldShow(defaults: freshDefaults, hasExistingHistory: false))

        // Existing history -> auto-skips and persists completedKey
        let historySuite = "modaPaste.tests.onboard.history.\(UUID().uuidString)"
        let historyDefaults = UserDefaults(suiteName: historySuite)!
        defer { historyDefaults.removePersistentDomain(forName: historySuite) }
        #expect(!OnboardingState.shouldShow(defaults: historyDefaults, hasExistingHistory: true))
        #expect(historyDefaults.bool(forKey: OnboardingState.completedKey))

        // Legacy UserDefaults key -> auto-skips and persists completedKey
        let prefSuite = "modaPaste.tests.onboard.pref.\(UUID().uuidString)"
        let prefDefaults = UserDefaults(suiteName: prefSuite)!
        defer { prefDefaults.removePersistentDomain(forName: prefSuite) }
        prefDefaults.set(100, forKey: "modaPaste.capacity")
        #expect(!OnboardingState.shouldShow(defaults: prefDefaults, hasExistingHistory: false))
        #expect(prefDefaults.bool(forKey: OnboardingState.completedKey))
    }

    // MARK: - Graceful Paste Fallback & Focus Polling

    @MainActor
    @Test("Paste without permission copies and shows an actionable toast without opening System Settings")
    func pasteWithoutPermissionGracefulFallback() async throws {
        let suite = "modaPaste.tests.fallback.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let (store, dir) = try makeTempStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let pbName = NSPasteboard.Name("modaPaste.tests.fallback.pb.\(UUID().uuidString)")
        let pb = NSPasteboard(name: pbName)
        defer { pb.releaseGlobally() }

        var requestCalls = 0
        var openSettingsCalls = 0
        var pasteCommandCalls = 0
        var toasts: [ToastNotificationPayload] = []

        let library = ClipboardLibrary(defaults: defaults, store: store, pasteboard: pb)
        let item = PasteItem(kind: .text, text: "Graceful copy")
        library.add(item)

        let controller = PasteController(
            library: library,
            hotKeys: PasteHotKeyAction.makeCenter(defaults: defaults, backend: DummyHotKeyBackend()),
            defaults: defaults,
            postEventPreflight: { false },
            postEventRequest: {
                requestCalls += 1
                return false
            },
            openSettingsURL: { _ in
                openSettingsCalls += 1
                return true
            },
            pasteCommandSender: { _ in
                pasteCommandCalls += 1
                return nil
            },
            toastPresenter: { payload, _ in
                toasts.append(payload)
            }
        )

        await controller.executePaste(item, targetPID: 9999, activateTarget: { true })

        #expect(pb.string(forType: .string) == "Graceful copy")
        #expect(requestCalls == 0)
        #expect(openSettingsCalls == 0)
        #expect(pasteCommandCalls == 0)
        #expect(toasts.count == 1)
        // 带按钮的提示要留出点击时间。
        #expect((toasts.first?.duration ?? 0) >= 3)
        #expect(toasts.first?.actionTitle != nil)

        // 没有目标应用时也要告知内容已复制。
        await controller.executePaste(item, targetPID: nil, activateTarget: { true })
        #expect(toasts.count == 2)
        #expect(pasteCommandCalls == 0)
    }

    @MainActor
    @Test("Paste target falls back to the last external app only when no own window is visible")
    func pasteTargetResolution() {
        func target(_ frontmost: String?, window: Bool) -> String? {
            PasteController.pasteTarget(frontmost: frontmost, current: "self", lastExternal: "last", ownWindowVisible: window)
        }
        #expect(target("other", window: false) == "other")
        #expect(target("other", window: true) == "other")
        #expect(target("self", window: false) == "last")
        #expect(target("self", window: true) == nil)
        #expect(target(nil, window: false) == nil)
    }

    @MainActor
    @Test("Delete and unpin select the neighbour, and key repeat never deletes again")
    func selectionAfterDeleteAndUnpin() async throws {
        let suite = "modaPaste.tests.selection.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let (store, dir) = try makeTempStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let library = ClipboardLibrary(defaults: defaults, store: store)
        let now = Date()
        let items = (0..<5).map {
            PasteItem(kind: .text, text: "Item \($0)", isPinned: $0 < 3, createdAt: now.addingTimeInterval(-Double($0)))
        }
        items.forEach { library.add($0) }
        let controller = PasteController(
            library: library,
            hotKeys: PasteHotKeyAction.makeCenter(defaults: defaults, backend: DummyHotKeyBackend()),
            defaults: defaults,
            postEventPreflight: { false },
            toastPresenter: { _, _ in }
        )

        await controller.waitForPendingSearch()
        controller.filter = .pinned
        await controller.waitForPendingSearch()
        controller.selectedID = items[1].id
        let tick = controller.lastKeyboardNavigationTick
        controller.togglePin(items[1])
        await controller.waitForPendingSearch()
        #expect(controller.selectedID == items[2].id)
        #expect(controller.lastKeyboardNavigationTick != tick)

        controller.filter = .all
        await controller.waitForPendingSearch()
        controller.selectedID = items[3].id
        controller.delete(items[3])
        await controller.waitForPendingSearch()
        #expect(controller.selectedID == items[4].id)
        // 删除其他行不改变当前选中项。
        controller.delete(items[1])
        await controller.waitForPendingSearch()
        #expect(controller.selectedID == items[4].id)
        // 置顶记录要先取消置顶才能删除。
        controller.delete(items[0])
        #expect(library.items.contains { $0.id == items[0].id })

        let count = library.items.count
        #expect(controller.handleKeyCommand(
            keyCode: UInt16(kVK_Delete), modifiers: [.command], hasMarkedText: false, isRepeat: true
        ))
        #expect(library.items.count == count)
    }

    @MainActor
    @Test("Lowering the history limit reports exactly how many items it deletes")
    func overflowCountMatchesTrim() throws {
        let suite = "modaPaste.tests.capacity.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let (store, dir) = try makeTempStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let library = ClipboardLibrary(defaults: defaults, store: store)
        for index in 0..<30 {
            library.add(PasteItem(kind: .text, text: "Item \(index)", isPinned: index < 4))
        }
        #expect(library.overflowCount(forCapacity: 50) == 0)
        #expect(library.overflowCount(forCapacity: 2) == 26)
        let expected = library.overflowCount(forCapacity: 20)
        library.capacity = 20
        #expect(30 - library.items.count == expected)
        #expect(library.items.filter(\.isPinned).count == 4)
    }

    @MainActor
    @Test("Panel routes editing shortcuts to the focused text and swallows Command+Q")
    func panelRoutesEditingShortcuts() throws {
        let panel = PastePanel(contentSize: CGSize(width: 200, height: 100)) { EmptyView() }
        let textView = NSTextView(frame: CGRect(x: 0, y: 0, width: 100, height: 20))
        textView.string = "query"
        panel.contentView?.addSubview(textView)
        panel.makeFirstResponder(textView)

        func press(_ key: String) throws -> Bool {
            let event = try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [.command], timestamp: 0,
                windowNumber: panel.windowNumber, context: nil, characters: key,
                charactersIgnoringModifiers: key, isARepeat: false, keyCode: 0
            ))
            return panel.performKeyEquivalent(with: event)
        }
        #expect(try press("a"))
        #expect(textView.selectedRange().length == 5)
        #expect(try press("q"))
        #expect(try !press("k"))
    }

    @MainActor
    @Test("Paste with permission polls target PID focus before sending Command+V")
    func pasteWithPermissionPollsFocus() async throws {
        let suite = "modaPaste.tests.focus.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let (store, dir) = try makeTempStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let pbName = NSPasteboard.Name("modaPaste.tests.focus.pb.\(UUID().uuidString)")
        let pb = NSPasteboard(name: pbName)
        defer { pb.releaseGlobally() }

        var polls = 0
        let sleepDurations = OSAllocatedUnfairLock<[UInt64]>(initialState: [])
        var sentCount = 0
        let targetPID: pid_t = 4242

        let library = ClipboardLibrary(defaults: defaults, store: store, pasteboard: pb)
        let item = PasteItem(kind: .text, text: "Auto pasted")
        library.add(item)

        let controller = PasteController(
            library: library,
            hotKeys: PasteHotKeyAction.makeCenter(defaults: defaults, backend: DummyHotKeyBackend()),
            defaults: defaults,
            postEventPreflight: { true },
            pasteCommandSender: { _ in
                sentCount += 1
                return nil
            },
            toastPresenter: { _, _ in },
            frontmostPIDProvider: {
                polls += 1
                return polls >= 3 ? targetPID : 1111
            },
            sleepNanoseconds: { nanos in
                sleepDurations.withLock { $0.append(nanos) }
            }
        )

        await controller.executePaste(item, targetPID: targetPID, activateTarget: { true })

        for _ in 0..<20 where sentCount == 0 {
            await Task.yield()
        }

        #expect(sentCount == 1)
        // Three poll checks + one post-settle verification check
        #expect(polls == 4)
        // Two 10ms poll sleeps + one 20ms settle buffer
        #expect(sleepDurations.withLock { $0 } == [10_000_000, 10_000_000, 20_000_000])
    }

    // MARK: - 15-Minute Timed Pause

    @MainActor
    @Test("15-minute timed pause auto-resumes and syncs lastChangeCount")
    func timedPauseAutoResumesAndSyncsChangeCount() throws {
        let suite = "modaPaste.tests.pause.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let (store, dir) = try makeTempStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let pbName = NSPasteboard.Name("modaPaste.tests.pause.pb.\(UUID().uuidString)")
        let pb = NSPasteboard(name: pbName)
        defer { pb.releaseGlobally() }

        var currentDate = Date(timeIntervalSince1970: 1_700_000_000)
        let library = ClipboardLibrary(defaults: defaults, store: store, pasteboard: pb, now: { currentDate })

        library.pause(for: ClipboardLibrary.timedPause15Minutes)
        #expect(library.isPaused)
        #expect(library.remainingPauseMinutes() == 15)

        // Simulate user copying sensitive content during the paused window
        pb.clearContents()
        pb.setString("copied-while-paused", forType: .string)
        let pausedChangeCount = pb.changeCount
        library.pollOnce()
        #expect(library.isPaused)
        #expect(library.items.isEmpty)

        // Advance clock 10 minutes -> still paused
        currentDate = currentDate.addingTimeInterval(10 * 60)
        library.pollOnce()
        #expect(library.isPaused)
        #expect(library.remainingPauseMinutes() == 5)

        // Advance clock past 15 minutes -> auto-resumes and syncs changeCount without ingesting paused copy
        currentDate = currentDate.addingTimeInterval(5 * 60 + 1)
        library.pollOnce()
        #expect(!library.isPaused)
        #expect(library.pausedUntil == nil)
        #expect(library.currentLastChangeCount == pausedChangeCount)
        #expect(library.items.isEmpty)
    }

    // MARK: - Color Formats & Filter Expansion

    @Test("Color format helper produces HEX, RGB, and HSL strings")
    func colorFormatsConversion() {
        let indigo = ClipboardClassifier.colorFormats(fromHex: "#515ADD")
        #expect(indigo?.hex == "#515ADD")
        #expect(indigo?.rgb == "rgb(81, 90, 221)")
        #expect(indigo?.hsl.hasPrefix("hsl(") == true)

        let translucent = ClipboardClassifier.colorFormats(fromHex: "#FF000080")
        #expect(translucent?.rgb.hasPrefix("rgba(255, 0, 0,") == true)
        #expect(translucent?.hsl.hasPrefix("hsla(") == true)
    }

    @MainActor
    @Test("PasteFilter supports files and colors in both library and SQLite store search")
    func filterSupportsFilesAndColors() throws {
        let suite = "modaPaste.tests.filters.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let (store, dir) = try makeTempStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let library = ClipboardLibrary(defaults: defaults, store: store)
        library.add(PasteItem(kind: .file, text: "report.pdf", filePaths: ["/tmp/report.pdf"]))
        library.add(PasteItem(kind: .color, text: "#515ADD", colorHex: "#515ADD"))
        library.add(PasteItem(kind: .text, text: "plain note"))

        #expect(library.filtered(query: "", filter: .files).count == 1)
        #expect(library.filtered(query: "report", filter: .files).count == 1)
        #expect(library.filtered(query: "", filter: .colors).count == 1)
        #expect(library.filtered(query: "515ADD", filter: .colors).count == 1)
    }

    // MARK: - Review Regression Tests

    @MainActor
    @Test("Activation failure and focus polling timeout never send Command+V")
    func activationFailureAndFocusTimeoutAbortAutoPaste() async throws {
        let suite = "modaPaste.tests.abort.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let (store, dir) = try makeTempStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let pbName = NSPasteboard.Name("modaPaste.tests.abort.pb.\(UUID().uuidString)")
        let pb = NSPasteboard(name: pbName)
        defer { pb.releaseGlobally() }

        let library = ClipboardLibrary(defaults: defaults, store: store, pasteboard: pb)
        let item = PasteItem(kind: .text, text: "Safe copy")
        library.add(item)

        var sentCount = 0
        var toasts: [ToastNotificationPayload] = []

        // Case 1: activateTarget returns false -> abort immediately with manual-paste toast
        let failActivateController = PasteController(
            library: library,
            hotKeys: PasteHotKeyAction.makeCenter(defaults: defaults, backend: DummyHotKeyBackend()),
            defaults: defaults,
            postEventPreflight: { true },
            pasteCommandSender: { _ in
                sentCount += 1
                return nil
            },
            toastPresenter: { payload, _ in
                toasts.append(payload)
            },
            frontmostPIDProvider: { 9999 },
            sleepNanoseconds: { _ in }
        )

        await failActivateController.executePaste(item, targetPID: 9999, activateTarget: { false })
        #expect(sentCount == 0)
        #expect(toasts.count == 1)
        #expect(toasts.first?.tone == .info)

        // Case 2: activateTarget returns true but targetPID never becomes frontmost -> abort after timeout
        var pollCount = 0
        var timeoutToasts: [ToastNotificationPayload] = []
        let timeoutController = PasteController(
            library: library,
            hotKeys: PasteHotKeyAction.makeCenter(defaults: defaults, backend: DummyHotKeyBackend()),
            defaults: defaults,
            postEventPreflight: { true },
            pasteCommandSender: { _ in
                sentCount += 1
                return nil
            },
            toastPresenter: { payload, _ in
                timeoutToasts.append(payload)
            },
            frontmostPIDProvider: {
                pollCount += 1
                return 1234 // never matches 5678
            },
            sleepNanoseconds: { _ in }
        )

        await timeoutController.executePaste(item, targetPID: 5678, activateTarget: { true })
        for _ in 0..<30 where timeoutToasts.isEmpty {
            await Task.yield()
        }
        #expect(pollCount == 15)
        #expect(sentCount == 0)
        #expect(timeoutToasts.count == 1)
        #expect(timeoutToasts.first?.tone == .info)

        // Case 3: focus gained during poll, then lost during settleDelay -> abort before sending Command+V
        var focusChecks = 0
        var focusLostToasts: [ToastNotificationPayload] = []
        let focusLostController = PasteController(
            library: library,
            hotKeys: PasteHotKeyAction.makeCenter(defaults: defaults, backend: DummyHotKeyBackend()),
            defaults: defaults,
            postEventPreflight: { true },
            pasteCommandSender: { _ in
                sentCount += 1
                return nil
            },
            toastPresenter: { payload, _ in
                focusLostToasts.append(payload)
            },
            frontmostPIDProvider: {
                focusChecks += 1
                return focusChecks == 1 ? 5678 : 1234
            },
            sleepNanoseconds: { _ in }
        )

        await focusLostController.executePaste(item, targetPID: 5678, activateTarget: { true })
        for _ in 0..<30 where focusLostToasts.isEmpty {
            await Task.yield()
        }
        #expect(focusChecks == 2)
        #expect(sentCount == 0)
        #expect(focusLostToasts.count == 1)
    }

    @MainActor
    @Test("Failed library.copy aborts paste and copyOnly without success toast or Command+V")
    func failedCopyAbortsPasteAndCopyOnly() async throws {
        let suite = "modaPaste.tests.copyfail.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let (store, dir) = try makeTempStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let pbName = NSPasteboard.Name("modaPaste.tests.copyfail.pb.\(UUID().uuidString)")
        let pb = NSPasteboard(name: pbName)
        defer { pb.releaseGlobally() }

        let library = ClipboardLibrary(defaults: defaults, store: store, pasteboard: pb)
        let missingImage = PasteItem(kind: .image, text: "broken", imageBlobPath: "blobs/nonexistent.png")
        library.add(missingImage)

        var sentCount = 0
        var toasts: [ToastNotificationPayload] = []
        let controller = PasteController(
            library: library,
            hotKeys: PasteHotKeyAction.makeCenter(defaults: defaults, backend: DummyHotKeyBackend()),
            defaults: defaults,
            postEventPreflight: { true },
            pasteCommandSender: { _ in
                sentCount += 1
                return nil
            },
            toastPresenter: { payload, _ in
                toasts.append(payload)
            },
            frontmostPIDProvider: { 4242 },
            sleepNanoseconds: { _ in }
        )

        await controller.copyOnlyAsync(missingImage)
        #expect(toasts.last?.tone == .warning)
        #expect(sentCount == 0)

        await controller.executePaste(missingImage, targetPID: 4242, activateTarget: { true })
        #expect(toasts.count == 2)
        #expect(toasts.last?.tone == .warning)
        #expect(sentCount == 0)
    }

    @MainActor
    @Test("PointerMovementTracker.suppressHover suppresses hover until mouse moves again")
    func pointerTrackerSuppressHoverResetsWindow() {
        var now: TimeInterval = 100
        var mouse = CGPoint(x: 10, y: 10)
        let tracker = PointerMovementTracker(
            nowProvider: { now },
            mouseLocationProvider: { mouse }
        )
        tracker.recordPointerLocation(CGPoint(x: 10, y: 10))
        #expect(!tracker.movedRecently)

        // Genuine mouse move enables hover selection within 0.25s
        now = 100.1
        mouse = CGPoint(x: 30, y: 30)
        tracker.recordPointerLocation(mouse)
        #expect(tracker.movedRecently)

        // Keyboard navigation suppresses hover immediately even 0.01s after mouse move
        now = 100.11
        tracker.suppressHover()
        #expect(!tracker.movedRecently)

        // Moving again re-enables hover selection
        now = 100.12
        mouse = CGPoint(x: 50, y: 50)
        tracker.recordPointerLocation(mouse)
        #expect(tracker.movedRecently)
    }

    @MainActor
    @Test("copyRawString syncs pasteboard changeCount to prevent duplicate ingestion")
    func copyRawStringSyncsChangeCount() throws {
        let suite = "modaPaste.tests.rawcopy.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let (store, dir) = try makeTempStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        let pbName = NSPasteboard.Name("modaPaste.tests.rawcopy.pb.\(UUID().uuidString)")
        let pb = NSPasteboard(name: pbName)
        defer { pb.releaseGlobally() }

        let library = ClipboardLibrary(defaults: defaults, store: store, pasteboard: pb)
        var toasts: [ToastNotificationPayload] = []
        let controller = PasteController(
            library: library,
            hotKeys: PasteHotKeyAction.makeCenter(defaults: defaults, backend: DummyHotKeyBackend()),
            defaults: defaults,
            postEventPreflight: { false },
            toastPresenter: { payload, _ in toasts.append(payload) }
        )

        let beforeCount = pb.changeCount
        controller.copyRawString("#515ADD", message: "Copied #515ADD")
        #expect(pb.string(forType: .string) == "#515ADD")
        #expect(pb.changeCount != beforeCount)
        #expect(library.currentLastChangeCount == pb.changeCount)
        #expect(toasts.last?.tone == .success)

        // Subsequent poll must not ingest the color format string we just copied.
        library.pollOnce()
        #expect(library.items.isEmpty)
    }

    @MainActor
    @Test("App switch immediately polls attributed to outgoing app before updating lastExternalApp")
    func appSwitchAttributesToOutgoingApp() async throws {
        let suite = "modaPaste.tests.appswitch.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let (store, dir) = try makeTempStore()
        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally(); defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: dir) }

        let library = ClipboardLibrary(defaults: defaults, store: store, pasteboard: pb)
        library.addIgnoredBundleID("com.example.SecretApp")
        let controller = PasteController(library: library, hotKeys: PasteHotKeyAction.makeCenter(defaults: defaults, backend: DummyHotKeyBackend()), defaults: defaults, postEventPreflight: { false }, toastPresenter: { _, _ in })

        // Copy in ignored app, switch immediately to Safari -> blocked and not re-captured later.
        controller.handleExternalAppSwitch(to: AppAttribution(bundleID: "com.example.SecretApp", name: "SecretApp"))
        pb.clearContents(); pb.setString("secret-from-ignored-app", forType: .string)
        controller.handleExternalAppSwitch(to: AppAttribution(bundleID: "com.apple.Safari", name: "Safari"))
        await library.waitForPendingIngests()
        library.pollOnce(attributedApp: AppAttribution(bundleID: "com.apple.Safari", name: "Safari"))
        await library.waitForPendingIngests()
        #expect(library.items.isEmpty)

        // Copy in Notes, switch immediately to Safari -> attributed to Notes, not Safari.
        controller.handleExternalAppSwitch(to: AppAttribution(bundleID: "com.apple.Notes", name: "Notes"))
        pb.clearContents(); pb.setString("copied-in-notes", forType: .string)
        controller.handleExternalAppSwitch(to: AppAttribution(bundleID: "com.apple.Safari", name: "Safari"))
        await library.waitForPendingIngests()
        #expect(library.items.count == 1 && library.items.first?.text == "copied-in-notes" && library.items.first?.sourceBundleID == "com.apple.Notes")

        // P2-4: Switching through modaPaste clears stale external attribution so a copy inside modaPaste is not attributed to Safari.
        controller.handleExternalAppSwitch(to: AppAttribution(bundleID: "com.modainnovation.modapaste", name: "modaPaste"), isCurrentApp: true)
        pb.clearContents(); pb.setString("copied-in-modapaste", forType: .string)
        controller.handleExternalAppSwitch(to: AppAttribution(bundleID: "com.apple.TextEdit", name: "TextEdit"))
        await library.waitForPendingIngests()
        #expect(library.items.count == 1 && library.items.first?.text == "copied-in-notes")

        // P2-4: Explicit unbundled attributedApp (bundleID == nil) must not inherit incoming frontmostApp bundle ID.
        let unbundledPayload = PasteboardReader.readPayload(
            from: pb,
            filterSensitiveContent: true,
            customIgnoredBundleIDs: [],
            frontmostApp: .current,
            attributedApp: AppAttribution(bundleID: nil, name: "cli-tool")
        )
        #expect(unbundledPayload?.sourceBundleID == nil && unbundledPayload?.sourceApp == "cli-tool")
    }

    @MainActor
    @Test("Polling suspends on sleep or screen lock and resumes with immediate sync on wake and unlock")
    func sleepAndLockSuspendPollingAndResumeWithSync() async throws {
        let suite = "modaPaste.tests.sleep.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let (store, dir) = try makeTempStore()
        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally(); defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: dir) }

        let (ws, dist) = (NotificationCenter(), NotificationCenter())
        let library = ClipboardLibrary(defaults: defaults, store: store, pasteboard: pb, workspaceNotificationCenter: ws, distributedNotificationCenter: dist)
        library.start(); defer { library.stop() }
        #expect(library.isPollerActive)

        ws.post(name: NSWorkspace.willSleepNotification, object: nil)
        #expect(!library.isPollerActive)
        pb.clearContents(); pb.setString("after-sleep-copy", forType: .string)
        library.pollOnce(); await library.waitForPendingIngests()
        #expect(library.items.isEmpty)

        ws.post(name: NSWorkspace.didWakeNotification, object: nil)
        #expect(library.isPollerActive)
        await library.waitForPendingIngests()
        #expect(library.items.first?.text == "after-sleep-copy")

        // Overlapping lock + screen sleep stays suspended on screensDidWake until unlock.
        dist.post(name: Notification.Name("com.apple.screenIsLocked"), object: nil)
        ws.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
        #expect(!library.isPollerActive)
        ws.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
        #expect(!library.isPollerActive)
        pb.clearContents(); pb.setString("after-unlock-copy", forType: .string)
        dist.post(name: Notification.Name("com.apple.screenIsUnlocked"), object: nil)
        #expect(library.isPollerActive)
        await library.waitForPendingIngests()
        #expect(library.items.first?.text == "after-unlock-copy")
    }
}
