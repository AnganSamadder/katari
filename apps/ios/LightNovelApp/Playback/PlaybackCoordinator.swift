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
    func speak(_ text: String, voiceID: String, rate: Double, started: (@MainActor @Sendable () -> Void)?,
               finished: @escaping @MainActor @Sendable (PlaybackResult) -> Void)
}

@MainActor @Observable
final class PlaybackCoordinator {
    typealias AudiobookLoader = @MainActor (Int) async throws -> PremiumGeneratedChapter?

    enum SleepTimer: Equatable {
        case minutes(Int, until: ContinuousClock.Instant)
        case chapterEnd(Int)
    }

    private enum PreviewSource {
        case voice(String, preparing: Bool)
        case cached(PremiumStoredClip)
    }

    private struct Preview {
        var source: PreviewSource
        let resumeBook: Bool
        let restartSkippingOpening: Bool?
        let started: ContinuousClock.Instant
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

    private(set) var premiumChapter: PremiumGeneratedChapter? {
        didSet {
            // A voice change while paused is not a seek. Capture the clip's
            // position before discarding its alignment. Device speech starts
            // a fresh sentence clock only when playback resumes.
            if oldValue != nil, premiumChapter == nil {
                heldSpeech = timeline.recordedElapsed(in: position, clip: clipIndex, seconds: clipOffset)
            }
            timeline.useRecording(premiumChapter)
            timingRevision += 1
            system?.publish()
        }
    }
    private var clipIndex = 0
    private(set) var clipOffset = 0.0

    var currentClip: PremiumNarrationClip? {
        guard !hasPreview, let chapter = premiumChapter, chapter.clips.indices.contains(clipIndex) else { return nil }
        return chapter.clips[clipIndex]
    }
    private var preview: Preview? {
        didSet {
            if let oldValue, preview == nil, let endedAt {
                self.endedAt = endedAt + (now() - oldValue.started)
            }
            system?.publish()
        }
    }
    var hasPreview: Bool { preview != nil }
    var previewVoiceID: String? {
        if case let .voice(id, _) = preview?.source { return id }
        return nil
    }
    var preparingVoiceID: String? {
        if case let .voice(id, true) = preview?.source { return id }
        return nil
    }
    var isPreviewingSample: Bool {
        if case .cached = preview?.source { return true }
        return false
    }

    private(set) var position: Int {
        didSet {
            if oldValue != position { heldSpeech = .zero }
            system?.publish()
        }
    }
    private(set) var pauseRevision = 0
    private(set) var seekRevision = 0
    private(set) var reachedBookEnd = false {
        didSet {
            guard oldValue != reachedBookEnd else { return }
            endedAt = reachedBookEnd ? now() : nil
        }
    }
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
    let listeningChapters: [ListeningChapter]
    var currentChapter: ListeningChapter? { listeningChapters.current(at: position) }
    // The player owns listening time even with the transcript off screen.
    @ObservationIgnored var listeningSequence: ListeningSequence?
    @ObservationIgnored private var timeline = NarrationTimeline()
    @ObservationIgnored private var playedOpening = false
    @ObservationIgnored private var speechStartedAt: ContinuousClock.Instant?
    @ObservationIgnored private var heldSpeech = Duration.zero
    @ObservationIgnored private var endedAt: ContinuousClock.Instant?
    @ObservationIgnored private var pendingRestart: Restart?
    private struct Restart {
        let passage: Int
        let seek: AudiobookTimeline.Target?
        let atEnd: Bool
        let chapter: PremiumGeneratedChapter?
        let clipIndex: Int
        let clipOffset: Double
        let timeline: NarrationTimeline
        let heldSpeech: Duration
        let endedAt: ContinuousClock.Instant?
        let playedOpening: Bool
        let hadStarted: Bool
        let explicitSeek: Bool
    }
    private(set) var timingRevision = 0
    private let output: any PlaybackOutput
    private let selectVoice: @MainActor () -> String?
    private let savePosition: (Int) -> Bool
    private let now: () -> ContinuousClock.Instant
    @ObservationIgnored private var sleepTask: Task<Void, Never>?
    @ObservationIgnored private(set) var system: PlaybackSystem?
    // Natural sentence and clip advances change generation without superseding a pending Play.
    @ObservationIgnored private(set) var playbackIntent = 0
    @ObservationIgnored private(set) var generation = 0
    @ObservationIgnored private var activeVoiceID: String?

