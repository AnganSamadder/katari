import MediaPlayer
import XCTest
@testable import LightNovelApp

@MainActor
final class PlaybackTests: XCTestCase {
    final class Output: PlaybackOutput {
        var active = false
        var failActivation = false
        var rejectSpeech = false
        var sampleFinished: (@MainActor @Sendable (PlaybackResult) -> Void)?
        var sampleURL: URL?
        func previewClip(_ url: URL, finished: @escaping @MainActor @Sendable (PlaybackResult) -> Void) {
            sampleURL = url
            sampleFinished = finished
        }
        var clipTime: Double?
        var clipStarts: [Double] = []
        var clipRates: [Double] = []
        var clipProgress: (@MainActor @Sendable (Double) -> Void)?
        var clipFinished: (@MainActor @Sendable (Bool) -> Void)?
        func playClip(_ url: URL, at seconds: Double, rate: Double, progress: @escaping @MainActor @Sendable (Double) -> Void,
                      finished: @escaping @MainActor @Sendable (Bool) -> Void) {
            clipTime = seconds
            clipStarts.append(seconds)
            clipRates.append(rate)
            clipProgress = progress
            clipFinished = finished
        }
        var spoken: [String] = []
        var rates: [Double] = []
        var voices: [String] = []
        var finished: (@MainActor @Sendable (PlaybackResult) -> Void)?

        func activate() throws {
            if failActivation { throw CocoaError(.featureUnsupported) }
            active = true
        }
        func deactivate() { active = false }
        func stop() { sampleFinished = nil; finished = nil; clipTime = nil; clipProgress = nil; clipFinished = nil }
        func speak(_ text: String, voiceID: String, rate: Double, finished: @escaping @MainActor @Sendable (PlaybackResult) -> Void) {
            XCTAssertTrue(active)
            if rejectSpeech { finished(.unavailable); return }
            voices.append(voiceID)
            spoken.append(text)
            rates.append(rate)
            self.finished = finished
        }
    }

    private var edition: Edition {
        let passages = ["ひがし。", "きょう。", "おわり。"].enumerated().map { index, reading in
            Passage(anchor: BookAnchor(editionID: "book", href: "one.xhtml", spineIndex: 0,
                                       selector: "#p\(index)", offset: 0, length: 2, quote: "字。"),
                    spokenText: reading)
        }
        return Edition(id: "book", title: "Book", author: "", language: "ja",
                       chapters: [], passages: passages, artwork: [])
    }

    #if READER_QA
    private func recording(_ passages: ClosedRange<Int>, in book: Edition, workspace: PremiumAudioWorkspace) async throws -> PremiumGeneratedChapter {
        let chunk = PremiumChapterQuote.Chunk(passages: passages, passageTexts: passages.map { book.passages[$0].spokenText })
        let quote = try await PremiumChapterQuote.estimate(edition: book, position: passages.lowerBound, voice: "V", model: .flash)
        let data = try await PremiumTestNarration.response(for: chunk)
        let file = try await PremiumStoredClip.prepare(data, for: chunk, quote: quote, workspace: workspace)
        return PremiumGeneratedChapter(editionID: book.id, files: [file])
    }

    private func waitForAudio(_ player: PlaybackCoordinator) async {
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while player.isLoadingAudiobook && ContinuousClock.now < deadline { await Task.yield() }
        XCTAssertFalse(player.isLoadingAudiobook)
    }

    func testRestoredAudiobookLoadsPartsOnDemandAndSleepsAtChapterEnd() async throws {
        var book = edition
        book.chapters = [.init(href: "one.xhtml", title: "One", firstPassage: 0), .init(href: "two", title: "Two", firstPassage: 2)]
        book.passages[2].anchor.spineIndex = 1
        book.passages[2].anchor.href = "two"
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let workspace = PremiumAudioWorkspace(temporaryRoot: root)
        let first = try await recording(0...0, in: book, workspace: workspace)
        let second = try await recording(1...1, in: book, workspace: workspace)
        let output = Output()
        var requests: [Int] = []
        var saved: [Int] = []
        let player = PlaybackCoordinator(edition: book, position: 0, output: output, selectVoice: { "device" }) {
            saved.append($0)
            return true
        }
        player.restoreAudiobook { passage in
            requests.append(passage)
            return [0: first, 1: second][passage]
        }
        XCTAssertTrue(player.isUsingAudiobook)
        XCTAssertFalse(player.isPlaying)
        XCTAssertFalse(player.isLoadingAudiobook)
        player.connectSystem(title: "Book", privateLockScreen: true)
        defer { player.close() }
        let remote = try XCTUnwrap(player.system)
        XCTAssertEqual(remote.perform(.play), .success)
        XCTAssertTrue(player.isLoadingAudiobook)
        player.sleepAtChapterEnd()
        await waitForAudio(player)
        XCTAssertTrue(player.premiumChapter === first)
        let finishFirst = try XCTUnwrap(output.clipFinished)
        finishFirst(true)
        finishFirst(true)
        await waitForAudio(player)
        XCTAssertTrue(player.premiumChapter === second)
        XCTAssertEqual(player.sleepTimer, .chapterEnd(2))
        XCTAssertTrue(player.isPlaying)
        output.clipFinished?(true)
        XCTAssertFalse(player.isPlaying)
        XCTAssertNil(player.sleepTimer)
        XCTAssertEqual(requests, [0, 1])
        XCTAssertEqual(saved, [1, 2])
        XCTAssertEqual(remote.perform(.play), .success)
        await waitForAudio(player)
        XCTAssertEqual(requests, [0, 1, 2])
        XCTAssertTrue(player.isUsingAudiobook)
        XCTAssertFalse(player.isPlaying)
        XCTAssertFalse(output.active)
        XCTAssertNotNil(player.message)
        XCTAssertTrue(output.spoken.isEmpty)
    }

