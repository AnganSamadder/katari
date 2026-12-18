import MediaPlayer
import XCTest
@testable import LightNovelApp

@MainActor
final class PlaybackTests: XCTestCase {
    final class Output: PlaybackOutput {
        var active = false {
            didSet {
                if oldValue != active { sessionChanges.append(active) }
            }
        }
        private(set) var sessionChanges: [Bool] = []
        var failActivation = false
        var rejectSpeech = false
        var rejectClip = false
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
            if rejectClip { finished(false); return }
            clipTime = seconds
            clipStarts.append(seconds)
            clipRates.append(rate)
            clipProgress = progress
            clipFinished = finished
        }
        var speechStarted: (@MainActor @Sendable () -> Void)?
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
        func speak(_ text: String, voiceID: String, rate: Double, started: (@MainActor @Sendable () -> Void)?,
                   finished: @escaping @MainActor @Sendable (PlaybackResult) -> Void) {
            XCTAssertTrue(active)
            if rejectSpeech { finished(.unavailable); return }
            speechStarted = started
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

    private func listeningBook(_ documents: [(String, [String])]) -> Edition {
        var book = Edition(id: "book", title: "Moon River, Volume 1", author: "", language: "en",
                           chapters: [], passages: [], artwork: [])
        for (index, document) in documents.enumerated() {
            let href = "Text/ch-\(index).xhtml"
            book.chapters.append(BookChapter(href: href, title: document.0, firstPassage: book.passages.count))
            for line in document.1 {
                let anchor = BookAnchor(editionID: book.id, href: href, spineIndex: index,
                                        selector: "#p\(book.passages.count)", offset: 0, length: line.utf16.count, quote: line)
                book.passages.append(Passage(anchor: anchor, spokenText: line))
            }
        }
        return book
    }

    func testListeningChaptersGroupSplitDocumentsInAnExistingImport() throws {
        let original = listeningBook([
            ("Welcome", ["Begin Reading"]), ("Prologue: Nightfall", ["The sky darkened."]),
            ("Chapter 1: Outbound", ["The ferry left."]), ("4", ["A breeze rose."]),
            ("5", ["A cloud passed."]), ("8", ["The bell rang."]), ("Map", []),
            ("Chapter 2: Return", ["The tide turned."]), ("6", ["It was late."]),
            ("Moon River, Volume 1", ["The ferry docked."]), ("MOON RIVER VOLUME 1", ["The moon set."])
        ])
        let book = try JSONDecoder().decode(Edition.self, from: JSONEncoder().encode(original))
        let chapters = book.listeningChapters
        XCTAssertEqual(chapters.map(\.title), ["Prologue", "Chapter 1: Outbound", "Chapter 2: Return"])
        XCTAssertEqual(chapters.map(\.start), [1, 2, 6])
        XCTAssertNil(chapters.current(at: 0))
        XCTAssertEqual(chapters.current(at: 5)?.start, 2)
        XCTAssertEqual(chapters.current(at: 6)?.start, 6)
        XCTAssertEqual(chapters.current(at: 9)?.start, 6)
        XCTAssertEqual(book.spokenRange(containing: 5), 5..<6)
        XCTAssertEqual(book.chapterTitle(at: 5), "8")
        XCTAssertEqual(book, original)
    }

    func testListeningChaptersRecoverOnlyLeadingHeadingsWithinTheSameDocument() {
        var book = listeningBook([
            ("Copyright", ["© 2026"]), ("Welcome", ["Begin Reading", "PROLOGUE: At dusk", "Night fell."]),
            ("Section 3", ["CHAPTER 1: Departure", "The ferry left."]),
            ("4", ["Chapter 5 was my favorite.", "CHAPTER 5: A story inside the story"]),
            ("Moon River, Volume 1", ["Moon River, Volume 1", "Chapter 2: Return", "The ferry docked."]),
            ("Section 6", ["The next morning."]), ("Afterword", ["Thank you."])
        ])
        book.storyStart = 2
        XCTAssertEqual(book.listeningChapters.map(\.title), ["Prologue", "CHAPTER 1: Departure", "Chapter 2: Return", "Afterword"])
        XCTAssertEqual(book.listeningChapters.map(\.start), [2, 4, 9, 12])
        XCTAssertNil(book.listeningChapters.current(at: 1))
        XCTAssertEqual(book.listeningChapters.current(at: 8)?.start, 4)
    }

    func testListeningChaptersKeepNumericAndTranslatedBooks() {
        for names in [["Welcome"], ["Welcome", "Chapter 1"], ["Prologue", "1", "2", "3"],
                      ["4", "5", "8"], ["Chapter 1", "2", "Chapter 3"], ["-1", "Chapter 1", "Chapter 2"],
                      ["序章", "第1章　出発", "第2章　帰還"], ["Prólogo: Noche", "Capítulo 1: Ida", "Capítulo 2: Vuelta"],
                      ["Prologue to a Journey", "Welcome", "Afterword"]] {
            let book = listeningBook(names.map { ($0, ["The boat returned."]) })
            XCTAssertEqual(book.listeningChapters.map(\.title), names)
        }
    }

    func testListeningChaptersRecognizePublisherMenuAndRepeatedShortTitle() {
        var book = listeningBook([
            ("Welcome", ["Begin Reading", "Insert", "Table of Contents", "Newsletter", "Copyright Page", "A notice."]),
            ("Illustrations", []), ("Prologue: Before dawn", ["A light appeared."]),
            ("Chapter 1: Departure", ["Welcome caught the first boat."]),
            ("Moon River", ["The sun rose."]), ("Moon River", ["A horn sounded."]),
            ("Moon River Crossing", ["She waved."]), ("Chapter 2: Arrival", ["The ferry docked."])
        ])
        book.title = "Moon River –The Last Crossing–, Vol. 1"
        book.storyStart = 5 // A stale index points inside the publisher's notice.
        XCTAssertEqual(book.listeningChapters.map(\.title), ["Prologue", "Chapter 1: Departure", "Moon River Crossing", "Chapter 2: Arrival"])
        XCTAssertEqual(book.listeningChapters.map(\.start), [6, 7, 10, 11])
    }

    func testEmbeddedPunctuationDoesNotSplitTheRunningSeriesTitle() {
        var book = listeningBook([
            ("Chapter 1: Departure", ["All aboard."]), ("Moon:River", ["The ferry left."]),
            ("Moon:River", ["Chapter 2: Crossing", "They watched the sky."]),
            ("Moon:River Crossing", ["She had made it."])
        ])
        book.title = "Moon:River -The Last Crossing-, Vol. 1"
        XCTAssertEqual(book.listeningChapters.map(\.title), ["Chapter 1: Departure", "Chapter 2: Crossing", "Moon:River Crossing"])
        XCTAssertEqual(book.listeningChapters.map(\.start), [0, 2, 4])
    }

    func testChapterNumberRecoveryIsLocalToEachRun() {
        var published = listeningBook(["Chapter 1", "4", "2", "Chapter 3"].map { ($0, ["A ferry."]) })
        published.contentsStarts = [0, 2, 3]
        XCTAssertEqual(published.listeningChapters.map(\.start), [0, 2, 3])
        XCTAssertEqual(published.audiobookRange(containing: 1), 0..<2)
        XCTAssertEqual(published.audiobookRange(containing: 2), 2..<3)
        let mixed = listeningBook(["Chapter 1", "2", "Chapter 3", "8", "Chapter 4"].map { ($0, ["They sailed."]) })
        XCTAssertEqual(mixed.listeningChapters.map(\.title), ["Chapter 1", "2", "Chapter 3", "Chapter 4"])
        let numbered = listeningBook(["Prologue: Night", "1", "Moon River", "Moon River", "2"].map { ($0, ["A ferry."]) })
        XCTAssertEqual(numbered.listeningChapters.map(\.title), ["Prologue", "1", "2"])
        let fragments = listeningBook(["Chapter 1", "Section 2", "8", "Section 4", "Chapter 2"].map { ($0, ["Dawn."]) })
        XCTAssertEqual(fragments.listeningChapters.map(\.title), ["Chapter 1", "Chapter 2"])
        let onlyTitle = listeningBook([("Moon River, Volume 1", ["A ferry."])])
        XCTAssertEqual(onlyTitle.listeningChapters.map(\.start), [0])
    }

    func testListeningChaptersIgnoreRepeatedSeriesLabelsWithoutPunctuation() {
        for (title, series) in [("Moon River Volume 1", "Moon River"), ("月の川 第１巻", "月の川")] {
            var book = listeningBook([
                ("Chapter 1", ["Night fell."]), (series, ["First half."]),
                (series, ["Second half."]), ("Chapter 2", ["The sun rose."])
            ])
            book.title = title
            XCTAssertEqual(book.listeningChapters.map(\.start), [0, 3])
            book.title = "The ferry"
            var metadata = BookInformation()
            metadata.series = series
            book.information = metadata
            XCTAssertEqual(book.listeningChapters.map(\.start), [0, 3])
            book.chapters[2].title = "Afterword"
            XCTAssertEqual(book.listeningChapters.map(\.start), [0, 1, 2, 3])
        }
    }

    func testListeningChaptersPreserveJapaneseHeadingsAcrossSpineBreaks() {
        var book = listeningBook([
            ("序章", ["夜が明けた。"]), ("第１章　出発", ["朝が来た。"]),
            ("４", ["乗船した。"]), ("5", ["船は進んだ。"]), ("8", ["港が見えた。"]),
            ("第二章　帰還", []), ("月の川", ["着いた。"]), ("月の川", ["第3章を思い出す。"]),
            ("Section 9", ["第３章　切符", "終点だった。"]), ("第４章", [])
        ])
        book.title = "月の川 第1巻"
        XCTAssertEqual(book.listeningChapters.map(\.title), ["序章", "第１章　出発", "第二章　帰還", "第３章　切符"])
        XCTAssertEqual(book.listeningChapters.map(\.start), [0, 1, 5, 7])
        let numbered = listeningBook(["第１章", "２", "第三章"].map { ($0, ["夜が明けた。"]) })
        XCTAssertEqual(numbered.listeningChapters.map(\.title), ["第１章", "２", "第三章"])
    }

    func testListeningChaptersCarryAHeadingAcrossUnspokenPlatesButNotNamedSections() {
        let book = listeningBook([("Chapter 1", ["First."]), ("Chapter 2: At sea", []),
                                  ("Section 3", []), ("4", []), ("Moon River, Volume 1", ["Second."]),
                                  ("Chapter 3: The mainland", []), ("Map", []), ("Section 8", []),
                                  ("Moon River, Volume 1", ["Still at sea."]), ("Chapter 3", []),
                                  ("Full sail", ["Third."]), ("Chapter 4", [])])
        XCTAssertEqual(book.listeningChapters.map(\.title), ["Chapter 1", "Chapter 2: At sea", "Full sail"])
        XCTAssertEqual(book.listeningChapters.map(\.start), [0, 1, 3])
        XCTAssertEqual(book.passages[1].anchor.spineIndex, 4)
        let player = PlaybackCoordinator(edition: book, position: 0, output: Output(),
                                         selectVoice: { "test-voice" }, savePosition: { _ in true })
        player.play()
        player.sleepAtChapterEnd()
        XCTAssertEqual(player.sleepTimer, .chapterEnd(1))
    }

    func testSleepAtChapterEndContinuesThroughSplitDocuments() {
        let book = listeningBook([("Chapter 1: Departure", ["First."]), ("4", ["Second."]),
                                  ("Moon River, Volume 1", ["Third."]), ("Chapter 2: Return", ["Fourth."])])
        let output = Output()
        let player = PlaybackCoordinator(edition: book, position: 0, output: output,
                                         selectVoice: { "test-voice" }, savePosition: { _ in true })
        player.play()
        player.sleepAtChapterEnd()
        XCTAssertEqual(player.sleepTimer, .chapterEnd(3))
        for _ in 0..<3 { output.finished?(.completed) }
        XCTAssertEqual(output.spoken, ["First.", "Second.", "Third."])
        XCTAssertEqual(player.position, 3)
        XCTAssertFalse(player.isPlaying)
        XCTAssertNil(player.sleepTimer)
    }

    func testAutomaticOpeningSkipRespectsExplicitSelectionsAndPersistsTheFirstStoryLine() {
        var book = edition
        book.storyStart = 2
        var saves: [Int] = []
        func player(_ output: Output) -> PlaybackCoordinator {
            PlaybackCoordinator(edition: book, position: 0, output: output,
                                selectVoice: { "v" }, savePosition: { saves.append($0); return true })
        }
        let output = Output()
        let automatic = player(output)
        automatic.play(skipOpening: true)
        XCTAssertEqual(saves, [2])
        XCTAssertEqual(output.spoken, ["おわり。"])
        XCTAssertTrue(automatic.seek(to: 1))
        automatic.pause()
        automatic.play(skipOpening: true)
        XCTAssertEqual(output.spoken.last, "きょう。")
        let playback = player(Output())
        XCTAssertTrue(playback.seek(to: 0))
        playback.play(skipOpening: true)
        XCTAssertEqual(playback.position, 0)
        let selected = player(Output())
        selected.play(skipOpening: false)
        XCTAssertEqual(selected.position, 0)

        let resumed = PlaybackCoordinator(edition: book, position: 1, output: Output(),
                                          selectVoice: { "v" }, savePosition: { _ in true })
        resumed.play(skipOpening: true)
        XCTAssertEqual(resumed.position, 2) // A saved copyright passage from an older app version.
    }

    func testBlockedPlaybackDoesNotSilentlyMoveOutOfFrontMatter() {
        var book = edition
        book.storyStart = 2
        for availability in ["voice", "session", "save"] {
            let output = Output()
            output.failActivation = availability == "session"
            let player = PlaybackCoordinator(edition: book, position: 0, output: output,
                                             selectVoice: { availability == "voice" ? nil : "v" },
                                             savePosition: { _ in availability != "save" })
            player.play(skipOpening: true)
            XCTAssertFalse(player.isPlaying)
            XCTAssertFalse(output.active)
            XCTAssertTrue(output.spoken.isEmpty)
            XCTAssertNotNil(player.message)
            XCTAssertEqual(player.position, 0)
        }
    }

    func testStartFromBeginningReplacesActiveSpeechAndHonorsOpeningPreference() throws {
        var book = edition
        book.storyStart = 1
        let output = Output()
        var saves: [Int] = []
        let player = PlaybackCoordinator(edition: book, position: 2, output: output, selectVoice: { "device" }) {
            saves.append($0)
            return true
        }
        player.play()
        let old = try XCTUnwrap(output.finished)
        player.sleepAtChapterEnd()
        player.playFromBeginning(skipOpening: true)
        XCTAssertTrue(saves.isEmpty)
        output.speechStarted?()
        XCTAssertEqual(player.position, 1)
        XCTAssertNil(player.sleepTimer)
        XCTAssertTrue(player.isPlaying)
        old(.completed)
        XCTAssertEqual(player.position, 1)
        let revision = player.seekRevision
        player.playFromBeginning(skipOpening: true)
        output.speechStarted?()
        XCTAssertGreaterThan(player.seekRevision, revision)
        XCTAssertEqual(output.spoken.suffix(2), ["きょう。", "きょう。"])
        player.pause()
        player.playFromBeginning(skipOpening: false)
        output.speechStarted?()
        XCTAssertEqual(output.spoken.last, "ひがし。")
        XCTAssertEqual(saves, [1, 0])
        XCTAssertTrue(player.isPlaying)
    }

    func testInterruptedRestartBeforeSpeechStartsCannotReplaceTheSavedPassage() throws {
        for reason in ["interrupt", "cancel", "pause", "redirect"] {
            let output = Output()
            var saves: [Int] = []
            let player = PlaybackCoordinator(edition: edition, position: 2, output: output,
                                             selectVoice: { "device" }, savePosition: { saves.append($0); return true })
            player.playFromBeginning(skipOpening: false)
            let stale = try XCTUnwrap(output.speechStarted)
            XCTAssertTrue(saves.isEmpty)
            switch reason {
            case "interrupt": player.interrupt()
            case "cancel": output.finished?(.cancelled)
            case "redirect": XCTAssertTrue(player.seek(to: 1))
            default: player.pause()
            }
            stale()
            XCTAssertEqual(saves, reason == "redirect" ? [1] : [], reason)
            XCTAssertEqual(player.position, reason == "redirect" ? 1 : 2, reason)
            XCTAssertEqual(player.isPlaying, reason == "redirect", reason)
        }
    }

    func testSpeedAndVoiceChangesDuringRestartWaitForTheReplacementSpeech() throws {
        var book = gallery
        book.storyStart = 1
        let output = Output()
        var voice = "first"
        var saves: [Int] = []
        let player = PlaybackCoordinator(edition: book, position: 2, output: output,
                                         selectVoice: { voice }, savePosition: { saves.append($0); return true })
        player.playFromBeginning(skipOpening: true)
        let slow = try XCTUnwrap(output.speechStarted)
        player.setRate(2)
        let fast = try XCTUnwrap(output.speechStarted)
        voice = "second"
        player.didApplyVoice(preferenceChanged: true)
        slow()
        fast()
        XCTAssertTrue(saves.isEmpty)
        XCTAssertEqual(player.position, 1)
        XCTAssertEqual(output.spoken, Array(repeating: book.passages[1].spokenText, count: 3))
        XCTAssertEqual(output.rates, [1, 2, 2])
        XCTAssertEqual(output.voices, ["first", "first", "second"])
        output.speechStarted?()
        XCTAssertEqual(saves, [1])
    }

    func testPreviewBeforeRestartSpeechBeginsKeepsTheRequestedLine() throws {
        var book = edition
        book.storyStart = 1
        let output = Output()
        var saves: [Int] = []
        let player = PlaybackCoordinator(edition: book, position: 2, output: output,
                                         selectVoice: { "voice" }, savePosition: { saves.append($0); return true })
        player.playFromBeginning(skipOpening: true)
        let stale = try XCTUnwrap(output.speechStarted)
        player.previewVoice("preview")
        player.previewVoice("another")
        output.finished?(.completed)
        stale()
        XCTAssertTrue(saves.isEmpty)
        XCTAssertEqual(player.position, 1)
        XCTAssertEqual(output.spoken.last, book.passages[1].spokenText)
        output.speechStarted?()
        XCTAssertEqual(saves, [1])
    }

    func testBlockedRestartPreservesTheSavedPassage() {
        for unavailable in ["voice", "session", "rejection", "save"] {
            let output = Output()
            output.failActivation = unavailable == "session"
            output.rejectSpeech = unavailable == "rejection"
            var saved = 2
            let player = PlaybackCoordinator(edition: edition, position: saved, output: output,
                                             selectVoice: { unavailable == "voice" ? nil : "device" }) { index in
                guard unavailable != "save" else { return false }
                saved = index
                return true
            }
            player.sleepAtChapterEnd()
            let sleep = player.sleepTimer
            player.playFromBeginning(skipOpening: true)
            if unavailable == "save" { output.speechStarted?() }
            XCTAssertEqual(player.position, 2, unavailable)
            XCTAssertEqual(saved, 2, unavailable)
            XCTAssertEqual(player.sleepTimer, sleep)
            XCTAssertFalse(player.isPlaying)
            XCTAssertFalse(output.active)
            XCTAssertNotNil(player.message)
        }
    }

    private var gallery: Edition {
        var book = edition
        book.coverResource = "jacket"
        book.artwork = ["moon", "boat"].map {
            ArtOccurrence(id: $0, editionID: book.id, reachedAt: nil, resourcePath: $0, alt: "", narrative: false, listeningAt: 0)
        }
        return book
    }

    func testPicturesFollowMeasuredSpeechAndIgnorePreparationStaleStartsAndPause() throws {
        let output = Output()
        var clock = ContinuousClock.now
        let player = PlaybackCoordinator(edition: gallery, position: 0, output: output, now: { clock },
                                         selectVoice: { "voice" }, savePosition: { _ in true })
        var show = ListeningSequence(edition: gallery)
        func sample() -> String? {
            player.synchronize(&show, timing: .init(minimum: 10), skipOpening: true)
            return show.current?.resource
        }
        player.play()
        let staleStart = try XCTUnwrap(output.speechStarted)
        let staleFinish = try XCTUnwrap(output.finished)
        clock += .seconds(20)
        XCTAssertEqual(sample(), "jacket")
        XCTAssertNil(show.nextChange)
        staleStart()
        clock += .seconds(8)
        XCTAssertEqual(sample(), "jacket")
        XCTAssertEqual(show.nextChange, clock + .seconds(2))
        staleFinish(.completed)
        clock += .seconds(15)
        staleStart()
        staleFinish(.completed)
        XCTAssertEqual(player.position, 1)
        XCTAssertEqual(sample(), "jacket")
        XCTAssertNil(show.nextChange)
        output.speechStarted?()
        clock += .seconds(3)
        XCTAssertEqual(sample(), "moon")
        player.pause()
        clock += .seconds(30)
        XCTAssertEqual(sample(), "moon")
        XCTAssertNil(show.nextChange)
        XCTAssertTrue(player.seek(to: 1, restartCurrent: true))
        XCTAssertEqual(sample(), "jacket")
        player.play()
        output.speechStarted?()
        clock += .seconds(13)
        output.finished?(.completed)
        XCTAssertEqual(sample(), "boat")
        player.pause()
        for (index, picture) in [(1, "jacket"), (2, "boat"), (0, "jacket"), (2, "boat")] {
            XCTAssertTrue(player.seek(to: index, restartCurrent: true))
            XCTAssertEqual(sample(), picture)
        }
        player.setRate(2)
        XCTAssertEqual(sample(), "jacket", "Do not apply slower voice measurements to a new speed")
    }

    func testUnheardPassagesUseLocalSpokenTextAndRateWithoutSpeakingOrSaving() {
        for phrase in ["on the water ", "水辺に降りる"] {
            var book = gallery
            book.passages[0].spokenText = String(repeating: phrase, count: 14)
            let output = Output()
            let player = PlaybackCoordinator(edition: book, position: 1, output: output,
                                             selectVoice: { "device" }, savePosition: { _ in XCTFail(); return false })
            var show = ListeningSequence(edition: book)
            player.synchronize(&show, timing: .init(minimum: 10), skipOpening: true)
            XCTAssertEqual(show.current?.resource, "moon", phrase)
            player.setRate(2)
            player.synchronize(&show, timing: .init(minimum: 10), skipOpening: true)
            XCTAssertEqual(show.current?.resource, "jacket", phrase)
            XCTAssertTrue(output.spoken.isEmpty)
        }
    }

    func testOnlyCompletedPassagesAdjustTheTimelineAndFinalPicturesDrainAtBookEnd() {
        var clock = ContinuousClock.now
        var book = gallery
        book.artwork[1].listeningAt = book.passages.count
        let output = Output()
        let player = PlaybackCoordinator(edition: book, position: 0, output: output, now: { clock },
                                         selectVoice: { "v" }, savePosition: { _ in true })
        var show = ListeningSequence(edition: book)
        func sample() -> String? {
            player.synchronize(&show, timing: .init(minimum: 10, maximum: 10), skipOpening: true)
            return show.current?.resource
        }
        player.play()
        output.speechStarted?()
        clock += .seconds(14)
        output.finished?(.cancelled)
        player.previewVoice("v")
        output.speechStarted?()
        clock += .seconds(30)
        output.finished?(.completed)
        XCTAssertTrue(player.seek(to: 2))
        XCTAssertEqual(sample(), "jacket")
        player.play()
        output.speechStarted?()
        clock += .seconds(2)
        output.finished?(.completed)
        XCTAssertTrue(player.reachedBookEnd)
        XCTAssertEqual(sample(), "jacket")
        clock += .seconds(10)
        XCTAssertEqual(sample(), "moon")
        player.previewVoice("v")
        clock += .seconds(60)
        XCTAssertEqual(sample(), "moon")
        output.finished?(.completed)
        XCTAssertEqual(sample(), "moon")
        output.rejectSpeech = true
        player.playFromBeginning()
        XCTAssertTrue(player.reachedBookEnd)
        XCTAssertEqual(sample(), "moon")
        clock += .seconds(10)
        XCTAssertEqual(sample(), "boat")
        clock += .seconds(10)
        XCTAssertNil(sample())
        XCTAssertNil(show.nextChange)
        XCTAssertTrue(player.seek(to: 0))
        XCTAssertEqual(sample(), "jacket")
    }

    func testFailedReadFromBeginningKeepsTheEndingIllustrationAndExpiry() {
        var clock = ContinuousClock.now
        let output = Output()
        let player = PlaybackCoordinator(edition: gallery, position: 2, output: output, now: { clock },
                                         selectVoice: { "voice" }, savePosition: { _ in false })
        var show = ListeningSequence(edition: gallery)
        player.play()
        output.speechStarted?()
        clock += .seconds(1)
        output.finished?(.completed)
        clock += .seconds(11)
        player.synchronize(&show, timing: .init(minimum: 10), skipOpening: true)
        XCTAssertEqual(show.current?.resource, "moon")
        let next = show.nextChange
        XCTAssertNotNil(next)
        XCTAssertFalse(player.seek(to: 0, restartCurrent: true))
        XCTAssertTrue(player.reachedBookEnd)
        player.synchronize(&show, timing: .init(minimum: 10), skipOpening: true)
        XCTAssertEqual(show.current?.resource, "moon")
        XCTAssertEqual(show.nextChange, next)
    }

    func testLeavingCreditsBeforeSpeechStartsDoesNotAddTimeToTheStory() {
        var book = gallery
        book.storyStart = 1
        book.passages[0].spokenText = String(repeating: "untold ", count: 50)
        let output = Output()
        let player = PlaybackCoordinator(edition: book, position: 1, output: output,
                                         selectVoice: { "voice" }, savePosition: { _ in true })
        player.play(skipOpening: true)
        output.speechStarted?()
        XCTAssertTrue(player.seek(to: 0))
        let cancelled = output.speechStarted
        XCTAssertTrue(player.seek(to: 1))
        cancelled?()
        output.speechStarted?()
        var show = ListeningSequence(edition: book)
        player.synchronize(&show, timing: .init(minimum: 10), skipOpening: true)
        XCTAssertEqual(show.current?.resource, "jacket")
    }

    func testDeliberatelySpokenCreditsDoNotResetTheGalleryWhenTheStoryStarts() {
        var book = gallery
        book.storyStart = 1
        let output = Output()
        var clock = ContinuousClock.now
        let player = PlaybackCoordinator(edition: book, position: 0, output: output, now: { clock },
                                         selectVoice: { "voice" }, savePosition: { _ in true })
        XCTAssertTrue(player.seek(to: 0))
        player.play(skipOpening: true)
        output.speechStarted?()
        clock += .seconds(15)
        output.finished?(.completed)
        // The listener was on the Shelf. Even a freshly opened player must
        // remember that the credits actually played.
        var show = ListeningSequence(edition: book)
        player.synchronize(&show, timing: .init(minimum: 10), skipOpening: true)
        XCTAssertEqual(player.position, 1)
        XCTAssertEqual(show.current?.resource, "moon")
        XCTAssertTrue(player.seek(to: 1, restartCurrent: true))
        player.synchronize(&show, timing: .init(minimum: 10), skipOpening: true)
        XCTAssertEqual(show.current?.resource, "moon")
        player.playFromBeginning(skipOpening: true)
        output.speechStarted?()
        player.synchronize(&show, timing: .init(minimum: 10), skipOpening: true)
        XCTAssertEqual(show.current?.resource, "jacket")
    }

    func testOnlyNaturalCompletionReleasesFinalPlates() {
        let output = Output()
        let player = PlaybackCoordinator(edition: edition, position: 2, output: output,
                                         selectVoice: { "v" }, savePosition: { _ in true })
        player.play()
        player.pause()
        XCTAssertFalse(player.reachedBookEnd)
        player.play()
        output.finished?(.unavailable)
        XCTAssertFalse(player.reachedBookEnd)
        player.play()
        output.finished?(.completed)
        XCTAssertTrue(player.reachedBookEnd)
        XCTAssertFalse(player.isPlaying)
        XCTAssertTrue(player.seek(to: 0))
        XCTAssertFalse(player.reachedBookEnd)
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

    func testAudiobookRestartSavesOnlyAfterTheRequestedPartStartsAtTheNewRate() async throws {
        var book = gallery
        book.storyStart = 1
        let chapter = try PremiumGeneratedChapter(editionID: book.id, files: [recordedClip(0...1, starts: [0, 4])])
        let output = Output()
        var saved: [Int] = []
        var requested: [Int] = []
        let player = PlaybackCoordinator(edition: book, position: 2, output: output,
                                         selectVoice: { "device" }, savePosition: { saved.append($0); return true })
        defer { player.close() }
        player.restoreAudiobook { passage in
            requested.append(passage)
            return chapter
        }
        player.playFromBeginning(skipOpening: true)
        XCTAssertTrue(player.isLoadingAudiobook)
        player.setRate(1.5)
        XCTAssertTrue(saved.isEmpty)
        await waitForAudio(player)
        XCTAssertEqual(requested, [1])
        XCTAssertEqual(output.sessionChanges, [true])
        XCTAssertEqual(output.clipRates, [1.5])
        XCTAssertEqual(output.clipStarts, [4])
        XCTAssertEqual(saved, [1])
        player.pause()
        XCTAssertEqual(player.position, 1)
        XCTAssertTrue(player.isUsingAudiobook)
    }

    func testFailedAudiobookRestartRestoresThePreviousPartAndOffset() async throws {
        let first = try PremiumGeneratedChapter(editionID: gallery.id, files: [recordedClip(0...0, starts: [0])])
        let last = try PremiumGeneratedChapter(editionID: gallery.id, files: [recordedClip(2...2, starts: [0])])
        for failure in ["missing", "rejected", "save", "cancelled"] {
            let output = Output()
            var saves: [Int] = []
            let player = PlaybackCoordinator(edition: gallery, position: 2, output: output, selectVoice: { "device" }) {
                saves.append($0)
                return failure != "save"
            }
            defer { player.close() }
            player.useAudiobook { passage in
                if passage == 2 { return last }
                return failure == "missing" ? nil : first
            }
            await waitForAudio(player)
            output.clipTime = 3.5
            output.rejectClip = failure == "rejected"
            player.playFromBeginning(skipOpening: false)
            if failure == "cancelled" { player.pause() }
            await waitForAudio(player)
            XCTAssertFalse(player.isPlaying, failure)
            XCTAssertFalse(output.active, failure)
            XCTAssertEqual(saves, failure == "save" ? [0] : [], failure)
            XCTAssertEqual(player.position, 2, failure)
            XCTAssertTrue(player.premiumChapter === last, failure)
            XCTAssertEqual(player.clipOffset, 3.5, failure)
            XCTAssertTrue(player.isUsingAudiobook, failure)
            output.rejectClip = false
            player.play()
            XCTAssertEqual(output.clipStarts.last, 3.5, failure)
            XCTAssertTrue(output.spoken.isEmpty, failure)
        }
    }

    func testSwitchingToDeviceSpeechDuringAudiobookRestartWaitsForSpeech() async throws {
        var book = gallery
        book.storyStart = 1
        let output = Output()
        var saves: [Int] = []
        let player = PlaybackCoordinator(edition: book, position: 2, output: output,
                                         selectVoice: { "device" }, savePosition: { saves.append($0); return true })
        defer { player.close() }
        let (loading, release) = AsyncStream<Void>.makeStream()
        let started = expectation(description: "Loading restart audio")
        let cancelled = expectation(description: "Cancelled old recording")
        player.restoreAudiobook { _ in
            started.fulfill()
            for await _ in loading {}
            XCTAssertTrue(Task.isCancelled)
            cancelled.fulfill()
            return nil
        }
        player.playFromBeginning(skipOpening: true)
        await fulfillment(of: [started], timeout: 2)
        player.useDeviceNarration()
        release.finish()
        await fulfillment(of: [cancelled], timeout: 2)
        XCTAssertFalse(player.isUsingAudiobook)
        XCTAssertEqual(output.spoken, [book.passages[1].spokenText])
        XCTAssertTrue(saves.isEmpty)
        output.speechStarted?()
        XCTAssertEqual(saves, [1])
        XCTAssertNil(player.message)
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
        let staleIntent = player.beginChapterRequest()
        player.useAudiobook { _ in chapter }
        XCTAssertFalse(player.playPremiumChapter(chapter, ifCurrent: staleIntent))
        XCTAssertTrue(player.isUsingAudiobook)
        XCTAssertTrue(player.playPremiumChapter(chapter, ifCurrent: player.beginChapterRequest()))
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
        let switching = Output()
        var restartSaves: [Int] = []
        let restarting = PlaybackCoordinator(edition: book, position: 1, output: switching,
                                             selectVoice: { "device" }, savePosition: { restartSaves.append($0); return true })
        restarting.playFromBeginning(skipOpening: false)
        let oldStart = try XCTUnwrap(switching.speechStarted)
        XCTAssertTrue(restarting.playPremiumChapter(chapter, ifCurrent: restarting.beginChapterRequest()))
        oldStart()
        XCTAssertEqual(restarting.position, 0)
        XCTAssertEqual(restartSaves, [0])
        restarting.pause()
        for playing in [false, true] {
            let sink = Output()
            let pending = PlaybackCoordinator(edition: book, position: 0, output: sink,
                                              selectVoice: { "device" }, savePosition: { _ in true })
            if playing { pending.play() }
            pending.previewCachedSample(sample)
            let delayed = try XCTUnwrap(sink.sampleFinished)
            let intent = pending.beginChapterRequest()
            delayed(.completed)
            XCTAssertTrue(pending.playPremiumChapter(chapter, ifCurrent: intent))
            pending.pause()
        }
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
        XCTAssertTrue(player.playPremiumChapter(chapter, ifCurrent: player.playbackIntent))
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
        XCTAssertTrue(player.playPremiumChapter(chapter, ifCurrent: player.playbackIntent))
        XCTAssertEqual(center.nowPlayingInfo?[MPMediaItemPropertyPlaybackDuration] as? Double, clip.duration)
        let staleProgress = try XCTUnwrap(output.clipProgress)
        let staleEnd = try XCTUnwrap(output.clipFinished)
        output.clipTime = 1.5
        staleProgress(1.5)
        XCTAssertEqual(player.clipOffset, 1.5)
        let mid = clip.timings[1].start + 0.5
        let pendingIntent = player.playbackIntent
        player.seekClip(to: mid, in: clip.url)
        XCTAssertNotEqual(player.playbackIntent, pendingIntent)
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
        XCTAssertFalse(player.playPremiumChapter(chapter, ifCurrent: player.playbackIntent))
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
        output.failActivation = false
        output.rejectClip = true
        player.playFromBeginning()
        XCTAssertFalse(player.isPlaying)
        XCTAssertEqual(player.position, 1)
        XCTAssertEqual(saves.last, 1)
        XCTAssertEqual(player.message, "Couldn’t restart chapter audio. Your saved place was kept.")
        output.rejectClip = false
        player.play()
        XCTAssertEqual(output.clipStarts.last, clip.timings[1].start)
        XCTAssertTrue(player.isPlaying)
        XCTAssertTrue(player.playPremiumChapter(chapter, ifCurrent: player.playbackIntent))
        player.playFromBeginning()
        XCTAssertEqual(player.position, 0)
        XCTAssertEqual(output.clipStarts.last, clip.timings[0].start)
        XCTAssertTrue(player.isPlaying)
        player.didApplyVoice(preferenceChanged: true)
        XCTAssertNil(player.currentClip)
        XCTAssertNil(center.nowPlayingInfo?[MPNowPlayingInfoPropertyElapsedPlaybackTime])
        XCTAssertNil(center.nowPlayingInfo?[MPMediaItemPropertyPlaybackDuration])
    }

    func testChapterSleepStopsAtARecoveredHeadingInsideRecordedAudio() async throws {
        let book = listeningBook([
            ("Chapter 1", ["They set out."]),
            ("Moon River, Volume 1", ["Moon River, Volume 1", "Chapter 2: Return", "They returned."]),
            ("Chapter 3", ["At dawn."])
        ])
        XCTAssertEqual(book.listeningChapters.map(\.start), [0, 2, 4])
        let quote = try await PremiumChapterQuote.estimate(edition: book, position: 1, voice: "V", model: .flash)
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let chapter = try await PremiumGeneratedChapter.generate(approved: quote, edition: book,
            ledger: root.appending(path: "ledger"), workspace: .init(temporaryRoot: root), checkAuthorization: {}) { chunk in
            Task { try await PremiumTestNarration.response(for: chunk) }
        }
        let clip = try XCTUnwrap(chapter.clips.first)
        let heading = try XCTUnwrap(clip.timings.first { $0.passage == 2 })
        let later = try XCTUnwrap(clip.timings.first { $0.passage == 3 })
        for progressArrives in [true, false] {
            let output = Output()
            let player = PlaybackCoordinator(edition: book, position: 1, output: output, selectVoice: { "device" }, savePosition: { _ in true })
            XCTAssertTrue(player.playPremiumChapter(chapter, ifCurrent: player.playbackIntent))
            player.sleepAtChapterEnd()
            XCTAssertEqual(player.sleepTimer, .chapterEnd(2))
            let finish = try XCTUnwrap(output.clipFinished)
            if progressArrives { output.clipProgress?(later.start) }
            finish(true)
            XCTAssertEqual(player.position, 2)
            XCTAssertFalse(player.isPlaying)
            XCTAssertNil(player.sleepTimer)
            XCTAssertTrue(output.spoken.isEmpty)
            player.play()
            XCTAssertEqual(output.clipStarts.last, heading.start)
            player.sleepAtChapterEnd()
            player.seekClip(to: later.start, in: clip.url)
            XCTAssertEqual(player.sleepTimer, .chapterEnd(4))
            player.seekClip(to: 0, in: clip.url)
            XCTAssertNil(player.sleepTimer)
            XCTAssertEqual(player.position, 1)
            player.close()
        }
    }

    private func recordedClip(_ range: ClosedRange<Int>, starts: [Double], seconds: Int = 18) throws -> PremiumStoredClip {
        let book = gallery
        let chunk = PremiumChapterQuote.Chunk(passages: range, passageTexts: range.map { book.passages[$0].spokenText })
        let marks = zip(range, starts).map { PremiumNarrationClip.Timing(passage: $0, start: $1) }
        let audio = NarrationFixtureAudio.wave(samples: 8_000 * seconds)
        let saved = try XCTUnwrap(PremiumStoredClip.SavedAudio(audio, duration: Double(seconds), timings: marks, chunk: chunk))
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return try PremiumStoredClip.pin(saved, requestID: UUID().uuidString, editionID: book.id, directory: directory)
    }

    func testPausedScrubAtExactPictureBoundaryAfterFractionalMark() throws {
        let file = try recordedClip(0...1, starts: [0, 1.3])
        let chapter = PremiumGeneratedChapter(editionID: gallery.id, files: [file])
        let player = PlaybackCoordinator(edition: gallery, position: 0, output: Output(),
                                         selectVoice: { "v" }, savePosition: { _ in true })
        var show = ListeningSequence(edition: gallery)
        var jacketOnly = gallery
        jacketOnly.artwork = []
        var single = ListeningSequence(edition: jacketOnly)
        XCTAssertTrue(player.playPremiumChapter(chapter, ifCurrent: player.playbackIntent))
        player.pause()
        for speed in [1.0, 1.25, 0.75] {
            player.setRate(speed)
            for offset in [-0.000001, 0.0, 0.000001, -0.000001] {
                player.seekClip(to: 10 * speed + offset, in: file.clip.url)
                XCTAssertFalse(player.isPlaying)
                XCTAssertEqual(player.position, 1)
                player.synchronize(&show, timing: .init(minimum: 10), skipOpening: true)
                player.synchronize(&single, timing: .init(minimum: 10, maximum: 10), skipOpening: true)
                XCTAssertEqual(show.current?.resource, offset < 0 ? "jacket" : "moon")
                XCTAssertEqual(single.current?.resource, offset < 0 ? "jacket" : nil)
            }
        }
    }

    func testChangingVoiceWhilePausedKeepsMeasuredTimeBeforeARecording() throws {
        let file = try recordedClip(1...2, starts: [0, 5])
        let chapter = PremiumGeneratedChapter(editionID: gallery.id, files: [file])
        var clock = ContinuousClock.now
        var voice = "first"
        let output = Output()
        let player = PlaybackCoordinator(edition: gallery, position: 0, output: output, now: { clock },
                                         selectVoice: { voice }, savePosition: { _ in true })
        var show = ListeningSequence(edition: gallery)
        player.play()
        output.speechStarted?()
        clock += .seconds(11)
        output.finished?(.completed)
        XCTAssertEqual(player.position, 1)
        XCTAssertTrue(player.playPremiumChapter(chapter, ifCurrent: player.playbackIntent))
        output.clipTime = 1
        player.pause()
        player.synchronize(&show, timing: .init(minimum: 10), skipOpening: true)
        XCTAssertEqual(show.current?.resource, "moon")
        voice = "second"
        player.didApplyVoice(preferenceChanged: true)
        XCTAssertFalse(player.isPlaying)
        XCTAssertNil(player.premiumChapter)
        player.synchronize(&show, timing: .init(minimum: 10), skipOpening: true)
        XCTAssertEqual(show.current?.resource, "moon")
        player.play()
        XCTAssertEqual(output.voices.last, "second")
    }

    func testRecordingFailurePreservesEarlierPictureTimingForDeviceFallback() throws {
        let file = try recordedClip(0...1, starts: [0, 12])
        let chapter = PremiumGeneratedChapter(editionID: gallery.id, files: [file])
        let output = Output()
        let player = PlaybackCoordinator(edition: gallery, position: 0, output: output,
                                         selectVoice: { "v" }, savePosition: { _ in true })
        var show = ListeningSequence(edition: gallery)
        XCTAssertTrue(player.playPremiumChapter(chapter, ifCurrent: player.playbackIntent))
        output.clipTime = 13
        output.clipProgress?(13)
        output.clipFinished?(false)
        XCTAssertFalse(player.isPlaying)
        XCTAssertNil(player.premiumChapter)
        XCTAssertEqual(player.position, 1)
        player.synchronize(&show, timing: .init(minimum: 10), skipOpening: true)
        XCTAssertEqual(show.current?.resource, "moon")
        player.play()
        output.speechStarted?()
        player.synchronize(&show, timing: .init(minimum: 10), skipOpening: true)
        XCTAssertEqual(show.current?.resource, "moon")
    }

    func testRecordingLeadInCountsTimeWithoutReachingTheNextSentence() throws {
        let chapter = try PremiumGeneratedChapter(editionID: gallery.id, files: [
            recordedClip(0...0, starts: [0], seconds: 9), recordedClip(1...2, starts: [2, 7])
        ])
        let output = Output()
        let player = PlaybackCoordinator(edition: gallery, position: 0, output: output,
                                         selectVoice: { "v" }, savePosition: { _ in true })
        var show = ListeningSequence(edition: gallery)
        var nextLine = gallery
        nextLine.coverResource = nil
        nextLine.artwork = [gallery.artwork[0]]
        nextLine.artwork[0].listeningAt = 1
        var delayed = ListeningSequence(edition: nextLine)
        XCTAssertTrue(player.playPremiumChapter(chapter, ifCurrent: player.playbackIntent))
        output.clipFinished?(true)
        for seconds in [0.0, 1, 2] {
            output.clipTime = seconds
            output.clipProgress?(seconds)
            player.synchronize(&show, timing: .init(minimum: 10), skipOpening: true)
            player.synchronize(&delayed, timing: .init(minimum: 10), skipOpening: true)
            XCTAssertEqual(player.position, seconds < 2 ? 0 : 1)
            XCTAssertEqual(show.current?.resource, seconds < 1 ? "jacket" : "moon")
            XCTAssertEqual(delayed.current?.resource, seconds < 2 ? nil : "moon")
        }
    }

    func testPauseBetweenClipTicksMatchesAScrubToTheSameTime() throws {
        var book = gallery
        book.coverResource = nil
        book.artwork = [book.artwork[0]]
        book.artwork[0].listeningAt = 1
        for leadIn in [false, true] {
            let files = try leadIn
                ? [recordedClip(0...0, starts: [0], seconds: 9), recordedClip(1...2, starts: [2, 7])]
                : [recordedClip(0...2, starts: [0, 2, 7])]
            let chapter = PremiumGeneratedChapter(editionID: book.id, files: files)
            let output = Output()
            var saved: [Int] = []
            let player = PlaybackCoordinator(edition: book, position: 0, output: output,
                                             selectVoice: { "v" }, savePosition: { saved.append($0); return true })
            var show = ListeningSequence(edition: book)
            XCTAssertTrue(player.playPremiumChapter(chapter, ifCurrent: player.playbackIntent))
            if leadIn { output.clipFinished?(true) }
            output.clipTime = 1.96
            output.clipProgress?(1.96)
            XCTAssertEqual(player.position, 0)
            output.clipTime = 2.02
            player.pause()
            XCTAssertEqual(player.position, 1)
            XCTAssertEqual(player.clipOffset, 2.02)
            player.synchronize(&show, timing: .init(minimum: 10), skipOpening: true)
            XCTAssertEqual(show.current?.resource, "moon")
            player.seekClip(to: 2.02, in: try XCTUnwrap(player.currentClip).url)
            player.synchronize(&show, timing: .init(minimum: 10), skipOpening: true)
            XCTAssertEqual(show.current?.resource, "moon")
            XCTAssertEqual(saved, [1])
        }
    }

    func testPauseBetweenTicksDoesNotRetryAFailedProgressSave() throws {
        let chapter = try PremiumGeneratedChapter(editionID: gallery.id, files: [recordedClip(0...1, starts: [0, 2])])
        let output = Output()
        var saves = 0
        let player = PlaybackCoordinator(edition: gallery, position: 0, output: output, selectVoice: { "v" },
                                         savePosition: { _ in saves += 1; return false })
        XCTAssertTrue(player.playPremiumChapter(chapter, ifCurrent: player.playbackIntent))
        output.clipTime = 2.02
        player.pause()
        XCTAssertEqual(saves, 1)
        XCTAssertFalse(player.isPlaying)
        XCTAssertEqual(player.position, 0)
        XCTAssertEqual(player.clipOffset, 0)
        XCTAssertNotNil(player.message)
        player.play()
        XCTAssertEqual(output.clipStarts, [0, 0])
    }

    func testChapterSleepStopsBeforeTheNextRecordingLeadIn() throws {
        let book = listeningBook([("Chapter 1", ["ひがし。"]), ("Chapter 2", ["きょう。", "おわり。"])])
        let chapter = try PremiumGeneratedChapter(editionID: book.id, files: [
            recordedClip(0...0, starts: [0], seconds: 9), recordedClip(1...2, starts: [2, 7])
        ])
        let output = Output()
        let player = PlaybackCoordinator(edition: book, position: 0, output: output,
                                         selectVoice: { "v" }, savePosition: { _ in true })
        XCTAssertTrue(player.playPremiumChapter(chapter, ifCurrent: player.playbackIntent))
        player.sleepAtChapterEnd()
        XCTAssertEqual(player.sleepTimer, .chapterEnd(1))
        output.clipFinished?(true)
        XCTAssertFalse(player.isPlaying)
        XCTAssertEqual(player.position, 1)
        XCTAssertEqual(output.clipStarts, [0])
        player.play()
        XCTAssertEqual(output.clipStarts, [0, 2])
    }

    func testPausedVoiceSwitchKeepsTheRecordingPictureOnTheSameSentence() async throws {
        var book = gallery
        book.passages = [book.passages[0]]
        let quote = try await PremiumChapterQuote.estimate(edition: book, position: 0, voice: "V", model: .flash)
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let chapter = try await PremiumGeneratedChapter.generate(approved: quote, edition: book,
            ledger: root.appending(path: "ledger"), workspace: .init(temporaryRoot: root), checkAuthorization: {}) { chunk in
                Task { try await PremiumTestNarration.response(for: chunk) }
            }
        for (speechSeconds, clipSeconds) in [(12, 1), (1, 12)] {
            let output = Output()
            var clock = ContinuousClock.now
            let player = PlaybackCoordinator(edition: book, position: 0, output: output, now: { clock },
                                             selectVoice: { "device" }, savePosition: { _ in true })
            var show = ListeningSequence(edition: book)
            func picture() -> String? {
                player.synchronize(&show, timing: .init(minimum: 10), skipOpening: true)
                return show.current?.resource
            }
            player.play()
            output.speechStarted?()
            clock += .seconds(speechSeconds)
            XCTAssertEqual(picture(), speechSeconds < 10 ? "jacket" : "moon")
            XCTAssertTrue(player.playPremiumChapter(chapter, ifCurrent: player.playbackIntent))
            output.clipTime = Double(clipSeconds)
            player.pause()
            let paused = picture()
            XCTAssertEqual(paused, clipSeconds < 10 ? "jacket" : "moon")
            player.didApplyVoice(preferenceChanged: true)
            XCTAssertNil(player.premiumChapter)
            XCTAssertFalse(player.isPlaying)
            XCTAssertEqual(picture(), paused)
            player.play()
            output.speechStarted?()
            XCTAssertEqual(picture(), "jacket", "Device speech starts the sentence over")
            player.close()
        }
    }

    func testRecordedChapterHandsItsElapsedTimeToTheNextDevicePassage() async throws {
        var book = gallery
        book.passages[0].anchor.href = "intro.xhtml"
        book.passages[1].anchor.spineIndex = 1
        book.passages[2].anchor.spineIndex = 1
        book.chapters = [.init(href: "intro.xhtml", title: "Prologue", firstPassage: 0),
                         .init(href: "one.xhtml", title: "Chapter 1", firstPassage: 1)]
        let quote = try await PremiumChapterQuote.estimate(edition: book, position: 0, voice: "V", model: .flash)
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let chapter = try await PremiumGeneratedChapter.generate(approved: quote, edition: book,
            ledger: root.appending(path: "ledger"), workspace: .init(temporaryRoot: root), checkAuthorization: {}) { chunk in
                Task { try await PremiumTestNarration.response(for: chunk) }
            }
        let output = Output()
        var clock = ContinuousClock.now
        let player = PlaybackCoordinator(edition: book, position: 0, output: output, now: { clock },
                                         selectVoice: { "device" }, savePosition: { _ in true })
        var show = ListeningSequence(edition: book)
        XCTAssertTrue(player.playPremiumChapter(chapter, ifCurrent: player.playbackIntent))
        output.clipTime = 13
        player.synchronize(&show, timing: .init(minimum: 10), skipOpening: true)
        XCTAssertEqual(show.current?.resource, "moon")
        player.pause()
        XCTAssertTrue(player.seek(to: 1, restartCurrent: true))
        player.synchronize(&show, timing: .init(minimum: 10), skipOpening: true)
        XCTAssertEqual(show.current?.resource, "moon", "Jumping ahead must keep the known recording durations")
        XCTAssertTrue(player.seek(to: 0))
        XCTAssertTrue(player.playPremiumChapter(chapter, ifCurrent: player.playbackIntent))
        output.clipFinished?(true)
        XCTAssertNil(player.premiumChapter)
        XCTAssertEqual(player.position, 1)
        output.speechStarted?()
        player.synchronize(&show, timing: .init(minimum: 10), skipOpening: true)
        XCTAssertEqual(show.current?.resource, "moon")
        XCTAssertTrue(player.seek(to: 1, restartCurrent: true))
        output.speechStarted?()
        player.synchronize(&show, timing: .init(minimum: 10), skipOpening: true)
        XCTAssertEqual(show.current?.resource, "moon", "Tapping the same line must not discard the previous chapter's clock")
        clock += .seconds(3)
        player.synchronize(&show, timing: .init(minimum: 10), skipOpening: true)
        XCTAssertEqual(show.current?.resource, "boat")
    }

    func testRestartOutsideARecordingKeepsItsDurationForLaterJumps() async throws {
        var book = gallery
        for i in book.passages.indices {
            let href = "\(i).xhtml"
            book.passages[i].anchor.href = href
            book.passages[i].anchor.spineIndex = i
            book.chapters.append(.init(href: href, title: "Chapter \(i + 1)", firstPassage: i))
        }
        let quote = try await PremiumChapterQuote.estimate(edition: book, position: 1, voice: "V", model: .flash)
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let chapter = try await PremiumGeneratedChapter.generate(approved: quote, edition: book,
            ledger: root.appending(path: "ledger"), workspace: .init(temporaryRoot: root), checkAuthorization: {}) { chunk in
                Task { try await PremiumTestNarration.response(for: chunk) }
            }
        for change in ["none", "voice", "preview"] {
            let output = Output()
            var voice = "device"
            let player = PlaybackCoordinator(edition: book, position: 1, output: output,
                                             selectVoice: { voice }, savePosition: { _ in true })
            XCTAssertTrue(player.playPremiumChapter(chapter, ifCurrent: player.playbackIntent))
            player.playFromBeginning(skipOpening: false)
            if change == "preview" { player.previewVoice("alternate") }
            if change != "none" {
                voice = "alternate"
                player.didApplyVoice(preferenceChanged: true)
            }
            output.speechStarted?()
            XCTAssertEqual(player.position, 0, change)
            XCTAssertEqual(output.voices.last, voice, change)
            XCTAssertTrue(player.seek(to: 2))
            var show = ListeningSequence(edition: book)
            player.synchronize(&show, timing: .init(minimum: 10), skipOpening: false)
            XCTAssertEqual(show.current?.resource, "moon", change)
        }
    }

    func testArtworkUsesRecordedOffsetsAcrossSplitPassagesAndSameLineScrubs() async throws {
        var book = gallery
        book.passages[0].spokenText = String(repeating: "字", count: 2_401)
        let quote = try await PremiumChapterQuote.estimate(edition: book, position: 0, voice: "V", model: .flash)
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let chapter = try await PremiumGeneratedChapter.generate(approved: quote, edition: book,
            ledger: root.appending(path: "ledger"), workspace: .init(temporaryRoot: root), checkAuthorization: {}) { chunk in
                Task { try await PremiumTestNarration.response(for: chunk) }
            }
        let output = Output()
        let player = PlaybackCoordinator(edition: book, position: 0, output: output, selectVoice: { "v" },
                                         savePosition: { _ in true })
        var show = ListeningSequence(edition: book)
        func sample() -> String? {
            player.synchronize(&show, timing: .init(minimum: 10), skipOpening: true)
            return show.current?.resource
        }
        XCTAssertTrue(player.playPremiumChapter(chapter, ifCurrent: player.playbackIntent))
        let first = try XCTUnwrap(player.currentClip)
        XCTAssertEqual(sample(), "jacket")
        player.seekClip(to: 13, in: first.url)
        XCTAssertEqual(sample(), "moon")
        player.pause()
        player.seekClip(to: 2, in: first.url)
        XCTAssertEqual(sample(), "jacket")
        player.play()
        output.clipFinished?(true)
        let second = try XCTUnwrap(player.currentClip)
        XCTAssertNotEqual(first.url, second.url)
        XCTAssertEqual(player.position, 0)
        XCTAssertEqual(sample(), "moon")
        player.seekClip(to: 4, in: second.url)
        XCTAssertEqual(sample(), "boat")
        player.setRate(2)
        XCTAssertEqual(sample(), "moon")
        XCTAssertTrue(player.seek(to: 0, restartCurrent: true))
        XCTAssertEqual(sample(), "jacket")
        XCTAssertTrue(player.seek(to: 1))
        XCTAssertEqual(sample(), "moon")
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
        let beforePause = player.playbackIntent
        player.pause()
        XCTAssertFalse(player.playPremiumChapter(chapter, ifCurrent: beforePause))
        XCTAssertTrue(output.clipStarts.isEmpty)
        XCTAssertTrue(player.playPremiumChapter(chapter, ifCurrent: player.playbackIntent))
        output.clipTime = 0.75
        player.interrupt()
        XCTAssertFalse(player.isPlaying)
        player.play()
        XCTAssertEqual(output.clipStarts.last, 0.75)
        player.pause()
        XCTAssertTrue(player.seek(to: 0, restartCurrent: true))
        player.play()
        XCTAssertEqual(output.clipStarts.last, chapter.clips.first?.timings.first?.start)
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
        XCTAssertTrue(player.playPremiumChapter(chapter, ifCurrent: player.playbackIntent))
        player.didApplyVoice(preferenceChanged: false)
        XCTAssertNil(player.premiumChapter)
        XCTAssertEqual(output.spoken.last, book.passages[0].spokenText)
    }
    #endif

    func testSleepExpirySupersedesPendingPlayButNaturalAdvanceDoesNot() throws {
        var now = ContinuousClock.now
        let output = Output()
        let player = PlaybackCoordinator(edition: edition, position: 0, output: output, now: { now },
                                         selectVoice: { "device" }, savePosition: { _ in true })
        player.play()
        player.setSleep(minutes: 1)
        let pending = player.playbackIntent
        output.finished?(.completed)
        XCTAssertEqual(player.position, 1)
        XCTAssertEqual(player.playbackIntent, pending)
        now = now.advanced(by: .seconds(61))
        output.finished?(.completed)
        XCTAssertFalse(player.isPlaying)
        XCTAssertNil(player.sleepTimer)
        XCTAssertNotEqual(player.playbackIntent, pending)
    }

    func testTranscriptTapsReuseTheActiveSessionAndReleaseItOnFailure() throws {
        for failure in ["save", "voice", "submission"] {
            let output = Output()
            var acceptsSave = true
            var voice: String? = "voice"
            let player = PlaybackCoordinator(edition: edition, position: 1, output: output,
                                             selectVoice: { voice }, savePosition: { _ in acceptsSave })
            player.play()
            let stale = try XCTUnwrap(output.finished)
            for target in [2, 0, 0, 1] {
                XCTAssertTrue(player.seek(to: target, restartCurrent: true))
                XCTAssertEqual(output.spoken.last, edition.passages[target].spokenText)
                XCTAssertTrue(player.isPlaying)
            }
            stale(.completed)
            XCTAssertEqual(player.position, 1)
            XCTAssertEqual(output.sessionChanges, [true])

            acceptsSave = failure != "save"
            if failure == "voice" { voice = nil }
            output.rejectSpeech = failure == "submission"
            XCTAssertEqual(player.seek(to: 2, restartCurrent: true), acceptsSave)
            XCTAssertFalse(player.isPlaying)
            XCTAssertEqual(output.sessionChanges, [true, false])
            XCTAssertNotNil(player.message)
        }
    }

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

    func testVoicePreviewShowsPreparationUntilTheCurrentUtteranceStarts() throws {
        let output = Output()
        let player = PlaybackCoordinator(edition: edition, position: 1, output: output,
                                         selectVoice: { "book" }, savePosition: { _ in true })
        player.previewVoice("sample")
        let firstStart = try XCTUnwrap(output.speechStarted)
        XCTAssertEqual(player.preparingVoiceID, "sample")
        player.stopVoicePreview()
        firstStart()
        XCTAssertNil(player.previewVoiceID)
        player.previewVoice("sample")
        firstStart()
        XCTAssertEqual(player.preparingVoiceID, "sample")
        try XCTUnwrap(output.speechStarted)()
        XCTAssertNil(player.preparingVoiceID)
        XCTAssertEqual(player.previewVoiceID, "sample")
        output.finished?(.completed)
        XCTAssertNil(player.previewVoiceID)
        XCTAssertEqual(player.position, 1)

        output.rejectSpeech = true
        player.previewVoice("missing")
        XCTAssertNil(player.preparingVoiceID)
        XCTAssertNil(player.previewVoiceID)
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
        XCTAssertFalse(player.reachedBookEnd)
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
        XCTAssertTrue(player.reachedBookEnd, "The end-of-chapter timer should release the last illustration after the final sentence.")
        XCTAssertEqual(player.message, "End of book")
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
