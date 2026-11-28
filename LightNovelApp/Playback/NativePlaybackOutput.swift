import AVFoundation

@MainActor
final class NativePlaybackOutput: NSObject, PlaybackOutput, AVSpeechSynthesizerDelegate {
    private var synthesizer: AVSpeechSynthesizer?
    private var utterance: AVSpeechUtterance?
    private var speechFinished: (@MainActor (SpeechResult) -> Void)?
    private var activated = false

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
        utterance = nil
        speechFinished = nil
        synthesizer?.stopSpeaking(at: .immediate)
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
