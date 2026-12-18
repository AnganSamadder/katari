import Foundation

extension AudiobookLibrary {
    /// The files stay intact. A longer take wins over an excerpt, including for
    /// libraries imported before Katari could play several files as one.
    struct Recording: Identifiable, Equatable {
        private(set) var segments: [Entry]
        private(set) var included = [Entry]()
        private(set) var cast: [AudiobookStatus.Role]
        var primary: Entry { segments[0] }
        var id: String { primary.id }
        var files: [Entry] { segments + included }
        var range: Range<Int> {
            let last = segments.last ?? primary
            return primary.offset..<(last.offset + last.status.completed)
        }

        init(_ entry: Entry) {
            segments = [entry]
            cast = entry.status.cast ?? []
        }

        func contains(_ id: String) -> Bool {
            segments.contains { $0.id == id } || included.contains { $0.id == id }
        }

        func segment(at passage: Int) -> Entry? {
            segments.first { passage >= $0.offset && passage - $0.offset < $0.status.total }
        }

        private mutating func append(_ entry: Entry) -> Bool {
            guard range.upperBound == entry.offset, let roles = entry.status.cast,
                  cast.contains(where: { $0.id == "narrator" }), roles.contains(where: { $0.id == "narrator" }) else { return false }
            // Use the same normalized identity check as the director. Keep
            // earlier display names even after a character gains a new alias.
            var owners = [String: String]()
            for role in cast + roles {
                for name in [role.id, role.name] + (role.aliases ?? []) {
                    let key = name.precomposedStringWithCompatibilityMapping.lowercased()
                    if let owner = owners[key], owner != role.id { return false }
                    owners[key] = role.id
                }
            }
            var combined = cast
            for role in roles {
                if let index = combined.firstIndex(where: { $0.id == role.id }) {
                    // Older exports only identify a voice by its description.
                    if let key = combined[index].voiceKey, let incoming = role.voiceKey {
                        guard key == incoming else { return false }
                    } else {
                        guard combined[index].voice == role.voice else { return false }
                        if let key = role.voiceKey { combined[index].voiceKey = key }
                    }
                    var names = combined[index].aliases ?? []
                    for name in [role.name] + (role.aliases ?? []) {
                        if name != combined[index].name && name != role.id && !names.contains(name) { names.append(name) }
                    }
                    guard names.count <= 8 else { return false }
                    if !names.isEmpty { combined[index].aliases = names }
                } else {
                    combined.append(role)
                }
            }
            guard combined.count <= 40 else { return false }
            segments.append(entry)
            cast = combined
            return true
        }

        // Try longer files first. A shorter opening or an older take can
        // still be the only one that connects to the rest of the book.
        private static func longest(in files: [Entry], startingWith first: Entry) -> Self {
            var choices = [Int: [Entry]]()
            var reach = [Int: Int]()
            for file in files.reversed() {
                let end = file.offset + file.status.total
                reach[file.offset] = max(reach[file.offset] ?? 0, reach[end] ?? end)
                choices[file.offset, default: []].append(file)
            }
            var best = Self(first)
            var pending: [(file: Entry, prefix: Self?)] = (choices[first.offset] ?? []).map { ($0, nil) }
            var seen = [Int: Set<[AudiobookStatus.Role]>]()
            // Bound backtracking over competing casts. If there are too many
            // permutations, show the remaining files as separate recordings.
            var remaining = files.count + 1_024
            while remaining > 0, let (file, prefix) = pending.popLast() {
                remaining -= 1
                let end = file.offset + file.status.total
                guard (reach[end] ?? end) > best.range.upperBound else { continue }
                let candidate: Self
                if var joined = prefix {
                    guard joined.append(file) else { continue }
                    candidate = joined
                } else {
                    candidate = Self(file)
                }
                if end > best.range.upperBound { best = candidate }
                if end == reach[first.offset] { break }
                // Equivalent casts allow exactly the same continuations.
                guard seen[end, default: []].insert(candidate.cast).inserted else { continue }
                for option in choices[end] ?? [] { pending.append((option, candidate)) }
            }
            return best
        }

