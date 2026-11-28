import XCTest
@testable import LightNovelApp

final class EditionAnchorTests: XCTestCase {
    func testSavedAnchorRetainsItsEditionAndTextRange() throws {
        let anchor = BookAnchor(
            editionID: "demo-ja", href: "chapter.xhtml", spineIndex: 0,
            selector: "#opening", offset: 2, length: 3, quote: "渡し舟"
        )

        let data = try JSONEncoder().encode(anchor)
        let restored = try JSONDecoder().decode(BookAnchor.self, from: data)

        XCTAssertEqual(restored, anchor)
        XCTAssertEqual(restored.id, anchor.id)
    }
}
