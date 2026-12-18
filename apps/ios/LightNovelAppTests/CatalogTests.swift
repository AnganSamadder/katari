import Foundation
import XCTest
@testable import LightNovelApp

@MainActor
final class CatalogTests: XCTestCase {
    private func libraryRoot() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: url) }
        return url
    }

    private func demo(_ name: String) throws -> URL {
        #if SWIFT_PACKAGE
        let bundle = Bundle.module
        #else
        let bundle = Bundle.main
        #endif
        return try XCTUnwrap(bundle.url(forResource: name, withExtension: "epub"))
    }

    func testIndependentEditionsStayPairedThroughRelaunchAndFiltering() async throws {
        let root = try libraryRoot()
        let store = try LibraryStore(root: root, importer: EPUBImporter())
        let english = try await store.importBook(demo("LanternFerry")).edition
        let japanese = try await store.importBook(demo("LanternFerryJA")).edition
        store.setPosition(2, in: english)
        store.toggleBookmark(1, in: english)
        store.markOpened(english)
        store.setVoice("fixture-voice", in: japanese)
        store.setPosition(1, in: japanese)
        store.setPairing(.with(japanese), for: english)
        XCTAssertEqual(store.visibleVolumes.count, 1)
        let library = try LibraryStore(root: root, importer: EPUBImporter())
        library.searchText = "Lantern"
        XCTAssertEqual(library.visibleVolumes.first?.books.map(\.id), [english.id, japanese.id])
        XCTAssertEqual(library.bookmarks(in: english), [1])
        XCTAssertEqual(library.position(in: english), 2)
        XCTAssertEqual(library.position(in: japanese), 1)
        XCTAssertEqual(library.voice(in: japanese), "fixture-voice")
        XCTAssertNil(library.voice(in: english))
        library.searchText = ""
        try library.saveCollection(nil, name: "Translations")
        let collection = try XCTUnwrap(library.collections.first)
        library.toggleMembership(japanese, in: collection)
        library.collectionID = collection.id
        XCTAssertEqual(library.visibleVolumes.first?.books.map(\.id), [japanese.id])
        library.collectionID = nil
        library.setPairing(.separate, for: japanese)
        XCTAssertEqual(library.visibleVolumes.count, 2)
        try library.remove(english)
        XCTAssertEqual(library.position(in: japanese), 1)
        XCTAssertEqual(library.voice(in: japanese), "fixture-voice")
    }

    func testChangingOrHidingASeriesStopsPairingOnTheOriginalAlias() async throws {
        let root = try libraryRoot()
        let store = try LibraryStore(root: root) { url, stage in
            var parsed = try await EPUBImporter().prepare(source: url, in: stage)
            parsed.information = parsed.language.hasPrefix("ja")
                ? BookInformation(series: "川", volume: "1")
                : BookInformation(series: "River", volume: "1", alternateSeries: ["川"])
            return parsed
        }
        let english = try await store.importBook(demo("LanternFerry")).edition
        _ = try await store.importBook(demo("LanternFerryJA"))
        XCTAssertEqual(store.visibleVolumes.count, 1)
        for series in ["Forest", "River", ""] {
            let before = store.shelfBook(english)
            var draft = before
            draft.information.series = series
            XCTAssertTrue(store.saveCatalog(draft, from: before))
            let expected = series == "River" ? 1 : 2
            XCTAssertEqual(store.visibleVolumes.count, expected, series)
            let reopened = try LibraryStore(root: root, importer: EPUBImporter())
            XCTAssertEqual(reopened.visibleVolumes.count, expected, series)
            let original = try XCTUnwrap(reopened.editions.first { $0.id == english.id })
            XCTAssertEqual(original.information?.alternateSeries, ["川"])
            XCTAssertEqual(reopened.shelfBook(original).information.series, series)
        }
    }

    func testLeavingManualPairDoesNotStrandTheOtherLanguage() async throws {
        let root = try libraryRoot()
        let store = try LibraryStore(root: root, importer: EPUBImporter())
        let en = try await store.importBook(demo("LanternFerry")).edition
        let ja = try await store.importBook(demo("LanternFerryJA")).edition
        store.updateMetadata(for: ja, title: en.title, author: en.author, series: "")
        XCTAssertEqual(store.visibleVolumes.count, 1)
        XCTAssertTrue(store.setPairing(.with(ja), for: en))
        XCTAssertTrue(store.setPairing(.automatic, for: en))
        XCTAssertNil(store.shelfBook(ja).pairing)
        XCTAssertEqual(store.visibleVolumes.count, 1)
        XCTAssertTrue(store.setPairing(.with(en), for: ja))
        try store.remove(en)
        let reopened = try LibraryStore(root: root, importer: EPUBImporter())
        XCTAssertNil(reopened.shelfBook(ja).pairing)
        _ = try await reopened.importBook(demo("LanternFerry"))
        XCTAssertEqual(reopened.visibleVolumes.count, 1)
    }

    func testDetailsSuggestALocalAuthorAndOnlyPersistAnExplicitCorrection() async throws {
        let root = try libraryRoot()
        let store = try LibraryStore(root: root) { source, stage in
            var edition = try await EPUBImporter().prepare(source: source, in: stage)
            let first = edition.language == "en"
            edition.language = "en"
            edition.author = first ? "Aki Mori" : ""
            edition.information = BookInformation(series: "River", volume: first ? "1" : "2")
            return edition
        }
        let first = try await store.importBook(demo("LanternFerry")).edition
        let second = try await store.importBook(demo("LanternFerryJA")).edition
        let proposed = store.detailsBook(second)
        XCTAssertEqual(proposed.author, "Aki Mori")
        XCTAssertTrue(proposed.learnedAuthor)
        XCTAssertTrue(store.saveCatalog(proposed, from: proposed))
        XCTAssertTrue(store.author(for: second).isEmpty)
        let match = OpenLibrary.Match(id: "OL57W", title: second.title, author: "Mina Lake",
                                      information: BookInformation(), coverID: nil)
        XCTAssertEqual(match.fillingGaps(in: proposed).author, "Mina Lake")
        var correction = proposed
        correction.author = "Mina Lake"
        let sameName = OpenLibrary.Match(id: "OL41W", title: second.title, author: "Aki Mori",
                                         information: BookInformation(), coverID: nil)
        XCTAssertEqual(sameName.fillingGaps(in: correction).author, "Mina Lake")
        let confirmed = sameName.fillingGaps(in: proposed)
        XCTAssertFalse(confirmed.learnedAuthor)
        XCTAssertTrue(store.saveCatalog(confirmed, from: proposed))
        XCTAssertEqual(store.author(for: second), "Aki Mori")
        try store.remove(first)
        let reopened = try LibraryStore(root: root, importer: EPUBImporter())
        XCTAssertEqual(reopened.detailsBook(second).author, "Aki Mori")
        XCTAssertFalse(reopened.detailsBook(second).learnedAuthor)
        XCTAssertTrue(reopened.saveCatalog(correction, from: reopened.detailsBook(second)))
        XCTAssertEqual(reopened.author(for: second), "Mina Lake")
    }

    func testCorrectionsCanClearGuessedNumbersAndReplaceAMatchedJacket() async throws {
        let root = try libraryRoot()
        let store = try LibraryStore(root: root) { url, stage in
            var parsed = try await EPUBImporter().prepare(source: url, in: stage)
            parsed.information = BookInformation(series: "Horizon", volume: "5")
            return parsed
        }
        let book = try await store.importBook(demo("LanternFerry")).edition
        let original = store.shelfBook(book)
        var cleared = original
        cleared.information.series = ""
        cleared.information.volume = ""
        cleared.workID = "OL1W"
        XCTAssertTrue(store.saveCatalog(cleared, from: original, jacket: Data([1])))
        XCTAssertEqual(store.matchedCover(for: book), Data([1]))
        var rematched = cleared
        rematched.workID = "OL2W"
        XCTAssertTrue(store.saveCatalog(rematched, from: cleared))
        XCTAssertNil(store.matchedCover(for: book))
        XCTAssertTrue(store.saveCatalog(rematched, from: rematched, jacket: Data([2])))
        let reopened = try LibraryStore(root: root, importer: EPUBImporter())
        let saved = reopened.shelfBook(book)
        XCTAssertEqual(saved.information.series, "")
        XCTAssertEqual(saved.information.volume, "")
        XCTAssertEqual(saved.workID, "OL2W")
        XCTAssertEqual(reopened.matchedCover(for: book), Data([2]))
    }

    func testRefreshingVersionNineListeningArtworkPreservesTheOriginalAndBothAnchors() async throws {
        let root = try libraryRoot()
        let library = try LibraryStore(root: root) { source, stage in
            var old = try await EPUBImporter().prepare(source: source, in: stage)
            old.renditionVersion = 9
            old.artwork[0].listeningAt = 0
            return old
        }
        let url = try demo("LanternFerry")
        let old = try await library.importBook(url).edition
        library.setPosition(2, in: old)
        library.toggleBookmark(3, in: old)
        XCTAssertTrue(old.needsRenditionUpdate)
        XCTAssertEqual(old.artwork.first?.listeningAt, 0)
        let updated = try LibraryStore(root: root, importer: EPUBImporter())
        let refreshed = await updated.editionForOpening(old)
        let book = try XCTUnwrap(refreshed)
        XCTAssertEqual(book.id, old.id)
        XCTAssertEqual(book.renditionVersion, EPUBImporter.renditionVersion)
        XCTAssertEqual(book.artwork.first?.listeningAt, 1)
        XCTAssertEqual(book.passages, old.passages)
        XCTAssertEqual(updated.position(in: book), 2)
        XCTAssertEqual(updated.bookmarks(in: book), [3])
        XCTAssertEqual(try Data(contentsOf: updated.files(for: book).original), try Data(contentsOf: url))
    }

    func testMetadataRefreshRetainsEditsAndAnchorsAcrossUpgradesAndRemoval() async throws {
        let root = try libraryRoot()
        let library = try LibraryStore(root: root) { source, stage in
            var legacy = try await EPUBImporter().prepare(source: source, in: stage)
            legacy.renditionVersion = 8
            legacy.information = nil
            return legacy
        }
        let url = try demo("LanternFerry")
        let old = try await library.importBook(url).edition
        library.setPosition(2, in: old)
        library.toggleBookmark(3, in: old)
        let initial = library.shelfBook(old)
        var draft = initial
        draft.title = "My Crossing"
        draft.information.publisher = "Leaf Press"
        draft.information.volume = "10.50"
        draft.information.series = "Estuary"
        XCTAssertTrue(library.saveCatalog(draft, from: initial))
        let updated = try LibraryStore(root: root, importer: EPUBImporter())
        let current = await updated.editionForOpening(old)
        let book = try XCTUnwrap(current)
        XCTAssertFalse(book.needsRenditionUpdate)
        XCTAssertEqual(updated.shelfBook(book).information.volume, "10.5")
        XCTAssertEqual(updated.shelfBook(book).information.publisher, "Leaf Press")
        XCTAssertEqual(updated.series(for: book), "Estuary")
        XCTAssertEqual(updated.title(for: book), "My Crossing")
        XCTAssertEqual(updated.position(in: book), 2)
        XCTAssertEqual(updated.bookmarks(in: book), [3])
        XCTAssertEqual(try Data(contentsOf: updated.files(for: book).original), try Data(contentsOf: url))
        try updated.remove(book)
        let fresh = try await updated.importBook(url).edition
        XCTAssertEqual(updated.shelfBook(fresh).information.publisher, "")
        XCTAssertEqual(updated.title(for: fresh), fresh.title)
    }
}
