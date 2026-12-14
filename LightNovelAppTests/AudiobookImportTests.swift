import CryptoKit
import Foundation
import SwiftUI
import Testing
import WebKit
import XCTest
@testable import LightNovelApp

final class AudiobookImportTests: XCTestCase {
    private struct Audition: Decodable {
        struct Paragraph: Decodable {
            struct Span: Decodable { let spoken: String }
            let spans: [Span]
            var text: String { spans.map(\.spoken).joined() }
        }
        let base: [Paragraph]
        let insertion: Paragraph
    }

    private func resource(_ name: String, _ ext: String) throws -> URL {
        try XCTUnwrap(Bundle(for: Self.self).url(forResource: name, withExtension: ext))
    }

    private func imported(_ name: String) async throws -> Edition {
        let staging = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: staging) }
        return try await EPUBImporter().prepare(source: resource(name, "epub"), in: staging)
    }

    #if READER_QA
    @MainActor
    func testTimedRecordingFollowsPrintedJapaneseThenClearsOnPause() async throws {
        let suite = UUID().uuidString
        let root = FileManager.default.temporaryDirectory.appending(path: suite, directoryHint: .isDirectory)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let oldFollow = UserDefaults.standard.object(forKey: "reading.follow")
        UserDefaults.standard.set(true, forKey: "reading.follow")
        defer {
            UserDefaults.standard.set(oldFollow, forKey: "reading.follow")
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let store = try LibraryStore(root: root, importer: EPUBImporter())
        let edition = try await store.importBook(resource("PaperFerry-ja", "epub")).edition
        let index = try XCTUnwrap(edition.passages.firstIndex { $0.anchor.quote.contains("提灯") })
        let selection = try AudiobookSelection(edition: edition, range: edition.passages.indices)
        XCTAssertTrue(selection.texts[index].contains("ちょうちん"))
        let api = AudiobookAPI(service: AudiobookFixture())
        let quote = try await api.quote(selection)
        let status = try await api.start(selection, quote: quote, request: UUID().uuidString)
        let library = AudiobookLibrary(defaults: defaults, files: AudiobookFiles(directory: root.appending(path: "Audio")))
        try library.record(status, offset: 0, edition: edition)
        let entry = try XCTUnwrap(library.entries(for: edition).first)
        let playback = BookPlaybackSession()
        let player = playback.prepare(edition, store: store, privateLockScreen: true)
        player.seek(to: index)
        player.setRate(0.5)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let host = UIHostingController(rootView: EPUBReader(edition: edition, store: store, openingPosition: index,
                                                            mode: .constant(.illustrated), playback: playback))
        window.rootViewController = host
        window.isHidden = false
        defer { playback.close(); window.isHidden = true; window.rootViewController = nil }
        func expectMark(_ quote: String, line: UInt = #line) async throws {
            let deadline = ContinuousClock.now + .seconds(8)
            var mark: String?
            repeat {
                if let page = VisiblePassage.settledPage(in: host.view) {
                    mark = try? await page.evaluateJavaScript("""
                        document.katariFollowDocumentID == null ? null :
                            Array.from(CSS.highlights.get('katari-current') ?? [], String).join('')
                        """) as? String
                    if mark == quote { return }
                }
                try await Task.sleep(for: .milliseconds(40))
            } while ContinuousClock.now < deadline
            XCTAssertEqual(mark, quote, line: line)
        }
        try await expectMark("")
        let loader = library.loader(entry, edition: edition, api: api)
        let (buffer, release) = AsyncStream<Void>.makeStream()
        player.useAudiobook { passage in
            for await _ in buffer {}
            return try await loader(passage)
        }
        // A pending audio download can be paused, but must not paint the passage as spoken.
        for _ in 0..<5 {
            try await Task.sleep(for: .milliseconds(60))
            XCTAssertTrue(player.isPlaying && player.isLoadingAudiobook)
            try await expectMark("")
        }
        release.finish()
        try await expectMark(edition.passages[index].anchor.quote)
        XCTAssertTrue(player.isUsingAudiobook && player.isPlaying)
        try await expectMark(edition.passages[index + 1].anchor.quote)
        player.pause()
        XCTAssertEqual(player.position, index + 1)
        try await expectMark("")
    }
    #endif

    func testOriginalAndRevisedEPUBsKeepSpokenFingerprintsAcrossMetadataAndRuby() async throws {
        let data = try Data(contentsOf: resource("expected-roles", "json"))
        let expected = try JSONDecoder().decode([String: Audition].self, from: data)
        for language in ["en", "ja"] {
            let key = try XCTUnwrap(expected[language])
            let original = try await imported("PaperFerry-\(language)")
            let revised = try await imported("PaperFerry-\(language)-revised")
            let before = try AudiobookSelection(edition: original, range: original.passages.indices)
            let after = try AudiobookSelection(edition: revised, range: revised.passages.indices)
            XCTAssertNotEqual(original.id, revised.id)
            XCTAssertNotEqual(before.work, after.work)
            XCTAssertEqual(before.language, language)
            XCTAssertEqual(after.language, language)
            let spoken = key.base.map(\.text).joined().filter { !$0.isWhitespace }
            XCTAssertTrue(before.texts.joined().filter { !$0.isWhitespace }.hasSuffix(spoken))
            let inserted = try XCTUnwrap(after.texts.firstIndex(of: key.insertion.text))
            XCTAssertEqual(after.passages[inserted].count, language == "en" ? 28 : 9)
            var remainder = after.passages
            remainder.remove(at: inserted)
            XCTAssertEqual(before.passages, remainder)
            if language == "ja" {
                let lantern = try XCTUnwrap(original.passages.first { $0.anchor.quote.contains("提灯") })
                XCTAssertTrue(lantern.spokenText.contains("ちょうちん"))
            }
        }
    }
}

