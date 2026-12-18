import AVFoundation
import Observation

enum PlaybackResult { case completed, cancelled, unavailable }

@MainActor @Observable
final class BookPlaybackSession {
    private(set) var player: PlaybackCoordinator?

    func existingPlayer(for edition: Edition) -> PlaybackCoordinator? {
        guard let player, player.edition.id == edition.id,
              player.edition.renditionVersion == edition.renditionVersion else { return nil }
        return player
    }

    func setBookVoice(_ id: String?, for edition: Edition, store: LibraryStore) {
        let player = existingPlayer(for: edition)
        let changed = store.voice(in: edition) != id
        guard store.setVoice(id, in: edition), changed || player?.isUsingAudiobook == true else { return }
        player?.didApplyVoice(preferenceChanged: changed)
    }

    func removeBook(_ edition: Edition, from store: LibraryStore) throws {
        try store.remove(edition)
        if player?.edition.id == edition.id { close() }
    }

    func prepare(_ edition: Edition, store: LibraryStore, privateLockScreen: Bool) -> PlaybackCoordinator {
        if let existing = existingPlayer(for: edition) { return existing }
        close()
        let next = PlaybackCoordinator(edition: edition, store: store)
        next.connectSystem(title: store.title(for: edition), privateLockScreen: privateLockScreen)
        player = next
        return next
    }

    func close() {
        player?.close()
        player = nil
    }

    isolated deinit { player?.close() }
}

@MainActor
protocol PlaybackOutput: AnyObject {
    func activate() throws
    func deactivate()
    func stop()
    var clipTime: Double? { get }
    func previewClip(_ url: URL, finished: @escaping @MainActor @Sendable (PlaybackResult) -> Void)
    func playClip(_ url: URL, at seconds: Double, rate: Double, progress: @escaping @MainActor @Sendable (Double) -> Void,
                  finished: @escaping @MainActor @Sendable (Bool) -> Void)
    func speak(_ text: String, voiceID: String, rate: Double, finished: @escaping @MainActor @Sendable (PlaybackResult) -> Void)
}

@MainActor @Observable
final class PlaybackCoordinator {
    typealias AudiobookLoader = @MainActor (Int) async throws -> PremiumGeneratedChapter?

    enum SleepTimer: Equatable {
        case minutes(Int, until: ContinuousClock.Instant)
        case chapterEnd(Int)
    }

    private enum PreviewSource {
        case voice(String)
        case cached(PremiumStoredClip)
    }

    private struct Preview {
        let source: PreviewSource
        let resumeBook: Bool
    }

    private var audiobookLoader: AudiobookLoader?
    private(set) var audiobookTimeline: AudiobookTimeline?
    private var pendingSeek: AudiobookTimeline.Target?
    private var atRecordingEnd = false

    var audiobookFrame: Int? {
        guard !hasPreview else { return nil }
        if atRecordingEnd, let timeline = audiobookTimeline { return timeline.frames }
        let seconds = currentClip == nil ? pendingSeek?.secondsInClip : clipOffset
        return audiobookTimeline?.frame(at: position, secondsInClip: seconds)
    }
    private var audiobookTask: Task<Void, Never>?
    @ObservationIgnored var onDeselectAudiobook: (() -> Void)?
    var isUsingAudiobook: Bool { audiobookLoader != nil }
    var isLoadingAudiobook: Bool { audiobookTask != nil }

    private(set) var premiumChapter: PremiumGeneratedChapter? { didSet { system?.publish() } }
    private var clipIndex = 0
    private(set) var clipOffset = 0.0

    var currentClip: PremiumNarrationClip? {
        guard !hasPreview, let chapter = premiumChapter, chapter.clips.indices.contains(clipIndex) else { return nil }
        return chapter.clips[clipIndex]
    }
    private var preview: Preview? { didSet { system?.publish() } }
    var hasPreview: Bool { preview != nil }
    var previewVoiceID: String? {
        if case let .voice(id) = preview?.source { return id }
        return nil
    }
    var isPreviewingSample: Bool {
        if case .cached = preview?.source { return true }
        return false
    }

