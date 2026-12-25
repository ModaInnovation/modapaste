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
    func fuzzySearchBoundaryFallback() throws {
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
    func redactAndPasteAndInvalidJSONSafety() throws {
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
    @Test("PasteStack handles FIFO/LIFO, skip, clear, privacy blocking, auto-deactivate, and sleep/lock reset")
    func pasteStackWorkflowAndPrivacy() throws {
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
        #expect(controller.pasteStack.dequeueNext()?.id == a.id)
        #expect(controller.pasteStack.skipNext()?.id == b.id)
        #expect(controller.pasteStack.dequeueNext()?.id == c.id)
        #expect(!controller.pasteStack.isActive && controller.pasteStack.isEmpty)

        // LIFO order + sequential paste via controller
        controller.pasteStack.order = .lifo
        #expect(controller.pasteStack.enqueue(a))
        #expect(controller.pasteStack.enqueue(b))
        controller.executePasteNextFromStack(targetPID: nil, activateTarget: { true })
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
    func quickLookAndModaKit060() throws {
        // Key resolution
        #expect(PasteKeyCommandResolver.resolve(keyCode: UInt16(kVK_ANSI_Y), modifiers: [.command], hasMarkedText: false, hasQuery: false, itemCount: 1, selectedIndex: 0) == .toggleQuickLook)
        #expect(PasteKeyCommandResolver.resolve(keyCode: UInt16(kVK_Space), modifiers: [], hasMarkedText: false, hasQuery: false, itemCount: 1, selectedIndex: 0, isQuickLookPresented: false) == nil)
        #expect(PasteKeyCommandResolver.resolve(keyCode: UInt16(kVK_Space), modifiers: [], hasMarkedText: false, hasQuery: false, itemCount: 1, selectedIndex: 0, isQuickLookPresented: true) == .dismissQuickLook)
        #expect(PasteKeyCommandResolver.resolve(keyCode: UInt16(kVK_Escape), modifiers: [], hasMarkedText: false, hasQuery: true, itemCount: 1, selectedIndex: 0, isQuickLookPresented: true) == .dismissQuickLook)
        #expect(PasteKeyCommandResolver.resolve(keyCode: UInt16(kVK_ANSI_Y), modifiers: [.command], hasMarkedText: false, hasQuery: false, itemCount: 1, selectedIndex: 0, isQuickLookPresented: true) == .dismissQuickLook)

        // Transform & Paste Stack shortcuts
        #expect(PasteKeyCommandResolver.resolve(keyCode: UInt16(kVK_ANSI_J), modifiers: [.command, .shift], hasMarkedText: false, hasQuery: false, itemCount: 1, selectedIndex: 0) == .transformSelected(.formatJSON))
        #expect(PasteKeyCommandResolver.resolve(keyCode: UInt16(kVK_ANSI_A), modifiers: [.command, .shift], hasMarkedText: false, hasQuery: false, itemCount: 1, selectedIndex: 0) == .transformSelected(.stripANSI))
        #expect(PasteKeyCommandResolver.resolve(keyCode: UInt16(kVK_ANSI_R), modifiers: [.command, .shift], hasMarkedText: false, hasQuery: false, itemCount: 1, selectedIndex: 0) == .transformSelected(.redactSecrets))
        #expect(PasteKeyCommandResolver.resolve(keyCode: UInt16(kVK_ANSI_C), modifiers: [.command, .shift], hasMarkedText: false, hasQuery: false, itemCount: 1, selectedIndex: 0) == .enqueuePasteStackSelected)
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
        controller.query = "alpha"; controller.selectedID = i1.id
        #expect(controller.handleKeyCommand(keyCode: UInt16(kVK_ANSI_Y), modifiers: [.command], hasMarkedText: false))
        #expect(controller.quickLookItemID == i1.id)
        #expect(controller.handleKeyCommand(keyCode: UInt16(kVK_DownArrow), modifiers: [], hasMarkedText: false))
        #expect(controller.quickLookItemID == i2.id)
        #expect(controller.handleKeyCommand(keyCode: UInt16(kVK_Escape), modifiers: [], hasMarkedText: false))
        #expect(controller.quickLookItemID == nil && controller.query == "alpha")
        controller.toggleQuickLook(for: i2); controller.delete(i2)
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
}