@MainActor
struct MacRecordingImportTests {
    private let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    private var source: URL { root.appending(path: "selection.katariaudio") }
    private var index: URL { root.appending(path: "Library") }
    private var downloads: URL { root.appending(path: "Downloads") }
    private let edition: Edition = {
        let passages = ["Before", "ちょうちん", "Café", "End", "After"].enumerated().map { index, text in
            Passage(anchor: BookAnchor(editionID: "book", href: "one", spineIndex: 0, selector: "#p\(index)",
                                       offset: 0, length: 2, quote: "提灯"), spokenText: text)
        }
        return Edition(id: "book", title: "Book", author: "", language: "ja", chapters: [], passages: passages, artwork: [])
    }()

    private struct Offline: AudiobookTransport {
        func request(_ route: String, body: Data) async throws -> Data {
            Issue.record("A Mac recording attempted a service request to \(route)")
            throw AudiobookServiceError.unavailable
        }
    }

    private func writeRecording(offset: Int = 1, starts: [Int] = [0, 6_000], model: String = "gpt-6.2-sol",
                                wrongRate: Bool = false) throws {
        func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
        func wave(_ frames: Int) -> Data {
            var data = NarrationFixtureAudio.wave(samples: frames)
            if !wrongRate { data.replaceSubrange(24..<32, with: [0xc0, 0x5d, 0, 0, 0x80, 0xbb, 0, 0]) }
            return data
        }
        let first = wave(24_000), second = wave(12_000)
        let parts: [[String: Any]] = [
            ["sha256": digest(first), "frames": 24_000, "first": 0, "starts": starts],
            ["sha256": digest(second), "frames": 12_000, "first": 2, "starts": [0]]
        ]
        let manifest: [String: Any] = [
            "editionID": edition.id, "offset": offset, "model": model,
            "passageHashes": edition.passages[1...3].map { digest(Data($0.spokenText.utf8)) }, "parts": parts,
            "cast": [["id": "narrator", "name": "Narrator", "voice": "Warm"]],
            "id": "remote", "shared": true, "credits": 100, "contribution": "eligible"
        ]
        let header = try JSONSerialization.data(withJSONObject: manifest, options: .sortedKeys)
        var data = Data("KatariAudio1\n".utf8)
        withUnsafeBytes(of: UInt32(header.count).littleEndian) { data.append(contentsOf: $0) }
        data.append(header)
        data.append(first)
        data.append(second)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try data.write(to: source)
    }

