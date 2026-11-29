import XCTest
@testable import LightNovelApp

final class PremiumChapterQuoteTests: XCTestCase {
    private func book(_ lines: [String]) -> Edition {
        let passages = lines.enumerated().map { index, text in
            Passage(anchor: BookAnchor(editionID: "book", href: "one", spineIndex: 0,
                                       selector: "#p\(index)", offset: 0, length: 1, quote: "字"), spokenText: text)
        }
        return Edition(id: "book", title: "Book", author: "", language: "ja",
                       chapters: [BookChapter(href: "one", title: "First", firstPassage: 0)], passages: passages, artwork: [])
    }

    func testWholeChapterUsesSpokenReadingsAndSplitsAtGraphemeBoundaries() async throws {
        let composed = "e\u{301}"
        let long = String(repeating: composed, count: 601)
        var edition = book(["  First. ", long, " Last. ", "Other."])
        edition.chapters.append(BookChapter(href: "two", title: "Next", firstPassage: 3))
        edition.passages[2].anchor.spineIndex = 17 // A legacy index still points to chapter one by href.
        edition.passages[3].anchor.href = "two"
        edition.passages[3].anchor.spineIndex = 1
        let quote = try await PremiumChapterQuote.estimate(edition: edition, position: 1, voice: "Demo", model: .flash)
        XCTAssertEqual(quote.passages, 0..<3)
        XCTAssertEqual(quote.chunks.map(\.passages), [0...0, 1...1, 1...2])
        XCTAssertEqual(quote.chunks.map(\.text), ["First.", String(repeating: composed, count: 600), composed + "\nLast."])
        XCTAssertEqual(quote.characters, 6 + 1_202 + 1 + 5)
        XCTAssertEqual(quote.microdollars, quote.characters * 40)
        let last = try await PremiumChapterQuote.estimate(edition: edition, position: 2, voice: "Demo", model: .flash)
        XCTAssertEqual(last, quote)
        let next = try await PremiumChapterQuote.estimate(edition: edition, position: 3, voice: "Demo", model: .multilingual)
        XCTAssertEqual(next.passages, 3..<4)
        XCTAssertEqual(next.title, "Next")
        XCTAssertEqual(next.chapter, 2)
        XCTAssertEqual(next.microdollars, 6 * 80)
    }

    func testEstimateTaskStaysStableAsPlaybackMovesInsideTheQuotedChapter() async throws {
        var edition = book(["First.", "Second.", "Third."])
        edition.chapters.append(BookChapter(href: "next", title: "Next", firstPassage: 2))
        edition.passages[2].anchor.href = "next"
        edition.passages[2].anchor.spineIndex = 1
        let quote = try await PremiumChapterQuote.estimate(edition: edition, position: 0, voice: "V", model: .flash)
        func selection(_ position: Int, id: String = "book", voice: String = "V", model: PremiumModel = .flash) -> PremiumEstimateSelection {
            PremiumEstimateSelection(editionID: id, position: position, voice: voice, model: model)
        }
        let initial = selection(0)
        XCTAssertEqual(selection(1).taskSelection(using: initial, quote: quote), initial)
        for changed in [selection(2), selection(1, id: "other"), selection(1, voice: "V2"), selection(1, model: .multilingual)] {
            XCTAssertEqual(changed.taskSelection(using: initial, quote: quote), changed)
        }
        XCTAssertEqual(selection(1).taskSelection(using: initial, quote: nil), selection(1))
    }

    func testRepeatedSpineDocumentsRemainSeparate() async throws {
        var edition = book(["First.", "Repeated."])
        edition.chapters.append(BookChapter(href: "one", title: "Again", firstPassage: 1))
        edition.passages[1].anchor.spineIndex = 1
        let quote = try await PremiumChapterQuote.estimate(edition: edition, position: 1, voice: "Demo", model: .flash)
        XCTAssertEqual(quote.chapter, 2)
        XCTAssertEqual(quote.passages, 1..<2)
        edition.chapters = []
        let legacy = try await PremiumChapterQuote.estimate(edition: edition, position: 0, voice: "Demo", model: .flash)
        XCTAssertEqual(legacy.chapter, 1)
        XCTAssertEqual(legacy.passages, 0..<1)
    }

    func testFullChapterCapRejectsWithoutTruncatingOrSplittingAGrapheme() async throws {
        let limit = String(repeating: "灯", count: 14_400)
        let accepted = try await PremiumChapterQuote.estimate(edition: book([limit]), position: 0, voice: "V", model: .flash)
        XCTAssertEqual(accepted.characters, 14_400)
        XCTAssertEqual(accepted.chunks.map(\.characters), Array(repeating: 1_200, count: 12))
        for lines in [[limit + "灯"], Array(repeating: String(repeating: "x", count: 601), count: 13),
                      ["e" + String(repeating: "\u{301}", count: 1_200)]] {
            do {
                _ = try await PremiumChapterQuote.estimate(edition: book(lines), position: 0, voice: "V", model: .flash)
                XCTFail("Unexpected partial estimate")
            } catch PremiumQuoteError.chapterLimit {}
        }
    }

    func testInvalidInputsHaveNoEstimate() async throws {
        let edition = book(["ok"])
        for voice in ["", "bad/id", "声", String(repeating: "a", count: 65)] {
            do {
                _ = try await PremiumChapterQuote.estimate(edition: edition, position: 0, voice: voice, model: .flash)
                XCTFail("Unexpected voice")
            } catch PremiumQuoteError.invalidVoice {}
        }
        var unknownChapter = edition
        unknownChapter.passages[0].anchor.href = "missing"
        for (input, position) in [(edition, -1), (book(["ok", " \n"]), 0), (unknownChapter, 0)] {
            do {
                _ = try await PremiumChapterQuote.estimate(edition: input, position: position, voice: "V", model: .flash)
                XCTFail("Unexpected estimate")
            } catch PremiumQuoteError.unavailable {}
        }
    }
}
