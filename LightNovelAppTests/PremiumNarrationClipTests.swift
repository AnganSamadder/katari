import AVFoundation
import XCTest
@testable import LightNovelApp

enum NarrationFixtureAudio {
    static func wave() -> Data {
        var bytes = Data("RIFF".utf8)
        func append<T: FixedWidthInteger>(_ value: T) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { bytes.append(contentsOf: $0) }
        }
        append(UInt32(36 + 16_000))
        bytes.append(contentsOf: "WAVEfmt ".utf8)
        append(UInt32(16)); append(UInt16(1)); append(UInt16(1))
        append(UInt32(8_000)); append(UInt32(16_000)); append(UInt16(2)); append(UInt16(16))
        bytes.append(contentsOf: "data".utf8)
        append(UInt32(16_000))
        bytes.append(Data(repeating: 0, count: 16_000))
        return bytes
    }
}

final class PremiumNarrationClipTests: XCTestCase {
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func book(_ lines: [String]) -> Edition {
        let passages = lines.enumerated().map { i, text in
            Passage(anchor: BookAnchor(editionID: "demo", href: "one", spineIndex: 0, selector: "#p\(i)",
                                       offset: 0, length: 1, quote: text), spokenText: text)
        }
        return Edition(id: "demo", title: "Demo", author: "", language: "en",
                       chapters: [BookChapter(href: "one", title: "One", firstPassage: 0)], passages: passages, artwork: [])
    }

    private func response(_ audio: Data, alignment: Any? = nil, normalized: Any? = nil) throws -> Data {
        var object: [String: Any] = ["audio_base64": audio.base64EncodedString()]
        object["alignment"] = alignment
        object["normalized_alignment"] = normalized
        return try JSONSerialization.data(withJSONObject: object)
    }

    private func times(_ pieces: [String], _ starts: [Double], _ ends: [Double]) -> [String: Any] {
        ["characters": pieces, "character_start_times_seconds": starts, "character_end_times_seconds": ends]
    }

    func testApprovedChapterProducesPlayableClipsWithExactPassageBoundariesAndReleasesFiles() async throws {
        let root = try directory(), edition = book(["A\n灯", "é", String(repeating: "Z", count: 1_200)])
        let quote = try await PremiumChapterQuote.estimate(edition: edition, position: 1, voice: "V", model: .flash)
        XCTAssertEqual(quote.chunks.map(\.passages), [0...1, 2...2])
        let alignment = times(["A\n", "灯", "\n", "é"], [0, 0.2, 0.4, 0.6], [0.2, 0.4, 0.6, 0.9])
        let audio = NarrationFixtureAudio.wave(), ledger = root.appending(path: "authorization.json")
        let multi = try response(audio, alignment: ["malformed"], normalized: alignment)
        let single = try response(audio)
        var chapter: PremiumGeneratedChapter? = try await PremiumGeneratedChapter.generate(
            approved: quote, edition: edition, ledger: ledger, workspace: PremiumAudioWorkspace(temporaryRoot: root), checkAuthorization: {}
        ) { chunk in Task { chunk.passages.count == 1 ? single : multi } }
        let clips = try XCTUnwrap(chapter?.clips)
        XCTAssertEqual(clips.count, 2)
        XCTAssertEqual(clips[0].timings, [.init(passage: 0, start: 0), .init(passage: 1, start: 0.6)])
        XCTAssertEqual(clips[1].timings, [.init(passage: 2, start: 0)])
        for clip in clips {
            XCTAssertEqual(clip.duration, 1, accuracy: 0.02)
            XCTAssertTrue(try AVAudioPlayer(contentsOf: clip.url).prepareToPlay())
            XCTAssertEqual(try Data(contentsOf: clip.url), audio)
        }
        let location = clips[0].url.deletingLastPathComponent()
        chapter = nil
        XCTAssertFalse(FileManager.default.fileExists(atPath: location.path))
    }

