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

    func testHistoricalRequestIdentityUsesExactTextScopeAndSplitOffset() async throws {
        // Fixed SHA-256 vectors use the original length-prefixed UTF-8 request format.
        let key = "d826054c01f678ddde88d7e84a4ad7ebeb03f57301021d51a84a360cf584731a"
        let history = PremiumAttemptHistory(attempts: [key])
        let line = String(repeating: "字", count: 2_400)
        func matches(_ edition: Edition, voice: String = "V", model: PremiumModel = .flash) async throws -> Bool {
            try await PremiumChapterQuote.estimate(edition: edition, position: 0, voice: voice, model: model,
                                                   history: history).hasRecordedAttempt
        }
        let original = book([line])
        let found = try await matches(original)
        XCTAssertTrue(found)
        var otherEdition = original
        otherEdition.id = "other"
        var otherLanguage = original
        otherLanguage.language = "en"
        for candidate in [otherEdition, otherLanguage, book([String(line.prefix(1_200))]), book([String(line.dropLast()) + "他"])] {
            let found = try await matches(candidate)
            XCTAssertFalse(found)
        }
        let otherVoice = try await matches(original, voice: "Other")
        let otherModel = try await matches(original, model: .multilingual)
        XCTAssertFalse(otherVoice)
        XCTAssertFalse(otherModel)
    }

    func testInteriorLegacyExcerptUsesHistoricalBoundsAndLedgerFallback() async throws {
        let key = "fa499bb798b59a0018ad20acf685c407c98c194d309b16849462531e5daf388e"
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        for (field, expected) in [("", true), (#","excerptAttempts":[]"#, false)] {
            try Data(#"{"consent":true,"retain":false,"spent":400,"attempts":["\#(key)"]\#(field)}"#.utf8).write(to: file)
            guard case let .available(_, history) = await PremiumLocalBudget.read(from: file) else {
                return XCTFail("Expected a readable ledger")
            }
            let quote = try await PremiumChapterQuote.estimate(edition: book(["One", "Two", "三"]), position: 0,
                                                               voice: "V", model: .flash, history: history)
            XCTAssertEqual(quote.hasRecordedAttempt, expected)
            XCTAssertEqual(quote.chunks.map(\.text), expected ? ["One", "Two\n三"] : ["One\nTwo\n三"])
        }
    }

    func testCompleteEarlierChapterCanReplaceAnIncompatibleCachedPrefix() async throws {
        let lines = [600, 500, 400].map { String(repeating: "字", count: $0) }
        let edition = book(lines)
        let regular = try await PremiumChapterQuote.estimate(edition: edition, position: 0, voice: "V", model: .flash)
        XCTAssertEqual(regular.chunks.map(\.passages), [0...1, 2...2])
        let partial = try await PremiumChapterQuote.estimate(edition: edition, position: 0, voice: "V", model: .flash,
                                                            cachedBytesByRequest: [regular.requestIDs[0]: 512])
        let old = [PremiumChapterQuote.Chunk(passages: 0...0, passageTexts: [lines[0]]),
                   PremiumChapterQuote.Chunk(passages: 1...2, passageTexts: Array(lines[1...]))]
        let ids = old.map { $0.requestID(editionID: edition.id, language: edition.language, voice: "V", model: .flash) }
        let incomplete = try await partial.historicalLayout(in: edition, requests: [regular.requestIDs[0], ids[1]])
        XCTAssertNil(incomplete)
        let complete = try await partial.historicalLayout(in: edition, requests: Set(ids).union(partial.cachedRequestIDs))
        XCTAssertEqual(complete?.quote.requestIDs, ids)
        XCTAssertEqual(complete?.quote.missingIndices, [0, 1])
    }

    func testLastPassageOfHistoricalSpineSplitIsRecognizedOnlyInThatLayout() async throws {
        let history = PremiumAttemptHistory(attempts: ["631e8cb383c08e83ac967e533e53ba08ca0ff523626906076cacbe3809042f8e"])
        var edition = book(["One", "Two", "三"])
        let regular = try await PremiumChapterQuote.estimate(edition: edition, position: 0, voice: "V",
                                                             model: .flash, history: history)
        XCTAssertFalse(regular.hasRecordedAttempt)
        edition.chapters.append(BookChapter(href: "plate", title: "Plate", firstPassage: 2))
        let trailingPlate = try await PremiumChapterQuote.estimate(edition: edition, position: 1, voice: "V",
                                                                   model: .flash, history: history)
        XCTAssertTrue(trailingPlate.hasRecordedAttempt)
        XCTAssertEqual(trailingPlate.chunks.map(\.text), ["One\nTwo", "三"])
        XCTAssertEqual(trailingPlate.microdollars, regular.microdollars - PremiumModel.flash.microdollarsPerCharacter)
        let partial = try await PremiumChapterQuote.estimate(edition: edition, position: 0, voice: "V", model: .flash,
                                                             history: history, cachedBytesByRequest: [trailingPlate.requestIDs[1]: 900])
        XCTAssertEqual(partial.requestIDs, partial.chunks.map {
            $0.requestID(editionID: edition.id, language: edition.language, voice: "V", model: .flash)
        })
        XCTAssertEqual(partial.requestIDs, trailingPlate.requestIDs)
        XCTAssertFalse(partial.hasRecordedAttempt)
        XCTAssertEqual(partial.missingIndices, [0])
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
