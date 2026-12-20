import Foundation
import ModaDiagnostics
import ModaHotKey

enum PasteDiagnostics {
    static let feedbackConfig = FeedbackConfig(
        appName: "modaPaste",
        issueURL: URL(string: "https://github.com/ModaInnovation/modapaste/issues/new")!,
        supportEmail: FeedbackConfig.defaultSupportEmail
    )

    static func failureReasonCode(_ reason: HotKeyFailureReason) -> String {
        switch reason {
        case .handlerInstallFailed(let status):
            return "handler_install_failed(\(status))"
        case .reservedBySystem:
            return "reserved_by_system"
        case .registrationFailed(let status):
            return "registration_failed(\(status))"
        }
    }
}

/// Privacy-first diagnostic contributor for modaPaste.
/// Only aggregate counts, configuration flags, and permission states are reported;
/// clipboard plaintext, images, source apps, and file paths are never included.
struct PasteDiagnosticContributor: DiagnosticContributor, Equatable, Sendable {
    let historyCount: Int
    let pinnedCount: Int
    let capacity: Int
    let persistsHistory: Bool
    let isPaused: Bool
    let togglePanelShortcutConfigured: Bool
    let pasteAccessGranted: Bool

    init(
        historyCount: Int,
        pinnedCount: Int,
        capacity: Int,
        persistsHistory: Bool,
        isPaused: Bool,
        togglePanelShortcutConfigured: Bool,
        pasteAccessGranted: Bool
    ) {
        self.historyCount = historyCount
        self.pinnedCount = pinnedCount
        self.capacity = capacity
        self.persistsHistory = persistsHistory
        self.isPaused = isPaused
        self.togglePanelShortcutConfigured = togglePanelShortcutConfigured
        self.pasteAccessGranted = pasteAccessGranted
    }

    @MainActor
    init(
        library: ClipboardLibrary,
        hotKeys: HotKeyCenter<PasteHotKeyAction>,
        pasteAccess: Bool
    ) {
        self.init(
            historyCount: library.items.count,
            pinnedCount: library.items.filter(\.isPinned).count,
            capacity: library.capacity,
            persistsHistory: library.persistsHistory,
            isPaused: library.isPaused,
            togglePanelShortcutConfigured: hotKeys.bindings[.togglePanel] != nil,
            pasteAccessGranted: pasteAccess
        )
    }

    func diagnosticSections() -> [DiagnosticSection] {
        [
            DiagnosticSection(
                id: "modapaste-state",
                title: "modaPaste State",
                pairs: [
                    ("historyCount", String(historyCount)),
                    ("pinnedCount", String(pinnedCount)),
                    ("capacity", String(capacity)),
                    ("persistsHistory", String(persistsHistory)),
                    ("isPaused", String(isPaused)),
                    ("togglePanelShortcutConfigured", String(togglePanelShortcutConfigured)),
                    ("pasteAccessGranted", String(pasteAccessGranted)),
                ]
            ),
        ]
    }
}