    init(edition: Edition, position: Int, output: any PlaybackOutput, now: @escaping () -> ContinuousClock.Instant = { .now },
         selectVoice: @escaping @MainActor () -> String?, savePosition: @escaping (Int) -> Bool) {
        self.edition = edition
        listeningChapters = edition.listeningChapters
        let initial = min(max(0, position), max(0, edition.passages.count - 1))
        self.position = initial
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
            restoreAudiobook(timing: library.timing(for: recording.primary), timeline: AudiobookTimeline(recording, edition: edition),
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

    /// Keep measured passage lengths when switching to device speech without
    /// retaining the chapter's audio files.
    private func leaveRecording() {
        timeline.retainRecordingDurations()
        premiumChapter = nil
    }

    func restoreAudiobook(timing: NarrationTimeline.AudiobookTiming? = nil, timeline clock: AudiobookTimeline? = nil,
                          loader: @escaping AudiobookLoader) {
        if isPlaying || hasPreview { pause() }
        leaveRecording()
        pendingSeek = nil
        atRecordingEnd = false
        defer { system?.publish() }
        audiobookTimeline = clock
        audiobookLoader = loader
        if let clock { timeline.audiobookTiming = clock.interval }
        else { timeline.audiobookTiming = timing }
        needsDeviceVoice = false
        message = nil
    }

    func useAudiobook(timing: NarrationTimeline.AudiobookTiming? = nil, timeline clock: AudiobookTimeline? = nil,
                      loader: @escaping AudiobookLoader) {
        restoreAudiobook(timing: timing, timeline: clock, loader: loader)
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
        self.timeline.audiobookTiming = timeline?.interval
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
        leaveRecording()
        if resume { play(skipOpening: false) }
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
        if pendingRestart != nil, replacingChapter || preferenceChanged || selectVoice() != activeVoiceID {
            let skipOpening = position > 0
            pause()
            leaveRecording()
            playFromBeginning(skipOpening: skipOpening)
            return
        }
        leaveRecording()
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
        listeningSequence = nil
        audiobookLoader = nil
        audiobookTimeline = nil
        pendingSeek = nil
        timeline.audiobookTiming = nil
    }

    private nonisolated static var skipsOpening: Bool {
        UserDefaults.standard.object(forKey: "audio.skipOpening") as? Bool ?? true
    }

    func playFromBeginning(skipOpening: Bool = PlaybackCoordinator.skipsOpening) {
        guard edition.passages.indices.contains(position), !expireSleep() else { return }
        pause()
        let previous = Restart(passage: position, seek: pendingSeek, atEnd: atRecordingEnd, chapter: premiumChapter, clipIndex: clipIndex,
                               clipOffset: clipOffset, timeline: timeline, heldSpeech: heldSpeech, endedAt: endedAt,
                               playedOpening: playedOpening, hadStarted: hasStartedNarration, explicitSeek: hasExplicitPausedSeek)
        let story = edition.storyStart.flatMap { edition.passages.indices.contains($0) ? $0 : nil }
        pendingSeek = nil
        atRecordingEnd = false
        position = skipOpening ? story ?? 0 : 0
        if let chapter = premiumChapter, let start = clipLocation(position, in: chapter) {
            (clipIndex, clipOffset) = start
        } else {
            leaveRecording()
        }
        startAtSelectedPassage(restarting: previous)
    }

    private func startAtSelectedPassage(restarting previous: Restart?) {
        // A cached clip starts synchronously. Keep the saved place while an
        // audiobook part loads or a device voice is waiting for didStart.
        play(skipOpening: false)
        pendingRestart = previous
        if !isPlaying || premiumChapter != nil || speechStartedAt != nil {
            finishRestart(started: isPlaying)
        }
    }

    @discardableResult
    private func finishRestart(started: Bool) -> Bool {
        guard let previous = pendingRestart else { return true }
        pendingRestart = nil
        guard started, previous.passage == position || commitPosition(position) else {
            if isPlaying { pause() }
            if previous.chapter != nil, message == Self.chapterAudioFailure {
                message = "Couldn’t restart chapter audio. Your saved place was kept."
            }
            position = previous.passage
            pendingSeek = previous.seek
            atRecordingEnd = previous.atEnd
            premiumChapter = previous.chapter
            clipIndex = previous.clipIndex
            clipOffset = previous.clipOffset
            timeline = previous.timeline
            timeline.rate = rate
            heldSpeech = previous.heldSpeech
            reachedBookEnd = previous.endedAt != nil
            endedAt = previous.endedAt
            playedOpening = previous.playedOpening
            hasStartedNarration = previous.hadStarted
            hasExplicitPausedSeek = previous.explicitSeek
            system?.publish()
            return false
        }
        if case .chapterEnd = sleepTimer { clearSleep() }
        playedOpening = position < (edition.storyStart ?? 0)
        seekRevision += 1
        return true
    }

    func play(skipOpening: Bool = PlaybackCoordinator.skipsOpening) {
        guard !isPlaying, edition.passages.indices.contains(position), !expireSleep() else { return }
        if let restart = preview?.restartSkippingOpening {
            playFromBeginning(skipOpening: restart)
            return
        }
        reachedBookEnd = false
        playbackIntent += 1
        // Output can reject a clip or voice synchronously and pause during startup.
        defer {
            if isPlaying {
                hasStartedNarration = true
                // A tap later in the same session must retain the time of
                // credits the listener explicitly chose to play.
                if premiumChapter != nil, position < (edition.storyStart ?? 0) { playedOpening = true }
            }
        }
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
        if skipOpening, !hasStartedNarration, !hasExplicitPausedSeek,
           let start = edition.storyStart, start > position, edition.passages.indices.contains(start) {
            guard commitPosition(start) else {
                output.deactivate()
                return
            }
            if case .chapterEnd = sleepTimer { sleepAtChapterEnd() }
        }
        activeVoiceID = voiceID
        isPlaying = true
        message = nil
        speak(voiceID: voiceID)
    }

    @discardableResult
    func playPremiumChapter(_ chapter: PremiumGeneratedChapter, ifCurrent intent: Int) -> Bool {
        guard intent == playbackIntent else { return false }
        guard edition.id == chapter.editionID, let start = clipLocation(position, in: chapter), !expireSleep() else { return false }
        // A matching recording may arrive before device speech starts. Keep
        // the requested passage and let this output settle the original save.
        let restart = pendingRestart
        pendingRestart = nil
        // The replacement begins at the passage validated above.
        stopOutput(deactivate: true)
        deselectAudiobook()
        timeline.audiobookTiming = nil
        (clipIndex, clipOffset) = start
        premiumChapter = chapter
        startAtSelectedPassage(restarting: restart)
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
            guard self.isPlaying, self.finishRestart(started: true) else { return }
            if self.position < (self.edition.storyStart ?? 0) { self.playedOpening = true }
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
                // A rejected first clip rolls back to the previous part in pause().
                let restarting = self.pendingRestart != nil
                self.pause()
                if !restarting { self.leaveRecording() }
                self.message = self.isUsingAudiobook ? "Audiobook stopped. Play to try again." : Self.chapterAudioFailure
                return
            }
            let nextClip = self.clipIndex + 1
            if chapter.clips.indices.contains(nextClip), let next = chapter.clips[nextClip].timings.first {
                // The new file can begin with silence. Keep the preceding
                // passage until the first mark, unless the sleep timer stops here.
                let leadIn = next.start > 0 && self.sleepTimer != .chapterEnd(next.passage)
                guard self.saveClipPosition(leadIn ? last.passage : next.passage, in: chapter) else { return }
                self.clipIndex = nextClip
                self.clipOffset = 0
                self.startClip(chapter)
            } else {
                self.timeline.retainRecordingDurations()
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
                    self.play()
                } else {
                    guard self.saveClipPosition(last.passage, in: chapter) else { return }
                    self.pause()
                    self.clearSleep()
                    self.atRecordingEnd = self.audiobookTimeline != nil
                    self.system?.publish()
                    self.message = next == self.edition.passages.count ? "End of book" : "End of recording"
                    self.reachedBookEnd = next == self.edition.passages.count
                    self.premiumChapter = nil
                }
            }
        }
    }

