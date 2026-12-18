import AVFoundation

@MainActor
final class NativePlaybackOutput: NSObject, PlaybackOutput, AVSpeechSynthesizerDelegate, AVAudioPlayerDelegate {
    private var synthesizer: AVSpeechSynthesizer?
    private var utterance: AVSpeechUtterance?
    private var speechStarted: (@MainActor @Sendable () -> Void)?
    private var speechFinished: (@MainActor (PlaybackResult) -> Void)?
    private var activated = false
    private var sampleEngine: AVAudioEngine?
    private var sampleConfigurationObserver: NSObjectProtocol?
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
        if let sampleConfigurationObserver {
            NotificationCenter.default.removeObserver(sampleConfigurationObserver)
            self.sampleConfigurationObserver = nil
        }
        sampleEngine?.stop()
        sampleEngine = nil
        ticker?.cancel()
        ticker = nil
        clip?.delegate = nil
        clip?.stop()
        clip = nil
        clipFinished = nil
        utterance = nil
        speechStarted = nil
        speechFinished = nil
        synthesizer?.stopSpeaking(at: .immediate)
    }

    func previewClip(_ url: URL, finished: @escaping @MainActor @Sendable (PlaybackResult) -> Void) {
        stop()
        do {
            let file = try AVAudioFile(forReading: url)
            let rate = file.processingFormat.sampleRate
            guard rate.isFinite, rate >= 1, rate * 8 <= Double(UInt32.max), file.length > 0 else {
                finished(.unavailable)
                return
            }
            let frames = AVAudioFrameCount(min(file.length, AVAudioFramePosition(rate * 8)))
            let engine = AVAudioEngine()
            let node = AVAudioPlayerNode()
            engine.attach(node)
            try engine.connectNode(node, to: engine.mainMixerNode, format: file.processingFormat)
            try engine.start()
            sampleEngine = engine
            sampleConfigurationObserver = NotificationCenter.default.addObserver(
                forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
            ) { [weak self, weak engine] _ in
                Task { @MainActor in
                    guard let self, let engine, self.sampleEngine === engine else { return }
                    self.stop()
                    finished(.cancelled)
                }
            }
            node.scheduleSegment(file, startingFrame: 0, frameCount: frames, at: nil,
                                 completionCallbackType: .dataPlayedBack) { @Sendable [weak self, weak engine] _ in
                Task { @MainActor in
                    guard let self, let engine, self.sampleEngine === engine else { return }
                    let result: PlaybackResult = engine.isRunning ? .completed : .cancelled
                    self.stop()
                    finished(result)
                }
            }
            try node.playAudio()
        } catch {
            stop()
            finished(.unavailable)
        }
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

    func speak(_ text: String, voiceID: String, rate: Double, started: (@MainActor @Sendable () -> Void)?,
               finished: @escaping @MainActor @Sendable (PlaybackResult) -> Void) {
        guard let synthesizer, let voice = AVSpeechSynthesisVoice(identifier: voiceID) else { finished(.unavailable); return }
        let line = AVSpeechUtterance(string: text)
        line.voice = voice
        line.rate = min(AVSpeechUtteranceMaximumSpeechRate,
                        max(AVSpeechUtteranceMinimumSpeechRate, AVSpeechUtteranceDefaultSpeechRate * Float(rate)))
        utterance = line
        speechStarted = started
        speechFinished = finished
        synthesizer.speak(line)
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) {
        Task { @MainActor [weak self] in
            guard let self, self.utterance === utterance else { return }
            let started = self.speechStarted
            self.speechStarted = nil
            started?()
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        finishSpeech(utterance, result: .completed)
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        finishSpeech(utterance, result: .cancelled)
    }

    private nonisolated func finishSpeech(_ completed: AVSpeechUtterance, result: PlaybackResult) {
        Task { @MainActor [weak self] in
            guard let self, self.utterance === completed else { return }
            let finished = self.speechFinished
            self.utterance = nil
            self.speechStarted = nil
            self.speechFinished = nil
            finished?(result)
        }
    }
}