    func testAudiobookSeekIgnoresLateLoadAndPreservesOffsetAcrossInterruption() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let chapter = try await recording(0...2, in: edition, workspace: .init(temporaryRoot: root))
        let output = Output()
        let player = PlaybackCoordinator(edition: edition, position: 0, output: output,
                                         selectVoice: { "device" }, savePosition: { _ in true })
        defer { player.close() }
        let started = expectation(description: "Requested the first passage")
        let returned = expectation(description: "Late audio returned after the seek")
        var pending: CheckedContinuation<Void, Never>?
        var requests: [Int] = []
        player.useAudiobook { passage in
            requests.append(passage)
            if passage == 0 {
                await withCheckedContinuation { pending = $0; started.fulfill() }
                XCTAssertTrue(Task.isCancelled)
                returned.fulfill()
            }
            return chapter
        }
        await fulfillment(of: [started], timeout: 2)
        XCTAssertTrue(player.seek(to: 1))
        player.setRate(1.5)
        await waitForAudio(player)
        pending?.resume()
        await fulfillment(of: [returned], timeout: 2)
        let clip = try XCTUnwrap(player.currentClip)
        XCTAssertEqual(output.clipStarts, [clip.timings[1].start])
        XCTAssertEqual(output.clipRates, [1.5])
        XCTAssertEqual(player.position, 1)
        output.clipTime = clip.timings[1].start + 0.25
        player.interrupt()
        XCTAssertFalse(player.isPlaying)
        player.play()
        XCTAssertEqual(output.clipStarts.last, clip.timings[1].start + 0.25)
        XCTAssertTrue(player.seek(to: 2))
        XCTAssertEqual(output.clipStarts.last, clip.timings[2].start)
        XCTAssertEqual(requests, [0, 1])
        output.clipFinished?(false)
        XCTAssertFalse(player.isPlaying)
        XCTAssertTrue(player.isUsingAudiobook)
        XCTAssertTrue(output.spoken.isEmpty)
        player.play()
        await waitForAudio(player)
        XCTAssertEqual(requests, [0, 1, 2])
        output.clipFinished?(true)
        XCTAssertEqual(player.message, "End of book")
    }

    func testAudiobookSelectionSurvivesPauseAndErrorsUntilExplicitlyReplaced() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let chapter = try await recording(1...1, in: edition, workspace: .init(temporaryRoot: root))
        let output = Output()
        let player = PlaybackCoordinator(edition: edition, position: 1, output: output,
                                         selectVoice: { "device" }, savePosition: { _ in true })
        var deselections = 0
        player.onDeselectAudiobook = { deselections += 1 }
        player.useAudiobook { _ in throw CocoaError(.fileReadCorruptFile) }
        await waitForAudio(player)
        XCTAssertNotNil(player.message)
        XCTAssertTrue(player.isUsingAudiobook)
        XCTAssertFalse(player.isPlaying)
        XCTAssertTrue(output.spoken.isEmpty)
        player.play()
        player.pause()
        XCTAssertFalse(player.isLoadingAudiobook)
        XCTAssertTrue(player.isUsingAudiobook)
        player.play()
        player.interrupt()
        XCTAssertFalse(player.isLoadingAudiobook)
        XCTAssertEqual(deselections, 0)
        player.play()
        player.useDeviceNarration()
        XCTAssertEqual(output.spoken, ["きょう。"])
        XCTAssertFalse(player.isUsingAudiobook)
        XCTAssertEqual(deselections, 1)
        player.useAudiobook { _ in chapter }
        XCTAssertTrue(player.playPremiumChapter(chapter))
        XCTAssertFalse(player.isUsingAudiobook)
        XCTAssertEqual(deselections, 2)
        output.clipFinished?(true)
        XCTAssertEqual(output.spoken.last, "おわり。")
        let started = expectation(description: "Loading during session close")
        let returned = expectation(description: "Late loader error")
        var pending: CheckedContinuation<Void, Never>?
        player.useAudiobook { _ in
            await withCheckedContinuation { pending = $0; started.fulfill() }
            returned.fulfill()
            throw CocoaError(.fileReadCorruptFile)
        }
        await fulfillment(of: [started], timeout: 2)
        player.close()
        pending?.resume()
        await fulfillment(of: [returned], timeout: 2)
        XCTAssertNil(player.message)
        XCTAssertFalse(player.isPlaying)
        XCTAssertFalse(player.isLoadingAudiobook)
        XCTAssertEqual(deselections, 2)
        XCTAssertFalse(output.active)
    }

    func testNativeCachedSampleEndsAfterEightSecondsOfALongerClip() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let chunk = PremiumChapterQuote.Chunk(passages: 0...0, passageTexts: ["Sample"])
        let data = try await PremiumTestNarration.response(for: chunk)
        let clip = try await PremiumNarrationClip.prepare(data, for: chunk, in: root)
        XCTAssertGreaterThan(clip.duration, 15)
        let output = NativePlaybackOutput()
        try output.activate()
        defer { output.stop(); output.deactivate() }
        let ended = expectation(description: "Rendered the bounded sample")
        let start = ContinuousClock.now
        output.previewClip(clip.url) { result in
            XCTAssertEqual(result, .completed)
            XCTAssertGreaterThanOrEqual(start.duration(to: .now), .seconds(7.5))
            ended.fulfill()
        }
        await fulfillment(of: [ended], timeout: 14)
    }

    func testCachedSampleRestoresBookOffsetAndRespectsPauseInterruptionAndSleep() async throws {
        let book = edition
        let quote = try await PremiumChapterQuote.estimate(edition: book, position: 0, voice: "V", model: .flash)
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = PremiumSessionAudio()
        let chapter = try await PremiumGeneratedChapter.generate(approved: quote, edition: book,
                                                                ledger: root.appending(path: "ledger"),
                                                                workspace: .init(temporaryRoot: root), cache: cache, checkAuthorization: {}) { chunk in
            Task { try await PremiumTestNarration.response(for: chunk) }
        }
        let cached = try await cache.sample(quote)
        let sample = try XCTUnwrap(cached)
        var instant = ContinuousClock.Instant.now
        var saves: [Int] = []
        let output = Output()
        let player = PlaybackCoordinator(edition: book, position: 1, output: output, now: { instant },
                                         selectVoice: { "device" }, savePosition: { saves.append($0); return true })
        player.previewCachedSample(sample)
        XCTAssertEqual(output.sampleURL, chapter.clips.first?.url)
        XCTAssertTrue(player.isPreviewingSample)
        output.sampleFinished?(.completed)
        XCTAssertFalse(player.hasPreview)
        XCTAssertFalse(player.isPlaying)
        XCTAssertTrue(player.playPremiumChapter(chapter))
        output.clipTime = 7.25
        player.previewCachedSample(sample)
        let stale = try XCTUnwrap(output.sampleFinished)
        player.stopCachedPreview()
        XCTAssertTrue(player.isPlaying)
        XCTAssertEqual(output.clipStarts.last, 7.25)
        player.previewCachedSample(sample)
        stale(.completed)
        XCTAssertTrue(player.isPreviewingSample)
        output.sampleFinished?(.cancelled)
        XCTAssertFalse(player.isPlaying)
        XCTAssertFalse(player.hasPreview)
        player.play()
        player.previewCachedSample(sample)
        player.setSleep(minutes: 1)
        instant = instant.advanced(by: .seconds(61))
        output.sampleFinished?(.completed)
        XCTAssertNil(player.sleepTimer)
        XCTAssertFalse(player.isPlaying)
        XCTAssertEqual(player.position, 1)
        XCTAssertTrue(saves.isEmpty)
    }

    func testSeekWithinGeneratedClipKeepsPlaybackStateAndPublishesItsTimeline() async throws {
        let book = edition
        let quote = try await PremiumChapterQuote.estimate(edition: book, position: 0, voice: "V", model: .flash)
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let chapter = try await PremiumGeneratedChapter.generate(approved: quote, edition: book,
            ledger: root.appending(path: "ledger"), workspace: .init(temporaryRoot: root), checkAuthorization: {}) { chunk in
            Task { try await PremiumTestNarration.response(for: chunk) }
        }
        let clip = try XCTUnwrap(chapter.clips.first)
        XCTAssertEqual(clip.timings.count, 3)
        let output = Output()
        var saves: [Int] = []
        var canSave = true
        let player = PlaybackCoordinator(edition: book, position: 0, output: output, selectVoice: { "device" }) {
            guard canSave else { return false }
            saves.append($0)
            return true
        }
        player.connectSystem(title: "Book", privateLockScreen: true)
        defer { player.close() }
        let center = MPNowPlayingInfoCenter.default()
        XCTAssertNil(center.nowPlayingInfo?[MPMediaItemPropertyPlaybackDuration])
        XCTAssertTrue(player.playPremiumChapter(chapter))
        XCTAssertEqual(center.nowPlayingInfo?[MPMediaItemPropertyPlaybackDuration] as? Double, clip.duration)
        let staleProgress = try XCTUnwrap(output.clipProgress)
        let staleEnd = try XCTUnwrap(output.clipFinished)
        output.clipTime = 1.5
        staleProgress(1.5)
        XCTAssertEqual(player.clipOffset, 1.5)
        let mid = clip.timings[1].start + 0.5
        player.seekClip(to: mid, in: clip.url)
        XCTAssertTrue(player.isPlaying)
        XCTAssertEqual(player.position, 1)
        XCTAssertEqual(output.clipStarts.last, mid)
        staleProgress(0)
        staleEnd(true)
        XCTAssertEqual(player.position, 1)
        XCTAssertEqual(player.clipOffset, mid)
        player.pause()
        let starts = output.clipStarts
        player.seekClip(to: .infinity, in: clip.url)
        player.seekClip(to: 0, in: root)
        XCTAssertEqual(player.clipOffset, mid)
        player.seekClip(to: 100, in: clip.url)
        XCTAssertFalse(player.isPlaying)
        XCTAssertTrue(player.hasExplicitPausedSeek)
        XCTAssertEqual(player.position, 2)
        XCTAssertEqual(player.clipOffset, clip.duration.nextDown)
        XCTAssertEqual(output.clipStarts, starts)
        XCTAssertEqual(center.nowPlayingInfo?[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? Double, player.clipOffset)
        XCTAssertEqual(center.nowPlayingInfo?[MPNowPlayingInfoPropertyPlaybackRate] as? Double, 0)
        player.seekClip(to: -5, in: clip.url)
        XCTAssertEqual(player.position, 0)
        XCTAssertEqual(player.clipOffset, clip.timings[0].start)
        player.play()
        XCTAssertEqual(output.clipStarts.last, clip.timings[0].start)
        output.clipTime = 1.25
        output.clipProgress?(1.25)
        canSave = false
        player.seekClip(to: mid, in: clip.url)
        XCTAssertFalse(player.isPlaying)
        XCTAssertEqual(player.position, 0)
        XCTAssertEqual(player.clipOffset, 1.25)
        XCTAssertNotNil(player.message)
        XCTAssertEqual(saves, [1, 2, 0])
        output.failActivation = true
        XCTAssertFalse(player.playPremiumChapter(chapter))
        XCTAssertEqual(player.clipOffset, clip.timings[0].start)
        XCTAssertEqual(center.nowPlayingInfo?[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? Double, player.clipOffset)
        canSave = true
        output.failActivation = false
        player.play()
        output.failActivation = true
        XCTAssertTrue(player.seek(to: 1))
        XCTAssertFalse(player.isPlaying)
        XCTAssertEqual(player.clipOffset, clip.timings[1].start)
        XCTAssertEqual(center.nowPlayingInfo?[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? Double, player.clipOffset)
        player.didApplyVoice(preferenceChanged: true)
        XCTAssertNil(player.currentClip)
        XCTAssertNil(center.nowPlayingInfo?[MPNowPlayingInfoPropertyElapsedPlaybackTime])
        XCTAssertNil(center.nowPlayingInfo?[MPMediaItemPropertyPlaybackDuration])
    }

    func testGeneratedPlaybackKeepsPositionAcrossClipsPauseSpeedSeekAndChapterSleep() async throws {
        var book = edition
        book.passages[0].spokenText = String(repeating: "字", count: 2_401)
        book.chapters = [.init(href: "one.xhtml", title: "One", firstPassage: 0), .init(href: "two", title: "Two", firstPassage: 2)]
        book.passages[2].anchor.spineIndex = 1
        book.passages[2].anchor.href = "two"
        let quote = try await PremiumChapterQuote.estimate(edition: book, position: 0, voice: "V", model: .flash)
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let chapter = try await PremiumGeneratedChapter.generate(approved: quote, edition: book,
                                                                ledger: root.appending(path: "ledger"),
                                                                workspace: .init(temporaryRoot: root), checkAuthorization: {}) { chunk in
            Task { try await PremiumTestNarration.response(for: chunk) }
        }
        let output = Output()
        var canSave = true
        let player = PlaybackCoordinator(edition: book, position: 0, output: output, selectVoice: { "device" }, savePosition: { _ in canSave })
        XCTAssertTrue(player.playPremiumChapter(chapter))
        output.clipTime = 0.75
        player.interrupt()
        XCTAssertFalse(player.isPlaying)
        player.play()
        XCTAssertEqual(output.clipStarts.last, 0.75)
        output.clipTime = 1.5
        player.setRate(1.5)
        XCTAssertEqual(output.clipStarts.last, 1.5)
        let stale = try XCTUnwrap(output.clipFinished)
        player.seek(to: 1)
        XCTAssertEqual(output.clipStarts.last, chapter.clips.last?.timings.last?.start)
        stale(true)
        XCTAssertEqual(player.position, 1)
        player.seek(to: 0)
        player.sleepAtChapterEnd()
        output.clipFinished?(true)
        XCTAssertEqual(player.position, 0)
        output.clipFinished?(true)
        XCTAssertEqual(player.position, 0)
        canSave = false
        output.clipTime = 17.9
        output.clipProgress?(17.9)
        XCTAssertEqual(player.position, 0)
        XCTAssertFalse(player.isPlaying)
        canSave = true
        player.play()
        XCTAssertEqual(output.clipStarts.last, chapter.clips.first?.timings.first?.start)
        output.clipFinished?(true)
        output.clipFinished?(true)
        output.clipProgress?(17.9)
        XCTAssertEqual(player.position, 1)
        canSave = false
        output.clipFinished?(true)
        XCTAssertEqual(player.position, 1)
        XCTAssertFalse(player.isPlaying)
        XCTAssertNotNil(player.premiumChapter)
        canSave = true
        player.play()
        XCTAssertEqual(output.clipStarts.last, chapter.clips.last?.timings.last?.start)
        output.clipFinished?(true)
        XCTAssertEqual(player.position, 2)
        XCTAssertFalse(player.isPlaying)
        XCTAssertNil(player.sleepTimer)
        XCTAssertNil(player.premiumChapter)
        XCTAssertTrue(output.spoken.isEmpty)
        XCTAssertTrue(player.seek(to: 0))
        XCTAssertTrue(player.playPremiumChapter(chapter))
        player.didApplyVoice(preferenceChanged: false)
        XCTAssertNil(player.premiumChapter)
        XCTAssertEqual(output.spoken.last, book.passages[0].spokenText)
    }
    #endif

    func testResumeAdvanceSeekAndIgnoreOldSpeech() throws {
        let output = Output()
        var saved: [Int] = []
        let player = PlaybackCoordinator(edition: edition, position: 1, output: output,
                                         selectVoice: { "test-voice" }, savePosition: { saved.append($0); return true })
        player.play()
        XCTAssertEqual(output.spoken, ["きょう。"])
        let interrupted = try XCTUnwrap(output.finished)
        player.interrupt()
        interrupted(.completed)
        XCTAssertFalse(player.isPlaying)
        XCTAssertFalse(output.active)
        XCTAssertEqual(player.position, 1)
        player.play()
        let beforeSeek = try XCTUnwrap(output.finished)
        player.seek(to: 0)
        beforeSeek(.completed)
        XCTAssertEqual(player.position, 0)
        XCTAssertEqual(output.spoken.last, "ひがし。")
        output.finished?(.completed)
        XCTAssertEqual(player.position, 1)
        XCTAssertEqual(output.spoken.last, "きょう。")
        player.pause()
        player.seek(to: 2)
        XCTAssertFalse(output.active)
        player.play()
        output.finished?(.completed)
        XCTAssertEqual(player.message, "End of book")
        XCTAssertFalse(output.active)
        XCTAssertEqual(saved, [0, 1, 2])
    }

    func testReplacingStoppingAndApplyingVoicePreviewsPreserveBookPosition() throws {
        let output = Output()
        var preferred = "book"
        var saved: [Int] = []
        let player = PlaybackCoordinator(edition: edition, position: 1, output: output,
                                         selectVoice: { preferred }, savePosition: { saved.append($0); return true })
        player.play()
        player.sleepAtChapterEnd()
        let story = try XCTUnwrap(output.finished)
        output.failActivation = true // Swapping between samples and the book reuses the active session.
        player.previewVoice("first")
        let first = try XCTUnwrap(output.finished)
        player.previewVoice("second")
        let second = try XCTUnwrap(output.finished)
        story(.completed)
        first(.cancelled)
        XCTAssertEqual(player.previewVoiceID, "second")
        XCTAssertFalse(player.isPlaying)
        XCTAssertEqual(output.voices, ["book", "first", "second"])
        XCTAssertEqual(output.spoken.last, "静かな朝、窓から柔らかな光が差し込みました。")
        second(.completed)
        XCTAssertNil(player.previewVoiceID)
        XCTAssertTrue(player.isPlaying)
        XCTAssertEqual(output.voices.last, "book")
        XCTAssertEqual(output.spoken.last, "きょう。")
        XCTAssertEqual(player.sleepTimer, .chapterEnd(3))
        player.previewVoice("third")
        let third = try XCTUnwrap(output.finished)
        preferred = "chosen"
        player.didApplyVoice(preferenceChanged: true)
        third(.completed)
        XCTAssertEqual(output.voices.last, "chosen")
        XCTAssertTrue(player.isPlaying)
        XCTAssertEqual(player.position, 1)
        XCTAssertTrue(saved.isEmpty)
        player.pause()
        output.failActivation = false
        player.previewVoice("first")
        player.stopVoicePreview()
        XCTAssertFalse(player.isPlaying)
        XCTAssertFalse(output.active)
        player.close()
    }

    func testPreviewUsesTheCurrentSpokenPassageForOtherLanguages() {
        let french = "À bientôt sur la rive."
        let chinese = String(repeating: "月光落在海面上。", count: 30)
        for (language, passage) in [("fr-CA", french), ("zh-Hant", chinese)] {
            var book = edition
            book.language = language
            book.passages[1].spokenText = passage
            let output = Output()
            let player = PlaybackCoordinator(edition: book, position: 1, output: output,
                                             selectVoice: { "book" }, savePosition: { _ in XCTFail("Preview moved the cursor"); return false })
            player.previewVoice("sample")
            XCTAssertEqual(output.spoken, [String(passage.prefix(120))])
            XCTAssertEqual(output.voices, ["sample"])
            output.finished?(.completed)
            XCTAssertEqual(player.position, 1)
            XCTAssertFalse(player.isPlaying)
        }
    }

    func testPreviewStopsOnDeadlineInterruptionRemotePauseAndClose() throws {
        let output = Output()
        var now = ContinuousClock.now
        let player = PlaybackCoordinator(edition: edition, position: 1, output: output, now: { now },
                                         selectVoice: { "book" }, savePosition: { _ in true })
        player.connectSystem(title: "Book", privateLockScreen: true)
        let system = try XCTUnwrap(player.system)
        player.play()
        player.setSleep(minutes: 5)
        player.previewVoice("sample")
        now = now.advanced(by: .seconds(301))
        output.finished?(.completed)
        XCTAssertNil(player.sleepTimer)
        XCTAssertNil(player.previewVoiceID)
        XCTAssertFalse(output.active)
        player.play()
        player.previewVoice("sample")
        let interrupted = try XCTUnwrap(output.finished)
        player.interrupt()
        interrupted(.completed)
        XCTAssertFalse(output.active)
        XCTAssertFalse(player.isPlaying)
        player.play()
        player.previewVoice("sample")
        XCTAssertEqual(system.perform(.toggle), .success)
        XCTAssertFalse(output.active)
        player.play()
        player.previewVoice("sample")
        let closed = try XCTUnwrap(output.finished)
        player.close()
        closed(.completed)
        XCTAssertFalse(output.active)
        XCTAssertNil(player.previewVoiceID)
        XCTAssertEqual(player.position, 1)
    }

    func testUnavailablePreviewReturnsToTheBookAndNativeCancellationStopsAudio() {
        var book = edition
        book.language = "en"
        let output = Output()
        let player = PlaybackCoordinator(edition: book, position: 0, output: output,
                                         selectVoice: { "book" }, savePosition: { _ in true })
        player.play()
        player.previewVoice("removed")
        XCTAssertEqual(output.spoken.last, "On a quiet morning, soft light came through the window.")
        output.finished?(.unavailable)
        XCTAssertTrue(player.isPlaying)
        XCTAssertEqual(output.voices.last, "book")
        XCTAssertEqual(player.message, "This voice could not be previewed.")
        player.previewVoice("available")
        output.finished?(.cancelled)
        XCTAssertFalse(output.active)
        XCTAssertFalse(player.isPlaying)
        XCTAssertNil(player.previewVoiceID)
        player.stopVoicePreview()
        XCTAssertFalse(output.active)
        XCTAssertEqual(player.position, 0)
    }

    func testChangingVoiceKeepsPassageTimerAndPlaybackIntent() throws {
        let output = Output()
        var preferred = "first"
        let player = PlaybackCoordinator(edition: edition, position: 1, output: output,
                                         selectVoice: { preferred }, savePosition: { _ in true })
        player.play()
        player.sleepAtChapterEnd()
        let stale = try XCTUnwrap(output.finished)
        player.didApplyVoice(preferenceChanged: false)
        XCTAssertEqual(output.voices, ["first"])
        preferred = "second"
        player.didApplyVoice(preferenceChanged: true)
        stale(.completed)
        XCTAssertEqual(output.voices, ["first", "second"])
        XCTAssertEqual(output.spoken, ["きょう。", "きょう。"])
        XCTAssertEqual(player.position, 1)
        XCTAssertTrue(player.isPlaying)
        XCTAssertEqual(player.sleepTimer, .chapterEnd(3))
        player.pause()
        preferred = "default"
        player.didApplyVoice(preferenceChanged: true)
        XCTAssertFalse(player.isPlaying)
        XCTAssertEqual(output.voices.count, 2)
        player.play()
        XCTAssertEqual(output.voices.last, "default")
        // The stored preference is unchanged, but its voice has become available again.
        preferred = "restored"
        player.didApplyVoice(preferenceChanged: false)
        XCTAssertEqual(output.voices, ["first", "second", "default", "restored"])
        XCTAssertEqual(player.position, 1)
        XCTAssertTrue(player.isPlaying)
        player.close()
    }

    func testSpeedChangeRestartsOnlyActiveSpeechAndPublishesTheRate() throws {
        let output = Output()
        var saved: [Int] = []
        let player = PlaybackCoordinator(edition: edition, position: 1, output: output,
                                         selectVoice: { "test-voice" }, savePosition: { saved.append($0); return true })
        player.connectSystem(title: "Book", privateLockScreen: true)
        defer { player.close() }
        let info = MPNowPlayingInfoCenter.default()
        player.setRate(.nan)
        XCTAssertEqual(player.rate, 1)
        player.setRate(0.1)
        XCTAssertFalse(output.active)
        XCTAssertTrue(output.rates.isEmpty)
        XCTAssertEqual(info.nowPlayingInfo?[MPNowPlayingInfoPropertyPlaybackRate] as? Double, 0)
        XCTAssertEqual(info.nowPlayingInfo?[MPNowPlayingInfoPropertyDefaultPlaybackRate] as? Double, 0.5)
        player.play()
        let old = try XCTUnwrap(output.finished)
        player.setRate(3)
        old(.completed)
        old(.cancelled)
        player.setRate(2)
        player.setRate(.infinity)
        XCTAssertTrue(player.isPlaying)
        XCTAssertEqual(player.position, 1)
        XCTAssertEqual(output.spoken, ["きょう。", "きょう。"])
        XCTAssertEqual(output.rates, [0.5, 2])
        XCTAssertEqual(info.nowPlayingInfo?[MPNowPlayingInfoPropertyPlaybackRate] as? Double, 2)
        XCTAssertTrue(saved.isEmpty)
        output.finished?(.completed)
        XCTAssertEqual(output.rates.last, 2)
        XCTAssertEqual(saved, [2])
        player.pause()
        player.setRate(1.25)
        XCTAssertFalse(output.active)
        player.play()
        XCTAssertEqual(output.rates.last, 1.25)
        XCTAssertEqual(player.position, 2)
    }

    func testChapterTimerStopsBeforeNextSpokenChapterAndCheckpointsResume() throws {
        var book = edition
        book.chapters = ["one.xhtml", "plate.xhtml", "two.xhtml"].enumerated().map { index, href in
            BookChapter(href: href, title: href, firstPassage: index == 0 ? 0 : 2)
        }
        book.passages[1].anchor.spineIndex = 9 // Old index, still the same href.
        book.passages[2].anchor.href = "two.xhtml"
        book.passages[2].anchor.spineIndex = 2
        let output = Output()
        var saved: [Int] = []
        let player = PlaybackCoordinator(edition: book, position: 0, output: output,
                                         selectVoice: { "test-voice" }, savePosition: { saved.append($0); return true })
        let beforePlay = player.pauseRevision
        player.play()
        player.setSleep(minutes: 15)
        player.sleepAtChapterEnd()
        output.finished?(.completed)
        XCTAssertTrue(player.isPlaying)
        let final = try XCTUnwrap(output.finished)
        final(.completed)
        final(.completed)
        XCTAssertEqual(output.spoken, ["ひがし。", "きょう。"])
        XCTAssertFalse(output.active)
        XCTAssertNil(player.sleepTimer)
        XCTAssertEqual(player.position, 2)
        XCTAssertEqual(saved, [1, 2])
        XCTAssertEqual(player.pauseRevision, beforePlay + 1)
        player.pause()
        XCTAssertEqual(player.pauseRevision, beforePlay + 1)
        player.sleepAtChapterEnd()
        player.seek(to: player.position)
        XCTAssertNil(player.sleepTimer)
        XCTAssertEqual(saved, [1, 2])
        player.sleepAtChapterEnd()
        player.seek(to: 1)
        XCTAssertNil(player.sleepTimer)
        player.seek(to: 2)
        player.sleepAtChapterEnd()
        player.play()
        output.finished?(.completed)
        XCTAssertFalse(player.isPlaying)
        XCTAssertNil(player.sleepTimer)
        XCTAssertEqual(player.position, 2)
        XCTAssertEqual(output.spoken.last, "おわり。")
    }

    func testTimedSleepReplacementSeekAndDelayedDeadline() throws {
        var instant = ContinuousClock.now
        let output = Output()
        let player = PlaybackCoordinator(edition: edition, position: 0, output: output, now: { instant },
                                         selectVoice: { "test-voice" }, savePosition: { _ in true })
        player.setSleep(minutes: 5)
        player.play()
        player.setSleep(minutes: 15)
        instant = instant.advanced(by: .seconds(300))
        player.seek(to: player.position)
        XCTAssertEqual(player.sleepSecondsRemaining, 600)
        XCTAssertEqual(output.spoken, ["ひがし。"])
        player.seek(to: 1)
        XCTAssertTrue(player.isPlaying)
        XCTAssertEqual(player.sleepSecondsRemaining, 600)
        instant = instant.advanced(by: .milliseconds(599_500))
        XCTAssertEqual(player.sleepSecondsRemaining, 1)
        instant = instant.advanced(by: .milliseconds(500))
        output.finished?(.completed)
        XCTAssertFalse(player.isPlaying)
        XCTAssertEqual(player.position, 1)
        XCTAssertNil(player.sleepTimer)
        player.setSleep(minutes: 5)
        instant = instant.advanced(by: .seconds(301))
        player.play()
        XCTAssertFalse(player.isPlaying)
        XCTAssertNil(player.sleepTimer)
        player.play()
        XCTAssertTrue(player.isPlaying)
        player.setSleep(minutes: Int.max)
        XCTAssertEqual(player.sleepSecondsRemaining, 86_400)
        player.clearSleep()
        XCTAssertTrue(player.isPlaying)
        player.setSleep(minutes: 5)
        player.close()
        XCTAssertNil(player.sleepTimer)
        XCTAssertFalse(output.active)
    }

    func testScheduledTimerStopsActiveUtteranceBeforeCompletion() async throws {
        let realNow = ContinuousClock.now
        var instant = realNow.advanced(by: .seconds(-301))
        let output = Output()
        let player = PlaybackCoordinator(edition: edition, position: 1, output: output, now: { instant },
                                         selectVoice: { "test-voice" }, savePosition: { _ in true })
        player.play()
        let old = try XCTUnwrap(output.finished)
        player.setSleep(minutes: 5)
        instant = realNow
        while player.isPlaying && ContinuousClock.now < realNow.advanced(by: .seconds(2)) {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(output.active)
        XCTAssertFalse(player.isPlaying)
        XCTAssertNil(player.sleepTimer)
        player.play()
        old(.completed)
        XCTAssertTrue(player.isPlaying)
        XCTAssertEqual(player.position, 1)
        player.close()
    }

    func testSystemTransportPrivacyBoundariesAndDismissal() throws {
        let output = Output()
        var saved: [Int] = []
        let player = PlaybackCoordinator(edition: edition, position: 0, output: output,
                                         selectVoice: { "test-voice" }, savePosition: { saved.append($0); return true })
        player.connectSystem(title: "Edited title", privateLockScreen: true)
        defer { player.close() }
        let system = try XCTUnwrap(player.system)
        let remote = MPRemoteCommandCenter.shared()
        let info = MPNowPlayingInfoCenter.default()
        XCTAssertEqual(info.nowPlayingInfo?[MPMediaItemPropertyTitle] as? String, BrandConfig.displayName)
        XCTAssertFalse(remote.previousTrackCommand.isEnabled)
        XCTAssertEqual(system.perform(.previous), .noSuchContent)
        XCTAssertEqual(system.perform(.play), .success)
        XCTAssertEqual(info.nowPlayingInfo?[MPNowPlayingInfoPropertyPlaybackRate] as? Double, 1)
        let first = try XCTUnwrap(output.finished)
        XCTAssertEqual(system.perform(.next), .success)
        first(.completed)
        XCTAssertEqual(player.position, 1)
        XCTAssertTrue(remote.previousTrackCommand.isEnabled)
        output.finished?(.completed)
        XCTAssertFalse(remote.nextTrackCommand.isEnabled)
        XCTAssertEqual(system.perform(.next), .noSuchContent)
        XCTAssertEqual(system.perform(.toggle), .success)
        XCTAssertFalse(output.active)
        XCTAssertEqual(info.nowPlayingInfo?[MPNowPlayingInfoPropertyPlaybackRate] as? Double, 0)
        system.privateLockScreen = false
        XCTAssertEqual(info.nowPlayingInfo?[MPMediaItemPropertyTitle] as? String, "Edited title")
        system.privateLockScreen = true
        XCTAssertEqual(info.nowPlayingInfo?[MPMediaItemPropertyTitle] as? String, BrandConfig.displayName)
        XCTAssertEqual(system.perform(.previous), .success)
        XCTAssertEqual(saved, [1, 2, 1])
        XCTAssertFalse(output.active)
        XCTAssertEqual(system.perform(.toggle), .success)
        let last = try XCTUnwrap(output.finished)
        player.close()
        last(.completed)
        XCTAssertFalse(output.active)
        XCTAssertNil(info.nowPlayingInfo)
        XCTAssertFalse(remote.togglePlayPauseCommand.isEnabled)
        XCTAssertEqual(system.perform(.play), .noActionableNowPlayingItem)
        XCTAssertEqual(player.position, 1)
    }

    func testFailedChapterStopAndRemoteSeekKeepTheLastSavedSentence() throws {
        var book = edition
        book.chapters = [BookChapter(href: "one.xhtml", title: "One", firstPassage: 0),
                         BookChapter(href: "two.xhtml", title: "Two", firstPassage: 2)]
        book.passages[2].anchor.href = "two.xhtml"
        book.passages[2].anchor.spineIndex = 1
        let output = Output()
        var canSave = false
        let player = PlaybackCoordinator(edition: book, position: 1, output: output,
                                         selectVoice: { "fixture" }, savePosition: { _ in canSave })
        player.connectSystem(title: "Book", privateLockScreen: true)
        defer { player.close() }
        let remote = try XCTUnwrap(player.system)
        player.play()
        player.sleepAtChapterEnd()
        let completion = try XCTUnwrap(output.finished)
        completion(.completed)
        XCTAssertNil(player.sleepTimer)
        XCTAssertFalse(player.isPlaying)
        XCTAssertFalse(output.active)
        XCTAssertEqual(player.position, 1)
        XCTAssertNotNil(player.message)
        XCTAssertEqual(output.spoken, ["きょう。"])

        player.play()
        player.sleepAtChapterEnd()
        XCTAssertEqual(remote.perform(.next), .commandFailed)
        XCTAssertEqual(player.sleepTimer, .chapterEnd(2))
        XCTAssertFalse(player.isPlaying)
        XCTAssertEqual(player.position, 1)
        XCTAssertNotNil(player.message)
        canSave = true
        XCTAssertEqual(remote.perform(.next), .success)
        XCTAssertNil(player.sleepTimer)
        XCTAssertEqual(player.position, 2)
        XCTAssertNil(player.message)
        completion(.completed)
        XCTAssertEqual(output.spoken, ["きょう。", "きょう。"])
    }

    func testUnavailableVoiceOrOutputKeepsSelectedPassageForRetry() {
        var voice: String?
        var saved: [Int] = []
        let output = Output()
        let player = PlaybackCoordinator(edition: edition, position: 99, output: output,
                                         selectVoice: { voice }, savePosition: { saved.append($0); return true })
        player.play()
        XCTAssertEqual(player.position, 2)
        XCTAssertTrue(player.message?.contains("ja") == true)
        XCTAssertTrue(player.needsDeviceVoice)
        XCTAssertFalse(player.hasStartedNarration)
        XCTAssertFalse(output.active)
        player.seek(to: 1)
        XCTAssertNil(player.message)
        XCTAssertTrue(player.needsDeviceVoice)
        player.seek(to: 2)
        voice = "test-voice"
        player.didApplyVoice(preferenceChanged: false)
        XCTAssertFalse(player.needsDeviceVoice)
        XCTAssertFalse(player.isPlaying)
        output.failActivation = true
        player.play()
        XCTAssertTrue(player.message?.contains("Audio output") == true)
        XCTAssertFalse(player.needsDeviceVoice)
        XCTAssertFalse(player.hasStartedNarration)
        output.failActivation = false
        output.rejectSpeech = true
        player.play()
        XCTAssertFalse(player.isPlaying)
        XCTAssertFalse(player.hasStartedNarration)
        output.rejectSpeech = false
        player.play()
        XCTAssertTrue(player.hasStartedNarration)
        output.finished?(.cancelled)
        XCTAssertTrue(player.hasStartedNarration)
        XCTAssertFalse(player.isPlaying)
        XCTAssertFalse(output.active)
        player.play()
        XCTAssertEqual(output.spoken, ["おわり。", "おわり。"])
        XCTAssertTrue(player.isPlaying)
        XCTAssertEqual(saved, [1, 2])
    }
}
