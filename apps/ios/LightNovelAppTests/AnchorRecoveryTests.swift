import Foundation
import SwiftData
import Testing
@testable import LightNovelApp

@MainActor
struct AnchorRecoveryTests {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let directoryID = UUID()

    private func edition(_ id: String = "Ferry") -> Edition {
        let chapter = "deck.xhtml"
        let passages = ["出発。", "A lantern swings.", "出発。"].enumerated().map { index, quote in
            Passage(anchor: BookAnchor(editionID: id, href: chapter, spineIndex: 0,
                                       selector: "#p\(index)", offset: 0,
                                       length: quote.utf16.count, quote: quote), spokenText: quote)
        }
        return Edition(id: id, title: id, author: "Author", language: "ja",
                       chapters: [BookChapter(href: chapter, title: "On deck", firstPassage: 0)],
                       passages: passages, artwork: [])
    }

    private func context(_ version: any VersionedSchema.Type) throws -> ModelContext {
        let schema = Schema(versionedSchema: version)
        let configuration = ModelConfiguration(schema: schema, url: root.appendingPathComponent("Shelf.store"),
                                               cloudKitDatabase: .none)
        let container = try ModelContainer(for: schema, configurations: configuration)
        let context = ModelContext(container)
        context.autosaveEnabled = false
        return context
    }

    private func writeV1(position: Int, bookmarks: [Int], corruptSecondBook: Bool = false) throws {
        let directory = root.appendingPathComponent("book-" + directoryID.uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("offline EPUB".utf8).write(to: EditionFiles(directory: directory).original)
        let db = try context(LibrarySchema.self)
        let book = try LibraryBook(edition: edition(), directoryID: directoryID)
        book.position = position
        book.bookmarks = bookmarks
        book.displayTitle = "Night ferry"
        book.voice = "ja-fixture"
        db.insert(book)
        let collection = ShelfCollection(name: "Travel")
        collection.editionIDs = [book.editionID]
        db.insert(collection)
        if corruptSecondBook {
            let other = try LibraryBook(edition: edition("Harbor"), directoryID: UUID())
            other.opened = .distantPast
            other.editionData = Data()
            db.insert(other)
        }
        try db.save()
    }

    private func open() throws -> LibraryStore {
        try LibraryStore(root: root) { _, _ in throw CocoaError(.fileNoSuchFile) }
    }

    private func replaceEditionIndex(_ edition: Edition) throws {
        let db = try context(LibrarySchemaV4.self)
        let book = try #require(try db.fetch(FetchDescriptor<LibraryBook>()).first { $0.editionID == edition.id })
        book.editionData = try JSONEncoder().encode(edition)
        try db.save()
    }

    @Test func existingShelfOpensVersionEightJSONBeforeRefreshingMetadata() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var original = edition()
        original.renditionVersion = 8
        do {
            let db = try context(LibrarySchemaV3.self)
            let book = try LibraryBook(edition: original, directoryID: directoryID)
            let legacy = try #require(JSONSerialization.jsonObject(with: book.editionData) as? [String: Any])
            #expect(legacy["information"] == nil && legacy["coverResource"] == nil && legacy["storyStart"] == nil)
            book.position = 1
            book.displayTitle = "My Crossing"
            book.series = "River Crossings"
            book.voice = "ja-fixture"
            db.insert(book)
            db.insert(try ReaderLocations(book: book, edition: original))
            let current = ShelfSelection()
            current.editionID = original.id
            db.insert(current)
            try db.save()
        }
        let library = try open()
        #expect(library.position(in: original) == 1)
        #expect(library.currentShelfBook?.id == original.id)
        #expect(library.title(for: original) == "My Crossing")
        #expect(library.voice(in: original) == "ja-fixture")
        #expect(library.series(for: original) == "River Crossings")
        #expect(library.editions.first?.needsRenditionUpdate == true)
        library.searchText = "River Crossings"
        #expect(library.visibleEditions.map(\.id) == [original.id])
    }

