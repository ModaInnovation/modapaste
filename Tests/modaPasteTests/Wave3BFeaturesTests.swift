import AppKit
import Carbon.HIToolbox
import CoreGraphics
import Foundation
import ImageIO
import ModaAppCore
import ModaHotKey
import ModaPermissions
import Testing
import UniformTypeIdentifiers
@testable import modaPaste

@MainActor
private final class NoopHotKeyBackend: HotKeyRegistrationBackend {
    func installHandler(onHotKey: @escaping @MainActor (UInt32) -> Void) -> OSStatus { noErr }
    func removeHandler() {}
    func isReservedBySystem(_ combo: KeyCombo) -> Bool { false }
    func register(_ combo: KeyCombo) -> Result<HotKeyRegistrationToken, HotKeyFailureReason> {
        .success(HotKeyRegistrationToken(rawValue: 1))
    }
    func unregister(_ token: HotKeyRegistrationToken) {}
}

private func makeStore(_ prefix: String) throws -> (HistoryStore, URL) {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("modapaste-w3b-\(prefix)-\(UUID().uuidString)", isDirectory: true)
    return (try HistoryStore(directoryURL: dir, inMemory: true), dir)
}

private func makeP3PNGData(width: Int, height: Int) -> Data {
    let cs = CGColorSpace(name: CGColorSpace.displayP3)!
    let ctx = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
        space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    ctx.setFillColor(red: 0.9, green: 0.2, blue: 0.4, alpha: 1.0)
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let img = ctx.makeImage()!
    let data = NSMutableData()
    let dest = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, img, nil)
    CGImageDestinationFinalize(dest)
    return data as Data
}

@Suite("Wave 3B: Fuzzy Search, Transforms, Paste Stack & Quick Look", .serialized)
struct Wave3BFeaturesTests {
    // MARK: - Fuzzy Search

    @Test("FuzzySearch handles CJK substrings, multi-term, bigrams, camelCase, snake_case, kebab-case, and highlights")
    func fuzzySearchCJKAndIdentifiers() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let cjk = PasteItem(kind: .text, text: "欢迎使用剪贴板历史工具", createdAt: now, lastUsedAt: now)
        let camel = PasteItem(kind: .text, text: "PasteKeyCommandResolver", createdAt: now, lastUsedAt: now)
        let store = PasteItem(kind: .text, text: "HistoryStore", createdAt: now, lastUsedAt: now)
        let snake = PasteItem(kind: .text, text: "user_profile_controller", createdAt: now, lastUsedAt: now)
        let kebab = PasteItem(kind: .text, text: "kebab-case-token", createdAt: now, lastUsedAt: now)
        let cross = PasteItem(kind: .text, text: "foo_bar_baz", createdAt: now, lastUsedAt: now)
        let pool = [cjk, camel, store, snake, kebab, cross]

        // CJK contiguous substring + valid highlight range
        let subHits = FuzzySearch.search(items: pool, query: "贴板", filter: .all)
        #expect(subHits.map(\.item.id) == [cjk.id])
        #expect(subHits[0].highlightRanges.map { String(cjk.listDisplayTitle[$0]) } == ["贴板"])

        // CJK multi-term query
        let multiHits = FuzzySearch.search(items: pool, query: "剪贴 历史", filter: .all)
        #expect(multiHits.map(\.item.id) == [cjk.id])
        #expect(multiHits[0].highlightRanges.count == 2)

        // CJK reordered bigram overlap
        let bigramHits = FuzzySearch.search(items: pool, query: "历史剪贴板", filter: .all)
        #expect(bigramHits.map(\.item.id) == [cjk.id])
        #expect(!bigramHits[0].highlightRanges.isEmpty)

        // camelCase acronyms
        let pkr = FuzzySearch.search(items: pool, query: "pkr", filter: .all)
        #expect(pkr.map(\.item.id) == [camel.id])
        #expect(pkr[0].highlightRanges.map { String(camel.listDisplayTitle[$0]) } == ["P", "K", "R"])

        let hs = FuzzySearch.search(items: pool, query: "hs", filter: .all)
        #expect(hs.map(\.item.id) == [store.id])

