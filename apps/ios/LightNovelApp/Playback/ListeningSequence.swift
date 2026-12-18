import Foundation

/// Project the narration playhead onto the book’s illustrations. The time
/// spent loading, inspecting or displaying a picture never determines its slot.
struct ListeningSequence {
    struct Cue: Equatable, Identifiable {
        let id: String
        let position: Int
        let resource: String? // nil only for a jacket saved with a catalog match
        let label: String
    }

    struct Timing: Equatable {
        let minimum: Duration
        let maximum: Duration?

        init(minimum: Int = 12, maximum: Int = 0) {
            self.minimum = .seconds(max(10, minimum))
            self.maximum = maximum > 0 ? max(self.minimum, .seconds(maximum)) : nil
        }
    }

    private let cues: [Cue]
    private let opening: Int
    private var unavailable = Set<String>()
    private(set) var current: Cue?
    private(set) var nextChange: ContinuousClock.Instant?

    init(edition: Edition, hasMatchedCover: Bool = false) {
        opening = edition.storyStart.flatMap { edition.passages.indices.contains($0) ? $0 : nil } ?? 0
        var items: [Cue] = []
        if edition.coverResource != nil || hasMatchedCover {
            items.append(Cue(id: "jacket", position: 0, resource: edition.coverResource, label: "Book cover"))
        }
        // The importer's timeline is in reading order, including multiple plates
        // before the same sentence. A cover can be both on and off the spine.
        var duplicateCover = edition.coverResource
        // Earlier indexes didn't verify cover roles. From v9 onward a nil
        // listening cue is an intentional omission, even during a later upgrade.
        let usesReaderIndex = (7...8).contains(edition.renditionVersion ?? 0)
        for art in edition.artwork where art.editionID == edition.id {
            let legacy = usesReaderIndex && art.narrative ? art.reachedAt : nil
            guard let start = art.listeningAt ?? legacy, (0...edition.passages.count).contains(start),
                  !art.resourcePath.isEmpty else { continue }
            if art.resourcePath == duplicateCover && start <= opening {
                duplicateCover = nil
                continue
            }
            items.append(Cue(id: art.id, position: start, resource: art.resourcePath,
                             label: art.alt.isEmpty ? "Book illustration" : art.alt))
        }
        cues = items
    }

    /// Each picture starts at its cue or the end of the previous minimum,
    /// whichever is later. A maximum creates a text-only gap, never a shortcut
    /// to a picture the narration has not reached.
    mutating func update(position: Int, elapsed: Duration = .zero, playing: Bool, timing: Timing = Timing(),
                         skipOpening: Bool = true, now: ContinuousClock.Instant,
                         duration: (_ passage: Int) -> Duration) {
        current = nil
        nextChange = nil
        let reached = cues.prefix { $0.position <= position }
        guard let first = reached.first else { return }
        let skipped = skipOpening && position >= opening
        let origin = skipped ? max(opening, first.position) : first.position

        // Even if every reached picture arrived together, the last one would
        // have started after (count - 1) minimums. Look back only that far,
        // plus its possible expiry. A jump near the end needn't time every
        // sentence in the book. Chapter boundaries don't reset the queue.
        let horizon = timing.minimum * (reached.count - 1) + (timing.maximum ?? .zero)
        var ages: [Duration] = [.zero]
        var span = Duration.zero
        while ages.count <= position - origin, span + elapsed < horizon {
            span += duration(position - ages.count)
            ages.append(span)
        }
        let playhead = span + elapsed
        var earliest = Duration.zero
        for cue in reached where !unavailable.contains(cue.id) {
            let age = ages[min(position - cue.position, ages.count - 1)]
            let start = max(earliest, span - age)
            if start > playhead {
                if playing { nextChange = now + (start - playhead) }
                return
            }
            current = cue
            earliest = start + timing.minimum
        }
        if current != nil, let maximum = timing.maximum {
            let remaining = earliest - timing.minimum + maximum - playhead
            if remaining <= .zero { current = nil }
            else if playing { nextChange = now + remaining }
        }
    }

    mutating func skipUnavailable() {
        if let current { unavailable.insert(current.id) }
    }
}
