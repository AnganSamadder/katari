import Foundation
import XCTest
@testable import LightNovelApp

final class LibraryStoreTests: XCTestCase {
    func testLibraryStorageCountsOnlyInstalledBookFiles() async throws {
        let root = try testRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let files = EditionFiles(directory: root.appendingPathComponent("book"))
        try FileManager.default.createDirectory(at: files.resources, withIntermediateDirectories: true)
        try Data(repeating: 1, count: 3).write(to: files.original)
        try Data(repeating: 2, count: 7).write(to: files.rendition)
        try Data(repeating: 3, count: 11).write(to: files.resources.appendingPathComponent("original.epub"))
        let sibling = root.appendingPathComponent("library.json")
        try Data(repeating: 4, count: 17).write(to: sibling)
        try FileManager.default.createSymbolicLink(at: files.resources.appendingPathComponent("link"), withDestinationURL: root)
        let second = EditionFiles(directory: root.appendingPathComponent("second"))
        try FileManager.default.createDirectory(at: second.directory, withIntermediateDirectories: false)
        try Data(repeating: 1, count: 2).write(to: second.original)
        try Data(repeating: 2, count: 5).write(to: second.rendition)
        let empty = try await LibraryStorageTotals.measure([])
        XCTAssertEqual(empty, LibraryStorageTotals())
        let totals = try await LibraryStorageTotals.measure([files, second])
        XCTAssertEqual(totals, LibraryStorageTotals(originals: 5, copies: 23))
    }

    func testLibraryStorageReportsIncompleteOrMissingBook() async throws {
        let root = try testRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = EditionFiles(directory: root)
        try Data([0]).write(to: paths.original)
        let missing = EditionFiles(directory: root.appendingPathComponent("missing"))
        for files in [paths, missing] {
            do {
                _ = try await LibraryStorageTotals.measure([files])
                XCTFail("Expected a read error for an incomplete book")
            } catch let error as CocoaError {
                XCTAssertTrue(error.isFileError)
            }
        }
    }

    func testResetClearsOnlyReadingAndAudioOverrides() throws {
        let suite = "KatariPreferenceTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let overrides: [String: Any] = [
            "reading.theme": "sepia", "reading.scale": 1.3, "reading.leading": 1.8, "reading.margin": 32.0,
            "reading.publisherFont": false, "reading.follow": false, "reading.layout": "stacked",
            "audio.rate": 1.75, "audio.private": false, "audio.illustrations": false,
            "audio.minimum": 20, "audio.maximum": 60, "audio.serif": true, "audio.skipOpening": false
        ]
        overrides.forEach { defaults.set($0.value, forKey: $0.key) }
        defaults.set("keep", forKey: "reading.unrelated")
        defaults.set("keep", forKey: "audio.unrelated")

