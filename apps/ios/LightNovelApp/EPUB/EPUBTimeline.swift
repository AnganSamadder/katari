import Foundation
import NaturalLanguage

/// Index the exact text nodes emitted in the script-free XHTML. Ancestor offsets
/// include nested block text and whitespace. Ruby readings have no display width here.
final class EPUBTimeline {
    let editionID: String
    private(set) var passages: [Passage] = []
    private(set) var artwork: [ArtOccurrence] = []
    private var pendingArt: [(index: Int, sourceOffset: Int, listen: Bool)] = []
    private var nextPendingArt = 0
    private var indexedLength = 0

    init(editionID: String) { self.editionID = editionID }

    private struct Block {
        var selector: String
        var start: Int
        var kind: EPUBOpening.Kind?
    }
    private struct Reading {
        var range: NSRange
        var pronunciation: String
        var annotation: EPUBElement
        var annotationOffset: Int? = nil
    }
    /// Keep sentence boundaries where the publisher's reading can be divided at the same punctuation.
    /// An indivisible reading joins only the sentences that overlap its base.
    private static func align(_ readings: [Reading], with sentences: [NSRange], source: NSString,
                              tokenizer: NLTokenizer) -> (sentences: [NSRange], readings: [Reading]) {
        guard !readings.isEmpty, !sentences.isEmpty else { return (sentences, []) }
        func punctuation(_ text: String) -> String {
            String(text.reversed().prefix(while: \.isPunctuation).reversed())
        }
        var aligned: [Reading] = []
        var joined = IndexSet()
        var first = 0
        for reading in readings {
            while first < sentences.count, NSMaxRange(sentences[first]) <= reading.range.location { first += 1 }
            guard first < sentences.count else { break }
            guard sentences[first].location < NSMaxRange(reading.range) else { continue }
            var last = first
            while last + 1 < sentences.count, sentences[last + 1].location < NSMaxRange(reading.range) { last += 1 }
            let base = NSIntersectionRange(NSUnionRange(sentences[first], sentences[last]), reading.range)
            guard first < last else {
                aligned.append(Reading(range: base, pronunciation: reading.pronunciation, annotation: reading.annotation))
                continue
            }

            let bases = sentences[first...last].map { NSIntersectionRange($0, base) }
            let pronunciation = reading.pronunciation
            tokenizer.string = pronunciation
            let tokens = tokenizer.tokens(for: pronunciation.startIndex..<pronunciation.endIndex)
            let parts = tokens.map {
                pronunciation[$0].trimmingCharacters(in: .whitespacesAndNewlines)
            }
            let matches = parts.count == bases.count && bases.indices.allSatisfy { index in
                let ending = punctuation(source.substring(with: bases[index]))
                return !parts[index].isEmpty && (index == bases.count - 1 || !ending.isEmpty) && ending == punctuation(parts[index])
            }
            if matches {
                let raw = reading.annotation.text as NSString
                let leading = raw.range(of: pronunciation, options: .literal).location
                let speech = pronunciation as NSString
                for index in parts.indices {
                    let token = NSRange(tokens[index], in: pronunciation)
                    let offset = speech.range(of: parts[index], options: .literal, range: token).location
                    aligned.append(Reading(range: bases[index], pronunciation: parts[index], annotation: reading.annotation,
                                           annotationOffset: leading + offset))
                }
            } else {
                joined.insert(integersIn: (first + 1)...last)
                aligned.append(Reading(range: base, pronunciation: pronunciation, annotation: reading.annotation))
            }
        }

        guard !joined.isEmpty else { return (sentences, aligned) }
        var groups: [NSRange] = []
        for (index, sentence) in sentences.enumerated() {
            if joined.contains(index) {
                groups[groups.count - 1] = NSUnionRange(groups[groups.count - 1], sentence)
            } else {
                groups.append(sentence)
            }
        }
        return (groups, aligned)
    }

    /// Consecutive rb elements are separate bases. Adjacent unwrapped text forms one base.
    private struct RubySegment {
        private var bases: [NSRange] = []
        private var nextAnnotation = 0
        private var endsWithImplicitBase = false

        mutating func addBase(_ range: NSRange, explicit: Bool) {
            if nextAnnotation > 0 {
                bases.removeAll(keepingCapacity: true)
                nextAnnotation = 0
                endsWithImplicitBase = false
            }
            if !explicit, endsWithImplicitBase {
                bases[bases.count - 1] = NSUnionRange(bases[bases.count - 1], range)
            } else {
                bases.append(range)
            }
            endsWithImplicitBase = !explicit
        }

        mutating func takeBase() -> NSRange? {
            defer { nextAnnotation += 1 }
            return bases.indices.contains(nextAnnotation) ? bases[nextAnnotation] : nil
        }
    }

    static let blockNames = "body section article main header footer aside nav address div p h1 h2 h3 h4 h5 h6 figure figcaption blockquote pre li dt dd caption td th"
    private static let blocks = Set(blockNames.split(separator: " ").map(String.init))

