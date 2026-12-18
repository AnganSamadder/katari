import XCTest
@testable import LightNovelApp

final class ReadingSearchTests: XCTestCase {
    func testResultAndBookmarkTitlesRespectSpinePositionAndLegacyFallback() async {
        let chapters = ["First", "Reprise"].enumerated().map {
            BookChapter(href: "song", title: $0.element, firstPassage: $0.offset)
        }
        let passages = [0, 1].map {
            Passage(anchor: BookAnchor(editionID: "test", href: "song", spineIndex: $0,
                                       selector: "#p", offset: 0, length: 4, quote: "Bell"), spokenText: "Bell")
        }
        var edition = Edition(id: "test", title: "", author: "", language: "en",
                              chapters: chapters, passages: passages, artwork: [])
        let results = await PassageSearch.find("Bell", in: edition)
        XCTAssertEqual(results.compactMap { edition.chapterTitle(at: $0) }, ["First", "Reprise"])
        edition.passages[0].anchor.spineIndex = 99
        XCTAssertEqual(edition.chapterTitle(at: 0), "First")
        edition.passages[0].anchor.href = "missing"
        XCTAssertNil(edition.chapterTitle(at: 0))
    }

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
