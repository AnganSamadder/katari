import CryptoKit
import Foundation
import MediaPlayer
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

    private func digest(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    private func writeRecording(offset: Int = 1, starts: [Int] = [0, 6_000], model: String = "gpt-6.2-sol",
                                wrongRate: Bool = false, firstFrames: Int = 24_000) throws {
        func wave(_ frames: Int) -> Data {
            var data = NarrationFixtureAudio.wave(samples: frames)
            if !wrongRate { data.replaceSubrange(24..<32, with: [0xc0, 0x5d, 0, 0, 0x80, 0xbb, 0, 0]) }
            return data
        }
        let first = wave(firstFrames), second = wave(12_000)
        let parts: [[String: Any]] = [
            ["sha256": digest(first), "frames": firstFrames, "first": 0, "starts": starts],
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

    private var illustratedBook: Edition {
        var book = edition
        book.artwork = ["dock", "ferry", "moon"].map {
            ArtOccurrence(id: $0, editionID: book.id, reachedAt: nil, resourcePath: $0,
                          alt: "", narrative: false, listeningAt: 1)
        }
        return book
    }

    private func picture(_ player: PlaybackCoordinator) -> String? {
        var sequence = ListeningSequence(edition: player.edition)
        player.synchronize(&sequence, timing: .init(minimum: 10), skipOpening: true)
        return sequence.current?.resource
    }

    private func laterPart(output: PlaybackTests.Output) -> PlaybackCoordinator {
        let player = PlaybackCoordinator(edition: illustratedBook, position: 3, output: output,
                                         selectVoice: { "voice" }, savePosition: { _ in true })
        player.restoreAudiobook(timing: { $0 == 2 ? 0.0..<18.0 : nil }, loader: { _ in nil })
        return player
    }

    @Test func shorterSelectionIgnoresUnplayedPartsOfThePreviousRecording() {
        let visible = laterPart(output: PlaybackTests.Output())
        let hidden = laterPart(output: PlaybackTests.Output())
        defer { visible.close(); hidden.close() }
        #expect(picture(visible) == "ferry")
        for player in [visible, hidden] {
            player.restoreAudiobook(timing: { $0 == 3 ? 0.0..<3.0 : nil }, loader: { _ in nil })
            #expect(picture(player) == "dock")
        }
    }

    @Test func deviceVoiceMustStartBeforeReplacingThePausedAudiobookClock() throws {
        let output = PlaybackTests.Output()
        let player = laterPart(output: output)
        defer { player.close() }
        player.useDeviceNarration()
        #expect(picture(player) == "ferry")
        output.rejectSpeech = true
        player.play()
        #expect(player.isPlaying == false)
        #expect(picture(player) == "ferry")
        output.rejectSpeech = false
        player.play()
        let stale = try #require(output.speechStarted)
        player.pause()
        stale()
        #expect(picture(player) == "ferry")
        player.play()
        #expect(picture(player) == "ferry")
        let started = try #require(output.speechStarted)
        started()
        #expect(picture(player) == "dock")

        let fallback = PlaybackTests.Output()
        let short = laterPart(output: fallback)
        defer { short.close() }
        short.useDeviceNarration()
        short.play()
        let finish = try #require(fallback.finished)
        finish(.completed)
        #expect(short.position == 4)
        #expect(picture(short) == "dock")
    }

    @Test func openingALaterPartShowsTheSamePictureAsPlayingThrough() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let book = illustratedBook
        try writeRecording(firstFrames: 18 * 24_000)
        let library = AudiobookLibrary(directory: index, files: AudiobookFiles(directory: downloads))
        try await library.importRecording(source, edition: book)
        let entry = try #require(library.entries(for: book).first)
        try #require(entry.offset == 1)
        let timing = library.timing(for: entry)
        #expect(timing(0) == nil)
        #expect(timing(1) == 0.0..<0.25)
        #expect(timing(2) == 0.25..<18.0)
        #expect(timing(3) == 0.0..<0.5)
        #expect(timing(4) == nil)

        func makePlayer(at passage: Int, output: PlaybackTests.Output) -> PlaybackCoordinator {
            let player = PlaybackCoordinator(edition: book, position: passage, output: output,
                                             selectVoice: { nil }, savePosition: { _ in true })
            player.restoreAudiobook(timing: library.timing(for: entry),
                                    loader: library.loader(entry, edition: book, api: nil))
            return player
        }
        func waitForClip(_ player: PlaybackCoordinator) async throws {
            let deadline = ContinuousClock.now + .seconds(5)
            while player.isLoadingAudiobook && ContinuousClock.now < deadline { await Task.yield() }
            try #require(player.currentClip != nil)
        }

        let output = PlaybackTests.Output()
        let through = makePlayer(at: 1, output: output)
        defer { through.close() }
        through.play()
        try await waitForClip(through)
        output.clipFinished?(true)
        try await waitForClip(through)
        try #require(through.position == 3)
        #expect(picture(through) == "ferry")

        let freshOutput = PlaybackTests.Output()
        let fresh = makePlayer(at: 3, output: freshOutput)
        defer { fresh.close() }
        #expect(picture(fresh) == picture(through))
        #expect(fresh.seek(to: 2))
        #expect(picture(fresh) == "dock")
        #expect(fresh.seek(to: 3))
        #expect(picture(fresh) == "ferry")
        #expect(freshOutput.clipStarts.isEmpty)
        fresh.play()
        try await waitForClip(fresh)
        #expect(picture(fresh) == picture(through))
        fresh.setRate(2)
        #expect(picture(fresh) == "dock")
        fresh.setRate(1)
        fresh.pause()
        #expect(picture(fresh) == "ferry")
        fresh.useDeviceNarration()
        #expect(fresh.isPlaying == false)
        #expect(picture(fresh) == "ferry")
    }


    private func add(_ range: Range<Int>, to library: AudiobookLibrary, book: Edition,
                     voice: String = "Warm", extraRole: Bool = false, voiceKey: String? = nil) async throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try recordingData(range, book: book, voice: voice, extraRole: extraRole, voiceKey: voiceKey).write(to: source)
        try await library.importRecording(source, edition: book)
    }

    private func recordingData(_ range: Range<Int>, book: Edition,
                               voice: String = "Warm", extraRole: Bool = false, voiceKey: String? = nil) throws -> Data {
        let frames = 12_000 * range.count
        var bytes = NarrationFixtureAudio.wave(samples: frames)
        bytes.replaceSubrange(24..<32, with: [0xc0, 0x5d, 0, 0, 0x80, 0xbb, 0, 0])
        var cast = [["id": "narrator", "name": "Narrator", "voice": voice]]
        cast[0]["voiceKey"] = voiceKey
        if extraRole { cast.append(["id": "guide", "name": "Guide", "voice": "Bright"]) }
        let manifest: [String: Any] = [
            "editionID": book.id, "offset": range.lowerBound, "model": "gpt-6.3-astra",
            "passageHashes": book.passages[range].map { digest(Data($0.spokenText.utf8)) },
            "parts": [["sha256": digest(bytes), "frames": frames, "first": 0,
                       "starts": (0..<range.count).map { $0 * 12_000 }]], "cast": cast
        ]
        let header = try JSONSerialization.data(withJSONObject: manifest, options: .sortedKeys)
        var file = Data("KatariAudio1\n".utf8)
        withUnsafeBytes(of: UInt32(header.count).littleEndian) { file.append(contentsOf: $0) }
        file.append(header)
        file.append(bytes)
        return file
    }

    @Test func filesSelectionExtendsPlaybackOutOfOrderAndKeepsValidatedChaptersOnFailure() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let library = AudiobookLibrary(directory: index, files: AudiobookFiles(directory: downloads))
        try await add(1..<2, to: library, book: edition, voice: "First audition")
        let preview = try #require(library.recordings(for: edition).first)
        #expect(library.select(preview.primary, edition: edition))
        let player = PlaybackCoordinator(edition: edition, position: 1, output: PlaybackTests.Output(), selectVoice: { nil }) { _ in true }
        defer { player.close() }
        player.restoreAudiobook(timeline: AudiobookTimeline(preview, edition: edition),
                                loader: library.loader(preview.primary, edition: edition, api: nil))
        let first = root.appending(path: "first.katariaudio")
        let second = root.appending(path: "second.katariaudio")
        let damaged = root.appending(path: "incomplete.katariaudio")
        try recordingData(0..<3, book: edition).write(to: first)
        try recordingData(3..<5, book: edition).write(to: second)
        try Data("KatariAudio1".utf8).write(to: damaged)
        var started = [Int]()
        do {
            try await AudiobookScreen.importFiles([second, first, damaged, second], edition: edition, library: library,
                                                  player: player) { started.append($0) }
            Issue.record("Expected the invalid file to stop the batch")
        } catch is AudiobookImportError {}
        #expect(started == [1, 2, 3])
        #expect(library.recordings(for: edition).count == 1)
        #expect(library.selectedRecording(for: edition)?.included.map(\.id) == [preview.id])
        #expect(player.audiobookTimeline?.passages == 0..<5)
        #expect(player.position == 1)
        #expect(!player.isPlaying)
        #expect(FileManager.default.fileExists(atPath: first.path))
    }

    @Test func aPartialOverlapKeepsTheSelectedFileUnderThePlayheadAfterRelaunch() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let files = AudiobookFiles(directory: downloads)
        let library = AudiobookLibrary(directory: index, files: files)
        try await add(1..<3, to: library, book: edition)
        try await add(3..<5, to: library, book: edition)
        let previous = try #require(library.recordings(for: edition).first)
        #expect(library.select(previous.primary, edition: edition))
        let player = PlaybackCoordinator(edition: edition, position: 4, output: PlaybackTests.Output(), selectVoice: { nil }) { _ in true }
        defer { player.close() }
        player.restoreAudiobook(timeline: AudiobookTimeline(previous, edition: edition),
                                loader: library.loader(previous.primary, edition: edition, api: nil))
        try recordingData(0..<4, book: edition).write(to: source)
        try await AudiobookScreen.importFiles([source], edition: edition, library: library, player: player) { _ in }
        #expect(library.recordings(for: edition).map(\.range) == [0..<4, 3..<5])
        #expect(player.audiobookTimeline?.passages == 3..<5)
        #expect(player.position == 4)
        let reopened = AudiobookLibrary(directory: index, files: files)
        let active = try #require(reopened.selected(for: edition))
        #expect(active.id == previous.segment(at: 4)?.id)
        #expect(try await reopened.loader(active, edition: edition, api: nil)(4) != nil)

        let overlap = try #require(library.recordings(for: edition).first?.primary)
        #expect(await library.remove(.init(overlap), edition: edition, player: player))
        #expect(library.selectedRecording(for: edition)?.range == 1..<5)
        let timeline = try #require(player.audiobookTimeline)
        #expect(timeline.passages == 1..<5)
        #expect(player.position == 4)
        #expect(player.seekAudiobook(toFrame: 0, in: timeline.id))
        #expect(player.position == 1)
    }

    @Test func uncoveringAnAlternateTakeInAnotherGroupKeepsThePlayingFileSelected() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let files = AudiobookFiles(directory: downloads)
        let library = AudiobookLibrary(directory: index, files: files)
        try await add(1..<2, to: library, book: edition, voice: "Other")
        try await add(2..<4, to: library, book: edition, voice: "Other")
        try await add(0..<3, to: library, book: edition, voice: "Third")
        try await add(2..<4, to: library, book: edition)
        try await add(4..<5, to: library, book: edition)
        let rows = library.recordings(for: edition)
        try #require(rows.map(\.range) == [0..<3, 2..<5])
        let selected = rows[1]
        #expect(library.select(selected.primary, edition: edition))
        let player = PlaybackCoordinator(edition: edition, position: 4, output: PlaybackTests.Output(), selectVoice: { nil }) { _ in true }
        defer { player.close() }
        player.restoreAudiobook(timeline: AudiobookTimeline(selected, edition: edition),
                                loader: library.loader(selected.primary, edition: edition, api: nil))
        #expect(await library.remove(.init(rows[0].primary), edition: edition, player: player))
        #expect(library.recordings(for: edition).map(\.range) == [1..<4, 4..<5])
        #expect(player.audiobookTimeline?.passages == 4..<5)
        #expect(player.position == 4)
        #expect(AudiobookLibrary(directory: index, files: files).selected(for: edition)?.id == selected.segment(at: 4)?.id)
        let last = try #require(library.selectedRecording(for: edition))
        #expect(await library.remove(last, edition: edition, player: player))
        #expect(!player.isUsingAudiobook)
        #expect(library.selectedRecording(for: edition) == nil)
    }

    @Test func longerImportWinsInEitherOrderEvenAfterRelaunchAndKeepsTheOriginalFiles() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let files = AudiobookFiles(directory: downloads)
        let library = AudiobookLibrary(directory: index, files: files)
        try await add(1..<4, to: library, book: edition, voice: "Old cast")
        let preview = try #require(library.entries(for: edition).first)
        #expect(library.select(preview, edition: edition))
        let load = library.loader(preview, edition: edition, api: AudiobookAPI(service: Offline()))
        try await add(2..<3, to: library, book: edition)
        try await add(0..<5, to: library, book: edition)
        try await add(2..<3, to: library, book: edition)
        let reopened = AudiobookLibrary(directory: index, files: files)
        let presentations = reopened.recordings(for: edition)
        #expect(presentations.count == 1)
        let book = try #require(presentations.first)
        #expect(book.range == 0..<5)
        #expect(book.included.count == 2)
        #expect(book.cast.map(\.voice) == ["Warm"])
        #expect(reopened.selected(for: edition) == book.primary)
        let beyond = try await load(4)
        #expect(beyond?.clips.first?.timings.last?.passage == 4)
        #expect(await reopened.remove(book.primary, edition: edition))
        #expect(reopened.recordings(for: edition).map(\.range) == [1..<4])
        #expect(await reopened.downloaded(preview))
        #expect(FileManager.default.fileExists(atPath: source.path))
    }

    @Test(arguments: [[], [0, 1, 2, 3], [0, 3]])
    func importedChapterSleepAndScrubbingFollowTheMenuAcrossSplitDocuments(contents: [Int]) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        var book = edition
        book.title = "Moon River, Volume 1"
        book.contentsStarts = contents
        let subsection = contents == [0, 3] ? "A named subsection" : "4"
        let labels = ["Chapter 1: Departure", subsection, book.title, "Chapter 2: Return"]
        book.chapters = labels.enumerated().map { i, title in
            BookChapter(href: "\(i).xhtml", title: title, firstPassage: i)
        }
        for i in book.passages.indices {
            let document = min(i, 3)
            book.passages[i].anchor.href = book.chapters[document].href
            book.passages[i].anchor.spineIndex = document
        }
        #expect(book.listeningChapters.map(\.start) == (contents == [0, 3] ? [0, 1, 3] : [0, 3]))
        #expect(AudiobookScope.chapter.range(book, at: 1) == 0..<3)
        let library = AudiobookLibrary(directory: index, files: AudiobookFiles(directory: downloads))
        try await add(0..<5, to: library, book: book)
        let entry = try #require(library.entries(for: book).first)
        try #require(library.select(entry, edition: book))
        let recording = try #require(library.selectedRecording(for: book))
        let clock = try #require(AudiobookTimeline(recording, edition: book))
        #expect(clock.bounds(.chapter, at: 1) == 0..<36_000)
        let player = PlaybackCoordinator(edition: book, position: 0, output: PlaybackTests.Output(),
                                         selectVoice: { nil }, savePosition: { _ in true })
        defer { player.close() }
        player.restoreAudiobook(timeline: clock, loader: library.loader(entry, edition: book, api: AudiobookAPI(service: Offline())))
        player.sleepAtChapterEnd()
        #expect(player.sleepTimer == .chapterEnd(3))
        player.seekAudiobook(toFrame: 24_000, in: clock.id)
        #expect(player.sleepTimer == .chapterEnd(3))
        player.seekAudiobook(toFrame: 36_000, in: clock.id)
        #expect(player.sleepTimer == nil)
        // A loaded clip takes the in-place seek path rather than loading a new part.
        try #require(player.seekAudiobook(toFrame: 0, in: clock.id))
        player.play()
        let deadline = ContinuousClock.now + .seconds(5)
        while player.isLoadingAudiobook && ContinuousClock.now < deadline { await Task.yield() }
        try #require(player.currentClip != nil)
        player.sleepAtChapterEnd()
        try #require(player.seekAudiobook(toFrame: 12_000, in: clock.id))
        #expect(player.sleepTimer == .chapterEnd(3))
        try #require(player.seekAudiobook(toFrame: 36_000, in: clock.id))
        #expect(player.sleepTimer == nil)
    }

    @Test func joiningAdjacentFilesPreservesBoundariesAndSeeksAcrossPartsWithoutPlayingWhilePaused() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        var book = edition
        book.passages[3].anchor.href = "two"
        book.passages[4].anchor.href = "two"
        let files = AudiobookFiles(directory: downloads)
        let library = AudiobookLibrary(directory: index, files: files)
        try await add(3..<5, to: library, book: book, extraRole: true)
        let tail = try #require(library.entries(for: book).first)
        #expect(library.select(tail, edition: book))
        try await add(1..<3, to: library, book: book)
        let before = try await files.storedBytes()
        let reopened = AudiobookLibrary(directory: index, files: files)
        let recording = try #require(reopened.selectedRecording(for: book))
        #expect(recording.range == 1..<5)
        #expect(recording.cast.map(\.id) == ["narrator", "guide"])
        #expect(recording.segments.map(\.offset) == [1, 3])
        let timeline = try #require(AudiobookTimeline(recording, edition: book))
        #expect(timeline.bounds(.chapter, at: 2) == 0..<24_000)
        #expect(timeline.bounds(.chapter, at: 3) == 24_000..<48_000)
        #expect(timeline.bounds(.book, at: 3) == 0..<48_000)
        #expect(timeline.bounds(.passage, at: 2) == 12_000..<24_000)
        #expect(timeline.bounds(.book, at: 0) == nil)
        #expect(timeline.target(at: 23_999).passage == 2)
        #expect(timeline.target(at: 24_000) == .init(passage: 3, secondsInClip: 0))
        #expect(timeline.target(at: .max).passage == 4)
        let output = PlaybackTests.Output()
        var saved = [Int]()
        let player = PlaybackCoordinator(edition: book, position: 1, output: output, selectVoice: { nil }) {
            saved.append($0)
            return true
        }
        defer { player.close() }
        player.restoreAudiobook(timeline: timeline, loader: reopened.loader(tail, edition: book, api: AudiobookAPI(service: Offline())))
        func waitForClip() async throws {
            let deadline = ContinuousClock.now + .seconds(5)
            while player.isLoadingAudiobook && ContinuousClock.now < deadline { await Task.yield() }
            try #require(player.currentClip != nil)
        }

        player.seekAudiobook(toFrame: 42_000, in: UUID())
        #expect(saved.isEmpty)
        player.seekAudiobook(toFrame: 42_000, in: timeline.id)
        #expect(saved == [4])
        #expect(player.audiobookFrame == 42_000)
        #expect(!player.isPlaying && output.clipStarts.isEmpty)
        player.play()
        try await waitForClip()
        #expect(output.clipStarts == [0.75])
        player.seekAudiobook(toFrame: 6_000, in: timeline.id)
        try await waitForClip()
        #expect(output.clipStarts == [0.75, 0.25])
        output.clipProgress?(0.9)
        #expect(player.position == 2)
        #expect(player.audiobookFrame == 21_600)
        output.clipFinished?(true)
        try await waitForClip()
        #expect(player.position == 3)
        #expect(player.audiobookFrame == 24_000)
        #expect(output.clipStarts == [0.75, 0.25, 0])
        #expect(saved == [4, 1, 2, 3])
        #expect(output.spoken.isEmpty)
        #expect(try await files.storedBytes() == before)
        #expect(await reopened.remove(recording, edition: book))
        #expect(reopened.selected(for: book) == nil)
        #expect(reopened.recordings(for: book).isEmpty)
        #expect(try await files.storedBytes() == 0)
    }

    @Test func sliderPreviewsOnlyDuringTrackingAndCommitsTheReleasePositionOnce() {
        let slider = AudiobookSlider()
        slider.maximumValue = 240
        slider.value = 25
        var previews = [Double]()
        var finishes = [Double?]()
        slider.preview = { previews.append($0) }
        slider.finish = { finishes.append($0) }
        slider.sendActions(for: .touchDown)
        slider.value = 87
        slider.sendActions(for: .valueChanged)
        #expect(previews == [25, 87])
        #expect(finishes.isEmpty)
        slider.value = 59
        slider.sendActions(for: .touchUpOutside)
        #expect(!slider.dragging)
        #expect(finishes == [59])
        slider.sendActions(for: .touchDown)
        slider.value = 187
        slider.sendActions(for: .touchUpInside)
        slider.sendActions(for: .touchDown)
        slider.sendActions(for: .touchCancel)
        #expect(finishes == [59, 187, nil])
        #expect(!slider.dragging)
        slider.value = 2
        slider.accessibilityDecrement()
        slider.value = 238
        slider.accessibilityIncrement()
        slider.value = 105
        slider.sendActions(for: .valueChanged)
        #expect(finishes == [59, 187, nil, 0, 240, 105])
    }

    @Test func coveringAnActivePreviewAndThenExtendingTheChapterKeepsThePlayhead() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let library = AudiobookLibrary(directory: index, files: AudiobookFiles(directory: downloads))
        let output = PlaybackTests.Output()
        let player = PlaybackCoordinator(edition: edition, position: 2, output: output, selectVoice: { nil }) { _ in true }
        defer { player.close() }
        func waitForClip() async throws {
            let deadline = ContinuousClock.now + .seconds(5)
            while player.isLoadingAudiobook && ContinuousClock.now < deadline { await Task.yield() }
            try #require(player.currentClip != nil)
        }
        try await add(1..<3, to: library, book: edition)
        let preview = try #require(library.recordings(for: edition).first)
        #expect(library.select(preview.primary, edition: edition))
        player.useAudiobook(timeline: AudiobookTimeline(preview, edition: edition),
                            loader: library.loader(preview.primary, edition: edition, api: nil))
        try await waitForClip()
        let oldFinish = try #require(output.clipFinished)
        let oldClock = try #require(player.audiobookTimeline)
        try await add(0..<4, to: library, book: edition)
        let chapter = try #require(library.selectedRecording(for: edition))
        player.updateRecording(from: preview, to: chapter, loader: library.loader(chapter.primary, edition: edition, api: nil))
        try await waitForClip()
        oldFinish(true)
        player.seekAudiobook(toFrame: 0, in: oldClock.id)
        #expect(player.isPlaying && player.position == 2)
        #expect(output.clipStarts == [0.5, 1])
        #expect(await library.remove(preview, edition: edition, player: player))
        let kept = try #require(library.selectedRecording(for: edition))
        #expect(player.isPlaying && output.clipStarts.count == 2)
        output.clipFinished?(true)
        #expect(!player.isPlaying && player.position == 3)
        #expect(player.message == "End of recording")
        #expect(player.audiobookFrame == 48_000)
        try await add(4..<5, to: library, book: edition)
        let all = try #require(library.selectedRecording(for: edition))
        player.updateRecording(from: kept, to: all, loader: library.loader(all.primary, edition: edition, api: nil))
        #expect(!player.isPlaying && player.position == 4)
        #expect(player.message == nil)
        #expect(player.audiobookFrame == 48_000)
        player.play()
        try await waitForClip()
        #expect(output.clipStarts.last == 0)
        output.clipFinished?(true)
        #expect(player.message == "End of book")
        #expect(player.audiobookFrame == 60_000)
        #expect(output.spoken.isEmpty)
    }

    @Test func matchingVoiceIdentitySurvivesLabelChangesButAnIdenticalDescriptionCannotHideARecast() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let files = AudiobookFiles(directory: downloads)
        let library = AudiobookLibrary(directory: index, files: files)
        let original = digest(Data("first".utf8))
        try await add(0..<1, to: library, book: edition, voiceKey: original)
        try await add(1..<2, to: library, book: edition, voice: "Quiet", voiceKey: original)
        try await add(2..<3, to: library, book: edition, voiceKey: digest(Data("second".utf8)))
        let groups = library.recordings(for: edition)
        #expect(groups.map(\.range) == [0..<2, 2..<3])
        let bytes = try await files.storedBytes()
        #expect(bytes == 24_044)
        #expect(await library.remove(groups[0], edition: edition))
        #expect(try await files.storedBytes() == bytes)
        let remaining = library.loader(groups[1].primary, edition: edition, api: nil)
        #expect(try await remaining(2) != nil)
        await #expect(throws: AudiobookImportError.self) {
            try await add(3..<4, to: library, book: edition, voiceKey: "invalid")
        }
    }

    @Test func lockScreenUsesTheFullRecordingBeforeAndAfterAChapterJoin() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let library = AudiobookLibrary(directory: index, files: AudiobookFiles(directory: downloads))
        try await add(0..<2, to: library, book: edition)
        let first = try #require(library.recordings(for: edition).first)
        let player = PlaybackCoordinator(edition: edition, position: 1, output: PlaybackTests.Output(), selectVoice: { nil }) { $0 != 4 }
        player.connectSystem(title: "Private title", privateLockScreen: true)
        defer { player.close() }
        let system = try #require(player.system)
        let info = MPNowPlayingInfoCenter.default()
        let command = MPRemoteCommandCenter.shared().changePlaybackPositionCommand
        #expect(!command.isEnabled)
        player.restoreAudiobook(timeline: AudiobookTimeline(first, edition: edition), loader: { _ in nil })
        #expect(command.isEnabled)
        #expect(info.nowPlayingInfo?[MPMediaItemPropertyPlaybackDuration] as? Double == 1)
        #expect(info.nowPlayingInfo?[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? Double == 0.5)
        try await add(2..<5, to: library, book: edition)
        let both = try #require(library.recordings(for: edition).first)
        player.updateRecording(from: first, to: both, loader: { _ in nil })
        #expect(info.nowPlayingInfo?[MPMediaItemPropertyPlaybackDuration] as? Double == 2.5)
        #expect(info.nowPlayingInfo?[MPMediaItemPropertyTitle] as? String == BrandConfig.displayName)
        #expect(system.perform(.position(1.75)) == .success)
        #expect(player.position == 3)
        #expect(player.audiobookFrame == 42_000)
        #expect(info.nowPlayingInfo?[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? Double == 1.75)
        #expect(!player.isPlaying)
        #expect(system.perform(.position(2.25)) == .commandFailed)
        #expect(system.perform(.position(.nan)) == .noSuchContent)
        #expect(system.perform(.position(2.51)) == .noSuchContent)
        #expect(player.position == 3)
        player.useDeviceNarration()
        #expect(!command.isEnabled)
        #expect(info.nowPlayingInfo?[MPMediaItemPropertyPlaybackDuration] == nil)
        #expect(system.perform(.position(0)) == .noSuchContent)
    }

    @Test func aShorterOpeningCanCompleteTheBookWhenALongerOneWouldBlockTheJoin() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let library = AudiobookLibrary(directory: index, files: AudiobookFiles(directory: downloads))
        try await add(0..<2, to: library, book: edition)
        try await add(2..<5, to: library, book: edition)
        try await add(0..<4, to: library, book: edition)
        let files = library.entries(for: edition)
        for order in [files, Array(files.reversed())] {
            let groups = AudiobookLibrary.Recording.group(order)
            #expect(groups.map(\.range) == [0..<5])
            #expect(groups.first?.segments.map(\.offset) == [0, 2])
            #expect(groups.first?.included.map(\.status.total) == [4])
        }
        try await add(0..<5, to: library, book: edition)
        #expect(library.recordings(for: edition).first?.segments.map(\.status.total) == [5])
    }

    @Test func aNewAuditionCannotBreakACompleteRecordingWithAMatchingCast() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let library = AudiobookLibrary(directory: index, files: AudiobookFiles(directory: downloads))
        let a = digest(Data("A".utf8))
        let b = digest(Data("B".utf8))
        try await add(0..<2, to: library, book: edition, voiceKey: a)
        try await add(2..<4, to: library, book: edition, voiceKey: a)
        try await add(4..<5, to: library, book: edition, voiceKey: a)
        for range in [0..<2, 0..<4] {
            try await add(range, to: library, book: edition, voiceKey: b)
            let entries = library.entries(for: edition)
            for order in [entries, Array(entries.reversed())] {
                let groups = AudiobookLibrary.Recording.group(order)
                #expect(groups.map(\.range) == [0..<5])
                #expect(groups.first?.segments.map(\.offset) == [0, 2, 4])
                #expect(groups.first?.cast.first?.voiceKey == a)
            }
        }
    }

    @Test func differentRoleIDsCannotClaimTheSameNormalizedCharacterName() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let library = AudiobookLibrary(directory: index, files: AudiobookFiles(directory: downloads))
        try await add(0..<2, to: library, book: edition, extraRole: true)
        try await add(2..<5, to: library, book: edition)
        var entries = library.entries(for: edition)
        var recast = entries[0].status
        recast.cast?.append(.init(id: "lead", name: "ＧＵＩＤＥ", voice: "Low"))
        entries[0] = .init(status: recast, offset: 2)
        #expect(AudiobookLibrary.Recording.group(entries).map(\.range) == [0..<2, 2..<5])
        // A combined file on the Mac can carry a later display name as an alias.
        var first = entries[1].status
        first.cast?[1] = .init(id: "guide", name: "Ferrywoman", voice: "Bright", aliases: ["Alice"])
        recast.cast?[1] = .init(id: "lead", name: "ＡＬＩＣＥ", voice: "Low")
        entries = [.init(status: first, offset: 0), .init(status: recast, offset: 2)]
        #expect(AudiobookLibrary.Recording.group(entries).map(\.range) == [0..<2, 2..<5])
        first.cast?[1].aliases = [String(repeating: "a", count: 65)]
        #expect(throws: AudiobookServiceError.self) { try first.validate() }
    }

    @Test func gapsMismatchedCastsAndPartialOverlapsDoNotSpliceSpeech() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let library = AudiobookLibrary(directory: index, files: AudiobookFiles(directory: downloads))
        try await add(0..<2, to: library, book: edition)
        try await add(3..<5, to: library, book: edition)
        let head = try #require(library.recordings(for: edition).first?.primary)
        let load = library.loader(head, edition: edition, api: AudiobookAPI(service: Offline()))
        #expect(try await load(3) == nil)
        try await add(1..<4, to: library, book: edition)
        try await add(2..<3, to: library, book: edition, voice: "Different narrator")
        #expect(library.recordings(for: edition).map(\.range) == [0..<2, 1..<4, 3..<5])
        #expect(try await load(2) == nil)
        try await add(2..<3, to: library, book: edition)
        #expect(library.recordings(for: edition).map(\.range) == [0..<5])
        #expect(try await load(4) != nil)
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
