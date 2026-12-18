import Foundation

/// Local passage durations for the illustration timeline. Successful speech
/// replaces estimates. Neither book text nor audio files are retained.
struct NarrationTimeline {
    typealias AudiobookTiming = @MainActor (Int) -> Range<Double>?

    // A paused voice change keeps the picture until a new seek or narration
    // begins. Looking at a picture never turns an unheard part into history.
    var audiobookTiming: AudiobookTiming?
    private var speech: [Int: Duration] = [:]
    private var voice: String?
    private var recording: Recording?
    private var recordedRanges: [Int: Range<Double>] = [:]
    var rate = 1.0 {
        didSet {
            guard rate != oldValue else { return }
            speech.removeAll()
        }
    }

    mutating func useVoice(_ id: String) {
        recording = nil
        audiobookTiming = nil
        if voice != id {
            speech.removeAll()
            voice = id
        }
    }

    mutating func completed(_ index: Int, in duration: Duration) {
        guard duration > .zero else { return }
        speech[index] = duration
        recordedRanges[index] = nil
    }

    mutating func useRecording(_ chapter: PremiumGeneratedChapter?) {
        recording = chapter.map { Recording(clips: $0.clips) }
    }

    /// Both a jump and a natural handoff keep timing without holding the audio.
    mutating func retainRecordingDurations() {
        guard let recording else { return }
        for index in recording.passages.keys {
            recordedRanges[index] = recording.interval(at: index)
            speech[index] = nil
        }
    }

    func recordedElapsed(in passage: Int, clip: Int, seconds: Double) -> Duration {
        guard let recording, recording.clips.indices.contains(clip),
              let start = recording.passages[passage] else { return .zero }
        return max(.zero, timestamp(recording.clips[clip] + seconds) - timestamp(start))
    }

    // Subtract aligned timestamps on one clock. Rounding the two sides of a
    // split separately can leave a paused scrub a fraction short of its cue.
    private func timestamp(_ seconds: Double) -> Duration {
        .nanoseconds((seconds / rate * 1_000_000_000).rounded())
    }

    @MainActor
    mutating func duration(at index: Int, in passages: [Passage]) -> Duration {
        if let interval = recording?.interval(at: index) ?? audiobookTiming?(index) ?? recordedRanges[index] {
            return timestamp(interval.upperBound) - timestamp(interval.lowerBound)
        }
        if let cached = speech[index] { return cached }
        let estimate = Duration.seconds(Self.estimate(passages[index].spokenText) / rate)
        speech[index] = estimate
        return estimate
    }

    /// The first alignment wins when a sentence spans multiple recordings.
    /// Later fragments still contribute their time, including any leading gap.
    private struct Recording {
        var passages: [Int: Double] = [:]
        var clips: [Double] = []
        var end = 0.0

        init(clips: [PremiumNarrationClip]) {
            for clip in clips {
                self.clips.append(end)
                for mark in clip.timings where passages[mark.passage] == nil {
                    passages[mark.passage] = end + mark.start
                }
                end += clip.duration
            }
        }

        func interval(at index: Int) -> Range<Double>? {
            guard let start = passages[index] else { return nil }
            return start..<(passages[index + 1] ?? end)
        }
    }

    /// Device voices don't provide a duration for lines they haven't spoken.
    /// Count spoken words and unspaced Japanese/Chinese characters separately.
    private static func estimate(_ text: String) -> Double {
        var seconds = 0.0
        var inWord = false
        for scalar in text.unicodeScalars {
            if scalar.properties.isIdeographic || (0x3040...0x30FF).contains(scalar.value)
                || (0xFF66...0xFF9F).contains(scalar.value) {
                seconds += 0.16
                inWord = false
            } else if scalar.properties.isAlphabetic || scalar.properties.numericType != nil {
                if !inWord { seconds += 0.36 }
                inWord = true
            } else if scalar != "'" && scalar != "’" {
                if ",;:、，。！？.!?".unicodeScalars.contains(scalar) { seconds += 0.15 }
                inWord = false
            }
        }
        return max(0.35, seconds)
    }
}