        ReadingPreferences.resetReadingAndAudio(in: defaults)
        let saved = try XCTUnwrap(defaults.persistentDomain(forName: suite))
        XCTAssertEqual(saved as? [String: String], ["reading.unrelated": "keep", "audio.unrelated": "keep"])
    }

    @MainActor
    func testPlaybackSessionReusesTheBookAndRetiresOldSystemCommands() async throws {
        let root = try testRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try LibraryStore(root: root, prepare: Self.prepare)
        let first = try await store.importBook(source("Ferry")).edition
        let second = try await store.importBook(source("Harbor")).edition
        let session = BookPlaybackSession()
        defer { session.close() }
        let player = session.prepare(first, store: store, privateLockScreen: true)
        let system = try XCTUnwrap(player.system)
        player.setSleep(minutes: 15)
        XCTAssertEqual(system.perform(.next), .success)
        XCTAssertTrue(session.prepare(first, store: store, privateLockScreen: true) === player)
        XCTAssertTrue(player.system === system)
        XCTAssertNotNil(player.sleepTimer)
        XCTAssertEqual(player.position, 1)
        var newer = first
        newer.renditionVersion = EPUBImporter.renditionVersion
        XCTAssertNil(session.existingPlayer(for: newer))
        let replacement = session.prepare(second, store: store, privateLockScreen: true)
        XCTAssertFalse(replacement === player)
        XCTAssertEqual(system.perform(.next), .noActionableNowPlayingItem)
        XCTAssertNil(player.sleepTimer)
        XCTAssertEqual(store.position(in: first), 1)
        XCTAssertEqual(replacement.position, 0)
    }

    @MainActor
    func testBookVoiceUpdatesOnlyItsExistingPlayerAfterSave() async throws {
        let root = try testRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        var rejectNextSave = false
        let store = try LibraryStore(root: root, saveContext: { context in
            if rejectNextSave {
                rejectNextSave = false
                throw CocoaError(.fileWriteOutOfSpace)
            }
            try context.save()
        }) { source, stage in
            var edition = try await Self.prepare(source, stage)
            edition.language = "qaa"
            return edition
        }
        let ferry = try await store.importBook(source("Ferry")).edition
        let harbor = try await store.importBook(source("Harbor")).edition
        let session = BookPlaybackSession()
        defer { session.close() }

        session.setBookVoice("former-voice", for: ferry, store: store)
        XCTAssertNil(session.player)
        let player = session.prepare(ferry, store: store, privateLockScreen: true)
        XCTAssertTrue(player.seek(to: 1))
        player.setSleep(minutes: 5)
        let timer = player.sleepTimer
        player.play()
        XCTAssertTrue(player.needsDeviceVoice, "The fixture language has no installed voice")

        session.setBookVoice("harbor-voice", for: harbor, store: store)
        session.setBookVoice("former-voice", for: ferry, store: store)
        XCTAssertTrue(session.player === player)
        XCTAssertTrue(player.needsDeviceVoice)
        rejectNextSave = true
        session.setBookVoice(nil, for: ferry, store: store)
        XCTAssertFalse(rejectNextSave)
        XCTAssertEqual(store.voice(in: ferry), "former-voice")
        XCTAssertTrue(player.needsDeviceVoice)

        session.setBookVoice(nil, for: ferry, store: store)
        XCTAssertFalse(player.needsDeviceVoice)
        XCTAssertFalse(player.isPlaying)
        XCTAssertEqual(player.position, 1)
        XCTAssertEqual(player.sleepTimer, timer)
        let reopened = try LibraryStore(root: root, prepare: Self.prepare)
        XCTAssertNil(reopened.voice(in: ferry))
        XCTAssertEqual(reopened.voice(in: harbor), "harbor-voice")
        XCTAssertEqual(reopened.position(in: ferry), 1)
        XCTAssertEqual(reopened.position(in: harbor), 0)
    }

    @MainActor
    func testFailedBookRemovalPreservesSavedStateAndPlaybackUntilRetry() async throws {
        let root = try testRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        var rejectSave = false
        let store = try LibraryStore(root: root, saveContext: { context in
            if rejectSave { throw CocoaError(.fileWriteOutOfSpace) }
            try context.save()
        }, prepare: Self.prepare)
        let ferry = try await store.importBook(source("Ferry")).edition
        let harbor = try await store.importBook(source("Harbor")).edition
        let files = store.files(for: ferry)
        let session = BookPlaybackSession()
        defer { session.close() }
        store.markOpened(ferry)
        let player = session.prepare(ferry, store: store, privateLockScreen: true)
        XCTAssertTrue(player.seek(to: 1))
        player.setSleep(minutes: 15)
        let timer = try XCTUnwrap(player.sleepTimer)
        let system = try XCTUnwrap(player.system)
        let generation = player.generation
        store.toggleBookmark(1, in: ferry)
        store.setVoice("ferry-voice", in: ferry)
        try store.saveCollection(nil, name: "Favorites")
        let collection = try XCTUnwrap(store.collections.first)
        store.toggleMembership(ferry, in: collection)
        store.toggleMembership(harbor, in: collection)

        rejectSave = true
        XCTAssertThrowsError(try session.removeBook(ferry, from: store))
        XCTAssertTrue(session.player === player)
        XCTAssertTrue(player.system === system)
        XCTAssertEqual(player.generation, generation, "Failed removal must leave the playback output untouched")
        XCTAssertEqual(player.sleepTimer, timer)
        XCTAssertEqual(player.position, 1)
        XCTAssertEqual(Set(collection.editionIDs), [ferry.id, harbor.id])
        let reopened = try LibraryStore(root: root, prepare: Self.prepare)
        XCTAssertEqual(reopened.currentShelfBook?.id, ferry.id)
        XCTAssertEqual(reopened.position(in: ferry), 1)
        XCTAssertEqual(reopened.bookmarks(in: ferry), [1])
        XCTAssertEqual(reopened.voice(in: ferry), "ferry-voice")
        XCTAssertEqual(Set(try XCTUnwrap(reopened.collections.first).editionIDs), [ferry.id, harbor.id])
        XCTAssertEqual(try Data(contentsOf: files.original), Data("Ferry".utf8))
        XCTAssertEqual(try Data(contentsOf: files.rendition), Data("Ferry".utf8))

        rejectSave = false
        try session.removeBook(ferry, from: store)
        XCTAssertNil(session.player)
        XCTAssertNil(player.sleepTimer)
        XCTAssertEqual(system.perform(.next), .noActionableNowPlayingItem)
        XCTAssertFalse(FileManager.default.fileExists(atPath: files.directory.path))
        let remaining = try LibraryStore(root: root, prepare: Self.prepare)
        XCTAssertEqual(remaining.editions, [harbor])
        XCTAssertEqual(remaining.collections.first?.editionIDs, [harbor.id])
        XCTAssertTrue(FileManager.default.fileExists(atPath: remaining.files(for: harbor).original.path))
    }

    @MainActor
    func testShelfPreviewUsesTheCurrentBookOrCommittedProgress() async throws {
        let root = try testRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        var failSave = false
        let store = try LibraryStore(root: root, saveContext: { context in
            if failSave { throw CocoaError(.fileWriteOutOfSpace) }
            try context.save()
        }, prepare: Self.prepare)
        let first = try await store.importBook(source("Ferry")).edition
        let second = try await store.importBook(source("Harbor")).edition
        XCTAssertNil(store.shelfResumePosition(in: first))
        XCTAssertNil(store.shelfResumePosition(in: second))
        XCTAssertNil(store.currentShelfBook)
        store.markOpened(first)
        XCTAssertEqual(store.shelfResumePosition(in: first), 0)
        failSave = true
        store.markOpened(second)
        XCTAssertNil(store.shelfResumePosition(in: second))
        XCTAssertEqual(store.shelfResumePosition(in: first), 0)
        XCTAssertFalse(store.setPosition(1, in: first))
        XCTAssertEqual(store.shelfResumePosition(in: first), 0)
        let afterFailure = try LibraryStore(root: root, prepare: Self.prepare)
        XCTAssertEqual(afterFailure.currentShelfBook?.id, first.id)
        XCTAssertEqual(afterFailure.shelfResumePosition(in: first), 0)
        XCTAssertNil(afterFailure.shelfResumePosition(in: second))
        failSave = false
        store.markOpened(second)
        XCTAssertNil(store.shelfResumePosition(in: first))
        XCTAssertTrue(store.setPosition(1, in: first))
        XCTAssertEqual(store.shelfResumePosition(in: first), 1)
        let reopened = try LibraryStore(root: root, prepare: Self.prepare)
        XCTAssertEqual(reopened.currentShelfBook?.id, second.id)
        XCTAssertEqual(reopened.shelfResumePosition(in: first), 1)
        XCTAssertEqual(reopened.shelfResumePosition(in: second), 0)
        failSave = true
        XCTAssertThrowsError(try store.remove(second))
        let afterFailedRemoval = try LibraryStore(root: root, prepare: Self.prepare)
        XCTAssertEqual(afterFailedRemoval.shelfResumePosition(in: second), 0)
        failSave = false
        try store.remove(second)
        let reimported = try await store.importBook(source("Harbor")).edition
        XCTAssertNil(store.shelfResumePosition(in: reimported))
        let afterReimport = try LibraryStore(root: root, prepare: Self.prepare)
        XCTAssertNil(afterReimport.currentShelfBook)
        XCTAssertNil(afterReimport.shelfResumePosition(in: reimported))
    }

    @MainActor
    func testDuplicateAndRelaunchPreserveReaderDataAndOrder() async throws {
        let root = try testRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let original = try await exerciseDuplicateImport(at: root)

        let reopened = try LibraryStore(root: root, prepare: Self.prepare)
        XCTAssertEqual(reopened.editions.map(\.id), ["Ferry", "Harbor"])
        XCTAssertEqual(reopened.bookmarks(in: original), [1])
        XCTAssertEqual(reopened.position(in: original), 1)
        XCTAssertEqual(reopened.voice(in: original), "local-voice")
        XCTAssertEqual(reopened.title(for: original), "Lantern Ferry")
        XCTAssertEqual(reopened.collections.first?.editionIDs, ["Ferry"])
        XCTAssertEqual(try Data(contentsOf: reopened.files(for: original).original), Data("Ferry".utf8))
    }

    @MainActor
    private func exerciseDuplicateImport(at root: URL) async throws -> Edition {
        let store = try LibraryStore(root: root, prepare: Self.prepare)
        let original = try await store.importBook(source("Ferry")).edition
        store.setPosition(1, in: original)
        store.toggleBookmark(1, in: original)
        store.setVoice("local-voice", in: original)
        store.updateMetadata(for: original, title: "Lantern Ferry", author: "Smith", series: "Crossings")
        try store.saveCollection(nil, name: "Favorites")
        let collection = try XCTUnwrap(store.collections.first)
        store.toggleMembership(original, in: collection)
        _ = try await store.importBook(source("Harbor"))
        let duplicate = try await store.importBook(source("Ferry"))
        XCTAssertTrue(duplicate.duplicate)
        XCTAssertEqual(duplicate.edition, original)
        XCTAssertEqual(store.editions.map(\.id), ["Harbor", "Ferry"])
        store.markOpened(original)
        return original
    }

    @MainActor
    func testFailedAndCanceledFilesDoNotUndoSuccessfulImports() async throws {
        let root = try testRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try LibraryStore(root: root, prepare: Self.prepare)
        for name in ["Ferry", "Broken", "Canceled", "Harbor"] {
            do {
                let result = try await store.importBook(source(name))
                XCTAssertTrue(["Ferry", "Harbor"].contains(result.edition.id))
            } catch is CancellationError {
                XCTAssertEqual(name, "Canceled")
            } catch {
                XCTAssertEqual(name, "Broken")
            }
        }
        XCTAssertEqual(store.editions.map(\.id), ["Harbor", "Ferry"])
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: root.path)
            .contains { $0.hasPrefix("stage-") })
    }

    @MainActor
    func testOutOfSpaceSavingSecondEditionPreservesFirstAndAllowsRetry() async throws {
        let root = try testRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let english = try XCTUnwrap(Bundle.main.url(forResource: "LanternFerry", withExtension: "epub"))
        let japanese = try XCTUnwrap(Bundle.main.url(forResource: "LanternFerryJA", withExtension: "epub"))
        let importer = EPUBImporter()
        var rejectNextSave = false
        let store = try LibraryStore(root: root, saveContext: { context in
            if rejectNextSave {
                rejectNextSave = false
                throw CocoaError(.fileWriteOutOfSpace)
            }
            try context.save()
        }, prepare: { try await importer.prepare(source: $0, in: $1) })

        let first = try await store.importBook(english).edition
        XCTAssertTrue(store.setPosition(2, in: first))
        store.toggleBookmark(1, in: first)
        store.setVoice("english-voice", in: first)
        store.updateMetadata(for: first, title: "My ferry", author: first.author, series: "Crossings")
        let files = store.files(for: first)
        let readingCopy = try Data(contentsOf: files.rendition)
        let original = try Data(contentsOf: english)
        func assertFirstEdition(in library: LibraryStore) throws {
            let saved = library.files(for: first)
            XCTAssertEqual(saved.directory, files.directory)
            XCTAssertEqual(try Data(contentsOf: saved.original), original)
            XCTAssertEqual(try Data(contentsOf: saved.rendition), readingCopy)
            XCTAssertEqual(library.positionRecovery(in: first)?.resolution, .exact(2))
            XCTAssertEqual(library.bookmarks(in: first), [1])
            XCTAssertEqual(library.voice(in: first), "english-voice")
            XCTAssertEqual(library.title(for: first), "My ferry")
            XCTAssertEqual(library.series(for: first), "Crossings")
        }

        rejectNextSave = true
        do {
            _ = try await store.importBook(japanese)
            XCTFail("The second import succeeded after its metadata save ran out of space")
        } catch {
            XCTAssertEqual(error.localizedDescription, "The EPUB was prepared, but the library could not save it. Please try again.")
        }
        XCTAssertFalse(rejectNextSave, "The second import must reach the metadata save")
        XCTAssertEqual(store.editions, [first])
        try assertFirstEdition(in: store)
        // Inspect before reopening the store, since startup also removes abandoned imports.
        let entries = try FileManager.default.contentsOfDirectory(atPath: root.path)
        XCTAssertEqual(entries.filter { $0.hasPrefix("book-") }, [files.directory.lastPathComponent])
        XCTAssertFalse(entries.contains { $0.hasPrefix("stage-") || $0.hasPrefix("input-") })
        let reopened = try LibraryStore(root: root, importer: importer)
        XCTAssertEqual(reopened.editions, [first])
        try assertFirstEdition(in: reopened)

        let retry = try await store.importBook(japanese)
        XCTAssertFalse(retry.duplicate)
        let second = retry.edition
        XCTAssertTrue(store.setPosition(1, in: second))
        store.toggleBookmark(2, in: second)
        store.setVoice("japanese-voice", in: second)

        let verified = try LibraryStore(root: root, importer: importer)
        XCTAssertEqual(Set(verified.editions.map(\.id)), [first.id, second.id])
        try assertFirstEdition(in: verified)
        XCTAssertEqual(verified.positionRecovery(in: second)?.resolution, .exact(1))
        XCTAssertEqual(verified.bookmarks(in: second), [2])
        XCTAssertEqual(verified.voice(in: second), "japanese-voice")
        let installed = verified.files(for: second)
        XCTAssertEqual(try Data(contentsOf: installed.original), try Data(contentsOf: japanese))
        _ = try await EPUBImporter.openRendition(installed.rendition, chapters: second.chapters)
    }

    @MainActor
    func testRetryAfterSourceIsRepairedKeepsEarlierImport() async throws {
        let root = try testRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try LibraryStore(root: root.appendingPathComponent("Library"), importer: EPUBImporter())
        let english = try XCTUnwrap(Bundle.main.url(forResource: "LanternFerry", withExtension: "epub"))
        let japanese = try XCTUnwrap(Bundle.main.url(forResource: "LanternFerryJA", withExtension: "epub"))
        let retryURL = root.appendingPathComponent("Retry.epub")
        try Data("Unreadable EPUB".utf8).write(to: retryURL)
        let first = try await store.importBook(english)
        do {
            _ = try await store.importBook(retryURL)
            XCTFail("Damaged EPUB unexpectedly imported")
        } catch is EPUBImportError {}
        XCTAssertEqual(store.editions, [first.edition])
        try Data(contentsOf: japanese).write(to: retryURL)
        let retried = try await store.importBook(retryURL)
        XCTAssertFalse(retried.duplicate)
        XCTAssertEqual(store.editions, [retried.edition, first.edition])
        let duplicate = try await store.importBook(retryURL)
        XCTAssertTrue(duplicate.duplicate)
        XCTAssertEqual(store.editions.count, 2)
    }

    @MainActor
    func testFailedCollectionDeletionPreservesFilterAndBookDataThroughRetry() async throws {
        let root = try testRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        var rejectSave = false
        let store = try LibraryStore(root: root, saveContext: { context in
            if rejectSave { throw CocoaError(.fileWriteOutOfSpace) }
            try context.save()
        }, prepare: Self.prepare)
        let ferry = try await store.importBook(source("Ferry")).edition
        let harbor = try await store.importBook(source("Harbor")).edition
        store.setPosition(1, in: ferry)
        store.toggleBookmark(1, in: ferry)
        try store.saveCollection(nil, name: "Crossings")
        let crossings = try XCTUnwrap(store.collections.first)
        store.toggleMembership(ferry, in: crossings)
        try store.saveCollection(nil, name: "History")
        let history = try XCTUnwrap(store.collections.first { $0.name == "History" })
        store.toggleMembership(ferry, in: history)
        store.collectionID = crossings.id

        rejectSave = true
        XCTAssertThrowsError(try store.deleteCollection(crossings))
        XCTAssertEqual(store.collectionID, crossings.id)
        XCTAssertEqual(store.visibleEditions, [ferry])
        let reopened = try LibraryStore(root: root, prepare: Self.prepare)
        XCTAssertEqual(reopened.collections.first { $0.id == crossings.id }?.editionIDs, [ferry.id])

        rejectSave = false
        try store.deleteCollection(crossings)
        XCTAssertNil(store.collectionID)
        XCTAssertEqual(Set(store.visibleEditions.map(\.id)), [ferry.id, harbor.id])
        let remaining = try LibraryStore(root: root, prepare: Self.prepare)
        XCTAssertEqual(remaining.collections.map(\.id), [history.id])
        XCTAssertEqual(remaining.collections.first?.editionIDs, [ferry.id])
        XCTAssertEqual(remaining.position(in: ferry), 1)
        XCTAssertEqual(remaining.bookmarks(in: ferry), [1])
        XCTAssertEqual(try Data(contentsOf: remaining.files(for: ferry).original), Data("Ferry".utf8))
    }

    @MainActor
    func testCollectionFilterTracksMembershipAndIgnoresBlankSearch() async throws {
        let root = try testRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try LibraryStore(root: root, prepare: Self.prepare)
        let first = try await store.importBook(source("Ferry")).edition
        let second = try await store.importBook(source("Harbor")).edition
        try store.saveCollection(nil, name: "Trips")
        let trips = try XCTUnwrap(store.collections.first)
        store.searchText = "  \n "
        XCTAssertTrue(store.shelfQuery.isEmpty)
        XCTAssertEqual(store.visibleEditions, [second, first])
        store.collectionID = trips.id
        XCTAssertTrue(store.visibleEditions.isEmpty)
        store.toggleMembership(first, in: trips)
        store.toggleMembership(second, in: trips)
        XCTAssertEqual(store.visibleEditions, [second, first])
        store.searchText = "  ferry "
        XCTAssertEqual(store.visibleEditions, [first])
        store.toggleMembership(first, in: trips)
        XCTAssertTrue(store.visibleEditions.isEmpty)
    }

    @MainActor
    func testSearchSortCollectionDeletionAndBookRemoval() async throws {
        let root = try testRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try LibraryStore(root: root, prepare: Self.prepare)
        let original = try await store.importBook(source("Ferry")).edition
        let other = try await store.importBook(source("Harbor")).edition
        store.updateMetadata(for: original, title: "A Ferry", author: "Zed", series: "Crossings")
        store.searchText = "crossings"
        XCTAssertEqual(store.visibleEditions, [original])
        store.searchText = ""
        store.sort = .title
        XCTAssertEqual(store.visibleEditions, [original, other])
        store.sort = .author
        XCTAssertEqual(store.visibleEditions, [other, original])

        try store.saveCollection(nil, name: "Favorites")
        let collection = try XCTUnwrap(store.collections.first)
        store.toggleMembership(original, in: collection)
        store.collectionID = collection.id
        XCTAssertEqual(store.visibleEditions, [original])
        try store.deleteCollection(collection)
        XCTAssertNil(store.collectionID)
        XCTAssertEqual(store.editions.count, 2)
        let files = store.files(for: original)
        XCTAssertTrue(FileManager.default.fileExists(atPath: files.original.path))
        try store.saveCollection(nil, name: "In progress")
        let remainingCollection = try XCTUnwrap(store.collections.first)
        store.toggleMembership(original, in: remainingCollection)
        try store.remove(original)
        XCTAssertTrue(remainingCollection.editionIDs.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: files.directory.path))
        XCTAssertEqual(store.editions, [other])
    }

    @MainActor
    func testMissingCatalogKeepsUnlistedOriginalAcrossRelaunches() throws {
        let root = try testRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("book-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let files = EditionFiles(directory: directory)
        let bytes = Data("recoverable original".utf8)
        try bytes.write(to: files.original)
        for _ in 0..<2 {
            let store = try LibraryStore(root: root, prepare: Self.prepare)
            XCTAssertTrue(store.editions.isEmpty)
            XCTAssertEqual(try Data(contentsOf: files.original), bytes)
        }
    }

    @MainActor
    func testRepairRetainsRequestAndWorkIdentityFromEarlierShelfWithoutStoredIdentity() async throws {
        let root = try testRoot()
        let url = source("Ferry")
        let first = try LibraryStore(root: root, prepare: Self.prepare)
        let original = try await first.importBook(url).edition
        XCTAssertNil(original.narrationIdentity)
        try FileManager.default.removeItem(at: first.files(for: original).rendition)
        let store = try LibraryStore(root: root) { source, stage in
            var edition = try await Self.prepare(source, stage)
            edition.renditionVersion = EPUBImporter.renditionVersion
            edition.author = "Updated credit"
            edition.language = "en-GB"
            edition.narrationIdentity = .init(title: "Earlier title", author: "Earlier credit", language: "und")
            return edition
        }
        let repaired = try await store.importBook(url).edition
        XCTAssertEqual(repaired.author, "Updated credit")
        XCTAssertEqual(repaired.language, "en-GB")
        let reopened = try LibraryStore(root: root, prepare: Self.prepare)
        let saved = try XCTUnwrap(reopened.editions.first)
        XCTAssertEqual(saved.narrationSource, original.narrationSource)
        XCTAssertEqual(AudiobookSelection.workID(saved), AudiobookSelection.workID(original))
    }

    @MainActor
    func testMatchingReimportRepairsMissingCopyAndPreservesSavedState() async throws {
        let root = try testRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try LibraryStore(root: root) { url, stage in
            var edition = try await Self.prepare(url, stage)
            edition.renditionVersion = EPUBImporter.renditionVersion
            return edition
        }
        let url = source("Ferry")
        let book = try await store.importBook(url).edition
        XCTAssertTrue(store.setPosition(1, in: book))
        store.toggleBookmark(1, in: book)
        try store.saveCollection(nil, name: "Travel")
        store.toggleMembership(book, in: try XCTUnwrap(store.collections.first))
        try FileManager.default.removeItem(at: store.files(for: book).rendition)
        let repair = try await store.importBook(url)
        XCTAssertTrue(repair.duplicate)
        let reopened = try LibraryStore(root: root, prepare: Self.prepare)
        XCTAssertEqual(reopened.editions.count, 1)
        XCTAssertEqual(reopened.position(in: repair.edition), 1)
        XCTAssertEqual(reopened.bookmarks(in: repair.edition), [1])
        XCTAssertEqual(reopened.collections.first?.editionIDs, [book.id])
        XCTAssertEqual(try Data(contentsOf: reopened.files(for: repair.edition).rendition), Data("Ferry".utf8))
    }

    @MainActor
    func testRepairKeepsConflictingOriginalAcrossRelaunch() async throws {
        let root = try testRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try LibraryStore(root: root) { url, stage in
            var edition = try await Self.prepare(url, stage)
            edition.renditionVersion = EPUBImporter.renditionVersion
            return edition
        }
        let book = try await store.importBook(source("Ferry")).edition
        let old = store.files(for: book)
        try Data("Harbor".utf8).write(to: old.original)
        try FileManager.default.removeItem(at: old.rendition)
        _ = try await store.importBook(source("Ferry"))
        let reopened = try LibraryStore(root: root, prepare: Self.prepare)
        XCTAssertEqual(try Data(contentsOf: reopened.files(for: book).original), Data("Ferry".utf8))
        XCTAssertEqual(try Data(contentsOf: old.original), Data("Harbor".utf8))
    }

    @MainActor
    func testRelaunchRecoversInterruptedImportAndRemoval() async throws {
        let root = try testRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let original = try await importOne(at: root)
        let leftovers = try ["stage-", "input-", "book-"].map { prefix in
            let url = root.appendingPathComponent(prefix + UUID().uuidString)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
            return url
        }
        let reopened = try LibraryStore(root: root, prepare: Self.prepare)
        XCTAssertEqual(reopened.editions, [original])
        XCTAssertTrue(FileManager.default.fileExists(atPath: reopened.files(for: original).original.path))
        for leftover in leftovers {
            XCTAssertFalse(FileManager.default.fileExists(atPath: leftover.path))
        }
    }

    @MainActor
    private func importOne(at root: URL) async throws -> Edition {
        let store = try LibraryStore(root: root, prepare: Self.prepare)
        return try await store.importBook(source("Ferry")).edition
    }

    private func testRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        return root
    }

    private func source(_ name: String) -> URL {
        URL(fileURLWithPath: "/\(name).epub")
    }

    private static let prepare: @Sendable (URL, URL) async throws -> Edition = { source, stage in
        let name = source.deletingPathExtension().lastPathComponent
        let files = EditionFiles(directory: stage)
        try Data(name.utf8).write(to: files.original)
        if name == "Broken" { throw CocoaError(.fileReadCorruptFile) }
        if name == "Canceled" { throw CancellationError() }
        try Data(name.utf8).write(to: files.rendition)
        let passages = (0..<2).map { index in
            Passage(anchor: BookAnchor(editionID: name, href: "chapter.xhtml", spineIndex: 0,
                                       selector: "#p", offset: index, length: 1, quote: "a"), spokenText: "a")
        }
        return Edition(id: name, title: name, author: "Author", language: "en",
                       chapters: [], passages: passages, artwork: [])
    }
}

