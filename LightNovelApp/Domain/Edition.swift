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
}

struct Edition: Codable, Hashable, Sendable, Identifiable {
    var id: String
    var title: String
    var author: String
    var language: String
    var chapters: [BookChapter]
    var passages: [Passage]
    var artwork: [ArtOccurrence]
    var renditionVersion: Int? = nil

    var needsRenditionUpdate: Bool { (renditionVersion ?? 0) < EPUBImporter.renditionVersion }

    /// First passage after the current spoken spine item, or the end of the book.
    func spokenChapterEnd(at position: Int) -> Int? {
        guard passages.indices.contains(position) else { return nil }
        let source = passages[position].anchor
        // Older anchors can have a stale spine index. Prefer the matching chapter in that case.
        func chapterIndex(for anchor: BookAnchor) -> Int? {
            if chapters.indices.contains(anchor.spineIndex), chapters[anchor.spineIndex].href == anchor.href {
                return anchor.spineIndex
            }
            return chapters.firstIndex { $0.href == anchor.href }
        }
        return passages.indices.dropFirst(position + 1).first { index in
            let next = passages[index].anchor
            guard source.href == next.href else { return true }
            guard source.spineIndex != next.spineIndex else { return false }
            guard let chapter = chapterIndex(for: source) else { return true }
            return chapterIndex(for: next) != chapter
        } ?? passages.endIndex
    }

    func spokenStart(for chapter: BookChapter) -> Int? {
        let start = chapter.firstPassage
        guard passages.indices.contains(start), passages[start].anchor.href == chapter.href else { return nil }
        return start
    }
}

struct EditionFiles: Sendable {
    let directory: URL
    var original: URL { directory.appendingPathComponent("original.epub") }
    /// Local, script-free, network-independent EPUB consumed by Readium.
    var rendition: URL { directory.appendingPathComponent("reader.epub") }
    var resources: URL { directory.appendingPathComponent("Resources", isDirectory: true) }
}
