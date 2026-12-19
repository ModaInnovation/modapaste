import XCTest
@testable import modaPaste

final class ModelsTests: XCTestCase {
    func testLinksAreDetectedFromText() {
        let item = PasteItem(kind: .link, text: "https://modainnovation.com")
        XCTAssertEqual(item.kind, .link)
        XCTAssertTrue(item.matches("innovation"))
    }

    func testPreviewFlattensWhitespace() {
        let item = PasteItem(kind: .text, text: "  First line\nSecond line  ")
        XCTAssertEqual(item.preview, "First line Second line")
    }

    func testPinnedItemsStayInTheSearchableModel() {
        let item = PasteItem(kind: .text, text: "Pinned note", isPinned: true)
        XCTAssertTrue(item.isPinned)
        XCTAssertTrue(item.matches("pinned"))
    }
}
