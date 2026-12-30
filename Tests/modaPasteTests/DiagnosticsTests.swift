import Foundation
import ModaAppCore
import ModaDiagnostics
import ModaHotKey
import Testing
@testable import modaPaste

@MainActor
private final class FailingHotKeyBackend: HotKeyRegistrationBackend {
    var failure: HotKeyFailureReason = .reservedBySystem

    func installHandler(onHotKey: @escaping @MainActor (UInt32) -> Void) -> OSStatus {
        noErr
    }

    func removeHandler() {}

    func isReservedBySystem(_ combo: KeyCombo) -> Bool {
        false
    }

    func register(_ combo: KeyCombo) -> Result<HotKeyRegistrationToken, HotKeyFailureReason> {
        .failure(failure)
    }

    func unregister(_ token: HotKeyRegistrationToken) {}
}

@Suite("modaPaste Diagnostics")
struct DiagnosticsTests {
    @MainActor
    @Test("DiagnosticContributor reports aggregate stats and never leaks clipboard content")
    func diagnosticContributorReportsStatsWithoutLeakingClipboardContent() throws {
        let suiteName = "modaPaste.tests.diagnostics.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("modapaste-diag-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let storeDir = tempDir.appendingPathComponent("store", isDirectory: true)
        let store = try HistoryStore(directoryURL: storeDir, inMemory: false)
        let library = ClipboardLibrary(defaults: defaults, store: store)
        library.capacity = 100
        library.persistsHistory = true
        library.isPaused = true

        let secretText = "SUPER_SECRET_CLIPBOARD_PASSWORD_9911 sk-proj-secret1234567890abcdef"
        let secretPath = "/Users/alice/Private/bank-statement.pdf"
        let secretLink = "https://internal.example.com/reset?token=secret_reset_token_42"
        let secretImageBytes = Data("FAKE_PNG_IMAGE_PAYLOAD_SECRET".utf8)
        let secretImageHash = ClipboardClassifier.sha256Hex(kind: .image, payload: secretImageBytes)
        let secretImagePath = "blobs/\(secretImageHash).png"
        try store.writeBlob(data: secretImageBytes, relativePath: secretImagePath)

        library.add(PasteItem(
            kind: .text,
            text: "\(secretText) \(secretPath)",
            sourceApp: "1Password",
            isPinned: true
        ))
        library.add(PasteItem(
            kind: .link,
            text: secretLink,
            sourceApp: "Safari",
            isPinned: false
        ))
        library.add(PasteItem(
            kind: .image,
            contentHash: secretImageHash,
            text: "",
            imageBlobPath: secretImagePath,
            sourceApp: "Preview",
            isPinned: false
        ))

        var granted = false
        let hotKeys = PasteHotKeyAction.makeCenter(defaults: defaults, backend: FailingHotKeyBackend())
        let diagnostics = DiagnosticCenter(directoryURL: tempDir, appName: "modaPaste")
        let controller = PasteController(
            library: library,
            hotKeys: hotKeys,
            diagnostics: diagnostics,
            postEventPreflight: { granted },
            postEventRequest: { granted },
            openSettingsURL: { _ in true },
            pasteCommandSender: { _ in nil }
        )

        let contributor = controller.diagnosticContributor()
        #expect(contributor.diagnosticAttachments().isEmpty)

        let sections = contributor.diagnosticSections()
        #expect(sections.count == 1)

        let items = Dictionary(uniqueKeysWithValues: sections[0].items.map { ($0.key, $0.value) })
        #expect(items["historyCount"] == "3")
        #expect(items["pinnedCount"] == "1")
        #expect(items["capacity"] == "100")
        #expect(items["persistsHistory"] == "true")
        #expect(items["isPaused"] == "true")
        #expect(items["togglePanelShortcutConfigured"] == "true")
        #expect(items["pasteAccessGranted"] == "false")

        // Verify state updates reflect in subsequent snapshots.
        granted = true
        controller.refreshPasteAccess()
        #expect(hotKeys.assign(nil, to: .togglePanel))

        let updatedItems = Dictionary(
            uniqueKeysWithValues: controller.diagnosticContributor().diagnosticSections()[0].items.map { ($0.key, $0.value) }
        )
        #expect(updatedItems["togglePanelShortcutConfigured"] == "false")
        #expect(updatedItems["pasteAccessGranted"] == "true")

        // Verify markdown report and ZIP export contain zero clipboard plaintext or secrets.
        let env = DiagnosticEnvironment.current(appName: "modaPaste", displays: [])
        let markdown = IssueReportBuilder.buildMarkdown(
            draft: IssueReportDraft(title: "Clipboard check", category: .bug),
            environment: env,
            recentErrors: diagnostics.recentErrors(),
            extraSections: sections
        )

        let forbiddenSnippets = [
            "SUPER_SECRET_CLIPBOARD_PASSWORD_9911",
            "sk-proj-secret1234567890abcdef",
            "bank-statement.pdf",
            "secret_reset_token_42",
            "FAKE_PNG_IMAGE_PAYLOAD_SECRET",
            secretImageBytes.base64EncodedString(),
            "1Password",
        ]
        for secret in forbiddenSnippets {
            #expect(!markdown.contains(secret))
        }
        #expect(DiagnosticRedactor.detectSensitiveLeak(in: markdown) == nil)

        let archiveURL = tempDir.appendingPathComponent("modaPaste-diagnostics-test.zip")
        try DiagnosticBundleExporter.exportArchive(
            center: diagnostics,
            environment: env,
            extraSectionsProvider: { sections },
            to: archiveURL
        )
        #expect(FileManager.default.fileExists(atPath: archiveURL.path))
    }