    @Test func configuringTheFirstServiceKeepsVerifiedOfflineImportsButNeverOverwritesAnotherLibrary() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try writeRecording()
        let base = root.resolvingSymlinksInPath()
        let local = base.appending(path: "Unconfigured")
        let configured = base.appending(path: String(repeating: "a", count: 64))
        func open(_ folder: URL) -> AudiobookLibrary {
            AudiobookLibrary(directory: folder.appending(path: "Library"),
                             files: AudiobookFiles(directory: folder.appending(path: "Downloads")))
        }
        let original = open(local)
        try await original.importRecording(source, edition: edition)
        let entry = try #require(original.entries(for: edition).first)
        #expect(original.select(entry, edition: edition))
        try FileManager.default.removeItem(at: source)
        try FileManager.default.createDirectory(at: configured, withIntermediateDirectories: true)
        AudiobookLibrary.adoptLocalImports(at: configured)
        #expect(open(configured).entries(for: edition).isEmpty)
        #expect(open(local).selected(for: edition) == entry)
        try FileManager.default.removeItem(at: configured)
        AudiobookLibrary.adoptLocalImports(at: configured)
        let reopened = open(configured)
        #expect(reopened.selected(for: edition) == entry)
        #expect(await reopened.downloaded(entry))
        #expect(!FileManager.default.fileExists(atPath: local.path))
        let another = base.appending(path: String(repeating: "b", count: 64))
        AudiobookLibrary.adoptLocalImports(at: another)
        #expect(open(another).entries(for: edition).isEmpty)
    }

    @Test func offlineSelectionFollowsPassagesAcrossPauseAndPartBoundary() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try writeRecording()
        let files = AudiobookFiles(directory: downloads)
        let library = AudiobookLibrary(directory: index, files: files)
        try await library.importRecording(source, edition: edition)
        try await library.importRecording(source, edition: edition)
        let entry = try #require(library.entries(for: edition).first)
        #expect(library.entries(for: edition).count == 1)
        #expect(entry.isImported && entry.offset == 1)
        #expect(entry.status.shared == false)
        #expect(entry.status.credits == 0)
        #expect(entry.status.contribution == nil)
        #expect(entry.status.cast?.first?.voice == "Warm")
        #expect(library.select(entry, edition: edition))
        try FileManager.default.removeItem(at: source)
        let reopened = AudiobookLibrary(directory: index, files: files)
        #expect(reopened.selected(for: edition) == entry)
        let load = reopened.loader(entry, edition: edition, api: nil)
        #expect(try await load(0) == nil)
        #expect(try await load(4) == nil)
        let output = PlaybackTests.Output()
        var saved = [Int]()
        let player = PlaybackCoordinator(edition: edition, position: 1, output: output, selectVoice: { nil }) {
            saved.append($0)
            return true
        }
        defer { player.close() }
        func waitForClip() async throws {
            let deadline = ContinuousClock.now + .seconds(5)
            while player.isLoadingAudiobook && ContinuousClock.now < deadline { await Task.yield() }
            try #require(player.currentClip != nil)
        }
        player.useAudiobook(loader: load)
        try await waitForClip()
        output.clipProgress?(0.24)
        #expect(player.position == 1)
        output.clipProgress?(0.25)
        #expect(player.position == 2)
        output.clipTime = 0.5
        player.pause()
        #expect(player.isPlaying == false)
        player.play()
        #expect(output.clipStarts == [0, 0.5])
        output.clipFinished?(true)
        try await waitForClip()
        #expect(player.currentClip?.timings == [.init(passage: 3, start: 0)])
        #expect(saved == [2, 3])
        #expect(output.spoken.isEmpty)
    }

    @Test func missingPrivateFileNeverUsesIdenticalManagedAudioOrContactsService() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try writeRecording()
        let files = AudiobookFiles(directory: downloads)
        let library = AudiobookLibrary(directory: index, files: files)
        let api = AudiobookAPI(service: Offline())
        try await library.importRecording(source, edition: edition)
        let entry = try #require(library.entries(for: edition).first)
        let first = try #require(entry.status.parts.first)
        var revised = edition
        revised.passages[1].spokenText = "A different reading"
        let stale = library.loader(entry, edition: revised, api: api)
        await #expect(throws: AudiobookImportError.self) { try await stale(1) }
        let managed = AudiobookPart(id: "remote", sha256: first.sha256, frames: first.frames, first: 0, starts: first.starts)
        #expect(await files.contains(managed) == false)
        let bytes = try #require(try await files.fileData(first))
        try await files.save(managed, data: bytes)
        try await files.remove([first])
        let load = library.loader(entry, edition: edition, api: api)
        await #expect(throws: AudiobookImportError.self) { try await load(1) }
        await #expect(throws: AudiobookServiceError.service("access_denied")) {
            try await library.download(entry, api: api) { _ in }
        }
        #expect(throws: AudiobookServiceError.invalidResponse) {
            try library.record(entry.status, offset: 1, edition: edition)
        }
        try await library.importRecording(source, edition: edition)
        #expect(try await load(1) != nil)
        #expect(await library.remove(entry, edition: edition))
        #expect(try await load(3) == nil)
        #expect(await files.contains(first) == false)
        #expect(await files.contains(managed))
        #expect(FileManager.default.fileExists(atPath: source.path))
    }

    @Test func rejectsWrongBookStaleSpeechInvalidTimingAndDamagedFilesBeforePublishing() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let files = AudiobookFiles(directory: downloads)
        let library = AudiobookLibrary(directory: index, files: files)
        func reject(_ book: Edition) async {
            await #expect(throws: AudiobookImportError.self) { try await library.importRecording(source, edition: book) }
        }
        try writeRecording()
        var other = edition
        other.id = "other"
        await reject(other)
        other = edition
        other.passages[1].spokenText = "提灯"
        await reject(other)
        let data = try Data(contentsOf: source)
        var corrupt = data
        corrupt[corrupt.count - 1] ^= 1
        var oversized = data
        oversized[Data("KatariAudio1\n".utf8).count + 3] = 1
        for invalid in [corrupt, oversized, Data(data.dropLast()), data + Data([0])] {
            try invalid.write(to: source)
            await reject(edition)
        }
        try writeRecording(offset: .max)
        await reject(edition)
        try writeRecording(starts: [0, 0])
        await reject(edition)
        try writeRecording(model: "unknown")
        await reject(edition)
        try writeRecording(wrongRate: true)
        await reject(edition)
        #expect(library.entries(for: edition).isEmpty)
        #expect(try await files.storedBytes() == 0)
    }

    @Test func cancellationStorageFailureAndPurgeLeaveNoPrivateState() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try writeRecording(model: "gpt-6.3-astra")
        let small = AudiobookLibrary(directory: index, files: AudiobookFiles(directory: downloads, byteLimit: 1))
        await #expect(throws: AudiobookImportError.self) { try await small.importRecording(source, edition: edition) }
        let files = AudiobookFiles(directory: downloads)
        let library = AudiobookLibrary(directory: index, files: files)
        let task = Task { @MainActor in try await library.importRecording(source, edition: edition) }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        // Block publication of the index after the parts have been installed.
        try FileManager.default.createDirectory(at: index.appending(path: "AudiobookLibrary-v2.json"), withIntermediateDirectories: true)
        await #expect(throws: (any Error).self) { try await library.importRecording(source, edition: edition) }
        #expect(try await files.storedBytes() == 0)
        #expect(library.entries(for: edition).isEmpty)
        try FileManager.default.removeItem(at: index)
        try await library.importRecording(source, edition: edition)
        let entry = try #require(library.entries(for: edition).first)
        #expect(library.select(entry, edition: edition))
        #expect(await library.purgeDownloads())
        let reopened = AudiobookLibrary(directory: index, files: files)
        #expect(reopened.selected(for: edition) == nil)
        #expect(reopened.entries(for: edition).isEmpty)
        #expect(try await files.storedBytes() == 0)
    }
}