    private(set) var position: Int { didSet { system?.publish() } }
    private(set) var pauseRevision = 0
    private(set) var hasStartedNarration = false
    private(set) var hasExplicitPausedSeek = false
    private(set) var isPlaying = false {
        didSet {
            guard isPlaying != oldValue else { return }
            hasExplicitPausedSeek = false
            if !isPlaying { pauseRevision += 1 }
            system?.publish()
        }
    }
    private(set) var rate = 1.0
    private(set) var sleepTimer: SleepTimer?
    private(set) var message: String?
    private(set) var needsDeviceVoice = false

    let edition: Edition
    private let output: any PlaybackOutput
    private let selectVoice: @MainActor () -> String?
    private let savePosition: (Int) -> Bool
    private let now: () -> ContinuousClock.Instant
    @ObservationIgnored private var sleepTask: Task<Void, Never>?
    @ObservationIgnored private(set) var system: PlaybackSystem?
    @ObservationIgnored private(set) var generation = 0
    @ObservationIgnored private var activeVoiceID: String?

    init(edition: Edition, position: Int, output: any PlaybackOutput, now: @escaping () -> ContinuousClock.Instant = { .now },
         selectVoice: @escaping @MainActor () -> String?, savePosition: @escaping (Int) -> Bool) {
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
        let library = AudiobookLibrary.shared
        onDeselectAudiobook = { library.deselect(edition) }
        if let recording = library.selectedRecording(for: edition) {
            restoreAudiobook(timeline: AudiobookTimeline(recording, edition: edition),
                              loader: library.loader(recording.primary, edition: edition, api: AudiobookEnvironment.api))
        }
    }

    static func compatibleVoices(language: String) -> [AVSpeechSynthesisVoice] {
        let code = language.replacingOccurrences(of: "_", with: "-").lowercased().split(separator: "-").first
        return AVSpeechSynthesisVoice.speechVoices().filter {
            $0.language.lowercased().split(separator: "-").first == code
        }
    }