    @MainActor func testSessionReplayValidatesEveryClipAndLeavesAttemptsAndBudgetAlone() async throws {
        let root = try directory(), ledger = root.appending(path: "ledger")
        let workspace = PremiumAudioWorkspace(temporaryRoot: root)
        let edition = book([String(repeating: "X", count: 1_200), "B"])
        let quote = try await PremiumChapterQuote.estimate(edition: edition, position: 0, voice: "Voice", model: .flash)
        let alternate = try await PremiumChapterQuote.estimate(edition: edition, position: 0, voice: "Other", model: .flash)
        let bytes = NarrationFixtureAudio.wave(), payload = try response(bytes)
        let chapter = try await PremiumGeneratedChapter.generate(approved: quote, edition: edition, ledger: ledger,
                                                                 workspace: workspace, checkAuthorization: {}) { _ in Task { payload } }
        let cache = PremiumSessionAudio(byteLimit: bytes.count * 2)
        cache.remember(chapter)
        let before = try Data(contentsOf: ledger)
        let wrongVoice = try await cache.replay(alternate)
        XCTAssertNil(wrongVoice)
        let hit = try await cache.replay(quote)
        XCTAssertTrue(hit === chapter)
        var edited = bytes
        edited[edited.count - 1] ^= 1
        try edited.write(to: chapter.clips[1].url)
        let corrupt = try await cache.replay(quote)
        XCTAssertNil(corrupt)
        XCTAssertFalse(cache.containsEdition(edition.id))
        XCTAssertEqual(try Data(contentsOf: ledger), before)
    }

    @MainActor func testEvictingTemporaryAudioKeepsActivePlaybackFilesAndMissingClipsCannotReplay() async throws {
        let root = try directory(), ledger = root.appending(path: "ledger")
        let workspace = PremiumAudioWorkspace(temporaryRoot: root), edition = book(["Short"])
        let bytes = NarrationFixtureAudio.wave(), payload = try response(bytes)
        let cache = PremiumSessionAudio(byteLimit: bytes.count)
        func generate(_ voice: String) async throws -> (PremiumChapterQuote, PremiumGeneratedChapter) {
            let quote = try await PremiumChapterQuote.estimate(edition: edition, position: 0, voice: voice, model: .flash)
            let chapter = try await PremiumGeneratedChapter.generate(approved: quote, edition: edition, ledger: ledger,
                                                                     workspace: workspace, checkAuthorization: {}) { _ in Task { payload } }
            cache.remember(chapter)
            return (quote, chapter)
        }
        let (first, playing) = try await generate("First")
        let (second, latest) = try await generate("Second")
        let evicted = try await cache.replay(first)
        XCTAssertNil(evicted)
        XCTAssertTrue(try AVAudioPlayer(contentsOf: playing.clips[0].url).prepareToPlay())
        let retained = try await cache.replay(second)
        XCTAssertTrue(retained === latest)
        try FileManager.default.removeItem(at: latest.clips[0].url)
        let missing = try await cache.replay(second)
        XCTAssertNil(missing)
    }

