import XCTest
@testable import LightNovelApp

final class PremiumDownloadsTests: XCTestCase {
    private let manager = FileManager.default
    private var base: URL!
    private var directory: URL { base.appending(path: "Live/Downloads") }

    override func setUpWithError() throws {
        base = manager.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
        try manager.createDirectory(at: base, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try manager.removeItem(at: base) }

    private func add(_ character: Character, metadata: String) throws -> URL {
        let folder = directory.appending(path: String(repeating: character, count: 64))
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(metadata.utf8).write(to: folder.appending(path: "alignment.json"))
        try Data([0, 1, 2]).write(to: folder.appending(path: "audio"))
        return folder
    }

    func testLegacyDownloadsAndConfirmedSelection() async throws {
        let store = PremiumDownloads(directory: directory)
        let empty = try await store.clips()
        XCTAssertTrue(empty.isEmpty)
        XCTAssertFalse(manager.fileExists(atPath: directory.path))
        let named = try add("a", metadata: #"{"bytes":3,"duration":1,"indices":[{"index":0,"start":0}],"identity":{"bookTitle":"Ferry","chapter":2,"chapterTitle":"Crossing","editionID":"example"}}"#)
        let anonymous = try add("b", metadata: #"{"bytes":3,"duration":1,"indices":[{"index":0,"start":0}]}"#)
        let listed = try await store.clips()
        XCTAssertEqual(listed.count, 2)
        let item = try XCTUnwrap(listed.first { $0.id == named.lastPathComponent })
        XCTAssertEqual(item.book, "Ferry")
        XCTAssertEqual(item.chapter, "Chapter 2 · Crossing")
        XCTAssertEqual(item.bytes, 3)
        let legacy = try XCTUnwrap(listed.first { $0.id == anonymous.lastPathComponent })
        XCTAssertEqual(legacy.book, "Unknown book")
        XCTAssertEqual(legacy.chapter, "Unknown chapter")
        let budget = directory.deletingLastPathComponent().appending(path: "authorization.json")
        try Data("test ledger".utf8).write(to: budget)
        let newer = try add("c", metadata: "damaged")
        let unrelated = directory.appending(path: ".staging")
        try manager.createDirectory(at: unrelated, withIntermediateDirectories: false)
        try await store.remove([item])
        XCTAssertFalse(manager.fileExists(atPath: named.path))
        XCTAssertTrue(manager.fileExists(atPath: anonymous.path))
        try await store.remove(listed)
        let remaining = try await store.clips()
        XCTAssertEqual(remaining.map(\.id), [newer.lastPathComponent])
        XCTAssertEqual(remaining.first?.book, "Unknown book")
        XCTAssertTrue(manager.fileExists(atPath: unrelated.path))
        XCTAssertEqual(try Data(contentsOf: budget), Data("test ledger".utf8))
    }

    func testListsAndRemovesOnlyRecognizedInterruptedWrites() async throws {
        let staging = directory.appending(path: "." + UUID().uuidString)
        try manager.createDirectory(at: staging, withIntermediateDirectories: true)
        try Data([1, 2, 3]).write(to: staging.appending(path: "audio"))
        let unrelated = directory.appending(path: ".staging")
        try manager.createDirectory(at: unrelated, withIntermediateDirectories: false)
        let store = PremiumDownloads(directory: directory)
        let clips = try await store.clips()
        XCTAssertEqual(clips.map(\.id), [staging.lastPathComponent])
        XCTAssertEqual(clips.first?.book, "Incomplete download")
        XCTAssertEqual(clips.first?.bytes, 3)
        try await store.remove(clips)
        XCTAssertFalse(manager.fileExists(atPath: staging.path))
        XCTAssertTrue(manager.fileExists(atPath: unrelated.path))
    }

    func testOptOutPersistsWhenCleanupFailsAndResumesBeforeReenabling() async throws {
        let store = PremiumDownloads(directory: directory)
        try await store.setRetention(true)
        let prior = try add("d", metadata: "{}")
        let aside = base.appending(path: "aside")
        try manager.moveItem(at: directory, to: aside)
        try Data("obstruction".utf8).write(to: directory)
        do { try await store.setRetention(false); XCTFail("Expected a cleanup error") } catch {}
        let disabled = await store.retentionAllowed
        XCTAssertFalse(disabled)
        try manager.removeItem(at: directory)
        try manager.moveItem(at: aside, to: directory)
        let reopened = PremiumDownloads(directory: directory)
        let stage = directory.deletingLastPathComponent().appending(path: "OfflineSave-v1")
        try manager.createDirectory(at: stage, withIntermediateDirectories: false)
        try Data([9]).write(to: stage.appending(path: "interrupted"))
        try await reopened.recoverInterruptedChanges()
        XCTAssertFalse(manager.fileExists(atPath: stage.path))
        XCTAssertFalse(manager.fileExists(atPath: prior.path))
        try await reopened.setRetention(true)
        let enabled = await reopened.retentionAllowed
        XCTAssertTrue(enabled)
    }

    func testKeepsReplacedClipAndRefusesLinkedDirectories() async throws {
        let folder = try add("c", metadata: "{}")
        let store = PremiumDownloads(directory: directory)
        let initial = try await store.clips()
        let item = try XCTUnwrap(initial.first)
        try manager.setAttributes([.modificationDate: item.date.addingTimeInterval(60)], ofItemAtPath: folder.path)
        do { try await store.remove([item]); XCTFail("Deleted a changed clip") } catch {}
        XCTAssertTrue(manager.fileExists(atPath: folder.path))
        try manager.createSymbolicLink(at: directory.appending(path: String(repeating: "f", count: 64)), withDestinationURL: base)
        let clips = try await store.clips()
        XCTAssertEqual(clips.map(\.id), [item.id])
        let link = base.appending(path: "Alias")
        try manager.createSymbolicLink(at: link, withDestinationURL: directory.deletingLastPathComponent())
        let redirected = PremiumDownloads(directory: link.appending(path: "Downloads"))
        do { try await redirected.remove(clips); XCTFail("Followed a redirected parent") } catch {}
        XCTAssertTrue(manager.fileExists(atPath: folder.path))
    }
}
