import ModaAppCore
import ModaDesign
import ModaPermissions
import Testing
@testable import modaPaste

@Suite("modaPaste", .serialized)
struct ModelsTests {
    @Test("Links are detected and searchable")
    func linksAreDetectedFromText() {
        let item = PasteItem(kind: .link, text: "https://modainnovation.com")
        #expect(item.kind == .link)
        #expect(item.matches("innovation"))
    }

    @Test("Preview flattens whitespace and newlines")
    func previewFlattensWhitespace() {
        let item = PasteItem(kind: .text, text: "  First line\nSecond line  ")
        #expect(item.preview == "First line Second line")
    }

    @Test("Pinned items stay in the searchable model")
    func pinnedItemsStayInTheSearchableModel() {
        let item = PasteItem(kind: .text, text: "Pinned note", isPinned: true)
        #expect(item.isPinned)
        #expect(item.matches("pinned"))
    }

    @Test("Settings pages and brand font integrate ModaKit")
    func settingsPagesAndBrandFontIntegrateModaKit() {
        let original = ModaLocale.shared.preference
        defer { ModaLocale.shared.preference = original }

        ModaLocale.shared.preference = .chinese
        #expect(SettingsPage.clipboard.title == "剪贴板")
        #expect(SettingsPage.general.title == "通用")
        #expect(SettingsPage.updates.title == "更新")
        #expect(PasteHotKeyAction.togglePanel.title == "打开剪贴板历史")
        #expect(PostEventAccess.guidance(appName: "modaPaste", pane: .accessibility).contains("辅助功能"))
        #expect(PostEventAccess.guidance(appName: "modaPaste", pane: .protection).contains("系统与 App 保护覆盖"))

        ModaLocale.shared.preference = .english
        #expect(SettingsPage.clipboard.title == "Clipboard")
        #expect(SettingsPage.general.title == "General")
        #expect(SettingsPage.updates.title == "Updates")
        #expect(PasteHotKeyAction.togglePanel.title == "Open clipboard history")
        #expect(PostEventAccess.guidance(appName: "modaPaste", pane: .accessibility).contains("Accessibility"))
        #expect(PostEventAccess.guidance(appName: "modaPaste", pane: .protection).contains("System & App Protection Overrides"))

        #expect(ModaTheme.registerBrandFont())
    }
}
