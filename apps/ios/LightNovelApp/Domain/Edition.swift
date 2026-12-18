import Foundation

struct BookAnchor: Codable, Hashable, Sendable, Identifiable {
    var editionID: String
    var href: String
    var spineIndex: Int
    /// CSS selector within the publisher document for the containing block.
    var selector: String
    /// UTF-16 offsets in the block's base text (ruby annotations excluded).
    var offset: Int
    var length: Int
    var quote: String
    var version: Int = 1
    var id: String { "\(version):\(editionID):\(spineIndex):\(selector):\(offset):\(length)" }
}

struct Passage: Codable, Hashable, Sendable, Identifiable {
    var anchor: BookAnchor
    var spokenText: String
    var id: String { anchor.id }
}

struct BookChapter: Codable, Hashable, Sendable, Identifiable {
    var href: String
    var title: String
    /// Navigation cursor. For chapters without speech this can belong to a nearby chapter.
    var firstPassage: Int
    var id: String { href }
}

struct ListeningChapter: Identifiable, Equatable, Sendable {
    let title: String
    let start: Int
    var id: Int { start }

    fileprivate static func number(in title: String) -> Int? {
        if title.hasPrefix("第"), let end = title.prefix(9).firstIndex(of: "章") {
            let digits = title[title.index(after: title.startIndex)..<end]
            guard !digits.isEmpty else { return nil }
            let token = String(digits).folding(options: .widthInsensitive, locale: nil)
            if let number = Int(token), number >= 0 { return number }
            return BookInformation.japaneseNumber(token).flatMap { Int($0) }
        }
        guard let prefix = title.range(of: #"(?i)^chapter\s+[0-9０-９]+\b"#, options: .regularExpression) else { return nil }
        return Int(title[prefix].drop(while: { !$0.isNumber }).folding(options: .widthInsensitive, locale: nil))
    }

    /// Keep the stricter punctuation boundary when a passage could be ordinary prose.
    fileprivate static func isHeading(_ line: String) -> Bool {
        line.range(of: #"(?i)^(?:chapter\s+[0-9０-９]+|prologue)(?:\s*[:：–—-]\s*\S.*)?$"#, options: .regularExpression) != nil
            || line.range(of: #"^(?:第[0-9０-９一二三四五六七八九十百]{1,6}章|序章)(?:[\s:：–—-]+[^。！？.!?]+)?$"#,
                          options: .regularExpression) != nil
    }
}

extension Array where Element == ListeningChapter {
    func current(at position: Int) -> ListeningChapter? {
        last { $0.start <= position }
    }
}

struct ArtOccurrence: Codable, Hashable, Sendable, Identifiable {
    var id: String
    var editionID: String
    /// Index of the first passage at which this occurrence is safe to reveal.
    var reachedAt: Int?
    /// Safe relative resource path in the edition's Resources directory.
    var resourcePath: String
    var alt: String
    var narrative: Bool
    /// The rendition document containing the marked image. Older indexes lack a visual destination.
    var figureHref: String? = nil
    /// Listening includes opening plates and image-only pages. The reader still uses reachedAt.
    var listeningAt: Int? = nil
}

struct Edition: Codable, Hashable, Sendable, Identifiable {
    /// Inputs used by the original narration request and work hashes. Shelf metadata
    /// may improve without changing the identity of a paid recording.
    struct NarrationIdentity: Codable, Hashable, Sendable {
        let title: String
        let author: String
        let language: String
    }

    var id: String
    var title: String
    var author: String
    var language: String
    var chapters: [BookChapter]
    var passages: [Passage]
    var artwork: [ArtOccurrence]
    var renditionVersion: Int? = nil
    var information: BookInformation? = nil
    var coverResource: String? = nil
    var storyStart: Int? = nil
    /// One entry in the publisher's contents can span several spine documents.
    /// Optional so existing shelves and their saved positions stay valid.
    var contentsStarts: [Int]? = nil
    var narrationIdentity: NarrationIdentity? = nil

    var narrationSource: NarrationIdentity {
        narrationIdentity ?? NarrationIdentity(title: title, author: author, language: language)
    }

    /// Indexes from before BookInformation used only OPF titles. Newer shelf
    /// labels can include a local filename, so require a known publisher title.
    var narrationTitle: String {
        guard let information else { return title }
        return information.publisherTitle ?? "Untitled"
    }

    var needsRenditionUpdate: Bool { (renditionVersion ?? 0) < EPUBImporter.renditionVersion }

    func spokenChapterIndex(at position: Int) -> Int? {
        guard passages.indices.contains(position) else { return nil }
        let anchor = passages[position].anchor
        if chapters.indices.contains(anchor.spineIndex), chapters[anchor.spineIndex].href == anchor.href {
            return anchor.spineIndex
        }
        return chapters.firstIndex { $0.href == anchor.href }
    }

    func chapterTitle(at position: Int) -> String? {
        spokenChapterIndex(at: position).map { chapters[$0].title }
    }

    private func sameSpokenChapter(_ position: Int, _ other: Int) -> Bool {
        let source = passages[position].anchor
        let next = passages[other].anchor
        guard source.href == next.href else { return false }
        if source.spineIndex == next.spineIndex { return true }
        guard let chapter = spokenChapterIndex(at: position) else { return false }
        return spokenChapterIndex(at: other) == chapter
    }

    /// First passage after the current spoken spine item, or the end of the book.
    func spokenChapterEnd(at position: Int) -> Int? {
        guard passages.indices.contains(position) else { return nil }
        return passages.indices.dropFirst(position + 1).first { !sameSpokenChapter(position, $0) } ?? passages.endIndex
    }

    func spokenRange(containing position: Int) -> Range<Int>? {
        guard let end = spokenChapterEnd(at: position) else { return nil }
        var start = position
        while start > 0, sameSpokenChapter(position, start - 1) { start -= 1 }
        return start..<end
    }

    func spokenStart(for chapter: BookChapter) -> Int? {
        let start = chapter.firstPassage
        guard passages.indices.contains(start), passages[start].anchor.href == chapter.href else { return nil }
        return start
    }

    /// A publisher may split one chapter across several spine documents. Derive
    /// listening destinations from the saved index without changing any anchors.
    var listeningChapters: [ListeningChapter] {
        let opening = storyStart.flatMap { passages.indices.contains($0) ? $0 : nil } ?? 0
        var runningTitles = Set([title.catalogKey])
        var candidates = Set([information?.series, BookInformation.numberedTitle(title, explicitOnly: true)?.series]
            .compactMap { $0?.catalogKey })
        if let separator = title.range(of: #"[,：–—]|:\s+|\s+-"#, options: .regularExpression) {
            candidates.insert(String(title[..<separator.lowerBound]).catalogKey)
        }
        for short in candidates where !short.isEmpty && !runningTitles.contains(short) {
            if chapters.lazy.filter({ $0.title.catalogKey == short }).prefix(2).count == 2 { runningTitles.insert(short) }
        }
        runningTitles.remove("")
        func placeholder(_ label: String) -> Bool {
            label.isEmpty || label.range(of: #"(?i)^(?:section\s+)?[0-9０-９]+$"#, options: .regularExpression) != nil
                || runningTitles.contains(label.catalogKey)
        }

        var destinations: [ListeningChapter] = []
        for (index, chapter) in chapters.enumerated() {
            guard let first = spokenStart(for: chapter) else { continue }
            var start = max(first, opening)
            guard spokenChapterIndex(at: start) == index else { continue }
            let original = chapter.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let preliminary = ["copyright", "copyright page", "table of contents", "title page"].contains(original.lowercased())
                || (destinations.isEmpty && original.lowercased() == "welcome" && hasWelcomeMenu(at: first, in: index))
            var label = preliminary ? "" : original
            if placeholder(label) {
                // Some split documents have only a running title in the index.
                // Look past running headers, never through prose or into the next document.
                for position in passages.indices.dropFirst(start).prefix(3) {
                    guard spokenChapterIndex(at: position) == index else { break }
                    let quote = passages[position].anchor.quote
                    guard quote.utf8.count <= 256 else { break }
                    let line = quote.trimmingCharacters(in: .whitespacesAndNewlines)
                    if ListeningChapter.isHeading(line) {
                        label = line
                        start = position
                        break
                    }
                    if !placeholder(line) { break }
                }
                // A chapter heading and its opening plates can each occupy a
                // silent file. Only cross placeholders pointing at this same sentence.
                if !preliminary, placeholder(label), start == first {
                    for page in chapters[..<index].reversed() {
                        guard page.firstPassage == first else { break }
                        let divider = page.title.trimmingCharacters(in: .whitespacesAndNewlines)
                        if ListeningChapter.isHeading(divider) || ListeningChapter.number(in: divider) != nil {
                            label = divider
                            break
                        }
                        if !placeholder(divider) { break }
                    }
                }
                if label.isEmpty { continue }
            }
            if label.range(of: #"(?i)^prologue(?:$|\s*[:：–—-])"#, options: .regularExpression) != nil {
                label = "Prologue"
            }
            destinations.append(ListeningChapter(title: label, start: start))
        }

        // Running headers also appear in books that use only numbers or non-English titles.
        func bareNumber(_ label: String) -> Int? {
            Int(label.folding(options: .widthInsensitive, locale: nil))
        }
        let titled = destinations.filter { !runningTitles.contains($0.title.catalogKey) || bareNumber($0.title) != nil }
        guard !titled.isEmpty else { return destinations }

        // Test each run of bare numbers against its surrounding chapter headings.
        // A stray file number in a later chapter must not hide an earlier valid run.
        guard titled.contains(where: { ListeningChapter.number(in: $0.title) != nil }) else { return titled }
        // Ignore unlisted file numbers before testing the sequence. A split file
        // called "4" must not invalidate a published "2" between chapters 1 and 3.
        let listed = Set(contentsStarts ?? [])
        let numbered = titled.filter { chapter in
            if !placeholder(chapter.title) { return true }
            guard bareNumber(chapter.title) != nil else { return false }
            return listed.count < 2 || listed.contains(chapter.start)
        }
        var result: [ListeningChapter] = []
        var index = 0
        while index < numbered.count {
            let label = numbered[index].title
            guard let firstNumber = bareNumber(label), firstNumber >= 0 else {
                result.append(numbered[index])
                index += 1
                continue
            }
            let start = index
            var numbers: [Int] = []
            if start > 0, let previous = ListeningChapter.number(in: numbered[start - 1].title) { numbers.append(previous) }
            numbers.append(firstNumber)
            index += 1
            while index < numbered.count, let number = bareNumber(numbered[index].title), number >= 0 {
                numbers.append(number)
                index += 1
            }
            if index < numbered.count, let next = ListeningChapter.number(in: numbered[index].title) { numbers.append(next) }
            if zip(numbers, numbers.dropFirst()).allSatisfy({ $1 - $0 == 1 }) {
                result.append(contentsOf: numbered[start..<index])
            }
        }
        return result
    }

    private func hasWelcomeMenu(at first: Int, in chapter: Int) -> Bool {
        for position in passages.indices.dropFirst(first).prefix(12) {
            guard spokenChapterIndex(at: position) == chapter else { break }
            let line = passages[position].anchor.quote.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if ["begin reading", "table of contents", "copyright page"].contains(line) { return true }
        }
        return false
    }
}

struct EditionFiles: Sendable {
    let directory: URL
    var original: URL { directory.appendingPathComponent("original.epub") }
    /// Local, script-free, network-independent EPUB consumed by Readium.
    var rendition: URL { directory.appendingPathComponent("reader.epub") }
    var resources: URL { directory.appendingPathComponent("Resources", isDirectory: true) }
}