    func testInvalidAudioStopsLaterRequestsRetainsBothAttemptsAndRemovesTemporaryFiles() async throws {
        let root = try directory(), edition = book([String(repeating: "a", count: 1_200), "Bad", String(repeating: "b", count: 1_200)])
        let quote = try await PremiumChapterQuote.estimate(edition: edition, position: 0, voice: "V", model: .flash)
        let valid = try response(NarrationFixtureAudio.wave()), invalid = try response(Data([1, 2, 3]))
        let ledger = root.appending(path: "authorization.json")
        do {
            _ = try await PremiumGeneratedChapter.generate(approved: quote, edition: edition, ledger: ledger, workspace: PremiumAudioWorkspace(temporaryRoot: root),
                                                          checkAuthorization: {}) { chunk in
                XCTAssertLessThan(chunk.passages.lowerBound, 2)
                return Task { chunk.passages.lowerBound == 0 ? valid : invalid }
            }
            XCTFail("Accepted invalid audio")
        } catch PremiumAudioError.malformedResponse {}
        let balance = await PremiumLocalBudget.read(from: ledger)
        XCTAssertEqual(balance, .available(microdollars: 1_000_000 - 1_203 * 40, history: .init(attempts: Set(quote.requestIDs.prefix(2)))))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.appending(path: "KatariGeneratedChapters-v1").path).isEmpty)
    }

    func testMultiPassageAlignmentRejectsDifferentBytesMissingBoundariesAndInvalidTimes() async throws {
        let root = try directory(), edition = book(["é", "B"])
        let quote = try await PremiumChapterQuote.estimate(edition: edition, position: 0, voice: "V", model: .flash)
        let tokens = ["é", "\n", "B"]
        let candidates = [
            times(["e\u{301}", "\n", "B"], [0, 0.3, 0.5], [0.3, 0.5, 0.9]),
            times(["é", "\nB"], [0, 0.3], [0.3, 0.9]),
            times(tokens, [0, 0.5, 0.4], [0.3, 0.6, 0.9]),
            times(tokens, [0, 0.3, 0.5], [0.3, 0.5, 1.5]),
            times(tokens, [0, 0.3], [0.3, 0.5, 0.9])
        ]
        for candidate in candidates {
            do {
                _ = try await PremiumNarrationClip.prepare(response(NarrationFixtureAudio.wave(), alignment: candidate), for: quote.chunks[0], in: root)
                XCTFail("Accepted an unverifiable alignment")
            } catch PremiumAudioError.malformedResponse {}
        }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }

    func testRawAlignmentWinsWhenBothCandidatesMatch() async throws {
        let root = try directory(), edition = book(["One", "Two"])
        let quote = try await PremiumChapterQuote.estimate(edition: edition, position: 0, voice: "V", model: .flash)
        let tokens = ["One", "\n", "Two"]
        let raw = times(tokens, [0, 0.2, 0.4], [0.2, 0.4, 0.9])
        let normalized = times(tokens, [0, 0.3, 0.7], [0.3, 0.7, 0.95])
        let clip = try await PremiumNarrationClip.prepare(response(NarrationFixtureAudio.wave(), alignment: raw, normalized: normalized),
                                                          for: quote.chunks[0], in: root)
        XCTAssertEqual(clip.timings, [.init(passage: 0, start: 0), .init(passage: 1, start: 0.4)])
    }

    func testCallerCancellationReachesSecondRequestAndRemovesFirstClip() async throws {
        let root = try directory(), edition = book([String(repeating: "a", count: 1_200), "Two"])
        let workspace = PremiumAudioWorkspace(temporaryRoot: root)
        let quote = try await PremiumChapterQuote.estimate(edition: edition, position: 0, voice: "V", model: .flash)
        let ledger = root.appending(path: "authorization.json"), valid = try response(NarrationFixtureAudio.wave())
        let (starts, started) = AsyncStream<Void>.makeStream()
        let caller = Task {
            defer { started.finish() }
            return try await PremiumGeneratedChapter.generate(approved: quote, edition: edition, ledger: ledger,
                                                              workspace: workspace, checkAuthorization: {}) { chunk in
                guard chunk.passages.lowerBound == 1 else { return Task { valid } }
                started.yield(())
                return Task {
                    try await Task.sleep(for: .seconds(5))
                    XCTFail("Provider task missed cancellation")
                    return valid
                }
            }
        }
        var iterator = starts.makeAsyncIterator()
        let didStart: Void? = await iterator.next()
        XCTAssertNotNil(didStart)
        caller.cancel()
        do { _ = try await caller.value; XCTFail("Cancelled chapter returned audio") }
        catch is CancellationError {}
        let balance = await PremiumLocalBudget.read(from: ledger)
        XCTAssertEqual(balance, .available(microdollars: 1_000_000 - quote.microdollars,
                                           history: .init(attempts: Set(quote.requestIDs))))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.appending(path: "KatariGeneratedChapters-v1").path).isEmpty)
    }

    func testNextSessionClearsAbandonedAudioOnlyFromItsOwnWorkspace() async throws {
        let root = try directory()
        let unrelated = root.appending(path: "keep")
        try Data([1]).write(to: unrelated)
        let firstSession = PremiumAudioWorkspace(temporaryRoot: root)
        let first = try await firstSession.makeDirectory()
        let another = try await firstSession.makeDirectory()
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.path))
        let nextSession = PremiumAudioWorkspace(temporaryRoot: root)
        try await nextSession.prepareSession()
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: another.path))
        let current = try await nextSession.makeDirectory()
        try await nextSession.prepareSession()
        XCTAssertTrue(FileManager.default.fileExists(atPath: current.path))
        XCTAssertEqual(try Data(contentsOf: unrelated), Data([1]))
    }

    func testResponseAndAudioSizeLimitsAndInvalidBase64() async throws {
        let root = try directory(), edition = book(["One"])
        let quote = try await PremiumChapterQuote.estimate(edition: edition, position: 0, voice: "V", model: .flash)
        for bytes in [Data(repeating: 0, count: 12_000_001), try response(Data(repeating: 0, count: 8_000_001)),
                      Data(#"{"audio_base64":"%"}"#.utf8)] {
            do {
                _ = try await PremiumNarrationClip.prepare(bytes, for: quote.chunks[0], in: root)
                XCTFail("Accepted oversized or malformed response")
            } catch PremiumAudioError.malformedResponse {}
        }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }
}
