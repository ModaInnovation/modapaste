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

    @Test("Long text previews are bounded and CRLF counts as one line break")
    func longTextPreviewIsBounded() {
        let limit = PasteItem.previewTextLimit
        let long = PasteItem(kind: .text, text: String(repeating: "a", count: limit + 1))
        #expect(long.previewText.count == limit)
        #expect(long.isPreviewTruncated)
        #expect(long.preview.count == 300)
        #expect(long.text.count == limit + 1)
        #expect(!PasteItem(kind: .text, text: String(repeating: "a", count: limit)).isPreviewTruncated)

        #expect(PasteItem(kind: .text, text: "a\r\nb\nc\rd").lineCount == 4)
        #expect(PasteItem(kind: .text, text: String(repeating: " ", count: 400) + "x").preview == "x")

        let multiline = PasteItem(kind: .text, text: String(repeating: "line\n", count: 800))
        let summary = multiline.summarized()
        #expect(!summary.hasResidentFullText)
        #expect(summary.text.count == PasteItem.summaryTextLimit)
        #expect(summary.charCount == multiline.charCount)
        #expect(summary.lineCount == multiline.lineCount)
        #expect(summary.withFullText(multiline.text).text == multiline.text)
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
        #expect(PostEventAccess.guidance(appName: "modaPaste", pane: .protection).contains("System & App Protection Override"))

        #expect(ModaTheme.registerBrandFont())

        ModaLocale.shared.preference = .chinese
        #expect(PrivacyPolicy.defaultProtectedApps.first { $0.bundleID == "com.apple.Passwords" }?.displayName == "密码")
        #expect(PrivacyPolicy.defaultProtectedApps.first { $0.bundleID == "com.apple.keychainaccess" }?.displayName == "钥匙串访问")

        ModaLocale.shared.preference = .english
        #expect(PrivacyPolicy.defaultProtectedApps.first { $0.bundleID == "com.apple.Passwords" }?.displayName == "Passwords")
        #expect(PrivacyPolicy.defaultProtectedApps.first { $0.bundleID == "com.apple.keychainaccess" }?.displayName == "Keychain Access")
    }
}
