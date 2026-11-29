import AVFoundation

@MainActor
final class NativePlaybackOutput: NSObject, PlaybackOutput, AVSpeechSynthesizerDelegate, AVAudioPlayerDelegate {
    private var synthesizer: AVSpeechSynthesizer?
    private var utterance: AVSpeechUtterance?
    private var speechFinished: (@MainActor (SpeechResult) -> Void)?
    private var activated = false
    private var clip: AVAudioPlayer?
    private var clipFinished: (@MainActor (Bool) -> Void)?
    private var ticker: Task<Void, Never>?
    var clipTime: Double? { clip?.currentTime }

    func activate() throws {
        guard !activated else { return }
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .spokenAudio)
        try session.setActive(true)
        activated = true
        let synthesizer = AVSpeechSynthesizer()
        synthesizer.delegate = self
        synthesizer.usesApplicationAudioSession = true
        self.synthesizer = synthesizer
    }

    func deactivate() {
        guard activated else { return }
        activated = false
        synthesizer?.delegate = nil
        synthesizer = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    func stop() {
        ticker?.cancel()
        ticker = nil
        clip?.delegate = nil
        clip?.stop()
        clip = nil
        clipFinished = nil
        utterance = nil
        speechFinished = nil
        synthesizer?.stopSpeaking(at: .immediate)
    }

    func playClip(_ url: URL, at seconds: Double, rate: Double, progress: @escaping @MainActor @Sendable (Double) -> Void,
                  finished: @escaping @MainActor @Sendable (Bool) -> Void) {
        stop()
        guard let player = try? AVAudioPlayer(contentsOf: url) else { finished(false); return }
        player.enableRate = true
        player.rate = Float(rate)
        player.currentTime = seconds
        player.delegate = self
        guard player.play() else { finished(false); return }
        clip = player
        clipFinished = finished
        ticker = Task { @MainActor [weak player] in
            while !Task.isCancelled, let player {
                progress(player.currentTime)
                do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
            }
        }
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        finishClip(player, success: flag)
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        finishClip(player, success: false)
    }

    private nonisolated func finishClip(_ completed: AVAudioPlayer, success: Bool) {
        Task { @MainActor [weak self] in
            guard let self, self.clip === completed else { return }
            let finished = self.clipFinished
            self.stop()
            finished?(success)
        }
    }

    func speak(_ text: String, voiceID: String, rate: Double, finished: @escaping @MainActor @Sendable (SpeechResult) -> Void) {
        guard let synthesizer, let voice = AVSpeechSynthesisVoice(identifier: voiceID) else { finished(.unavailable); return }
        let line = AVSpeechUtterance(string: text)
        line.voice = voice
        line.rate = min(AVSpeechUtteranceMaximumSpeechRate,
                        max(AVSpeechUtteranceMinimumSpeechRate, AVSpeechUtteranceDefaultSpeechRate * Float(rate)))
        utterance = line
        speechFinished = finished
        synthesizer.speak(line)
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        finishSpeech(utterance, result: .completed)
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        finishSpeech(utterance, result: .cancelled)
    }

    private nonisolated func finishSpeech(_ completed: AVSpeechUtterance, result: SpeechResult) {
        Task { @MainActor [weak self] in
            guard let self, self.utterance === completed else { return }
            let finished = self.speechFinished
            self.utterance = nil
            self.speechFinished = nil
            finished?(result)
        }
    }
}
