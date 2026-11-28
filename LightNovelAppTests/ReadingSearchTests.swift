import XCTest
@testable import LightNovelApp

final class ReadingSearchTests: XCTestCase {
    func testSearchUsesRenderedTextAndPreservesRepeatedPassagesInReadingOrder() async {
        let snippets = ["The bell rang.", "A leaf fell.", "The bell rang.", "灯がともった。"]
        let passages = snippets.enumerated().map { i, quote in
            Passage(anchor: BookAnchor(editionID: "test", href: "first", spineIndex: 0, selector: "#p" + String(i),
                                       offset: 0, length: quote.utf16.count, quote: quote),
                    spokenText: "Spoken pronunciation")
        }
        let edition = Edition(id: "test", title: "", author: "", language: "en", chapters: [], passages: passages, artwork: [])
        let repeated = await PassageSearch.find("  BELL  ", in: edition)
        let japanese = await PassageSearch.find("灯", in: edition)
        let empty = await PassageSearch.find(" ", in: edition)
        XCTAssertEqual(repeated, [0, 2])
        XCTAssertEqual(japanese, [3])
        XCTAssertTrue(empty.isEmpty)
        let spokenOnly = await PassageSearch.find("pronunciation", in: edition)
        XCTAssertTrue(spokenOnly.isEmpty)
    }
}