    @discardableResult
    private func saveClipPosition(_ passage: Int, in chapter: PremiumGeneratedChapter) -> Bool {
        // One recorded file can straddle a chapter heading recovered inside a
        // spine item. A progress callback can also skip over that heading.
        let stop: Int?
        if case let .chapterEnd(end) = sleepTimer, passage >= end { stop = end }
        else { stop = nil }
        let target = stop ?? passage
        let saved = target == position || commitPosition(target)
        guard !saved || stop != nil else { return true }
        if isPlaying { stopOutput(deactivate: true) }
        if saved { clearSleep() }
        // Resume at the heading or retry from the last successfully saved passage.
        if let saved = clipLocation(position, in: chapter) { (clipIndex, clipOffset) = saved }
        else { premiumChapter = nil }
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
        guard let token = startPreview(.voice(id, preparing: true)) else { return }
        output.speak(sample, voiceID: id, rate: rate, started: { [weak self] in
            guard let self, self.generation == token, self.preparingVoiceID == id else { return }
            self.preview?.source = .voice(id, preparing: false)
        }) { [weak self] result in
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
        let restart = pendingRestart.map { _ in position > 0 } ?? preview?.restartSkippingOpening
        needsDeviceVoice = false
        if isPlaying || hasPreview {
            stopOutput(deactivate: false)
        } else if !activateOutput() {
            return nil
        }
        message = nil
        playbackIntent += 1
        preview = Preview(source: source, resumeBook: resumeBook, restartSkippingOpening: restart, started: now())
        return generation
    }

    /// Finish restoring the book before capturing intent for an asynchronous chapter start.
    func beginChapterRequest() -> Int {
        stopCachedPreview()
        return playbackIntent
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

    /// Sample only at a passage, seek, setting change or scheduled picture
    /// boundary. A delayed view update can therefore skip directly to "now".
    func synchronize(_ sequence: inout ListeningSequence, timing: ListeningSequence.Timing, skipOpening: Bool) {
        let instant = now()
        let elapsed: Duration
        if let endedAt {
            elapsed = (preview?.started ?? instant) - endedAt
        } else if premiumChapter != nil {
            let seconds = isPlaying ? output.clipTime ?? clipOffset : clipOffset
            elapsed = timeline.recordedElapsed(in: position, clip: clipIndex, seconds: seconds)
        } else {
            elapsed = speechStartedAt.map { instant - $0 } ?? heldSpeech
        }
        let running = reachedBookEnd || (isPlaying && (premiumChapter != nil || speechStartedAt != nil))
        sequence.update(position: reachedBookEnd ? edition.passages.count : position, elapsed: elapsed,
                        playing: running && !hasPreview, timing: timing,
                        skipOpening: skipOpening && !playedOpening, now: instant) { passage in
            timeline.duration(at: passage, in: edition.passages)
        }
    }

    private func acceptSpeech(voiceID: String) {
        // Preparing or rejecting a voice must leave the paused picture alone.
        timeline.useVoice(voiceID)
        heldSpeech = .zero
        if position < (edition.storyStart ?? 0) { playedOpening = true }
    }

    private func speak(voiceID: String) {
        generation += 1
        let token = generation
        speechStartedAt = nil
        output.speak(edition.passages[position].spokenText, voiceID: voiceID, rate: rate, started: { [weak self] in
            guard let self, self.generation == token, !self.expireSleep(), self.finishRestart(started: true) else { return }
            self.acceptSpeech(voiceID: voiceID)
            self.speechStartedAt = self.now()
            self.timingRevision += 1
        }) { [weak self] result in
            guard let self, self.generation == token, !self.expireSleep() else { return }
            let success = result == .completed
            if self.pendingRestart != nil {
                guard success else {
                    self.pause()
                    self.message = "Couldn’t restart narration. Your saved place was kept."
                    return
                }
                guard self.finishRestart(started: true) else { return }
            }
            if success {
                if let start = self.speechStartedAt {
                    self.timeline.completed(self.position, in: self.now() - start)
                } else {
                    self.acceptSpeech(voiceID: voiceID)
                }
            }
            let next = self.position + 1
            if success, self.sleepTimer == .chapterEnd(next), self.edition.passages.indices.contains(next) {
                self.clearSleep()
                self.pause()
                self.commitPosition(next)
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
                self.reachedBookEnd = success
            }
        }
    }

    func pause() {
        let chapter = isPlaying && preview == nil ? premiumChapter : nil
        stopOutput(deactivate: true)
        // The output can cross a sentence after its last progress callback.
        // Resolve the paused offset exactly as a scrub to that time would.
        if let chapter, chapter === premiumChapter,
           let mark = currentClip?.timings.last(where: { $0.start <= clipOffset }), mark.passage > position {
            saveClipPosition(mark.passage, in: chapter)
        }
    }

    private func stopOutput(deactivate: Bool) {
        playbackIntent += 1
        if let start = speechStartedAt {
            heldSpeech = now() - start
            speechStartedAt = nil
        }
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
        finishRestart(started: false)
    }

    private static let positionSaveFailure = "Your reading position could not be saved. Please try again."
    private static let chapterAudioFailure = "Chapter audio stopped. Play to continue with device voice."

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
    func seek(to index: Int, restartCurrent: Bool = false) -> Bool {
        seek(to: index, target: nil, restartCurrent: restartCurrent)
    }

    @discardableResult
    private func seek(to index: Int, target: AudiobookTimeline.Target?, restartCurrent: Bool = false) -> Bool {
        guard edition.passages.indices.contains(index) else { return false }
        let previous = position
        let reposition = index != position || restartCurrent || target != nil
        let resume = isPlaying && reposition
        // A line tap replaces the current utterance, not the audio session.
        // Relinquish the session if saving or starting its replacement fails.
        defer { if resume && !isPlaying { output.deactivate() } }
        if reposition {
            stopOutput(deactivate: !resume)
            if index != position, !commitPosition(index) { return false }
            pendingSeek = target
            atRecordingEnd = false
            message = nil
            if let chapter = premiumChapter {
                if let location = clipLocation(index, in: chapter) {
                    (clipIndex, clipOffset) = location
                    if let target { clipOffset = target.secondsInClip }
                    pendingSeek = nil
                } else { leaveRecording() }
            }
        } else {
            if preview != nil { pause() }
            if message == Self.positionSaveFailure { message = nil }
        }
        reachedBookEnd = false
        if case .chapterEnd = sleepTimer,
           target == nil || sleepBoundary(at: previous) != sleepBoundary(at: index) { clearSleep() }
        if reposition {
            if !isUsingAudiobook { timeline.audiobookTiming = nil }
            heldSpeech = .zero
            seekRevision += 1
        }
        hasExplicitPausedSeek = !isPlaying && !resume
        if resume { play(skipOpening: false) }
        if !isPlaying { system?.publish() }
        return true
    }

    func seekClip(to seconds: Double, in url: URL) {
        guard seconds.isFinite, let clip = currentClip, clip.url == url,
              let first = clip.timings.first, !expireSleep() else { return }
        let target = min(clip.duration.nextDown, max(first.start, seconds))
        let passage = clip.timings.last(where: { $0.start <= target })?.passage ?? first.passage
        let previousChapter = currentChapter
        if passage != position, !commitPosition(passage) {
            stopOutput(deactivate: true)
            return
        }
        if case .chapterEnd = sleepTimer, currentChapter != previousChapter { clearSleep() }
        playbackIntent += 1
        seekRevision += 1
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
        let resume = isPlaying && !isLoadingAudiobook
        let restartSkippingOpening = resume ? pendingRestart.map { _ in position > 0 } : nil
        if resume { pause() }
        rate = newRate
        timeline.rate = newRate
        timingRevision += 1
        if let restartSkippingOpening {
            playFromBeginning(skipOpening: restartSkippingOpening)
        } else if resume {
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
        guard edition.passages.indices.contains(position) else { return }
        // A chapter may span more than one publisher file. Stop at the next
        // destination the listener can choose, even across those internal splits.
        let end: Int
        if let boundary = audiobookTimeline?.chapterEnd(at: position) {
            end = boundary
        } else if currentChapter != nil {
            end = listeningChapters.first { $0.start > position }?.start ?? edition.passages.endIndex
        } else if let boundary = edition.spokenChapterEnd(at: position) {
            end = boundary
        } else {
            return
        }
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
