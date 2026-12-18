import Foundation

/// Detect a contiguous run of preliminary pages. Keep every passage addressable in
/// the reader and in the transcript, including chapters the listener elects to skip.
struct EPUBOpening {
    enum Kind { case preliminary, story }
    static let noticeTypes: Set<Substring> = ["titlepage", "halftitlepage", "copyright-page", "imprint", "credits", "colophon"]
    private var firstContent: Int?
    private var marked = false

    static func kind(of node: EPUBElement) -> Kind? {
        let types = node.epubTypes
        if !types.isDisjoint(with: ["chapter", "prologue", "preface", "introduction", "foreword", "epigraph", "dedication"])
            || node.roles.contains(where: { ["doc-chapter", "doc-prologue", "doc-introduction"].contains($0) }) {
            return .story
        }
        if !types.isDisjoint(with: ["cover", "titlepage", "halftitlepage", "toc", "loi", "copyright-page", "imprint"])
            || node.roles.contains("doc-toc") { return .preliminary }
        return nil
    }

    static func boilerplateLabel(_ text: String) -> Bool {
        guard text.utf8.count <= 64 else { return false }
        let label = text.lowercased().split { $0.isWhitespace || $0 == "-" || $0 == "_" }.joined()
        return ["titlepage", "halftitle", "halftitlepage", "copyright", "copyrightpage", "credits", "imprint",
                "colophon", "tableofcontents", "toc", "扉", "本扉", "著作権", "奥付", "目次"].contains(label)
    }

    static func standalonePlate(in body: EPUBElement) -> Bool {
        guard body.descendants("img").count == 1 else { return false }
        let text = body.trimmedText
        return text.isEmpty || boilerplateLabel(text)
    }

    /// Only suppress the marked occurrence. A title page may also contain a
    /// cover, a gallery or the beginning of the story.
    static func listeningBoilerplate(_ node: EPUBElement, inherited: Bool) -> Bool {
        let types = node.epubTypes
        let classes = (node.attributes["class"] ?? "").lowercased().split(whereSeparator: \.isWhitespace)
        if !types.isDisjoint(with: ["cover", "frontispiece"]) || node.roles.contains("doc-cover")
            || classes.contains(where: { ["cover", "gallery", "frontispiece", "characters", "character-sheet"].contains($0) }) {
            return false
        }
        if node.isNoticeTarget || !types.isDisjoint(with: noticeTypes) || !types.isDisjoint(with: ["toc", "loi"])
            || node.roles.contains(where: { ["doc-toc", "doc-credits", "doc-colophon"].contains($0) })
            || node.attributes["id"].map(boilerplateLabel) == true
            || node.attributes["alt"].map(boilerplateLabel) == true
            || classes.contains(where: { boilerplateLabel(String($0)) }) { return true }
        return inherited && kind(of: node) != .story
    }

    mutating func record(_ kind: Kind?, at index: Int) {
        if kind != nil { marked = true }
        if kind != .preliminary && firstContent == nil { firstContent = index }
    }

    func storyStart(in body: EPUBElement, title: String, path: String,
                    passages: ArraySlice<Passage>, standaloneNotice: Bool) -> Int? {
        guard let firstContent else { return nil }
        // Tagged sections may share a page. Never classify the whole page by
        // its title or a legal notice if a story passage has already been found.
        if marked { return firstContent }
        // Keep a publisher's printed title addressable, even when a conflicting
        // table of contents would otherwise start automatic narration there.
        if standaloneNotice { return nil }
        let label = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let stem = ((path as NSString).lastPathComponent as NSString).deletingPathExtension.lowercased()
        let names = ["copyright", "copyright page", "credits", "cover", "table of contents", "toc", "title page",
                     "titlepage", "contents", "目次", "表紙", "扉", "著作権", "奥付"]
        let namedPage = names.contains(label) || names.contains(stem)
        let opening = passages.first.map { String($0.anchor.quote.prefix(256)).lowercased() } ?? ""
        let sample = passages.prefix(24).map { String($0.anchor.quote.prefix(256)) }.joined(separator: " ").lowercased()
        let notices = ["no part of this publication", "copyright ©", "copyright (c)", "無断転載", "無断複製", "著作権法"]
        let rights = ["value of copyright", "purpose of copyright", "contact the publisher", "author’s rights", "author's rights"]
        let links = ["table of contents", "copyright page", "begin reading", "newsletter", "isbn:", "isbn ",
                     "©", "目次", "発行所", "発行者"]
        let signals = links.filter(sample.contains)
        let startsWithNotice = ["copyright", "©", "著作権", "無断転載", "the publisher",
                                "begin reading", "table of contents", "welcome"].contains(where: opening.hasPrefix)
        let legal = sample.contains("all rights reserved") || notices.contains(where: sample.contains)
            || rights.contains(where: sample.contains)
        let notice = startsWithNotice && legal && (!signals.isEmpty || opening.hasPrefix("copyright"))
        let anchors = signals.count >= 3 ? body.descendants("a") : []
        let welcome = signals.count >= 3 && (label == "welcome" || anchors.count >= 3)
        guard notice || welcome else { return namedPage ? nil : firstContent }

        // A single spine item can contain both a publisher notice and a
        // chapter. Stop at the first uncertain sentence, even without a heading.
        let menu = Set(anchors.prefix(60).map { $0.trimmedText.lowercased() })
        return passages.firstIndex { passage in
            let text = String(passage.anchor.quote.prefix(256)).lowercased()
            if names.contains(text) || ["welcome", "all rights reserved.", "all rights reserved"].contains(text) { return false }
            if welcome && (menu.contains(text) || text.hasSuffix(" newsletter")) { return false }
            if rights.contains(where: text.contains) { return false }
            if text.contains("permission") && ["copying", "scanning", "distribution", "reproduc", "publication"]
                .contains(where: text.contains) { return false }
            if text.range(of: #"^copyright\s+\d{4}\b"#, options: .regularExpression) != nil { return false }
            return !links.contains(where: text.hasPrefix) && !notices.contains(where: text.hasPrefix)
        }
    }

    static func jacket(in node: EPUBElement, fragments: Set<String>, withinCover: Bool = false) -> String? {
        guard node.attributes["aria-hidden"]?.lowercased() != "true" else { return nil }
        let marked = withinCover || node.epubTypes.contains("cover") || node.roles.contains("doc-cover")
            || node.attributes["class"]?.split(whereSeparator: \.isWhitespace).contains("cover") == true
            || node.attributes["id"].map(fragments.contains) == true
        if marked, node.name == "img", let src = node.attributes["src"], src.hasPrefix("../Assets/") {
            return String(src.dropFirst("../Assets/".count))
        }
        for child in node.elements {
            if let file = jacket(in: child, fragments: fragments, withinCover: marked) { return file }
        }
        return nil
    }
}
