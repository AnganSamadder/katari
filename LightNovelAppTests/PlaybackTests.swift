import MediaPlayer
import XCTest
@testable import LightNovelApp

@MainActor
final class PlaybackTests: XCTestCase {
    private final class Output: PlaybackOutput {
        var active = false
        var failActivation = false
        var spoken: [String] = []
        var rates: [Double] = []
        var finished: (@MainActor @Sendable (Bool) -> Void)?

        func activate() throws {
            if failActivation { throw CocoaError(.featureUnsupported) }
            active = true
        }
        func deactivate() { active = false }
        func stop() { finished = nil }
        func speak(_ text: String, voiceID: String, rate: Double, finished: @escaping @MainActor @Sendable (Bool) -> Void) {
            XCTAssertTrue(active)
            XCTAssertEqual(voiceID, "test-voice")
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

    func testSpeedChangeRestartsOnlyActiveSpeechAndPublishesTheRate() throws {
        let output = Output()
        var saved: [Int] = []
        let player = PlaybackCoordinator(edition: edition, position: 1, output: output,
                                         selectVoice: { "test-voice" }, savePosition: { saved.append($0) })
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
        old(true)
        old(false)
        player.setRate(2)
        player.setRate(.infinity)
        XCTAssertTrue(player.isPlaying)
        XCTAssertEqual(player.position, 1)
        XCTAssertEqual(output.spoken, ["きょう。", "きょう。"])
        XCTAssertEqual(output.rates, [0.5, 2])
        XCTAssertEqual(info.nowPlayingInfo?[MPNowPlayingInfoPropertyPlaybackRate] as? Double, 2)
        XCTAssertTrue(saved.isEmpty)
        output.finished?(true)
        XCTAssertEqual(output.rates.last, 2)
        XCTAssertEqual(saved, [2])
        player.pause()
        player.setRate(1.25)
        XCTAssertFalse(output.active)
        player.play()
        XCTAssertEqual(output.rates.last, 1.25)
        XCTAssertEqual(player.position, 2)
    }

    func testSystemTransportPrivacyBoundariesAndDismissal() throws {
        let output = Output()
        var saved: [Int] = []
        let player = PlaybackCoordinator(edition: edition, position: 0, output: output,
                                         selectVoice: { "test-voice" }, savePosition: { saved.append($0) })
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
        first(true)
        XCTAssertEqual(player.position, 1)
        XCTAssertTrue(remote.previousTrackCommand.isEnabled)
        output.finished?(true)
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
        last(true)
        XCTAssertFalse(output.active)
        XCTAssertNil(info.nowPlayingInfo)
        XCTAssertFalse(remote.togglePlayPauseCommand.isEnabled)
        XCTAssertEqual(system.perform(.play), .noActionableNowPlayingItem)
        XCTAssertEqual(player.position, 1)
    }

    func testUnavailableVoiceOrOutputKeepsSelectedPassageForRetry() {
        var voice: String?
        var saved: [Int] = []
        let output = Output()
        let player = PlaybackCoordinator(edition: edition, position: 99, output: output,
                                         selectVoice: { voice }, savePosition: { saved.append($0) })
        player.play()
        XCTAssertEqual(player.position, 2)
        XCTAssertTrue(player.message?.contains("ja") == true)
        XCTAssertTrue(player.needsDeviceVoice)
        XCTAssertFalse(output.active)
        player.seek(to: 1)
        XCTAssertNil(player.message)
        XCTAssertTrue(player.needsDeviceVoice)
        player.seek(to: 2)
        voice = "test-voice"
        output.failActivation = true
        player.play()
        XCTAssertTrue(player.message?.contains("Audio output") == true)
        XCTAssertFalse(player.needsDeviceVoice)
        output.failActivation = false
        player.play()
        output.finished?(false)
        XCTAssertFalse(player.isPlaying)
        XCTAssertFalse(output.active)
        player.play()
        XCTAssertEqual(output.spoken, ["おわり。", "おわり。"])
        XCTAssertTrue(player.isPlaying)
        XCTAssertEqual(saved, [1, 2])
    }
}