    @MainActor
    @Test("PasteController records hotkey and auto-paste failures and exposes expected FeedbackConfig")
    func controllerRecordsFailuresAndFeedbackConfig() throws {
        let suiteName = "modaPaste.tests.diagnostics.events.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("modapaste-diag-events-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let backend = FailingHotKeyBackend()
        backend.failure = .reservedBySystem
        let hotKeys = PasteHotKeyAction.makeCenter(defaults: defaults, backend: backend)
        let diagnostics = DiagnosticCenter(directoryURL: tempDir, appName: "modaPaste")
        let store = try HistoryStore(
            directoryURL: tempDir.appendingPathComponent("store", isDirectory: true),
            inMemory: true
        )

        let controller = PasteController(
            library: ClipboardLibrary(defaults: defaults, store: store),
            hotKeys: hotKeys,
            diagnostics: diagnostics,
            postEventPreflight: { true },
            postEventRequest: { true },
            openSettingsURL: { _ in true },
            pasteCommandSender: { _ in "event_source_unavailable" }
        )

        hotKeys.start()
        controller.performAutoPasteCommand(kind: .text)

        let errors = diagnostics.recentErrors()
        #expect(errors.count == 4)

        let hotKeyErrors = errors.filter { $0.category == "hotkey" && $0.event == "registration_failed" }
        #expect(hotKeyErrors.count == PasteHotKeyAction.allCases.count)
        let actions = Set(hotKeyErrors.compactMap { $0.fields["action"] })
        #expect(actions == Set(PasteHotKeyAction.allCases.map(\.rawValue)))
        #expect(hotKeyErrors.allSatisfy { $0.fields["reason"] == "reserved_by_system" })

        let pasteError = try #require(errors.last)
        #expect(pasteError.category == "paste")
        #expect(pasteError.event == "auto_paste_failed")
        #expect(pasteError.fields["kind"] == "text")
        #expect(pasteError.fields["reason"] == "event_source_unavailable")

        #expect(PasteDiagnostics.feedbackConfig.appName == "modaPaste")
        #expect(PasteDiagnostics.feedbackConfig.issueURL.absoluteString == "https://github.com/ModaInnovation/modapaste/issues/new")
        #expect(PasteDiagnostics.feedbackConfig.supportEmail == "support@modainnovation.com")
    }
}
