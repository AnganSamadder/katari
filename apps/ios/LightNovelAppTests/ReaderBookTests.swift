import ReadiumZIPFoundation
import UIKit
import XCTest
@testable import LightNovelApp

@MainActor
final class ReaderBookTests: XCTestCase {
    func testRestartKeepsSavedPassageUntilTheFirstSentenceIsVisible() async throws {
        let source = try XCTUnwrap(Bundle.main.url(forResource: "LanternFerry", withExtension: "epub"))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try LibraryStore(root: root, importer: EPUBImporter())
        let edition = try await store.importBook(source).edition
        let saved = try XCTUnwrap(edition.passages.firstIndex { $0.anchor.quote.contains("Mira unfolded") })
        XCTAssertTrue(store.setPosition(saved, in: edition))
        let reader = ReaderBook()
        let missing = EditionFiles(directory: root.appendingPathComponent("missing"))
        let failed = await reader.open(edition: edition, files: missing, position: saved, restartIn: store)
        XCTAssertFalse(failed)
        XCTAssertEqual(store.position(in: edition), saved)
        XCTAssertFalse(reader.canJumpBack)

        let opened = await reader.open(edition: edition, files: store.files(for: edition), position: saved, restartIn: store)
        XCTAssertTrue(opened)
        XCTAssertEqual(store.position(in: edition), saved)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = try XCTUnwrap(reader.navigator)
        window.isHidden = false
        defer {
            reader.close()
            window.isHidden = true
            window.rootViewController = nil
        }
        let deadline = ContinuousClock.now + .seconds(12)
        while !reader.ready, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertTrue(reader.ready)
        XCTAssertNil(reader.notice)
        XCTAssertNil(reader.player)
        XCTAssertEqual(reader.currentDocument, edition.passages[0].anchor.href)
        XCTAssertEqual(store.position(in: edition), 0)
        XCTAssertEqual(reader.returnPosition, saved)
    }

    func testRetryReadingCopyAndRestoreSavedChapter() async throws {
        let source = try XCTUnwrap(Bundle.main.url(forResource: "LanternFerry", withExtension: "epub"))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let files = EditionFiles(directory: directory)
        let edition = try await EPUBImporter().prepare(source: source, in: directory)
        let saved = try XCTUnwrap(edition.passages.firstIndex { $0.anchor.quote.contains("Mira unfolded") })
        let misplaced = directory.appendingPathComponent("misplaced.epub")
        try FileManager.default.moveItem(at: files.rendition, to: misplaced)
        let reader = ReaderBook()
        let failed = await reader.open(edition: edition, files: files, position: saved)
        XCTAssertFalse(failed)
        XCTAssertTrue(reader.openFailed)
        XCTAssertNil(reader.navigator)

        try FileManager.default.copyItem(at: misplaced, to: files.rendition)
        let archive = try await Archive(url: files.rendition, accessMode: .update)
        let entries = try await archive.entries()
        let chapter = try XCTUnwrap(entries.first { $0.path == edition.passages[saved].anchor.href })
        try await archive.remove(chapter)
        let missingChapter = await reader.open(edition: edition, files: files, position: saved)
        XCTAssertFalse(missingChapter)
        XCTAssertTrue(reader.openFailed)
        XCTAssertNil(reader.navigator)

        try FileManager.default.removeItem(at: files.rendition)
        try FileManager.default.moveItem(at: misplaced, to: files.rendition)
        try FileManager.default.removeItem(at: files.original)
        let opened = await reader.open(edition: edition, files: files, position: saved)
        XCTAssertTrue(opened)
        XCTAssertFalse(reader.openFailed)
        XCTAssertFalse(reader.ready)
        let navigator = try XCTUnwrap(reader.navigator)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = navigator
        window.isHidden = false
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        let deadline = ContinuousClock.now + .seconds(12)
        while ContinuousClock.now < deadline {
            let actual = try? await navigator.evaluateJavaScript("document.body.innerText").get() as? String
            if reader.ready, actual?.contains(edition.passages[saved].anchor.quote) == true {
                XCTAssertEqual(reader.currentDocument, edition.passages[saved].anchor.href)
                reader.close()
                XCTAssertNil(reader.currentDocument)
                return
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTFail("Readium did not display the chapter containing the saved passage")
    }
}