        static func group(_ entries: [Entry]) -> [Self] {
            var imports = entries.filter(\.isImported).sorted {
                $0.offset == $1.offset ? $0.status.total > $1.status.total : $0.offset < $1.offset
            }
            var groups = [Self]()
            while let first = imports.first {
                var recording = longest(in: imports, startingWith: first)
                let chosen = Set(recording.segments.map(\.id))
                let end = recording.range.upperBound
                // This also covers an excerpt that straddles a chapter join.
                imports.removeAll { file in
                    if chosen.contains(file.id) { return true }
                    guard file.offset + file.status.total <= end else { return false }
                    recording.included.append(file)
                    return true
                }
                groups.append(recording)
            }
            // Leave server jobs and their individual grants, receipts and controls alone.
            var result = entries.filter { !$0.isImported }.map(Self.init)
            result.insert(contentsOf: groups, at: entries.prefix(while: { !$0.isImported }).count)
            return result
        }
    }
}

/// One frame clock over the available narration. The loader still verifies and
/// opens just the part containing the requested passage.
struct AudiobookTimeline {
    enum Scope: String, CaseIterable {
        case chapter = "Chapter"
        case book = "Book"
        case passage = "Passage"
    }

    struct Target: Equatable {
        let passage: Int
        let secondsInClip: Double
    }

    private struct Mark {
        let frame: Int
        let clipStart: Int
        let chapter: Range<Int>
    }

    static let rate = 24_000
    let id = UUID()
    let passages: Range<Int>
    let frames: Int
    private let marks: [Mark]

    init?(_ recording: AudiobookLibrary.Recording, edition: Edition) {
        let range = recording.range
        guard !range.isEmpty, edition.passages.indices.contains(range) else { return nil }
        var marks = [Mark]()
        marks.reserveCapacity(range.count)
        var frame = 0
        var chapter = range.lowerBound..<range.lowerBound
        let starts = edition.audiobookChapterStarts
        var nextChapter = starts.startIndex
        for segment in recording.segments {
            guard segment.status.state == "ready", segment.status.catalogUnavailable != true else { return nil }
            for part in segment.status.parts {
                guard segment.offset + part.first == range.lowerBound + marks.count else { return nil }
                for start in part.starts {
                    let passage = range.lowerBound + marks.count
                    if passage == chapter.upperBound {
                        while nextChapter < starts.count && starts[nextChapter] <= passage { nextChapter += 1 }
                        let end = starts.isEmpty ? edition.spokenChapterEnd(at: passage)
                            : nextChapter < starts.count ? starts[nextChapter] : range.upperBound
                        guard let end, end > passage else { return nil }
                        chapter = passage..<min(end, range.upperBound)
                    }
                    marks.append(Mark(frame: frame + start, clipStart: frame, chapter: chapter))
                }
                frame += part.frames
            }
        }
        guard marks.count == range.count, frame > 0 else { return nil }
        self.marks = marks
        frames = frame
        passages = range
    }

    private func start(_ passage: Int) -> Int {
        passage == passages.upperBound ? frames : marks[passage - passages.lowerBound].frame
    }

    func interval(_ index: Int) -> Range<Double>? {
        guard let range = bounds(.passage, at: index) else { return nil }
        let start = target(at: range.lowerBound).secondsInClip
        return start..<(start + Double(range.count) / Double(Self.rate))
    }

    func chapterEnd(at passage: Int) -> Int? {
        guard passages.contains(passage) else { return nil }
        return marks[passage - passages.lowerBound].chapter.upperBound
    }

    func bounds(_ scope: Scope, at passage: Int) -> Range<Int>? {
        guard passages.contains(passage) else { return nil }
        switch scope {
        case .book: return 0..<frames
        case .chapter:
            let chapter = marks[passage - passages.lowerBound].chapter
            return start(chapter.lowerBound)..<start(chapter.upperBound)
        case .passage: return start(passage)..<start(passage + 1)
        }
    }

    func frame(at passage: Int, secondsInClip: Double?) -> Int? {
        guard let bounds = bounds(.passage, at: passage) else { return nil }
        guard let secondsInClip, secondsInClip.isFinite, secondsInClip >= 0,
              secondsInClip <= Double(frames) / Double(Self.rate) else { return bounds.lowerBound }
        let offset = Int((secondsInClip * Double(Self.rate)).rounded())
        let frame = marks[passage - passages.lowerBound].clipStart + offset
        return min(bounds.upperBound - 1, max(bounds.lowerBound, frame))
    }

    func target(at frame: Int) -> Target {
        let frame = min(max(0, frame), frames - 1)
        var lower = 0, upper = marks.count
        while upper - lower > 1 {
            let mid = lower + (upper - lower) / 2
            if marks[mid].frame <= frame { lower = mid } else { upper = mid }
        }
        return Target(passage: passages.lowerBound + lower,
                      secondsInClip: Double(frame - marks[lower].clipStart) / Double(Self.rate))
    }
}
