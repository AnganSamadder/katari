import XCTest
@testable import LightNovelApp

@MainActor
final class PlaybackTests: XCTestCase {
    private final class Output: PlaybackOutput {
        var active = false
        var failActivation = false
        var spoken: [String] = []
        var finished: (@MainActor @Sendable (Bool) -> Void)?

        func activate() throws {
            if failActivation { throw CocoaError(.featureUnsupported) }
            active = true
        }
        func deactivate() { active = false }
        func stop() { finished = nil }
        func speak(_ text: String, voiceID: String, finished: @escaping @MainActor @Sendable (Bool) -> Void) {
            XCTAssertTrue(active)
            XCTAssertEqual(voiceID, "test-voice")
            spoken.append(text)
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

    func testResumeAdvanceSeekAndIgnoreOldSpeech() throws {
        let output = Output()
        var saved: [Int] = []
        let player = PlaybackCoordinator(edition: edition, position: 1, output: output,
                                         selectVoice: { "test-voice" }, savePosition: { saved.append($0) })
        player.play()
        XCTAssertEqual(output.spoken, ["きょう。"])
        let interrupted = try XCTUnwrap(output.finished)
        player.interrupt()
        interrupted(true)
        XCTAssertFalse(player.isPlaying)
        XCTAssertFalse(output.active)
        XCTAssertEqual(player.position, 1)
        player.play()
        let beforeSeek = try XCTUnwrap(output.finished)
        player.seek(to: 0)
        beforeSeek(true)
        XCTAssertEqual(player.position, 0)
        XCTAssertEqual(output.spoken.last, "ひがし。")
        output.finished?(true)
        XCTAssertEqual(player.position, 1)
        XCTAssertEqual(output.spoken.last, "きょう。")
        player.pause()
        player.seek(to: 2)
        XCTAssertFalse(output.active)
        player.play()
        output.finished?(true)
        XCTAssertEqual(player.message, "End of book")
        XCTAssertFalse(output.active)
        XCTAssertEqual(saved, [0, 1, 2])
    }

    func testUnavailableVoiceOrOutputKeepsSelectedPassageForRetry() {
        var voice: String?
        let output = Output()
        let player = PlaybackCoordinator(edition: edition, position: 99, output: output,
                                         selectVoice: { voice }, savePosition: { _ in XCTFail("Unexpected move") })
        player.play()
        XCTAssertEqual(player.position, 2)
        XCTAssertTrue(player.message?.contains("ja") == true)
        XCTAssertFalse(output.active)
        voice = "test-voice"
        output.failActivation = true
        player.play()
        XCTAssertTrue(player.message?.contains("Audio output") == true)
        output.failActivation = false
        player.play()
        output.finished?(false)
        XCTAssertFalse(player.isPlaying)
        XCTAssertFalse(output.active)
        player.play()
        XCTAssertEqual(output.spoken, ["おわり。", "おわり。"])
        XCTAssertTrue(player.isPlaying)
    }
}