    @Test func upgradingV2KeepsSavedAnchorsAndLeavesUnopenedBooksUnselected() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let original = edition()
        do {
            let db = try context(LibrarySchemaV2.self)
            let book = try LibraryBook(edition: original, directoryID: directoryID)
            book.bookmarks = [2]
            db.insert(book)
            db.insert(try ReaderLocations(book: book, edition: original))
            try db.save()
        }
        do {
            let store = try open()
            #expect(store.shelfResumePosition(in: original) == nil)
            #expect(store.positionRecovery(in: original)?.resolution == .exact(0))
            #expect(store.bookmarks(in: original) == [2])
            store.markOpened(original)
        }
        let reopened = try open()
        #expect(reopened.shelfResumePosition(in: original) == 0)
        #expect(reopened.bookmarks(in: original) == [2])
    }

    @Test func migratesDiskFixtureAndUsesAnchorsAfterReindexing() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try writeV1(position: 1, bookmarks: [0, 2])
        let original = edition()
        do {
            let store = try open()
            #expect(store.positionRecovery(in: original)?.resolution == .exact(1))
            #expect(store.bookmarks(in: original) == [0, 2])
            #expect(store.collections.first?.editionIDs == [original.id])
            #expect(store.title(for: original) == "Night ferry")
            #expect(store.voice(in: original) == "ja-fixture")
            #expect(try Data(contentsOf: store.files(for: original).original) == Data("offline EPUB".utf8))
        }
        var changed = original
        changed.passages.swapAt(0, 1)
        changed.passages[0].anchor.selector = "#reindexed"
        try replaceEditionIndex(changed)
        do {
            let store = try open()
            #expect(store.positionRecovery(in: changed)?.resolution == .contextual(0))
            #expect(store.bookmarks(in: changed) == [1, 2])
            store.setPosition(0, in: changed)
            store.toggleBookmark(1, in: changed)
        }
        let reopened = try open()
        #expect(reopened.positionRecovery(in: changed)?.resolution == .exact(0))
        #expect(reopened.bookmarks(in: changed) == [2])
    }

    @Test func ambiguitySurvivesPreviewAndRequiresExplicitChapterConfirmation() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try writeV1(position: 2, bookmarks: [1, 19])
        let original = edition()
        _ = try open()
        var changed = original
        changed.passages[2].anchor.selector = "#moved"
        let chapter = try #require(changed.chapters.first)
        let mismatched = BookChapter(href: "wrong.xhtml", title: "Wrong", firstPassage: 1)
        changed.chapters.append(mismatched)
        try replaceEditionIndex(changed)
        do {
            let store = try open()
            let position = try #require(store.positionRecovery(in: changed))
            #expect(position.resolution == .unresolved)
            #expect(store.artworkPosition(in: changed) == nil)
            store.markOpened(changed)
            #expect(store.currentShelfBook == nil)
            #expect(store.shelfResumePosition(in: changed) == nil)
            #expect(store.recoveryChapters(in: changed) == [chapter])
            store.setPosition(0, in: changed)
            #expect(store.positionRecovery(in: changed) == position)
            #expect(throws: (any Error).self) { try store.confirmChapter(mismatched, for: position, in: changed) }
            let bookmark = try #require(store.bookmarkRecoveries(in: changed).first { $0.resolution == .unresolved })
            #expect(bookmark.location == .missingLegacyIndex(19))
            #expect(try store.confirmChapter(chapter, for: bookmark, in: changed) == 0)
            #expect(store.positionRecovery(in: changed) == position)
            #expect(throws: (any Error).self) { try store.confirmChapter(chapter, for: bookmark, in: changed) }
        }
        do {
            let reopened = try open()
            let pending = try #require(reopened.positionRecovery(in: changed))
            #expect(pending.resolution == .unresolved)
            #expect(reopened.bookmarks(in: changed) == [0, 1])
            #expect(try reopened.confirmChapter(chapter, for: pending, in: changed) == 0)
        }
        let confirmed = try open()
        #expect(confirmed.positionRecovery(in: changed)?.resolution == .exact(0))
        #expect(confirmed.bookmarks(in: changed) == [0, 1])
    }

    @Test func confirmingBookmarkReplacesContextualMatchWithChosenAnchor() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try writeV1(position: 2, bookmarks: [1, 19])
        _ = try open()
        var changed = edition()
        changed.passages.swapAt(0, 1)
        changed.passages[0].anchor.selector = "#new-opening"
        try replaceEditionIndex(changed)
        do {
            let store = try open()
            let recoveries = store.bookmarkRecoveries(in: changed)
            #expect(recoveries.contains { $0.resolution == .contextual(0) })
            let lost = try #require(recoveries.first { $0.resolution == .unresolved })
            try store.confirmChapter(changed.chapters[0], for: lost, in: changed)
        }
        var repeated = changed.passages[0]
        repeated.anchor.selector = "#echo"
        changed.passages.append(repeated)
        try replaceEditionIndex(changed)
        let reopened = try open()
        #expect(reopened.bookmarkRecoveries(in: changed).map(\.resolution) == [.exact(0)])
        #expect(reopened.position(in: changed) == 2)
    }

    @Test(arguments: ["edition", "position", "bookmark"])
    func damagedCurrentRowDoesNotHideOtherBooks(field: String) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let damaged = edition("Harbor")
        let folder = root.appendingPathComponent("book-" + directoryID.uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let original = EditionFiles(directory: folder).original
        try Data("recoverable".utf8).write(to: original)
        do {
            let db = try context(LibrarySchemaV3.self)
            for item in [edition(), damaged] {
                let book = try LibraryBook(edition: item, directoryID: item == damaged ? directoryID : UUID())
                let locations = try ReaderLocations(book: book, edition: item)
                if item == damaged {
                    if field == "edition" { book.editionData = Data() }
                    if field == "position" { locations.positionData = Data() }
                    if field == "bookmark" { locations.bookmarkData = Data() }
                }
                db.insert(book)
                db.insert(locations)
            }
            try db.save()
        }
        let unlisted = root.appendingPathComponent("book-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: unlisted, withIntermediateDirectories: false)
        let sentinel = EditionFiles(directory: unlisted).original
        try Data("unlisted".utf8).write(to: sentinel)
        let store = try LibraryStore(root: root) { _, stage in
            let files = EditionFiles(directory: stage)
            try Data("replacement".utf8).write(to: files.original)
            try Data("replacement".utf8).write(to: files.rendition)
            return damaged
        }
        #expect(store.editions == [edition()])
        #expect(store.message != nil)
        #expect(store.setPosition(1, in: edition()))
        do {
            _ = try await store.importBook(original)
            Issue.record("Duplicate import replaced a damaged record")
        } catch {
            #expect(try Data(contentsOf: original) == Data("recoverable".utf8))
        }
        _ = try LibraryStore(root: root) { _, _ in throw CocoaError(.fileReadUnknown) }
        #expect(try Data(contentsOf: sentinel) == Data("unlisted".utf8))
        let db = try context(LibrarySchemaV4.self)
        #expect(try db.fetchCount(FetchDescriptor<LibraryBook>()) == 2)
        let saved = try #require(try db.fetch(FetchDescriptor<ReaderLocations>()).first { $0.editionID == damaged.id })
        if field == "position" { #expect(saved.positionData.isEmpty) }
        if field == "bookmark" { #expect(saved.bookmarkData.isEmpty) }
    }

    @Test func failedBackfillPreservesAllV1RowsAndCanRetry() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try writeV1(position: 2, bookmarks: [1], corruptSecondBook: true)
        #expect(throws: DecodingError.self) { try open() }
        do {
            let db = try context(LibrarySchemaV4.self)
            #expect(try db.fetchCount(FetchDescriptor<ReaderLocations>()) == 0)
            let books = try db.fetch(FetchDescriptor<LibraryBook>())
            #expect(books.count == 2)
            let intact = try #require(books.first { $0.editionID == "Ferry" })
            #expect(intact.position == 2)
            #expect(intact.bookmarks == [1])
        }
        try replaceEditionIndex(edition("Harbor"))
        let store = try open()
        #expect(store.editions.count == 2)
        #expect(store.positionRecovery(in: edition())?.resolution == .exact(2))
        #expect(store.bookmarks(in: edition()) == [1])
    }

    @Test func failedSavesAndStaleSelectionsPreserveTheLastCommittedLocations() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try writeV1(position: 1, bookmarks: [2])
        let book = edition()
        var rejectSave = false
        let store = try LibraryStore(root: root, saveContext: { context in
            if rejectSave { throw CocoaError(.fileWriteOutOfSpace) }
            try context.save()
        }, prepare: { _, _ in throw CocoaError(.fileNoSuchFile) })
        rejectSave = true
        #expect(!store.setPosition(2, in: book))
        store.toggleBookmark(2, in: book)
        #expect(store.position(in: book) == 1)
        #expect(store.bookmarks(in: book) == [2])
        let reopened = try open()
        #expect(reopened.position(in: book) == 1)
        #expect(reopened.bookmarks(in: book) == [2])

        rejectSave = false
        var stale = book
        stale.passages.swapAt(0, 2)
        #expect(!store.setPosition(0, in: stale))
        store.toggleBookmark(0, in: stale)
        #expect(store.bookmarks(in: book) == [2])
        #expect(store.setPosition(2, in: book))
        store.toggleBookmark(2, in: book)
        let retried = try open()
        #expect(retried.position(in: book) == 2)
        #expect(retried.bookmarks(in: book).isEmpty)
    }

    @Test func mergedPassageRecoveryRequiresOneMatchingSourceRange() {
        var book = edition()
        var merged = book.passages[0].anchor
        merged.quote = "出発。到着。"
        merged.length = 6
        let old = book.passages[0].anchor
        book.passages[0] = Passage(anchor: merged, spokenText: "しゅっぱつ、とうちゃく。")
        // The same quote also appears as a standalone passage in another block.
        #expect(AnchorIndex(book).resolve(.anchor(old)) == .contextual(0))
        book.passages.append(book.passages[0])
        #expect(AnchorIndex(book).resolve(.anchor(old)) == .unresolved)
    }

    @Test func contextRequiresASupportedVersionAndUniqueQuoteInTheSameEditionAndDocument() {
        var book = edition()
        let original = book.passages[1].anchor
        var moved = original
        moved.selector = "#missing"
        moved.quote = "A  lantern\nswings."
        var otherDocument = book.passages[1]
        otherDocument.anchor.href = "harbor.xhtml"
        book.passages.append(otherDocument)
        let index = AnchorIndex(book)
        #expect(index.resolve(.anchor(moved)) == .contextual(1))
        moved.href = "absent.xhtml"
        #expect(index.resolve(.anchor(moved)) == .unresolved)
        moved = original
        moved.editionID = "Harbor"
        #expect(index.resolve(.anchor(moved)) == .unresolved)
        moved = original
        moved.version = 2
        #expect(index.resolve(.anchor(moved)) == .unresolved)
        book.passages.append(book.passages[1])
        #expect(AnchorIndex(book).resolve(.anchor(original)) == .unresolved)
    }
}