private actor RefreshGate {
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var released = false
    private let started: XCTestExpectation

    init(_ started: XCTestExpectation) { self.started = started }

    func pause() async {
        guard !released else { return }
        await withCheckedContinuation { continuation in
            waiting.append(continuation)
            started.fulfill()
        }
    }

    func releaseAll() {
        released = true
        for request in waiting { request.resume() }
        waiting.removeAll()
    }
}

extension LibraryStoreTests {
    @MainActor
    func testFailedNarrationSaveKeepsTheAudibleAnchorThroughRetryAndRefresh() async throws {
        let root = try testRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let legacy = try await importOne(at: root)
        var failNextWrite = false
        let store = try LibraryStore(root: root, saveContext: { context in
            if failNextWrite {
                failNextWrite = false
                throw CocoaError(.fileWriteOutOfSpace)
            }
            try context.save()
        }) { _, stage in
            var refreshed = try await Self.prepare(URL(fileURLWithPath: "/Ferry.epub"), stage)
            refreshed.renditionVersion = EPUBImporter.renditionVersion
            refreshed.passages.swapAt(0, 1)
            return refreshed
        }
        XCTAssertTrue(store.setPosition(0, in: legacy))
        let output = PlaybackTests.Output()
        let player = PlaybackCoordinator(edition: legacy, position: 0, output: output,
                                         selectVoice: { "fixture" }, savePosition: { store.setPosition($0, in: legacy) })
        player.play()
        let first = try XCTUnwrap(output.finished)
        failNextWrite = true
        first(.completed)
        XCTAssertFalse(failNextWrite)
        XCTAssertFalse(player.isPlaying)
        XCTAssertFalse(output.active)
        XCTAssertNotNil(player.message)
        XCTAssertNil(store.message)
        XCTAssertEqual(output.spoken.count, 1)
        XCTAssertEqual(store.artworkPosition(in: legacy), 0)
        XCTAssertEqual(player.position, 0)
        XCTAssertEqual(try LibraryStore(root: root, prepare: Self.prepare).position(in: legacy), 0)

        XCTAssertTrue(player.seek(to: 0))
        XCTAssertNil(player.message)
        player.play()
        first(.completed)
        XCTAssertEqual(player.position, 0)
        output.finished?(.completed)
        XCTAssertTrue(player.isPlaying)
        XCTAssertEqual(player.position, 1)
        XCTAssertEqual(store.position(in: legacy), 1)
        player.close()

        let reopened = await store.editionForOpening(legacy)
        let refreshed = try XCTUnwrap(reopened)
        XCTAssertNil(store.artworkPosition(in: legacy))
        XCTAssertEqual(store.artworkPosition(in: refreshed), 0)
        XCTAssertEqual(refreshed.passages[0].anchor, legacy.passages[1].anchor)
        let relaunched = try LibraryStore(root: root, prepare: Self.prepare)
        XCTAssertEqual(relaunched.positionRecovery(in: refreshed)?.resolution, .exact(0))
    }

