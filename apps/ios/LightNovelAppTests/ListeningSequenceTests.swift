import CoreGraphics
import XCTest
@testable import LightNovelApp

final class ListeningSequenceTests: XCTestCase {
    private let t = ContinuousClock.now

    func testPaperWhiteIllustrationsKeepTheTranscriptBackdropDarkWithoutChangingTheArt() async throws {
        let bitmap = try XCTUnwrap(CGContext(data: nil, width: 3, height: 4, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let bounds = CGRect(x: 0, y: 0, width: 3, height: 4)
        bitmap.setFillColor(gray: 1, alpha: 1)
        bitmap.fill(bounds)
        let original = try XCTUnwrap(bitmap.makeImage())
        let palette = await ArtImageLoader.shared.palette(for: original)
        bitmap.draw(try XCTUnwrap(palette), in: bounds)
        let sample = try XCTUnwrap(bitmap.data).assumingMemoryBound(to: UInt8.self)
        XCTAssertLessThanOrEqual(sample[0], 112)
        XCTAssertEqual(sample[3], 255)
        bitmap.draw(original, in: bounds)
        XCTAssertEqual(sample[0], 255)
    }

    private func edition() -> Edition {
        let passages = (0..<12).map { n in
            Passage(anchor: BookAnchor(editionID: "b", href: "c", spineIndex: 1, selector: "#p\(n)",
                                       offset: 0, length: 1, quote: "a"), spokenText: "a")
        }
        func plate(_ name: String, _ position: Int?, resource: String? = nil) -> ArtOccurrence {
            ArtOccurrence(id: name, editionID: "b", reachedAt: nil, resourcePath: resource ?? name,
                          alt: "", narrative: false, listeningAt: position)
        }
        let plates = [plate("duplicate", 0, resource: "cover"), plate("one", 1), plate("logo", nil),
                      plate("two", 2), plate("forest", 4), plate("arrival", 10), plate("invalid", 13)]
        return Edition(id: "b", title: "Book", author: "", language: "en", chapters: [],
                       passages: passages, artwork: plates, coverResource: "cover", storyStart: 2)
    }

    /// Eight seconds per sentence. Skipping the credits releases the jacket
    /// and two opening pictures together at passage 2, just like an EPUB gallery.
    private func project(_ show: inout ListeningSequence, _ position: Int, elapsed: Duration = .zero,
                         minimum: Int = 10, maximum: Int = 0, skipOpening: Bool = true,
                         playing: Bool = false, now: ContinuousClock.Instant? = nil) {
        show.update(position: position, elapsed: elapsed, playing: playing,
                    timing: .init(minimum: minimum, maximum: maximum), skipOpening: skipOpening,
                    now: now ?? t) { _ in .seconds(8) }
    }

    func testTappingBackAndForthAlwaysShowsThePictureAtTheSelectedSentence() {
        let book = edition()
        var show = ListeningSequence(edition: book)
        // Absolute starts are 0, 10, 20, 30, 64. The forest cannot jump the
        // queue at 16 seconds and stays up past its minimum until the arrival.
        let expected = ["cover", "cover", "one", "two", "forest", "forest", "forest", "forest", "arrival", "arrival"]
        for (revision, index) in [2, 6, 3, 5, 4, 5, 7, 8, 11, 9, 10, 2, 4, 4].enumerated() {
            project(&show, index, now: t + .seconds(99 * revision))
            var fresh = ListeningSequence(edition: book)
            project(&fresh, index)
            XCTAssertEqual(show.current?.resource, expected[index - 2], "Passage \(index)")
            XCTAssertEqual(show.current, fresh.current)
            XCTAssertNil(show.nextChange, "Tapping a paused transcript must not start playback")
        }
    }

    func testPicturesChangeAtExactBoundariesAndIgnoreDecodeOrWallClockDelay() {
        var show = ListeningSequence(edition: edition())
        project(&show, 3, elapsed: .milliseconds(1_999), playing: true)
        XCTAssertEqual(show.current?.resource, "cover")
        XCTAssertEqual(show.nextChange, t + .milliseconds(1))
        project(&show, 3, elapsed: .seconds(2), playing: true, now: t + .milliseconds(1))
        XCTAssertEqual(show.current?.resource, "one")
        XCTAssertEqual(show.nextChange, t + .milliseconds(10_001))
        project(&show, 3, elapsed: .seconds(2), now: t + .seconds(80))
        XCTAssertNil(show.nextChange)
        project(&show, 3, elapsed: .seconds(2), playing: true, now: t + .seconds(180))
        XCTAssertEqual(show.nextChange, t + .seconds(190))
        // Rejoining after full-screen inspection or dismissal must catch up.
        project(&show, 9, playing: true, now: t + .seconds(225))
        XCTAssertEqual(show.current?.resource, "forest")
        XCTAssertNil(show.nextChange)
    }

    func testMaximumProducesATextGapAndRewindRestoresTheSamePicture() {
        var show = ListeningSequence(edition: edition())
        project(&show, 8, elapsed: .milliseconds(1_999), maximum: 20, playing: true)
        XCTAssertEqual(show.current?.resource, "forest")
        XCTAssertEqual(show.nextChange, t + .milliseconds(1))
        project(&show, 8, elapsed: .seconds(2), maximum: 20, playing: true)
        XCTAssertNil(show.current)
        XCTAssertNil(show.nextChange)
        project(&show, 9, maximum: 20)
        XCTAssertNil(show.current)
        project(&show, 10, maximum: 20)
        XCTAssertEqual(show.current?.resource, "arrival")
        project(&show, 7, maximum: 20, playing: true)
        XCTAssertEqual(show.current?.resource, "forest")
        XCTAssertEqual(show.nextChange, t + .seconds(10))
        project(&show, 9, maximum: 20)
        XCTAssertNil(show.current)
    }

    func testTimingEditsImmediatelyRecalculateEvenWhenPaused() {
        var show = ListeningSequence(edition: edition())
        for (minimum, expected) in [(10, "forest"), (12, "two"), (20, "one"), (30, "one"), (10, "forest")] {
            project(&show, 6, minimum: minimum)
            XCTAssertEqual(show.current?.resource, expected)
        }
        project(&show, 9, maximum: 10)
        XCTAssertNil(show.current)
        project(&show, 9, maximum: 0)
        XCTAssertEqual(show.current?.resource, "forest")
        project(&show, 3, skipOpening: false)
        XCTAssertEqual(show.current?.resource, "two")
        project(&show, 3, skipOpening: true)
        XCTAssertEqual(show.current?.resource, "cover")
    }

    func testNoFuturePictureEvenOnALongPassageAndSameLineReplayRestartsGallery() {
        var show = ListeningSequence(edition: edition())
        project(&show, 2, elapsed: .seconds(65), playing: true)
        XCTAssertEqual(show.current?.resource, "two")
        XCTAssertNil(show.nextChange)
        project(&show, 2, elapsed: .seconds(65), maximum: 20)
        XCTAssertNil(show.current)
        project(&show, 2, maximum: 20, playing: true)
        XCTAssertEqual(show.current?.resource, "cover")
        XCTAssertEqual(show.nextChange, t + .seconds(10))
    }

    func testAnUnavailablePictureDoesNotConsumeAWindowOrDisqualifyOtherOccurrences() {
        var book = edition()
        book.artwork[3].resourcePath = "one"
        var show = ListeningSequence(edition: book)
        project(&show, 4)
        XCTAssertEqual(show.current?.id, "one")
        show.skipUnavailable()
        project(&show, 4)
        XCTAssertEqual(show.current?.id, "two")
        XCTAssertEqual(show.current?.resource, "one")
        project(&show, 5)
        XCTAssertEqual(show.current?.id, "forest")
        project(&show, 3)
        XCTAssertEqual(show.current?.id, "jacket")
        show.skipUnavailable()
        project(&show, 0)
        XCTAssertNil(show.current)
    }

    func testMinimumRestartsAtTheActualCueAfterALongGap() {
        var book = edition()
        book.artwork.insert(ArtOccurrence(id: "river", editionID: "b", reachedAt: nil, resourcePath: "river",
                                          alt: "", narrative: false, listeningAt: 10), at: 6)
        var show = ListeningSequence(edition: book)
        project(&show, 10, playing: true)
        XCTAssertEqual(show.current?.resource, "arrival")
        XCTAssertEqual(show.nextChange, t + .seconds(10))
        project(&show, 11, elapsed: .seconds(2), playing: true)
        XCTAssertEqual(show.current?.resource, "river")
        project(&show, 11)
        XCTAssertEqual(show.current?.resource, "arrival")
        project(&show, 9)
        XCTAssertEqual(show.current?.resource, "forest")
    }

    func testChapterJumpTapAndResumeMatchUninterruptedPlayback() {
        var book = edition()
        book.chapters = [BookChapter(href: "c", title: "Prologue", firstPassage: 0),
                         BookChapter(href: "d", title: "Chapter 1", firstPassage: 6)]
        for index in book.passages.indices {
            book.passages[index].anchor.spineIndex = index < 6 ? 0 : 1
            book.passages[index].anchor.href = index < 6 ? "c" : "d"
        }
        var show = ListeningSequence(edition: book)
        project(&show, 5, elapsed: .seconds(7), playing: true)
        project(&show, 6, playing: true)
        XCTAssertEqual(show.current?.resource, "forest")
        // The same sentence keeps the picture from the end of the prologue,
        // even if the listener selects the chapter or relaunches the app.
        for target in [6, 7, 9, 10] {
            var jumped = show
            project(&jumped, target, playing: false)
            var fresh = ListeningSequence(edition: book)
            project(&fresh, target, playing: false)
            project(&show, target, playing: true)
            XCTAssertEqual(show.current, fresh.current, "Continuous playback to \(target)")
            XCTAssertEqual(jumped.current, fresh.current, "Seek to \(target)")
        }
        project(&show, 5, playing: false)
        project(&show, 6, playing: false)
        XCTAssertEqual(show.current?.resource, "forest")
        project(&show, 10, playing: true)
        XCTAssertEqual(show.current?.resource, "arrival")
        project(&show, 9, playing: true)
        XCTAssertEqual(show.current?.resource, "forest")
        var resumed = ListeningSequence(edition: book)
        project(&resumed, 9, maximum: 10, playing: true)
        XCTAssertNil(resumed.current)
        project(&resumed, 6, maximum: 10, playing: true)
        XCTAssertEqual(resumed.current?.resource, "forest")
        XCTAssertEqual(resumed.nextChange, t + .seconds(8))
    }

    func testJumpNearTheEndOnlyMeasuresSentencesThatCanAffectThePicture() {
        var book = edition()
        book.artwork = []
        var cover = ListeningSequence(edition: book)
        cover.update(position: 11, playing: false, now: t) { _ in
            XCTFail("A single unlimited cover needs no estimates")
            return .zero
        }
        XCTAssertEqual(cover.current?.id, "jacket")
        var measured = [Int]()
        cover.update(position: 11, playing: false, timing: .init(minimum: 10, maximum: 10), now: t) { index in
            measured.append(index)
            return .seconds(5)
        }
        XCTAssertNil(cover.current)
        XCTAssertEqual(measured, [10, 9])
    }

    func testOnlyVerifiedIndexesBeforeListeningCuesFallBackToReaderArtwork() {
        var book = edition()
        book.coverResource = nil
        book.artwork = [ArtOccurrence(id: "legacy", editionID: "b", reachedAt: 4, resourcePath: "legacy",
                                      alt: "", narrative: true)]
        for version in [6, 7, 8, 9, 10] {
            book.renditionVersion = version
            var show = ListeningSequence(edition: book)
            project(&show, 4, playing: true)
            XCTAssertEqual(show.current?.resource, [7, 8].contains(version) ? "legacy" : nil)
        }
    }

    func testNoJacketWaitsForReachedArtAndMatchedCoverIsOptional() {
        var book = edition()
        book.coverResource = nil
        book.artwork.removeFirst()
        var plain = ListeningSequence(edition: book)
        project(&plain, 0, playing: true)
        XCTAssertNil(plain.current)
        var withMatch = ListeningSequence(edition: book, hasMatchedCover: true)
        project(&withMatch, 0, playing: true)
        XCTAssertNotNil(withMatch.current)
        XCTAssertNil(withMatch.current?.resource)
        XCTAssertEqual(ListeningSequence.Timing(minimum: 25, maximum: 10).maximum, .seconds(25))
    }
}
