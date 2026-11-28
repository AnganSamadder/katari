import AVFoundation
import Observation

@MainActor
protocol PlaybackOutput: AnyObject {
    func activate() throws
    func deactivate()
    func stop()
    func speak(_ text: String, voiceID: String, rate: Double, finished: @escaping @MainActor @Sendable (Bool) -> Void)
}

@MainActor @Observable
final class PlaybackCoordinator {
    enum SleepTimer: Equatable {
        case minutes(Int, until: ContinuousClock.Instant)
        case chapterEnd(Int)
    }

    private(set) var position: Int { didSet { system?.publish() } }
    private(set) var isPlaying = false { didSet { if isPlaying != oldValue { system?.publish() } } }
    private(set) var rate = 1.0
    private(set) var sleepTimer: SleepTimer?
    private(set) var message: String?
    private(set) var needsDeviceVoice = false

    let edition: Edition
    private let output: any PlaybackOutput
    private let selectVoice: @MainActor () -> String?
    private let savePosition: (Int) -> Void
    private let now: () -> ContinuousClock.Instant
    @ObservationIgnored private var sleepTask: Task<Void, Never>?
    @ObservationIgnored private(set) var system: PlaybackSystem?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var activeVoiceID: String?

    init(edition: Edition, position: Int, output: any PlaybackOutput, now: @escaping () -> ContinuousClock.Instant = { .now },
         selectVoice: @escaping @MainActor () -> String?, savePosition: @escaping (Int) -> Void) {
        self.edition = edition
        self.position = min(max(0, position), max(0, edition.passages.count - 1))
        self.output = output
        self.now = now
        self.selectVoice = selectVoice
        self.savePosition = savePosition
    }

    convenience init(edition: Edition, store: LibraryStore) {
        self.init(edition: edition, position: store.position(in: edition), output: NativePlaybackOutput()) {
            let language = edition.language.replacingOccurrences(of: "_", with: "-")
            let voices = Self.compatibleVoices(language: language)
            let preferred = store.voice(in: edition) ?? AVSpeechSynthesisVoice(language: language)?.identifier
            return (voices.first { $0.identifier == preferred }
                    ?? voices.first { $0.language.caseInsensitiveCompare(language) == .orderedSame }
                    ?? voices.first)?.identifier
        } savePosition: { store.setPosition($0, in: edition) }
        if let preferredRate = UserDefaults.standard.object(forKey: "audio.rate") as? Double {
            setRate(preferredRate)
        }
    }

    static func compatibleVoices(language: String) -> [AVSpeechSynthesisVoice] {
        let code = language.replacingOccurrences(of: "_", with: "-").lowercased().split(separator: "-").first
        return AVSpeechSynthesisVoice.speechVoices().filter {
            $0.language.lowercased().split(separator: "-").first == code
        }
    }

    func didApplyVoice(preferenceChanged: Bool) {
        guard preferenceChanged || needsDeviceVoice || (isPlaying && selectVoice() != activeVoiceID) else { return }
        needsDeviceVoice = false
        message = nil
        if isPlaying {
            pause()
            play()
        }
    }

    func connectSystem(title: String, privateLockScreen: Bool) {
        system?.disconnect()
        system = PlaybackSystem(player: self, title: title, privateLockScreen: privateLockScreen)
    }

    func close() {
        clearSleep()
        system?.disconnect()
        system = nil
        pause()
    }

    func play() {
        guard !isPlaying, edition.passages.indices.contains(position), !expireSleep() else { return }
        guard let voiceID = selectVoice() else {
            needsDeviceVoice = true
            message = "No compatible device voice is installed for \(edition.language)."
            return
        }
        needsDeviceVoice = false
        do { try output.activate() }
        catch {
            message = "Audio output is unavailable. Play to try again."
            return
        }
        activeVoiceID = voiceID
        isPlaying = true
        message = nil
        speak(voiceID: voiceID)
    }

    private func speak(voiceID: String) {
        generation += 1
        let token = generation
        output.speak(edition.passages[position].spokenText, voiceID: voiceID, rate: rate) { [weak self] success in
            guard let self, self.generation == token, !self.expireSleep() else { return }
            let next = self.position + 1
            if success, self.sleepTimer == .chapterEnd(next) {
                self.clearSleep()
                self.pause()
                self.position = min(next, self.edition.passages.count - 1)
                self.savePosition(self.position)
            } else if success, self.edition.passages.indices.contains(next) {
                self.position = next
                self.savePosition(next)
                self.speak(voiceID: voiceID)
            } else {
                if success { self.clearSleep() }
                self.pause()
                self.message = success ? "End of book" : "Device speech stopped. Play to try again."
            }
        }
    }

    func pause() {
        generation += 1
        activeVoiceID = nil
        isPlaying = false
        output.stop()
        output.deactivate()
    }

    func seek(to index: Int) {
        guard edition.passages.indices.contains(index) else { return }
        if case .chapterEnd = sleepTimer { clearSleep() }
        guard index != position else { return }
        let resume = isPlaying
        pause()
        position = index
        savePosition(index)
        message = nil
        if resume { play() }
    }

    func setRate(_ value: Double) {
        guard value.isFinite else { return }
        let newRate = min(2, max(0.5, value))
        guard newRate != rate else { return }
        rate = newRate
        if isPlaying {
            pause()
            play()
        } else {
            system?.publish()
        }
    }

    var sleepSecondsRemaining: Int? {
        guard case let .minutes(_, deadline) = sleepTimer else { return nil }
        let remaining = now().duration(to: deadline).components
        return max(0, Int(remaining.seconds) + (remaining.attoseconds > 0 ? 1 : 0))
    }

    func setSleep(minutes: Int) {
        clearSleep()
        guard minutes > 0 else { return }
        let minutes = min(minutes, 1440)
        let deadline = now().advanced(by: .seconds(minutes * 60))
        sleepTimer = .minutes(minutes, until: deadline)
        sleepTask = Task { [weak self] in
            do { try await ContinuousClock().sleep(until: deadline) } catch { return }
            guard !Task.isCancelled else { return }
            _ = self?.expireSleep()
        }
    }

    func sleepAtChapterEnd() {
        guard let end = edition.spokenChapterEnd(at: position) else { return }
        clearSleep()
        sleepTimer = .chapterEnd(end)
    }

    func clearSleep() {
        sleepTask?.cancel()
        sleepTask = nil
        sleepTimer = nil
    }

    private func expireSleep() -> Bool {
        guard case let .minutes(_, deadline) = sleepTimer, now() >= deadline else { return false }
        clearSleep()
        pause()
        return true
    }

    func interrupt() {
        guard isPlaying else { return }
        pause()
        message = "Playback interrupted. Play to resume."
    }
}