    @MainActor
    func testConcurrentRefreshKeepsLatestAnchorAndCommitsOneCopy() async throws {
        let root = try testRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let original = try await importOne(at: root)
        let started = expectation(description: "Both replacement copies are prepared")
        started.expectedFulfillmentCount = 2
        let gate = RefreshGate(started)
        let store = try LibraryStore(root: root) { _, stage in
            var updated = try await Self.prepare(URL(fileURLWithPath: "/Ferry.epub"), stage)
            updated.renditionVersion = EPUBImporter.renditionVersion
            updated.passages.swapAt(0, 1)
            await gate.pause()
            return updated
        }
        let first = Task { await store.editionForOpening(original) }
        let second = Task { await store.editionForOpening(original) }
        await fulfillment(of: [started], timeout: 5)
        XCTAssertTrue(store.setPosition(1, in: original))
        store.toggleBookmark(0, in: original)
        await gate.releaseAll()
        let updated = await first.value
        let other = await second.value
        let edition = try XCTUnwrap(updated)
        XCTAssertFalse(edition.needsRenditionUpdate)
        XCTAssertEqual(other, edition)
        XCTAssertEqual(store.editions, [edition])
        XCTAssertEqual(store.position(in: edition), 0)
        XCTAssertEqual(store.bookmarks(in: edition), [1])
        let names = try FileManager.default.contentsOfDirectory(atPath: root.path)
        XCTAssertEqual(names.filter { $0.hasPrefix("book-") }.count, 1)
        XCTAssertFalse(names.contains { $0.hasPrefix("stage-") })
    }