        // snake_case & kebab-case & cross-style camelCase -> snake_case
        #expect(FuzzySearch.search(items: pool, query: "upc", filter: .all).map(\.item.id) == [snake.id])
        #expect(FuzzySearch.search(items: pool, query: "kc", filter: .all).first?.item.id == kebab.id)
        #expect(FuzzySearch.search(items: pool, query: "kct", filter: .all).map(\.item.id) == [kebab.id])
        #expect(FuzzySearch.search(items: pool, query: "fooBar", filter: .all).map(\.item.id) == [cross.id])
    }

    @Test("FuzzySearch ranks exact > prefix > boundary > substring > acronym > secondary deterministically")
    func fuzzySearchDeterministicRanking() {
        let t = Date(timeIntervalSince1970: 1_700_000_000)
        let exact = PasteItem(kind: .text, text: "note", createdAt: t, lastUsedAt: t)
        let prefix = PasteItem(kind: .text, text: "notebook entry", createdAt: t, lastUsedAt: t)
        let boundary = PasteItem(kind: .text, text: "my note here", createdAt: t, lastUsedAt: t)
        let substring = PasteItem(kind: .text, text: "denotes value", createdAt: t, lastUsedAt: t)
        let acronym = PasteItem(kind: .text, text: "node_old_tree_env", createdAt: t, lastUsedAt: t)
        let secondary = PasteItem(kind: .text, text: "misc body", sourceApp: "note", createdAt: t, lastUsedAt: t)

        let hits = FuzzySearch.search(
            items: [secondary, acronym, substring, boundary, prefix, exact],
            query: "note",
            filter: .all
        )
        #expect(hits.map(\.item.id) == [exact.id, prefix.id, boundary.id, substring.id, acronym.id, secondary.id])
        #expect(hits.last?.highlightRanges.isEmpty == true)
    }

    @MainActor
    @Test("Fuzzy search handles 500 items in memory and falls back cleanly at 501 items")
    func fuzzySearchBoundaryFallback() async throws {
        let target = PasteItem(kind: .text, text: "PasteKeyCommandResolver", isPinned: true)
        let fillers500 = (0..<499).map { PasteItem(kind: .text, text: "filler item \($0)", isPinned: true) }
        let atLimit = [target] + fillers500
        #expect(atLimit.count == 500)
        let inMemoryHits = FuzzySearch.search(items: atLimit, query: "pkr", filter: .all)
        #expect(inMemoryHits.map(\.item.id) == [target.id])
        #expect(!inMemoryHits[0].highlightRanges.isEmpty)

        let extra = PasteItem(kind: .text, text: "fallback sentinel", isPinned: true)
        let overLimit = atLimit + [extra]
        #expect(overLimit.count == 501)
        let fallbackHits = FuzzySearch.search(items: overLimit, query: "pkr", filter: .all) { [extra] }
        #expect(fallbackHits.map(\.item.id) == [extra.id])
        #expect(fallbackHits[0].highlightRanges.isEmpty)

        // End-to-end check through ClipboardLibrary + HistoryStore.
        let suite = "modaPaste.tests.w3b.fuzzy.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let (store, dir) = try makeStore("fuzzy-limit")
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: dir) }

        let library = ClipboardLibrary(defaults: defaults, store: store)
        for item in atLimit { library.add(item) }
        #expect(library.items.count == 500)
        #expect(library.searchMatches(query: "pkr", filter: .all).map(\.item.id) == [target.id])

        library.add(extra)
        #expect(library.items.count == 501)
        await library.waitForPendingStoreWork()
        #expect(library.searchMatches(query: "pkr", filter: .all).isEmpty)
        let sqlFallback = library.searchMatches(query: "Command", filter: .all)
        #expect(sqlFallback.map(\.item.id) == [target.id])
        #expect(sqlFallback[0].highlightRanges.isEmpty)
    }

    // MARK: - Developer Transforms

    @Test("JSON pretty-print handles valid nested UTF-8 JSON and rejects invalid JSON")
    func jsonPrettyPrintTransform() {
        let raw = "\u{FEFF}{\"z\":1,\"a\":{\"url\":\"https://example.com/a/b\",\"zh\":\"你好\"}}"
        guard case .success(let pretty) = ClipboardTransforms.prettyPrintJSON(raw) else {
            Issue.record("Expected valid JSON to pretty-print")
            return
        }
        #expect(pretty.contains("\n"))
        #expect(pretty.contains("https://example.com/a/b"))
        #expect(pretty.contains("你好"))
        #expect(pretty.range(of: "\"a\"")!.lowerBound < pretty.range(of: "\"z\"")!.lowerBound)

        #expect(ClipboardTransforms.prettyPrintJSON("{not valid json") == .failure(.invalidJSON))
        #expect(ClipboardTransforms.prettyPrintJSON("\"bare string\"") == .failure(.invalidJSON))
        #expect(ClipboardTransforms.apply(.formatJSON, to: PasteItem(kind: .image, text: "")) == .failure(.unsupportedItemKind))
    }

    @Test("ANSI stripping cleans CSI colors, 256/RGB codes, and OSC 8/title sequences")
    func stripANSITransform() {
        let input = "\u{001B}]0;Terminal Title\u{0007}\u{001B}[31mERROR\u{001B}[0m \u{001B}[38;5;208mwarn\u{001B}[m \u{001B}]8;;https://example.com\u{001B}\\点击这里\u{001B}]8;;\u{001B}\\\nNext line"
        #expect(ClipboardTransforms.containsANSI(input))
        let stripped = ClipboardTransforms.stripANSI(input)
        #expect(stripped == "ERROR warn 点击这里\nNext line")
        #expect(!ClipboardTransforms.containsANSI(stripped))
    }

    @MainActor
    @Test("Redact & Paste uses ModaSecretRedactor without mutating stored original, and invalid JSON preserves clipboard")
    func redactAndPasteAndInvalidJSONSafety() async throws {
        let suite = "modaPaste.tests.w3b.transform.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let (store, dir) = try makeStore("transform")
        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally(); defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: dir) }

        let library = ClipboardLibrary(defaults: defaults, store: store, pasteboard: pb)
        var toasts: [ToastNotificationPayload] = []
        let controller = PasteController(
            library: library,
            hotKeys: PasteHotKeyAction.makeCenter(defaults: defaults, backend: NoopHotKeyBackend()),
            defaults: defaults,
            postEventPreflight: { false },
            toastPresenter: { payload, _ in toasts.append(payload) }
        )

        // Runtime-joined synthetic secret fixtures (zero contiguous secret literals).
        let ghToken = ["ghp", "1234567890" + "abcdefghij" + "1234567890"].joined(separator: "_")
        let stripeKey = ["sk", "live", "51H2xYz9AbCdEf1234567890"].joined(separator: "_")
        let awsKey = ["AKIA", "IOSFODNN7", "EXAMPLE"].joined()
        let bearer = ["Bearer", "AbCdEf1234567890GhIjKl"].joined(separator: " ")
        let envLine = ["API_KEY", "a9B8c7D6e5F4g3H2j1K0"].joined(separator: "=")
        let pem = ["-----BEGIN RSA", "PRIVATE KEY-----\nMIIE\n-----END RSA", "PRIVATE KEY-----"].joined(separator: " ")
        let payloadText = [ghToken, stripeKey, awsKey, bearer, envLine, pem].joined(separator: "\n")

        let secretItem = PasteItem(kind: .text, text: payloadText)
        library.add(secretItem)
        await library.waitForPendingStoreWork()

        controller.executeTransformedPaste(secretItem, transform: .redactSecrets, targetPID: nil, activateTarget: { true })
        let pasted = try #require(pb.string(forType: .string))
        #expect(pasted.contains("[REDACTED]"))
        for secret in [ghToken, stripeKey, awsKey, "AbCdEf1234567890GhIjKl", "a9B8c7D6e5F4g3H2j1K0", "PRIVATE KEY"] {
            #expect(!pasted.contains(secret))
        }
        // Stored original must remain untouched.
        #expect(library.items.first { $0.id == secretItem.id }?.text == payloadText)
        #expect(store.loadAll().first { $0.id == secretItem.id }?.text == payloadText)

        // Invalid JSON must never corrupt existing pasteboard contents.
        let sentinel = "preserve-me-on-clipboard"
        library.writeRawString(sentinel)
        let badJSON = PasteItem(kind: .text, text: "{broken")
        library.add(badJSON)
        controller.executeTransformedPaste(badJSON, transform: .formatJSON, targetPID: nil, activateTarget: { true })
        #expect(pb.string(forType: .string) == sentinel)
        #expect(toasts.last?.tone == .warning)
    }

    // MARK: - Paste Stack

    @MainActor
    @Test("Paste Stack stays on the chosen screen edge and moves above the history shelf")
    func stackOverlayPlacement() {
        let screen = CGRect(x: -1440, y: 90, width: 1440, height: 810)
        let size = PasteStackOverlay.size(count: 100)
        #expect(size == PasteStackOverlay.size(count: 5))
        #expect(PasteStackOverlay.size(count: 0) == PasteStackOverlay.size(count: 1))
        let shelf = PanelPlacementCalculator.frame(
            size: PastePanel.splitSize, visibleFrame: screen, invocation: .hotkey,
            preference: .bottom, statusItemFrame: nil, cursorLocation: .zero
        )
        for placement in PasteStackOverlayPlacement.allCases {
            let frame = placement.frame(in: screen, size: size)
            #expect(screen.contains(frame))
            switch placement {
            case .bottomLeft, .left: #expect(frame.minX == screen.minX + 14)
            case .bottomRight, .right: #expect(frame.maxX == screen.maxX - 14)
            }
            switch placement {
            case .bottomLeft, .bottomRight: #expect(frame.minY == screen.minY + 14)
            case .left, .right: #expect(frame.midY == screen.midY)
            }
            let moved = placement.frame(in: screen, size: size, avoiding: shelf)
            #expect(screen.contains(moved))
            #expect(!moved.intersects(shelf))
            #expect(moved.minX == frame.minX)
        }
    }

    @MainActor
    @Test("PasteStack handles FIFO/LIFO, skip, clear, privacy blocking, auto-deactivate, and sleep/lock reset")
    func pasteStackWorkflowAndPrivacy() async throws {
        let suite = "modaPaste.tests.w3b.stack.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let (store, dir) = try makeStore("stack")
        let pb = NSPasteboard.withUniqueName()
        let ws = NotificationCenter(), dist = NotificationCenter()
        defer { pb.releaseGlobally(); defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: dir) }

        let library = ClipboardLibrary(defaults: defaults, store: store, pasteboard: pb, workspaceNotificationCenter: ws, distributedNotificationCenter: dist)
        library.addIgnoredBundleID("com.example.Excluded")
        let controller = PasteController(
            library: library,
            hotKeys: PasteHotKeyAction.makeCenter(defaults: defaults, backend: NoopHotKeyBackend()),
            defaults: defaults,
            postEventPreflight: { false },
            toastPresenter: { _, _ in }
        )

        let a = PasteItem(kind: .text, text: "First")
        let b = PasteItem(kind: .text, text: "Second")
        let c = PasteItem(kind: .text, text: "Third")
        let blockedApp = PasteItem(kind: .text, text: "From 1P", sourceBundleID: "com.1password.1password")
        let ignoredApp = PasteItem(kind: .text, text: "From Excluded", sourceBundleID: "com.example.Excluded")
        let syntheticBearer = PasteItem(kind: .text, text: ["Bearer", "ZzYyXx9876543210AbCdEf"].joined(separator: " "))
        let syntheticEnv = PasteItem(kind: .text, text: ["TOKEN", "m8N7b6V5c4X3z2L1k0J9"].joined(separator: "="))

        // Privacy guards block protected apps, custom excluded apps, and secrets.
        for blocked in [blockedApp, ignoredApp, syntheticBearer, syntheticEnv] {
            #expect(!controller.pasteStack.enqueue(blocked, filterSensitiveContent: true, ignoreSecrets: true, customIgnoredBundleIDs: Set(library.ignoredBundleIDs)))
        }
        #expect(controller.pasteStack.isEmpty)

        // FIFO enqueue & dequeue
        #expect(controller.pasteStack.enqueue(a))
        #expect(controller.pasteStack.enqueue(b))
        #expect(controller.pasteStack.enqueue(c))
        #expect(controller.pasteStack.count == 3)
        #expect(controller.pasteStack.upcomingItems(limit: 2).map(\.id) == [a.id, b.id])
        #expect(controller.pasteStack.dequeueNext()?.id == a.id)
        #expect(controller.pasteStack.skipNext()?.id == b.id)
        #expect(controller.pasteStack.dequeueNext()?.id == c.id)
        #expect(!controller.pasteStack.isActive && controller.pasteStack.isEmpty)

        // LIFO order + sequential paste via controller
        controller.pasteStack.order = .lifo
        #expect(controller.pasteStack.enqueue(a))
        #expect(controller.pasteStack.enqueue(b))
        #expect(controller.pasteStack.upcomingItems(limit: 2).map(\.id) == [b.id, a.id])
        controller.executePasteNextFromStack(targetPID: nil, activateTarget: { true })
        await controller.waitForPendingPaste()
        #expect(pb.string(forType: .string) == "Second")
        #expect(controller.pasteStack.count == 1)
        controller.pasteStack.clear()
        #expect(controller.pasteStack.isEmpty && controller.pasteStack.isActive)

        // System sleep / screen lock resets stack cleanly.
        #expect(controller.pasteStack.enqueue(a))
        library.start(); defer { library.stop() }
        ws.post(name: NSWorkspace.willSleepNotification, object: nil)
        #expect(!controller.pasteStack.isActive && controller.pasteStack.isEmpty)

        #expect(controller.pasteStack.enqueue(b))
        dist.post(name: Notification.Name("com.apple.screenIsLocked"), object: nil)
        #expect(!controller.pasteStack.isActive && controller.pasteStack.isEmpty)
    }

    // MARK: - Quick Look, ModaKit 0.6.0 & Localization Parity

    @MainActor
    @Test("Quick Look key handling, preview models, P3 color-space preservation, and ModaKit 0.6.0 compatibility")
    func quickLookAndModaKit060() async throws {
        // Key resolution
        #expect(PasteKeyCommandResolver.resolve(keyCode: UInt16(kVK_ANSI_Y), modifiers: [.command], hasMarkedText: false, hasQuery: false, itemCount: 1, selectedIndex: 0) == .toggleQuickLook)
        #expect(PasteKeyCommandResolver.resolve(keyCode: UInt16(kVK_Space), modifiers: [], hasMarkedText: false, hasQuery: false, itemCount: 1, selectedIndex: 0, isSearching: true) == nil)
        #expect(PasteKeyCommandResolver.resolve(keyCode: UInt16(kVK_Space), modifiers: [], hasMarkedText: false, hasQuery: false, itemCount: 1, selectedIndex: 0) == .toggleQuickLook)
        #expect(PasteKeyCommandResolver.resolve(keyCode: UInt16(kVK_Space), modifiers: [], hasMarkedText: false, hasQuery: false, itemCount: 1, selectedIndex: 0, isQuickLookPresented: true) == .dismissQuickLook)
        #expect(PasteKeyCommandResolver.resolve(keyCode: UInt16(kVK_Escape), modifiers: [], hasMarkedText: false, hasQuery: true, itemCount: 1, selectedIndex: 0, isQuickLookPresented: true) == .dismissQuickLook)
        #expect(PasteKeyCommandResolver.resolve(keyCode: UInt16(kVK_ANSI_Y), modifiers: [.command], hasMarkedText: false, hasQuery: false, itemCount: 1, selectedIndex: 0, isQuickLookPresented: true) == .dismissQuickLook)

        // Transform & Paste Stack shortcuts
        #expect(PasteKeyCommandResolver.resolve(keyCode: UInt16(kVK_ANSI_J), modifiers: [.command, .shift], hasMarkedText: false, hasQuery: false, itemCount: 1, selectedIndex: 0) == .transformSelected(.formatJSON))
        #expect(PasteKeyCommandResolver.resolve(keyCode: UInt16(kVK_ANSI_A), modifiers: [.command, .shift], hasMarkedText: false, hasQuery: false, itemCount: 1, selectedIndex: 0) == .transformSelected(.stripANSI))
        #expect(PasteKeyCommandResolver.resolve(keyCode: UInt16(kVK_ANSI_R), modifiers: [.command, .shift], hasMarkedText: false, hasQuery: false, itemCount: 1, selectedIndex: 0) == .transformSelected(.redactSecrets))
        #expect(PasteKeyCommandResolver.resolve(keyCode: UInt16(kVK_ANSI_C), modifiers: [.command, .shift], hasMarkedText: false, hasQuery: false, itemCount: 1, selectedIndex: 0) == nil)
        #expect(PasteKeyCommandResolver.resolve(keyCode: UInt16(kVK_ANSI_C), modifiers: [.option, .shift, .command], hasMarkedText: false, hasQuery: false, itemCount: 1, selectedIndex: 0) == .enqueuePasteStackSelected)
        #expect(PasteKeyCommandResolver.resolve(keyCode: UInt16(kVK_ANSI_V), modifiers: [.option, .shift, .command], hasMarkedText: false, hasQuery: false, itemCount: 0, selectedIndex: nil) == .pasteNextFromStack)

        // Preview model modes
        let jsonModel = QuickLookPreviewModel.make(for: PasteItem(kind: .text, text: "{\"b\":2,\"a\":1}"))
        #expect(jsonModel.kindBadge == "JSON")
        if case .json(let formatted) = jsonModel.mode { #expect(formatted.contains("\n")) } else { Issue.record("Expected JSON mode") }
        let codeModel = QuickLookPreviewModel.make(for: PasteItem(kind: .text, text: "import SwiftUI\nstruct A { let x = 1 }"))
        if case .code = codeModel.mode {} else { Issue.record("Expected code mode") }

        // Display P3 color-space preservation
        let tempPNG = FileManager.default.temporaryDirectory.appendingPathComponent("modapaste-p3-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: tempPNG) }
        try makeP3PNGData(width: 24, height: 16).write(to: tempPNG)
        let loaded = try #require(QuickLookPreviewModel.loadImagePreservingColorSpace(from: tempPNG))
        #expect(loaded.cgImage.colorSpace?.name == CGColorSpace.displayP3)
        #expect(loaded.colorSpaceLabel == "Display P3")
        #expect((loaded.byteSize ?? 0) > 0)

        // Controller Quick Look lifecycle: Esc doesn't wipe query, arrows track, delete dismisses.
        let suite = "modaPaste.tests.w3b.ql.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let (store, dir) = try makeStore("ql")
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: dir) }
        let library = ClipboardLibrary(defaults: defaults, store: store)
        let i1 = PasteItem(kind: .text, text: "alpha one", createdAt: Date(timeIntervalSince1970: 20))
        let i2 = PasteItem(kind: .text, text: "alpha two", createdAt: Date(timeIntervalSince1970: 10))
        library.add(i1); library.add(i2)
        let controller = PasteController(library: library, hotKeys: PasteHotKeyAction.makeCenter(defaults: defaults, backend: NoopHotKeyBackend()), defaults: defaults, postEventPreflight: { false }, toastPresenter: { _, _ in })
        controller.query = "alpha"
        await controller.waitForPendingSearch()
        controller.selectedID = i1.id
        #expect(controller.handleKeyCommand(keyCode: UInt16(kVK_ANSI_Y), modifiers: [.command], hasMarkedText: false))
        #expect(controller.quickLookItemID == i1.id)
        #expect(controller.handleKeyCommand(keyCode: UInt16(kVK_DownArrow), modifiers: [], hasMarkedText: false))
        #expect(controller.quickLookItemID == i2.id)
        #expect(controller.handleKeyCommand(keyCode: UInt16(kVK_Escape), modifiers: [], hasMarkedText: false))
        #expect(controller.quickLookItemID == nil && controller.query == "alpha")
        controller.toggleQuickLook(for: i2); controller.delete(i2)
        await controller.waitForPendingSearch()
        #expect(!controller.isQuickLookPresented)

        // ModaKit 0.6.0 API presence check
        #expect(ModaPermissionKind.allCases.contains(.notifications))
        #expect(ModaPermissionKind.allCases.contains(.fullDiskAccess))
        let probe = ["ghp", "9876543210" + "zyxwvutsrq" + "0123456789"].joined(separator: "_")
        #expect(ModaSecretRedactor.containsSecret(probe))
        #expect(ModaSecretRedactor.redact(probe) == "[REDACTED]")
    }

    @Test("EN and ZH localization parity holds for all new Wave 3B labels")
    func localizationParityENZH() {
        let original = ModaLocale.shared.preference
        defer { ModaLocale.shared.preference = original }

        func snapshot() -> [String] {
            PasteHotKeyAction.allCases.map(\.title)
                + ClipboardTransformKind.allCases.map(\.title)
                + PasteStackOrder.allCases.map(\.title)
                + PasteStackOverlayPlacement.allCases.map(\.title)
                + [QuickLookPreviewModel.make(for: PasteItem(kind: .text, text: "func a() { return 1 }")).kindBadge,
                   QuickLookPreviewModel.make(for: PasteItem(kind: .text, text: "hello")).metricSummary,
                   QuickLookPreviewModel.make(for: PasteItem(kind: .file, text: "a", filePaths: ["/a", "/b"])).metricSummary]
        }

        ModaLocale.shared.preference = .chinese
        let zh = snapshot()
        ModaLocale.shared.preference = .english
        let en = snapshot()

        #expect(zh.count == en.count)
        for (z, e) in zip(zh, en) {
            #expect(!z.isEmpty && !e.isEmpty && z != e)
        }
    }

    // MARK: - Blind Review Regressions

    @MainActor
    @Test("P0-1 & P0-2: Live paste target resolution for closed panel and Option+Shift+Command+C default with migration")
    func livePasteTargetAndHotKeyMigration() async throws {
        let suite = "modaPaste.tests.w3b.p0.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let (store, dir) = try makeStore("p0")
        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally(); defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: dir) }

        #expect(PasteHotKeyAction.defaultTogglePasteStackCombo.display == "⌥⇧⌘C")
        #expect(PasteKeyCommandResolver.resolve(keyCode: UInt16(kVK_ANSI_C), modifiers: [.command, .shift], hasMarkedText: false, hasQuery: false, itemCount: 1, selectedIndex: 0) == nil)
        #expect(PasteKeyCommandResolver.resolve(keyCode: UInt16(kVK_ANSI_C), modifiers: [.option, .shift, .command], hasMarkedText: false, hasQuery: false, itemCount: 1, selectedIndex: 0) == .enqueuePasteStackSelected)

        // Pre-existing v0.3.4 togglePanel binding survives one-time Wave 3B migration, while clears persist.
        let customToggle = KeyCombo(code: UInt32(kVK_ANSI_K), modifiers: UInt32(controlKey | optionKey), name: "K")
        let encoded = try JSONEncoder().encode([PasteHotKeyAction.togglePanel: customToggle])
        defaults.set(encoded, forKey: PasteHotKeyAction.storageKey)
        let migrated = PasteHotKeyAction.makeCenter(defaults: defaults, backend: NoopHotKeyBackend())
        #expect(migrated.bindings[.togglePanel] == customToggle)
        #expect(migrated.bindings[.togglePasteStack] == PasteHotKeyAction.defaultTogglePasteStackCombo)
        #expect(migrated.bindings[.pasteNextFromStack] == PasteHotKeyAction.defaultPasteNextFromStackCombo)
        #expect(migrated.assign(nil, to: .togglePasteStack))
        let reloaded = PasteHotKeyAction.makeCenter(defaults: defaults, backend: NoopHotKeyBackend())
        #expect(reloaded.bindings[.togglePasteStack] == nil)

        // pasteNextFromStack() without opening PastePanel resolves live target PID and activates it.
        var activated = 0, sent = 0
        let livePID: pid_t = 7777
        let library = ClipboardLibrary(defaults: defaults, store: store, pasteboard: pb)
        let controller = PasteController(
            library: library,
            hotKeys: migrated,
            defaults: defaults,
            postEventPreflight: { true },
            pasteCommandSender: { _ in sent += 1; return nil },
            toastPresenter: { _, _ in },
            frontmostPIDProvider: { livePID },
            livePasteTargetProvider: { (livePID, { activated += 1; return true }) },
            sleepNanoseconds: { _ in }
        )
        controller.pasteStack.enqueue(PasteItem(kind: .text, text: "Queued live"))
        controller.pasteNextFromStack()
        for _ in 0..<20 where sent == 0 { await Task.yield() }
        #expect(pb.string(forType: .string) == "Queued live")
        #expect(activated == 1 && sent == 1)
    }

    @Test("P1-1: ANSI stripping stays linear on 20k repeated U+009D and terminates on C1 ST")
    func ansiLinearPerformanceAndC1ST() {
        let osc7 = "\u{001B}]8;;https://example.com\u{009C}link\u{001B}]8;;\u{009C}"
        let osc8 = "\u{009D}0;title\u{009C}body"
        #expect(ClipboardTransforms.stripANSI(osc7) == "link")
        #expect(ClipboardTransforms.stripANSI(osc8) == "body")

        let hostile = String(repeating: "\u{009D}", count: 20_000) + "tail"
        let start = ProcessInfo.processInfo.systemUptime
        let out = ClipboardTransforms.stripANSI(hostile)
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        #expect(out == hostile)
        #expect(elapsed < 0.5)
    }

    @MainActor
    @Test("P1-2: delete, clearUnpinned, trim, and clearAll prune or reset PasteStack")
    func pasteStackPruningOnMutations() throws {
        let suite = "modaPaste.tests.w3b.prune.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let (store, dir) = try makeStore("prune")
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: dir) }

        let library = ClipboardLibrary(defaults: defaults, store: store)
        let controller = PasteController(library: library, hotKeys: PasteHotKeyAction.makeCenter(defaults: defaults, backend: NoopHotKeyBackend()), defaults: defaults, postEventPreflight: { false }, toastPresenter: { _, _ in })

        let pinned = PasteItem(kind: .text, text: "keep pinned", isPinned: true)
        let unpinned = PasteItem(kind: .text, text: "drop unpinned")
        let deleted = PasteItem(kind: .text, text: "delete me")
        [pinned, unpinned, deleted].forEach { library.add($0); controller.pasteStack.enqueue($0) }
        controller.delete(deleted)
        #expect(!controller.pasteStack.items.contains { $0.id == deleted.id })

        library.clearUnpinned()
        #expect(controller.pasteStack.items.map(\.id) == [pinned.id])

        // Lowering capacity trims older unpinned items from pasteStack as well.
        let now = Date()
        let overflow = (0..<25).map { PasteItem(kind: .text, text: "t\($0)", createdAt: now.addingTimeInterval(Double($0)), lastUsedAt: now.addingTimeInterval(Double($0))) }
        overflow.forEach { library.add($0); controller.pasteStack.enqueue($0) }
        library.capacity = 20
        let liveIDs = Set(library.items.map(\.id))
        #expect(controller.pasteStack.items.allSatisfy { liveIDs.contains($0.id) })

        library.clearAll()
        #expect(controller.pasteStack.isEmpty && !controller.pasteStack.isActive)
    }

    @Test("P1-3: FuzzySearch finds matches past 2048 chars and misses fast over 500 long items")
    func fuzzySearchFullTextAndMissLatency() {
        let needle = "DEEP_NEEDLE_4096"
        let longItem = PasteItem(kind: .text, text: String(repeating: "a", count: 4096) + " " + needle)
        let hits = FuzzySearch.search(items: [longItem], query: "deep_needle_4096", filter: .all)
        #expect(hits.map(\.item.id) == [longItem.id])
        #expect(hits[0].highlightRanges.isEmpty)

        let body = String(repeating: "lorem ipsum dolor sit amet ", count: 120)
        let pool = (0..<500).map { PasteItem(kind: .text, text: "\($0) \(body)") }
        let start = ProcessInfo.processInfo.systemUptime
        let miss = FuzzySearch.search(items: pool, query: "zzzzqqqxxx", filter: .all)
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        #expect(miss.isEmpty)
        #expect(elapsed < 0.5)
    }

    @MainActor
    @Test("P1-4: Search cache invalidates on locale switch and keeps matchedTitle aligned")
    func searchCacheLocaleSwitch() throws {
        let original = ModaLocale.shared.preference
        defer { ModaLocale.shared.preference = original }
        let suite = "modaPaste.tests.w3b.locale.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let (store, dir) = try makeStore("locale")
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: dir) }

        let library = ClipboardLibrary(defaults: defaults, store: store)
        let img = PasteItem(kind: .image, text: "", pixelWidth: 100, pixelHeight: 50)
        library.add(img)

        ModaLocale.shared.preference = .chinese
        let zhHits = library.searchMatches(query: "图片", filter: .all)
        #expect(zhHits.map(\.item.id) == [img.id])
        #expect(zhHits[0].matchedTitle.contains("图片"))

        ModaLocale.shared.preference = .english
        let enHits = library.searchMatches(query: "Image", filter: .all)
        #expect(enHits.map(\.item.id) == [img.id])
        #expect(enHits[0].matchedTitle == img.listDisplayTitle)
        #expect(enHits[0].matchedTitle.contains("Image"))
    }

    @MainActor
    @Test("P1-5 & P1-6: Quick Look preserves scroll tick, isolates background shortcuts, and clears phantom state")
    func quickLookIsolationScrollAndPhantomState() throws {
        let isolatedKeys: [(Int, NSEvent.ModifierFlags)] = [
            (kVK_Tab, []), (kVK_Tab, [.shift]), (kVK_ANSI_1, [.command]), (kVK_ANSI_9, [.command]),
            (kVK_ANSI_C, [.command]), (kVK_ANSI_P, [.command]), (kVK_Delete, [.command]), (kVK_ANSI_Comma, [.command]),
        ]
        for (code, mods) in isolatedKeys {
            #expect(PasteKeyCommandResolver.resolve(keyCode: UInt16(code), modifiers: mods, hasMarkedText: false, hasQuery: false, itemCount: 9, selectedIndex: 0, isQuickLookPresented: true) == nil)
        }

        let suite = "modaPaste.tests.w3b.qliso.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let (store, dir) = try makeStore("qliso")
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: dir) }
        let library = ClipboardLibrary(defaults: defaults, store: store)
        let item = PasteItem(kind: .text, text: "hello")
        library.add(item)
        let controller = PasteController(library: library, hotKeys: PasteHotKeyAction.makeCenter(defaults: defaults, backend: NoopHotKeyBackend()), defaults: defaults, postEventPreflight: { false }, toastPresenter: { _, _ in })

        controller.toggleQuickLook(for: item)
        let tickBefore = controller.panelShownTick
        controller.dismissQuickLook()
        #expect(controller.panelShownTick == tickBefore)

        controller.toggleQuickLook(for: item)
        library.clearAll()
        #expect(!controller.isQuickLookPresented && controller.quickLookItemID == nil)
    }

    @MainActor
    @Test("P2-1, P2-3 & P2-4: Missing image blob finishes loading, multi-term matches, non-persistent dedup, and manual toast forwarding")
    func p2Regressions() async throws {
        let suite = "modaPaste.tests.w3b.p2.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let (store, dir) = try makeStore("p2")
        let pb = NSPasteboard.withUniqueName()
        defer { pb.releaseGlobally(); defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: dir) }

        // P2-1: Missing/invalid imageBlobPath resolves to (nil, item.id) cleanly.
        let missingImg = PasteItem(kind: .image, text: "", imageBlobPath: nil)
        #expect(QuickLookPreviewModel.resolveImageURL(for: missingImg, store: store) == nil)
        let loaded = await QuickLookPreviewModel.loadImage(for: missingImg, store: store)
        #expect(loaded.loaded == nil && loaded.finishedID == missingImg.id)

        // P2-3: Multi-term non-persistent fallback matches terms in any order.
        let note = PasteItem(kind: .text, text: "beta follows alpha")
        #expect(note.matches("alpha beta"))
        #expect(!note.matches("alpha gamma"))

        // P2-4: Non-persistent dedup emits merged item with updated fields.
        let library = ClipboardLibrary(defaults: defaults, store: store, pasteboard: pb)
        library.persistsHistory = false
        var captured: PasteItem?
        library.onItemCaptured = { captured = $0 }
        let t0 = Date(timeIntervalSince1970: 100), t1 = Date(timeIntervalSince1970: 200)
        library.add(PasteItem(kind: .text, text: "dup-note", sourceApp: "Old", createdAt: t0, lastUsedAt: t0))
        library.add(PasteItem(kind: .text, text: "dup-note", sourceApp: "New", createdAt: t1, lastUsedAt: t1), notifyCapture: true)
        #expect(captured?.sourceApp == "New" && captured?.lastUsedAt == t1)

        // P2-4: deliverPreparedClipboard forwards manualToastMessage on activation failure and focus timeout.
        var toasts: [ToastNotificationPayload] = []
        let controller = PasteController(
            library: library,
            hotKeys: PasteHotKeyAction.makeCenter(defaults: defaults, backend: NoopHotKeyBackend()),
            defaults: defaults,
            postEventPreflight: { true },
            toastPresenter: { payload, _ in toasts.append(payload) },
            frontmostPIDProvider: { 1 },
            sleepNanoseconds: { _ in }
        )
        let jsonItem = PasteItem(kind: .text, text: "{\"a\":1}")
        controller.executeTransformedPaste(jsonItem, transform: .formatJSON, targetPID: 99, activateTarget: { false })
        #expect(toasts.last?.message.contains("JSON") == true)
        controller.executeTransformedPaste(jsonItem, transform: .formatJSON, targetPID: 99, activateTarget: { true })
        for _ in 0..<30 where toasts.count < 2 { await Task.yield() }
        #expect(toasts.count == 2 && toasts.last?.message.contains("JSON") == true)
    }

    @Test("Bridged non-ASCII NSString full-text ASCII search avoids dangling buffer pointer")
    func bridgedNonASCIINSStringFullTextSearch() {
        let raw = "测试" + String(repeating: "a", count: 3000) + "target_needle"
        let utf16 = Array(raw.utf16)
        let bridged = NSString(characters: utf16, length: utf16.count) as String
        let item = PasteItem(kind: .text, text: bridged)
        let hits = FuzzySearch.search(items: [item], query: "target_needle", filter: .all)
        #expect(hits.count == 1)
        #expect(hits.first?.item.id == item.id)
    }

    @Test("CJK full-text search past 2048 chars succeeds and CJK miss stays fast")
    func cjkFullTextAndFastMiss() {
        let longCJK = String(repeating: "文档记录剪贴内容示例", count: 420) + "深层关键字"
        let targetItem = PasteItem(kind: .text, text: longCJK)
        let hits = FuzzySearch.search(items: [targetItem], query: "深层关键字", filter: .all)
        #expect(hits.map(\.item.id) == [targetItem.id])

        let pool = (0..<500).map { PasteItem(kind: .text, text: "\($0) " + String(repeating: "剪贴板历史搜索性能优化示例", count: 240)) }
        let start = ProcessInfo.processInfo.systemUptime
        let miss = FuzzySearch.search(items: pool, query: "不存在的火星词组", filter: .all)
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        #expect(miss.isEmpty)
        #expect(elapsed < 0.5)
    }

    @MainActor
    @Test("Empty query results are cached by libraryVersion and filter")
    func emptyQueryCacheHit() throws {
        let suite = "modaPaste.tests.w3b.emptycache.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let (store, dir) = try makeStore("emptycache")
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: dir) }

        let library = ClipboardLibrary(defaults: defaults, store: store)
        library.add(PasteItem(kind: .text, text: "alpha note"))
        library.add(PasteItem(kind: .link, text: "https://example.com"))

        let first = library.searchMatches(query: "   ", filter: .all)
        let afterFirst = library.searchComputeCount
        let second = library.searchMatches(query: "", filter: .all)
        #expect(library.searchComputeCount == afterFirst)
        #expect(second.map(\.item.id) == first.map(\.item.id))
        #expect(second.map(\.matchedTitle) == first.map(\.matchedTitle))

        _ = library.searchMatches(query: "", filter: .links)
        #expect(library.searchComputeCount == afterFirst + 1)
        _ = library.searchMatches(query: "", filter: .links)
        #expect(library.searchComputeCount == afterFirst + 1)
    }

    @MainActor
    @Test("Search debounce delays typing, clear and filter apply immediately, stale generations are dropped")
    func searchDebounceGenerationAndImmediateClear() async throws {
        let suite = "modaPaste.tests.w3b.debounce.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let (store, dir) = try makeStore("debounce")
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: dir) }

        let library = ClipboardLibrary(defaults: defaults, store: store)
        let alpha = PasteItem(kind: .text, text: "Alpha note")
        let beta = PasteItem(kind: .text, text: "Beta note")
        library.add(alpha)
        library.add(beta)

        let controller = PasteController(
            library: library,
            hotKeys: PasteHotKeyAction.makeCenter(defaults: defaults, backend: NoopHotKeyBackend()),
            defaults: defaults,
            postEventPreflight: { false },
            toastPresenter: { _, _ in }
        )
        controller.searchDebounceNanoseconds = 120_000_000
        await controller.waitForPendingSearch()
        let unfilteredIDs = controller.displayedMatches.map(\.item.id)
        #expect(unfilteredIDs.count == 2)

        controller.query = "Alpha"
        #expect(controller.displayedMatches.map(\.item.id) == unfilteredIDs)
        try await Task.sleep(for: .milliseconds(40))
        #expect(controller.displayedMatches.map(\.item.id) == unfilteredIDs)
        await controller.waitForPendingSearch()
        #expect(controller.displayedMatches.map(\.item.id) == [alpha.id])
        #expect(controller.selectedID == alpha.id)
        #expect(controller.displayedMatches.first?.matchedTitle == alpha.listDisplayTitle)

        controller.query = "zzzz-no-hit"
        controller.query = "Beta"
        await controller.waitForPendingSearch()
        #expect(controller.displayedMatches.map(\.item.id) == [beta.id])
        #expect(controller.selectedID == beta.id)
        #expect(!controller.displayedMatches.contains(where: { $0.item.id == alpha.id }))

        let clearStarted = ProcessInfo.processInfo.systemUptime
        controller.query = ""
        await controller.waitForPendingSearch()
        let clearElapsed = ProcessInfo.processInfo.systemUptime - clearStarted
        #expect(clearElapsed < 0.08)
        #expect(Set(controller.displayedMatches.map(\.item.id)) == Set([alpha.id, beta.id]))

        controller.query = "Alpha"
        await controller.waitForPendingSearch()
        let filterStarted = ProcessInfo.processInfo.systemUptime
        controller.filter = .text
        await controller.waitForPendingSearch()
        #expect(ProcessInfo.processInfo.systemUptime - filterStarted < 0.08)
        #expect(controller.displayedMatches.map(\.item.id) == [alpha.id])
    }

    @MainActor
    @Test("500-item miss search does not block the main actor")
    func backgroundMissSearchDoesNotBlockMainActor() async throws {
        let suite = "modaPaste.tests.w3b.bgsearch.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let (store, dir) = try makeStore("bgsearch")
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: dir) }

        let library = ClipboardLibrary(defaults: defaults, store: store)
        library.capacity = 500
        let body = String(repeating: "lorem ipsum dolor sit amet ", count: 120)
        for index in 0..<500 {
            library.add(PasteItem(kind: .text, text: "\(index) \(body)", isPinned: true))
        }

        let controller = PasteController(
            library: library,
            hotKeys: PasteHotKeyAction.makeCenter(defaults: defaults, backend: NoopHotKeyBackend()),
            defaults: defaults,
            postEventPreflight: { false },
            toastPresenter: { _, _ in }
        )
        controller.searchDebounceNanoseconds = 0
        await controller.waitForPendingSearch()

        let started = ProcessInfo.processInfo.systemUptime
        controller.query = "zzzzqqqxxx"
        let assignElapsed = ProcessInfo.processInfo.systemUptime - started
        #expect(assignElapsed < 0.05)

        let mainActorStarted = ProcessInfo.processInfo.systemUptime
        #expect(controller.displayedMatches.count == 500)
        #expect(ProcessInfo.processInfo.systemUptime - mainActorStarted < 0.02)

        await controller.waitForPendingSearch()
        #expect(controller.displayedMatches.isEmpty)
        #expect(controller.currentMatches().isEmpty)
    }
}