    static func voiceChoices(language: String) -> [AVSpeechSynthesisVoice] {
        let preferred = AVSpeechSynthesisVoice(language: language.replacingOccurrences(of: "_", with: "-"))?.identifier
        return compatibleVoices(language: language).sorted {
            if ($0.identifier == preferred) != ($1.identifier == preferred) { return $0.identifier == preferred }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    func restoreAudiobook(timeline: AudiobookTimeline? = nil, loader: @escaping AudiobookLoader) {
        if isPlaying || hasPreview { pause() }
        premiumChapter = nil
        pendingSeek = nil
        atRecordingEnd = false
        defer { system?.publish() }
        audiobookTimeline = timeline
        audiobookLoader = loader
        needsDeviceVoice = false
        message = nil
    }

    func useAudiobook(timeline: AudiobookTimeline? = nil, loader: @escaping AudiobookLoader) {
        restoreAudiobook(timeline: timeline, loader: loader)
        play()
    }

    func updateRecording(from previous: AudiobookLibrary.Recording, to current: AudiobookLibrary.Recording,
                         loader: @escaping AudiobookLoader) {
        guard isUsingAudiobook else { return }
        audiobookLoader = loader
        if previous.segments.map(\.id) == current.segments.map(\.id) { return }
        let timeline = AudiobookTimeline(current, edition: edition)
        let old = previous.segment(at: position)
        let new = current.segment(at: position)
        defer { system?.publish() }
        audiobookTimeline = timeline
        if atRecordingEnd, current.range.contains(position + 1) {
            atRecordingEnd = false
            _ = seek(to: position + 1)
            return
        }
        if case .chapterEnd = sleepTimer { sleepAtChapterEnd() }
        // Appending a chapter must not stop the current one. When an excerpt
        // is superseded, its file clock is no longer valid for the next seek.
        guard old?.id != new?.id else { return }
        let resume = isPlaying
        if resume { pause() }
        pendingSeek = nil
        premiumChapter = nil
        if resume { play() }
    }

    private func deselectAudiobook() {
        guard isUsingAudiobook else { return }
        audiobookLoader = nil
        audiobookTimeline = nil
        pendingSeek = nil
        atRecordingEnd = false
        onDeselectAudiobook?()
    }

    func useDeviceNarration() {
        didApplyVoice(preferenceChanged: false)
    }

    func didApplyVoice(preferenceChanged: Bool) {
        let replacingChapter = premiumChapter != nil || isUsingAudiobook
        deselectAudiobook()
        premiumChapter = nil
        if preview != nil {
            needsDeviceVoice = false
            message = nil
            stopPreview()
            return
        }
        guard replacingChapter || preferenceChanged || needsDeviceVoice || (isPlaying && selectVoice() != activeVoiceID) else { return }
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
        premiumChapter = nil
        audiobookLoader = nil
        audiobookTimeline = nil
        pendingSeek = nil
    }

    func play() {
        guard !isPlaying, edition.passages.indices.contains(position), !expireSleep() else { return }
        // Output can reject a clip or voice synchronously and pause during startup.
        defer { if isPlaying { hasStartedNarration = true } }
        let replacingPreview = preview != nil
        if replacingPreview { stopOutput(deactivate: false) }
        if premiumChapter != nil || isUsingAudiobook {
            guard replacingPreview || activateOutput() else { return }
            atRecordingEnd = false
            needsDeviceVoice = false
            message = nil
            isPlaying = true
            if let premiumChapter { startClip(premiumChapter) }
            else if let audiobookLoader { loadAudiobook(audiobookLoader) }
            return
        }
        guard let voiceID = selectVoice() else {
            if replacingPreview { output.deactivate() }
            needsDeviceVoice = true
            message = "No compatible device voice is installed for \(edition.language)."
            return
        }
        needsDeviceVoice = false
        guard replacingPreview || activateOutput() else { return }
        activeVoiceID = voiceID
        isPlaying = true
        message = nil
        speak(voiceID: voiceID)
    }

    @discardableResult
    func playPremiumChapter(_ chapter: PremiumGeneratedChapter) -> Bool {
        guard edition.id == chapter.editionID, let start = clipLocation(position, in: chapter), !expireSleep() else { return false }
        pause()
        deselectAudiobook()
        (clipIndex, clipOffset) = start
        premiumChapter = chapter
        play()
        return isPlaying
    }

    private func loadAudiobook(_ loader: @escaping AudiobookLoader) {
        // Keep transport controls active while loading. A cancelled loader may still return audio.
        generation += 1
        let token = generation
        audiobookTask = Task { [weak self, position] in
            guard !Task.isCancelled else { return }
            let chapter = try? await loader(position)
            guard let self, self.generation == token, !self.expireSleep() else { return }
            self.audiobookTask = nil
            guard let chapter, chapter.editionID == self.edition.id,
                  let start = self.clipLocation(position, in: chapter) else {
                self.pause()
                self.message = "This passage is unavailable in the audiobook. Try again or choose a device voice."
                return
            }
            (self.clipIndex, self.clipOffset) = start
            if let seek = self.pendingSeek, seek.passage == position {
                let clip = chapter.clips[start.0]
                let end = clip.timings.first(where: { $0.passage > position })?.start ?? clip.duration
                if seek.secondsInClip >= start.1, seek.secondsInClip < end { self.clipOffset = seek.secondsInClip }
            }
            self.pendingSeek = nil
            self.premiumChapter = chapter
            self.startClip(chapter)
        }
    }

    private func clipLocation(_ passage: Int, in chapter: PremiumGeneratedChapter) -> (Int, Double)? {
        for (index, clip) in chapter.clips.enumerated() {
            if let timing = clip.timings.first(where: { $0.passage == passage }) { return (index, timing.start) }
        }
        return nil
    }

    private func startClip(_ chapter: PremiumGeneratedChapter) {
        let clip = chapter.clips[clipIndex]
        generation += 1
        let token = generation
        system?.publish()
        output.playClip(clip.url, at: clipOffset, rate: rate) { [weak self] seconds in
            guard let self, self.generation == token, !self.expireSleep(), seconds.isFinite,
                  seconds >= 0, seconds < clip.duration else { return }
            self.clipOffset = seconds
            if let timing = clip.timings.last(where: { $0.start <= seconds }), timing.passage != self.position {
                self.saveClipPosition(timing.passage, in: chapter)
            }
        } finished: { [weak self, weak chapter] success in
            guard let self, let chapter, self.generation == token, !self.expireSleep() else { return }
            guard success, let last = clip.timings.last else {
                self.pause()
                self.premiumChapter = nil
                self.message = self.isUsingAudiobook ? "Audiobook stopped. Play to try again."
                    : "Chapter audio stopped. Play to continue with device voice."
                return
            }
            let nextClip = self.clipIndex + 1
            if chapter.clips.indices.contains(nextClip), let next = chapter.clips[nextClip].timings.first {
                guard self.saveClipPosition(next.passage, in: chapter) else { return }
                self.clipIndex = nextClip
                self.clipOffset = 0
                self.startClip(chapter)
            } else {
                let next = last.passage + 1
                if self.edition.passages.indices.contains(next), self.audiobookTimeline?.passages.upperBound != next {
                    guard self.saveClipPosition(next, in: chapter) else { return }
                    if let loader = self.audiobookLoader, self.sleepTimer != .chapterEnd(next) {
                        self.premiumChapter = nil
                        self.loadAudiobook(loader)
                        return
                    }
                    self.pause()
                    self.premiumChapter = nil
                    if self.sleepTimer == .chapterEnd(next) { self.clearSleep() } else { self.play() }
                } else {
                    guard self.saveClipPosition(last.passage, in: chapter) else { return }
                    self.pause()
                    self.premiumChapter = nil
                    self.clearSleep()
                    self.atRecordingEnd = self.audiobookTimeline != nil
                    self.system?.publish()
                    self.message = next == self.edition.passages.count ? "End of book" : "End of recording"
                }
            }
        }
    }

    @discardableResult
    private func saveClipPosition(_ passage: Int, in chapter: PremiumGeneratedChapter) -> Bool {
        guard passage != position, !commitPosition(passage) else { return true }
        pause()
        // Retry from the last saved passage, including after the final clip.
        if let saved = clipLocation(position, in: chapter) { (clipIndex, clipOffset) = saved }
        system?.publish()
        return false
    }

    private func activateOutput() -> Bool {
        do {
            try output.activate()
            return true
        } catch {
            message = "Audio output is unavailable. Play to try again."
            return false
        }
    }

    func previewVoice(_ id: String) {
        guard !expireSleep() else { return }
        let language = edition.language.lowercased().split { $0 == "-" || $0 == "_" }.first
        let sample: String
        switch language {
        case "ja": sample = "静かな朝、窓から柔らかな光が差し込みました。"
        case "en": sample = "On a quiet morning, soft light came through the window."
        default:
            guard edition.passages.indices.contains(position) else { return }
            sample = String(edition.passages[position].spokenText.prefix(120))
            guard !sample.isEmpty else { return }
        }
        guard let token = startPreview(.voice(id)) else { return }
        output.speak(sample, voiceID: id, rate: rate) { [weak self] result in
            guard let self, self.generation == token, !self.expireSleep() else { return }
            switch result {
            case .completed:
                self.stopVoicePreview()
            case .cancelled:
                self.interrupt()
            case .unavailable:
                self.stopVoicePreview()
                if self.message == nil { self.message = "This voice could not be previewed." }
            }
        }
    }

    func previewCachedSample(_ file: PremiumStoredClip) {
        guard file.editionID == edition.id, !expireSleep(), let token = startPreview(.cached(file)) else { return }
        output.previewClip(file.clip.url) { [weak self] result in
            guard let self, self.generation == token, !self.expireSleep() else { return }
            if result == .cancelled {
                self.interrupt()
            } else {
                self.stopCachedPreview()
                if result == .unavailable && self.message == nil { self.message = "The cached sample could not be played." }
            }
        }
    }

    private func startPreview(_ source: PreviewSource) -> Int? {
        let resumeBook = isPlaying || preview?.resumeBook == true
        needsDeviceVoice = false
        if isPlaying || hasPreview {
            stopOutput(deactivate: false)
        } else if !activateOutput() {
            return nil
        }
        message = nil
        preview = Preview(source: source, resumeBook: resumeBook)
        return generation
    }

    func stopCachedPreview() {
        if isPreviewingSample { stopPreview() }
    }

    func stopVoicePreview() {
        if previewVoiceID != nil { stopPreview() }
    }

    private func stopPreview() {
        guard let preview else { return }
        if preview.resumeBook { play() } else { pause() }
    }

    private func speak(voiceID: String) {
        generation += 1
        let token = generation
        output.speak(edition.passages[position].spokenText, voiceID: voiceID, rate: rate) { [weak self] result in
            guard let self, self.generation == token, !self.expireSleep() else { return }
            let success = result == .completed
            let next = self.position + 1
            if success, self.sleepTimer == .chapterEnd(next) {
                self.clearSleep()
                self.pause()
                self.commitPosition(min(next, self.edition.passages.count - 1))
            } else if success, self.edition.passages.indices.contains(next) {
                guard self.commitPosition(next) else {
                    self.pause()
                    return
                }
                self.speak(voiceID: voiceID)
            } else {
                if success { self.clearSleep() }
                self.pause()
                self.message = success ? "End of book" : "Device speech stopped. Play to try again."
            }
        }
    }

    func pause() {
        stopOutput(deactivate: true)
    }

    private func stopOutput(deactivate: Bool) {
        if let chapter = premiumChapter, chapter.clips.indices.contains(clipIndex), let time = output.clipTime,
           time >= 0 && time < chapter.clips[clipIndex].duration { clipOffset = time }
        generation += 1
        audiobookTask?.cancel()
        audiobookTask = nil
        if preview != nil { preview = nil }
        activeVoiceID = nil
        isPlaying = false
        output.stop()
        if deactivate { output.deactivate() }
    }

    private static let positionSaveFailure = "Your reading position could not be saved. Please try again."

    @discardableResult
    private func commitPosition(_ index: Int) -> Bool {
        guard savePosition(index) else {
            message = Self.positionSaveFailure
            return false
        }
        position = index
        message = nil
        return true
    }

    @discardableResult
    func seekAudiobook(toFrame frame: Int, in timelineID: UUID) -> Bool {
        guard let timeline = audiobookTimeline, timeline.id == timelineID,
              isUsingAudiobook, !hasPreview, !expireSleep() else { return false }
        let target = timeline.target(at: frame)
        if let clip = currentClip, clip.timings.contains(where: { $0.passage == target.passage }) {
            seekClip(to: target.secondsInClip, in: clip.url)
            return position == target.passage
        }
        return seek(to: target.passage, target: target)
    }

    @discardableResult
    func seek(to index: Int) -> Bool { seek(to: index, target: nil) }

    @discardableResult
    private func seek(to index: Int, target: AudiobookTimeline.Target?) -> Bool {
        guard edition.passages.indices.contains(index) else { return false }
        let reposition = index != position || target != nil
        let resume = isPlaying && reposition
        let previous = position
        if reposition {
            pause()
            if index != position, !commitPosition(index) { return false }
            pendingSeek = target
            atRecordingEnd = false
            message = nil
            if let chapter = premiumChapter {
                if let location = clipLocation(index, in: chapter) {
                    (clipIndex, clipOffset) = location
                    if let target { clipOffset = target.secondsInClip }
                    pendingSeek = nil
                } else { premiumChapter = nil }
            }
        } else {
            if preview != nil { pause() }
            if message == Self.positionSaveFailure { message = nil }
        }
        if case .chapterEnd = sleepTimer,
           target == nil || sleepBoundary(at: previous) != sleepBoundary(at: index) { clearSleep() }
        hasExplicitPausedSeek = !isPlaying && !resume
        if resume { play() }
        if !isPlaying { system?.publish() }
        return true
    }

    func seekClip(to seconds: Double, in url: URL) {
        guard seconds.isFinite, let clip = currentClip, clip.url == url,
              let first = clip.timings.first, !expireSleep() else { return }
        let target = min(clip.duration.nextDown, max(first.start, seconds))
        let passage = clip.timings.last(where: { $0.start <= target })?.passage ?? first.passage
        let previous = position
        if passage != position, !commitPosition(passage) {
            pause()
            return
        }
        if case .chapterEnd = sleepTimer,
           sleepBoundary(at: previous) != sleepBoundary(at: passage) { clearSleep() }
        clipOffset = target
        message = nil
        hasExplicitPausedSeek = !isPlaying
        if isPlaying, let premiumChapter {
            startClip(premiumChapter)
        } else {
            system?.publish()
        }
    }

    static let speedPresets = [0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2]

    static func boundedRate(_ value: Double) -> Double? {
        value.isFinite ? min(2, max(0.5, value)) : nil
    }

    func setRate(_ value: Double) {
        guard let newRate = Self.boundedRate(value), newRate != rate else { return }
        rate = newRate
        if isPlaying && !isLoadingAudiobook {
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

    private func sleepBoundary(at passage: Int) -> Int? {
        audiobookTimeline?.chapterEnd(at: passage) ?? edition.spokenChapterEnd(at: passage)
    }

    func sleepAtChapterEnd() {
        guard let end = sleepBoundary(at: position) else { return }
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
        guard isPlaying || preview != nil else { return }
        pause()
        message = "Playback interrupted. Play to resume."
    }
}