    @MainActor
    func testCanceledRefreshAndRemovalDuringPreparationCannotReplaceTheBook() async throws {
        for removeBook in [false, true] {
            let root = try testRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            let legacy = try await importOne(at: root)
            let started = expectation(description: "Replacement prepared")
            let gate = RefreshGate(started)
            let store = try LibraryStore(root: root) { _, stage in
                var edition = try await Self.prepare(URL(fileURLWithPath: "/Ferry.epub"), stage)
                edition.renditionVersion = EPUBImporter.renditionVersion
                await gate.pause()
                return edition
            }
            let task = Task { await store.editionForOpening(legacy) }
            await fulfillment(of: [started], timeout: 5)
            if removeBook { try store.remove(legacy) } else { task.cancel() }
            await gate.releaseAll()
            let result = await task.value
            XCTAssertNil(result)
            let reopened = try LibraryStore(root: root, prepare: Self.prepare)
            XCTAssertEqual(reopened.editions, removeBook ? [] : [legacy])
            let names = try FileManager.default.contentsOfDirectory(atPath: root.path)
            XCTAssertEqual(names.filter { $0.hasPrefix("book-") }.count, removeBook ? 0 : 1)
            XCTAssertFalse(names.contains { $0.hasPrefix("stage-") })
        }
    }
}