    func index(_ body: EPUBElement, href: String, spineIndex: Int, title: String, language: String,
               front: Bool, coverFiles: Set<String>, excludedIDs: Set<String> = [], largeImages: Set<String> = [],
               boilerplate: Bool = false) throws -> EPUBOpening {
        var opening = EPUBOpening()
        var ids: [String: Int] = [:]
        var excludedFigures: Set<ObjectIdentifier> = []
        func indexIDs(_ node: EPUBElement, enclosingFigure: EPUBElement?) {
            let figure = node.startsFigure ? node : enclosingFigure
            if let id = node.attributes["id"] {
                ids[id, default: 0] += 1
                if excludedIDs.contains(id), let figure { excludedFigures.insert(ObjectIdentifier(figure)) }
                // Some landmark links point to an empty anchor beside the image.
                if node.isNoticeTarget, node.name == "a", node.children.isEmpty {
                    figure?.isNoticeTarget = true
                }
            }
            for child in node.elements { indexIDs(child, enclosingFigure: figure) }
        }
        indexIDs(body, enclosingFigure: nil)
        let tokenizer = NLTokenizer(unit: .sentence)
        tokenizer.setLanguage(NLLanguage(rawValue: String(language.split(separator: "-").first ?? "und")))
        var position = 0
        var run = ""
        var runStart = 0
        var runLength = 0
        var current: Block?
        var readings: [Reading] = []
        var chapterHasProse = false
        let chapterStart = indexedLength

        func flush() throws {
            defer { run = ""; current = nil; readings.removeAll(keepingCapacity: true); runLength = 0 }
            guard let block = current, !run.isEmpty else { return }
            let source = run as NSString
            tokenizer.string = run
            var ranges = tokenizer.tokens(for: run.startIndex..<run.endIndex).map { NSRange($0, in: run) }
            if ranges.isEmpty { ranges = [NSRange(location: 0, length: source.length)] }
            let sentences = ranges.compactMap { range -> NSRange? in
                let raw = source.substring(with: range) as NSString
                let quote = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !quote.isEmpty else { return nil }
                let trimmed = raw.range(of: quote, options: .literal)
                return NSRange(location: range.location + trimmed.location, length: trimmed.length)
            }
            let aligned = Self.align(readings, with: sentences, source: source, tokenizer: tokenizer)
            // Record only slices actually used to build a passage’s spoken text.
            var slices: [ObjectIdentifier: [String]] = [:]
            var readingIndex = 0
            for display in aligned.sentences {
                let quote = source.substring(with: display)
                var cursor = display.location
                var spoken = ""
                while readingIndex < aligned.readings.count, aligned.readings[readingIndex].range.location < NSMaxRange(display) {
                    let reading = aligned.readings[readingIndex]
                    readingIndex += 1
                    guard reading.range.location >= cursor, NSMaxRange(reading.range) <= NSMaxRange(display) else { continue }
                    spoken += source.substring(with: NSRange(location: cursor, length: reading.range.location - cursor))
                    spoken += reading.pronunciation
                    let passageOffset = runStart - block.start + display.location
                    if let start = reading.annotationOffset {
                        let slice = "\(passageOffset):\(display.length):\(start):\(reading.pronunciation.utf16.count)"
                        slices[ObjectIdentifier(reading.annotation), default: []].append(slice)
                    } else {
                        reading.annotation.attributes["data-katari-reading-owner"] = String(passageOffset)
                    }
                    cursor = NSMaxRange(reading.range)
                }
                spoken += source.substring(with: NSRange(location: cursor, length: NSMaxRange(display) - cursor))
                let sentenceStart = chapterStart + runStart + display.location
                while nextPendingArt < pendingArt.count, pendingArt[nextPendingArt].sourceOffset <= sentenceStart {
                    let pending = pendingArt[nextPendingArt]
                    if artwork[pending.index].narrative { artwork[pending.index].reachedAt = passages.count }
                    if pending.listen { artwork[pending.index].listeningAt = passages.count }
                    nextPendingArt += 1
                }
                let anchor = BookAnchor(editionID: editionID, href: href, spineIndex: spineIndex, selector: block.selector,
                                        offset: runStart - block.start + display.location, length: display.length, quote: quote)
                opening.record(block.kind, at: passages.count)
                passages.append(Passage(anchor: anchor, spokenText: spoken))
                guard passages.count <= 200_000 else { throw EPUBImportError.oversized }
            }
            for reading in readings {
                if let parts = slices[ObjectIdentifier(reading.annotation)] {
                    reading.annotation.attributes["data-katari-reading-block"] = block.selector
                    reading.annotation.attributes["data-katari-reading-parts"] = parts.joined(separator: " ")
                }
            }
        }

        func append(_ text: String, block: Block, speak: Bool) throws {
            let width = text.utf16.count
            if speak {
                if current?.selector != block.selector { try flush(); current = block; runStart = position }
                if !chapterHasProse, text.rangeOfCharacter(from: .whitespacesAndNewlines.inverted) != nil {
                    chapterHasProse = true
                }
                run += text
                runLength += width
            }
            position += width
            indexedLength += width
            guard indexedLength <= 24_000_000 else { throw EPUBImportError.oversized }
        }

        func visit(_ node: EPUBElement, selector path: String, block parent: Block,
                   speak: Bool, figure: Bool, excluded: Bool, decorative: Bool = false, boilerplate: Bool) throws {
            if ["rt","rtc","rp"].contains(node.name) { return }
            let selector: String
            if let id = node.attributes["id"], ids[id] == 1, id.utf8.count <= 128,
               id.range(of: #"^[A-Za-z_][A-Za-z0-9_-]*$"#, options: .regularExpression) != nil {
                selector = "#" + id
            } else { selector = path }
            let block = Self.blocks.contains(node.name)
                ? Block(selector: selector, start: position, kind: EPUBOpening.kind(of: node) ?? parent.kind) : parent
            let isTitle = ["h1","h2"].contains(node.name) && node.trimmedText == title
            let visible = speak && !isTitle && node.attributes["aria-hidden"]?.lowercased() != "true"
            let types = node.epubTypes
            let classes = Set((node.attributes["class"] ?? "").lowercased().split { !$0.isLetter })
            let isFigure = figure || node.startsFigure
            let boilerplate = EPUBOpening.listeningBoilerplate(node, inherited: boilerplate)
            let decoration = decorative || !visible || node.name == "nav"
                || !classes.isDisjoint(with: ["ornament", "decoration", "icon", "logo", "banner", "advertisement"])
                || !types.isDisjoint(with: ["toc", "loi", "copyright-page", "backmatter", "advertisement"])
                || ["presentation", "none"].contains(node.roles.first)
            let omitArt = excluded || excludedFigures.contains(ObjectIdentifier(node)) || node.attributes["id"].map(excludedIDs.contains) == true
                || !classes.isDisjoint(with: ["cover", "gallery", "ornament", "decoration", "icon", "logo"])
                || !types.isDisjoint(with: ["cover","frontmatter","titlepage","toc","loi","backmatter","copyright-page"])
                || node.excludesArtworkByRole || !visible || node.name == "nav"
            if node.name == "img" {
                let filename = String((node.attributes["src"] ?? "").dropFirst("../Assets/".count))
                let alt = node.attributes["alt"] ?? ""
                let narrative = isFigure && !omitArt && !coverFiles.contains(filename) && !alt.isEmpty
                    && (chapterHasProse || (!passages.isEmpty && spineIndex > 0))
                guard artwork.count < 25_000 else { throw EPUBImportError.oversized }
                let id = "\(editionID):\(spineIndex):\(artwork.count)"
                if narrative { node.attributes["data-katari-artwork"] = id }
                artwork.append(ArtOccurrence(id: id, editionID: editionID, reachedAt: nil, resourcePath: filename,
                                             alt: alt, narrative: narrative, figureHref: narrative ? href : nil))
                let listen = !decoration && !boilerplate && (narrative || largeImages.contains(filename))
                if narrative || listen { pendingArt.append((artwork.count - 1, chapterStart + position, listen)) }
                return
            }
            if block.selector != parent.selector || !visible || node.name == "br" { try flush() }
            var names: [String: Int] = [:]
            var ruby = RubySegment()
            for child in node.children {
                let start = position
                switch child {
                case let .text(text):
                    try append(text, block: block, speak: visible)
                    if node.name == "ruby", !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        ruby.addBase(NSRange(location: start, length: position - start), explicit: false)
                    }
                case let .element(element):
                    if node.name == "ruby", element.name == "rt" {
                        if let base = ruby.takeBase(), visible, base.length > 0,
                           base.location >= runStart, NSMaxRange(base) <= runStart + runLength,
                           !element.trimmedText.isEmpty {
                            let range = NSRange(location: base.location - runStart, length: base.length)
                            readings.append(Reading(range: range, pronunciation: element.trimmedText, annotation: element))
                        }
                        continue
                    }
                    names[element.name, default: 0] += 1
                    try visit(element, selector: "\(selector) > \(element.name):nth-of-type(\(names[element.name]!))",
                              block: block, speak: visible, figure: isFigure, excluded: omitArt,
                              decorative: decoration, boilerplate: boilerplate)
                    if node.name == "ruby", element.name == "rb" || position > start {
                        ruby.addBase(NSRange(location: start, length: position - start), explicit: element.name == "rb")
                    }
                }
            }
            if block.selector != parent.selector || !visible { try flush() }
        }

        try visit(body, selector: "body", block: Block(selector: "body", start: 0), speak: true, figure: false,
                  excluded: front, boilerplate: boilerplate)
        try flush()
        return opening
    }

    /// Plates after the last sentence become available on natural completion.
    /// The reader's reached-at anchor is deliberately left untouched.
    func finishListening() {
        for pending in pendingArt.dropFirst(nextPendingArt) where pending.listen {
            artwork[pending.index].listeningAt = passages.count
        }
    }
}
