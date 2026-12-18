import Testing
@testable import LightNovelApp

struct AudiobookScopeTests {
    private let edition: Edition = {
        let texts = ["At the dock.", "“You’re late.”", "灯", String(repeating: "🪷", count: 480),
                     String(repeating: "s", count: 200), "Later.", "On the ferry."]
        let passages = texts.enumerated().map { i, text in
            Passage(anchor: BookAnchor(editionID: "story", href: i < 6 ? "one" : "two", spineIndex: i < 6 ? 0 : 1,
                                       selector: "p\(i)", offset: 0, length: text.utf16.count, quote: text), spokenText: text)
        }
        return Edition(id: "story", title: "Story", author: "", language: "en",
                       chapters: [.init(href: "one", title: "One", firstPassage: 0),
                                  .init(href: "two", title: "Two", firstPassage: 6)], passages: passages, artwork: [])
    }()

    @Test func testPreviewStaysWithinCurrentChapterAndCountsSpokenScalars() {
        #expect(AudiobookScope.preview.range(edition, at: 1) == 1..<4)
        #expect(AudiobookScope.preview.range(edition, at: 4) == 4..<6)
        #expect(AudiobookScope.preview.range(edition, at: 6) == 6..<7)
        #expect(AudiobookScope.chapter.range(edition, at: 2) == 0..<6)
        #expect(AudiobookScope.book.range(edition, at: 2) == 0..<7)
        #expect(AudiobookScope.preview.range(edition, at: -1) == nil)
        #expect(AudiobookScope.chapter.range(edition, at: 7) == nil)
    }

    @Test func chapterScrubbingAndSelectionUsePublishedHeadingsAcrossSpineFiles() {
        var book = edition
        book.chapters = [.init(href: "one", title: "Chapter 1", firstPassage: 0),
                         .init(href: "insert", title: "4", firstPassage: 2),
                         .init(href: "two", title: "Chapter 2", firstPassage: 6)]
        for i in 2..<6 {
            book.passages[i].anchor.spineIndex = 1
            book.passages[i].anchor.href = "insert"
        }
        #expect(book.spokenChapterEnd(at: 1) == 2)
        #expect(AudiobookScope.chapter.range(book, at: 4) == 0..<6)
        book.chapters[1].title = "A named subsection"
        book.contentsStarts = [0, 6]
        #expect(AudiobookScope.chapter.range(book, at: 1) == 0..<6)
        #expect(AudiobookScope.chapter.range(book, at: 6) == 6..<7)
        book.contentsStarts = []
        #expect(AudiobookScope.chapter.range(book, at: 1) == 0..<2)
    }

    @Test func testPreviewNeverCutsAnAnchorEvenIfItIsLong() {
        var book = edition
        book.passages[1].spokenText = String(repeating: "x", count: 1200)
        #expect(AudiobookScope.preview.range(book, at: 1) == 1..<2)
        book.passages = []
        #expect(AudiobookScope.book.range(book, at: 0) == nil)
    }
}
