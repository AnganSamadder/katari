import Foundation
import ReadiumZIPFoundation
#if os(iOS)
import ReadiumShared
import ReadiumStreamer
#endif

actor EPUBImporter {
    static let renditionVersion = 10

    func prepare(source: URL, in staging: URL) async throws -> Edition {
        // LibraryStore promotes the entire staging directory, or removes it on failure.
        let files = EditionFiles(directory: staging)
        let id = try EPUBArchive.copySource(source, to: files.original)
        let archive = try await EPUBArchive(url: files.original)
        let package = try await EPUBPackage(archive)
        try FileManager.default.createDirectory(at: files.resources, withIntermediateDirectories: false)
        let output = try await Archive(url: files.rendition, accessMode: .create)
        let rendition = EPUBRendition(archive: archive, output: output, files: files, package: package)
        try await output.writeEPUBMember("mimetype", Data("application/epub+zip".utf8), compress: false)
        try await output.writeEPUBMember("META-INF/container.xml", Data("""
            <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container"><rootfiles>
            <rootfile full-path="publication.opf" media-type="application/oebps-package+xml"/></rootfiles></container>
            """.utf8))
        try await rendition.prepareFonts()

        let timeline = EPUBTimeline(editionID: id)
        var chapters: [BookChapter] = []
        var markedCover: String?
        var storyStart: Int?
        var chapterLanguages: [String: Int] = [:]
        var contentsStarts = [Int]()
        let targets = package.contents?.fragmentTargets() ?? [:]
        var fragments: [String: Set<Data>] = [:]
        var markupBytes = 0
        for (index, item) in package.documents.enumerated() {
            try Task.checkCancellation()
            let root = try await parseEPUBXML(archive.read(item.path))
            guard root.name == "html", let body = root.elements.first(where: { $0.name == "body" }),
                  let safe = try await rendition.sanitize(body, at: item.path), let href = rendition.links[item.path]
            else { throw EPUBImportError.malformed }
            let headTitle = root.elements.first(where: { $0.name == "head" })?.descendants("title").first?.trimmedText
            let indexingTitle = [package.indexingTitles[item.path], body.descendants("h1").first?.trimmedText, headTitle]
                .compactMap { $0 }.first(where: { !$0.isEmpty }) ?? "Section \(index + 1)"
            let title = package.navigationTitles[item.path] ?? indexingTitle
            let rootLanguage = root.attributes["xml:lang"] ?? root.attributes["lang"]
            let lang = rootLanguage ?? package.language
            // Preserve the tokenizer's original fallback too. Passage boundaries are part of the request ID.
            let bodyLanguage = body.attributes["xml:lang"] ?? body.attributes["lang"] ?? rootLanguage
                ?? package.narrationIdentity.language
            if markedCover == nil {
                let coverPage = root.epubTypes.contains("cover") || root.roles.contains("doc-cover")
                    || ["cover", "表紙"].contains(title.lowercased())
                markedCover = EPUBOpening.jacket(in: safe, fragments: package.coverDocuments.fragments[item.path] ?? [],
                                                withinCover: coverPage || package.coverDocuments.documents.contains(item.path))
            }
            if index < package.spine.count {
                let first = timeline.passages.count
                chapters.append(BookChapter(href: href, title: title, firstPassage: first))
                if (package.navigationTitles[item.path] ?? package.indexingTitles[item.path]) != nil, contentsStarts.last != first {
                    contentsStarts.append(first)
                }
                let covers = Set(package.coverImages.compactMap { rendition.images[$0]?.filename })
                let excludedIDs = package.frontMatter.fragments[item.path] ?? []
                let front = root.excludesArtworkByRole || root.epubTypes.contains("cover")
                    || root.attributes["id"].map(excludedIDs.contains) == true || package.frontMatter.documents.contains(item.path)
                    || Self.frontMatterLabel(indexingTitle) || Self.frontMatterLabel((item.path as NSString).lastPathComponent)
                // A navigation label can name only the first section of a mixed document.
                let stem = ((item.path as NSString).lastPathComponent as NSString).deletingPathExtension
                let named = [title, indexingTitle, headTitle, stem].compactMap { $0 }.contains {
                    EPUBOpening.boilerplateLabel($0) || ["title", "contents"].contains($0.lowercased())
                }
                let declared = package.notices.documents.contains(item.path)
                    || root.attributes["id"].map { package.notices.fragments[item.path]?.contains($0) == true } == true
                let standalone = (named || declared) && EPUBOpening.standalonePlate(in: safe)
                let boilerplate = EPUBOpening.listeningBoilerplate(root, inherited: standalone)
                let opening = try timeline.index(safe, href: href, spineIndex: index, title: indexingTitle, language: bodyLanguage,
                                   front: front, coverFiles: covers, excludedIDs: excludedIDs, largeImages: rendition.largeImages,
                                   boilerplate: boilerplate)
                if package.language == "und", !bodyLanguage.isEmpty, bodyLanguage != "und" {
                    let tag = Locale.canonicalLanguageIdentifier(from: bodyLanguage)
                    chapterLanguages[tag, default: 0] += timeline.passages.count - first
                }
                if storyStart == nil {
                    storyStart = opening.storyStart(in: safe, title: title, path: item.path,
                                                    passages: timeline.passages[first...], standaloneNotice: standalone)
                }
                if let requested = targets[item.path] {
                    fragments[item.path] = Self.visibleFragmentIDs(in: safe, rootID: root.attributes["id"], requested: requested)
                }
            }

            let css = try await rendition.styles(for: root, at: item.path)
            var rootAttrs = ""
            for attr in ["dir","class","id"] {
                if let value = root.attributes[attr] { rootAttrs += " \(attr)=\"\(xmlEscape(value))\"" }
            }
            if let style = root.attributes["style"] { rootAttrs += " style=\"\(xmlEscape(EPUBStyles.declarations(style)))\"" }
            let xhtml = """
                <html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops" xml:lang="\(xmlEscape(lang))" lang="\(xmlEscape(lang))"\(rootAttrs)>
                <head><title>\(xmlEscape(title))</title><style type="text/css">\(xmlEscape(css))</style></head>\(renderEPUBElement(safe))</html>
                """
            markupBytes += xhtml.utf8.count
            guard markupBytes <= 96 * 1024 * 1024 else { throw EPUBImportError.oversized }
            try await output.writeEPUBMember(href, Data(xhtml.utf8))
        }
        guard !timeline.passages.isEmpty else { throw EPUBImportError.empty }
        timeline.finishListening()
        for i in chapters.indices { chapters[i].firstPassage = min(chapters[i].firstPassage, timeline.passages.count - 1) }
        let filename = source.deletingPathExtension().lastPathComponent.replacingOccurrences(of: "_", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let useFilename = package.title == "Untitled" && !filename.isEmpty && filename != "original"
        let title = useFilename ? filename : package.title
        var information = package.information
        information.inferSeries(from: title, filename: useFilename ? nil : filename)
        let jacket = try await rendition.jacket(marked: markedCover)
        // Only replace an unknown language if one declared language covers
        // the majority of the book. A stray translated preface is not enough.
        let language = chapterLanguages.first { $0.value > timeline.passages.count / 2 }?.key ?? package.language
        let edition = Edition(id: id, title: title, author: package.author, language: language,
                              chapters: chapters, passages: timeline.passages, artwork: timeline.artwork,
                              renditionVersion: Self.renditionVersion, information: information,
                              coverResource: jacket, storyStart: storyStart == 0 ? nil : storyStart,
                              contentsStarts: contentsStarts.filter { $0 < timeline.passages.count },
                              narrationIdentity: package.narrationIdentity)
        let chapterHrefs = Dictionary(uniqueKeysWithValues: zip(package.spine.map(\.path), chapters.map(\.href)))
        let contents = package.contents?.renderedList(chapters: chapterHrefs, fragments: fragments) ?? ""
        try await finish(edition, rendition: rendition, contents: contents)
        #if os(iOS)
        _ = try await Self.openRendition(files.rendition, chapters: chapters)
        #endif
        try Task.checkCancellation()
        return edition
    }

    // DOM IDs match exact characters. Swift String equality also matches canonically equivalent spellings.
    private static func visibleFragmentIDs(in body: EPUBElement, rootID: String?, requested: Set<Data>) -> Set<Data> {
        var seen = Set<Data>()
        var visible = Set<Data>()
        func record(_ id: String?, hidden: Bool) {
            guard let id else { return }
            let bytes = Data(id.utf8)
            guard requested.contains(bytes) else { return }
            if seen.insert(bytes).inserted && !hidden { visible.insert(bytes) } else { visible.remove(bytes) }
        }
        record(rootID, hidden: false)
        func visit(_ element: EPUBElement, hidden: Bool) {
            let hidden = hidden || element.attributes["aria-hidden"] == "true"
            record(element.attributes["id"], hidden: hidden)
            for child in element.elements { visit(child, hidden: hidden) }
        }
        visit(body, hidden: false)
        return visible
    }

    private static func frontMatterLabel(_ text: String) -> Bool {
        ["口絵", "表紙", "目次", "扉", "挿絵一覧"].contains(text) || text.range(of: #"(?i)(^|[ ._-])(cover|frontispiece|frontmatter|gallery|illustrations|titlepage|contents)([ ._-]|$)"#,
                   options: .regularExpression) != nil
    }

    private func finish(_ edition: Edition, rendition: EPUBRendition, contents: String) async throws {
        let chapters = edition.chapters
        let nav = contents.isEmpty ? chapters.map { "<li><a href=\"\($0.href)\">\(xmlEscape($0.title))</a></li>" }.joined() : contents
        try await rendition.output.writeEPUBMember("nav.xhtml", Data("""
            <html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops">
            <head><title>Contents</title></head><body><nav epub:type="toc"><ol>\(nav)</ol></nav></body></html>
            """.utf8))
        let items = chapters.enumerated().map {
            "<item id=\"s\($0)\" href=\"\($1.href)\" media-type=\"application/xhtml+xml\"/>"
        }.joined()
        let notes = rendition.package.auxiliaryDocuments.enumerated().compactMap { index, item -> String? in
            guard let href = rendition.links[item.path] else { return nil }
            return "<item id=\"aux\(index)\" href=\"\(href)\" media-type=\"application/xhtml+xml\"/>"
        }.joined()
        let auxiliaryRefs = rendition.package.auxiliaryDocuments.indices.map {
            "<itemref idref=\"aux\($0)\" linear=\"no\"/>"
        }.joined()
        let assets = rendition.assets.enumerated().map {
            "<item id=\"a\($0)\" href=\"Assets/\($1.filename)\" media-type=\"\($1.mime)\"/>"
        }.joined()
        let spine = chapters.indices.map { "<itemref idref=\"s\($0)\"/>" }.joined()
        try await rendition.output.writeEPUBMember("publication.opf", Data("""
            <package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="edition">
            <metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:identifier id="edition">urn:sha256:\(edition.id)</dc:identifier>
            <dc:title>\(xmlEscape(edition.title))</dc:title><dc:creator>\(xmlEscape(edition.author))</dc:creator>
            <dc:language>\(xmlEscape(edition.language))</dc:language><meta property="dcterms:modified">\(ISO8601DateFormatter().string(from: Date()))</meta></metadata>
            <manifest><item id="nav" href="nav.xhtml" properties="nav" media-type="application/xhtml+xml"/>\(items)\(notes)\(assets)</manifest>
            <spine page-progression-direction="\(rendition.package.progression)">\(spine)\(auxiliaryRefs)</spine></package>
            """.utf8))
    }

    #if os(iOS)
    static func openRendition(_ url: URL, chapters: [BookChapter]) async throws -> Publication {
        guard let file = FileURL(url: url) else { throw EPUBImportError.malformed }
        let client = DefaultHTTPClient()
        let retriever = AssetRetriever(httpClient: client)
        let parser = DefaultPublicationParser(httpClient: client, assetRetriever: retriever, pdfFactory: DefaultPDFDocumentFactory())
        let asset = try await retriever.retrieve(url: file).get()
        let publication = try await PublicationOpener(parser: parser).open(asset: asset, allowUserInteraction: false).get()
        guard publication.baseURL == nil, publication.metadata.layout != .fixed, !publication.isRestricted,
              publication.readingOrder.map(\.href) == chapters.map(\.href) else {
            throw EPUBImportError.malformed
        }
        return publication
    }
    #endif
}
