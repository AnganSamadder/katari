import Foundation

struct PublicationItem {
    let id: String
    let path: String
    let mediaType: String
    let properties: Set<Substring>
}

struct EPUBContentsEntry {
    let title: String
    let reference: String?
    let children: [EPUBContentsEntry]
}

struct EPUBContents {
    let document: String
    let entries: [EPUBContentsEntry]

    static func tocList(_ node: EPUBElement) -> EPUBElement? {
        if node.name == "nav", (node.declaredEPUBType ?? "").split(whereSeparator: \.isWhitespace).contains("toc") {
            return node.elements.first { $0.name == "ol" }
        }
        for child in node.elements {
            if let list = tocList(child) { return list }
        }
        return nil
    }

    private static func labelText(_ node: EPUBElement) -> String {
        if node.name == "img" { return node.attributes["alt"] ?? node.attributes["title"] ?? "" }
        let label = node.children.map { child in
            switch child {
            case let .text(value): return value
            case let .element(element): return labelText(element)
            }
        }.joined()
        return label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? node.attributes["title"] ?? label : label
    }

    static func navigationTitle(_ label: EPUBElement) -> String {
        labelText(label).split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    static func navEntries(_ list: EPUBElement) -> [EPUBContentsEntry] {
        list.elements.filter { $0.name == "li" }.flatMap { item in
            let children = item.elements.filter { $0.name == "ol" }.flatMap(navEntries)
            guard let label = item.elements.first(where: { ["a", "span"].contains($0.name) }) else { return children }
            let title = navigationTitle(label)
            return [EPUBContentsEntry(title: title, reference: label.attributes["href"], children: children)]
        }
    }

    static func ncxEntries(_ list: EPUBElement) -> [EPUBContentsEntry] {
        list.elements.filter { $0.name == "navpoint" }.map { point in
            let title = point.elements.first { $0.name == "navlabel" }?.descendants("text").first?.trimmedText ?? ""
            let reference = point.elements.first { $0.name == "content" }?.attributes["src"]
            return EPUBContentsEntry(title: title, reference: reference, children: ncxEntries(point))
        }
    }

    func fragmentTargets() -> [String: Set<Data>] {
        var targets: [String: Set<Data>] = [:]
        func visit(_ entries: [EPUBContentsEntry]) {
            for entry in entries {
                if let ref = entry.reference, let path = resolveEPUBPath(ref, from: document),
                   let id = URLComponents(string: ref)?.fragment, !id.isEmpty {
                    targets[path, default: []].insert(Data(id.utf8))
                }
                visit(entry.children)
            }
        }
        visit(entries)
        return targets
    }

    func renderedList(chapters: [String: String], fragments: [String: Set<Data>]) -> String {
        func render(_ entries: [EPUBContentsEntry]) -> String {
            entries.map { entry in
                let children = render(entry.children)
                let title = xmlEscape(entry.title)
                guard !title.isEmpty else { return children }
                let label: String
                if let ref = entry.reference {
                    guard !ref.isEmpty, let path = resolveEPUBPath(ref, from: document), let chapter = chapters[path],
                          let url = URLComponents(string: ref) else { return children }
                    var href = chapter
                    if let encoded = url.percentEncodedFragment, !encoded.isEmpty {
                        guard let id = url.fragment, fragments[path]?.contains(Data(id.utf8)) == true else { return children }
                        href += "#" + encoded
                    }
                    label = "<a href=\"\(xmlEscape(href))\">\(title)</a>"
                } else {
                    guard !children.isEmpty else { return "" }
                    label = "<span>\(title)</span>"
                }
                return "<li>" + label + (children.isEmpty ? "" : "<ol>\(children)</ol>") + "</li>"
            }.joined()
        }
        return render(entries)
    }
}

struct EPUBPackage {
    let title: String
    let author: String
    let language: String
    let narrationIdentity: Edition.NarrationIdentity
    let information: BookInformation
    let progression: String
    let spine: [PublicationItem]
    let auxiliaryDocuments: [PublicationItem]
    var documents: [PublicationItem] { spine + auxiliaryDocuments }
    let items: [String: PublicationItem]
    let contents: EPUBContents?
    let navigationTitles: [String: String]
    let indexingTitles: [String: String]
    struct Targets {
        var documents: Set<String> = []
        var fragments: [String: Set<String>] = [:]

        mutating func record(_ path: String, fragment: String?) {
            if let fragment, !fragment.isEmpty {
                fragments[path, default: []].insert(fragment)
            } else {
                documents.insert(path)
            }
        }
    }
    let frontMatter: Targets
    let notices: Targets
    let coverImages: Set<String>
    let coverCandidates: [String]
    let coverDocuments: Targets
    let obfuscated: Set<String>

    init(_ archive: EPUBArchive) async throws {
        guard try await archive.read("mimetype", limit: 64) == Data("application/epub+zip".utf8) else {
            throw EPUBImportError.unsupported
        }
        let container = try await parseEPUBXML(archive.read("META-INF/container.xml"))
        guard container.name == "container",
              let href = container.descendants("rootfile").first?.attributes["full-path"],
              let path = resolveEPUBPath(href, from: "") else { throw EPUBImportError.malformed }
        let package = try await parseEPUBXML(archive.read(path))
        guard package.name == "package", let metadata = package.elements.first(where: { $0.name == "metadata" }),
              let manifest = package.elements.first(where: { $0.name == "manifest" }),
              let order = package.elements.first(where: { $0.name == "spine" }) else { throw EPUBImportError.malformed }
        let meta = metadata.elements.filter { $0.name == "meta" }
        guard !meta.contains(where: { ($0.attributes["property"] == "rendition:layout" && $0.trimmedText == "pre-paginated")
            || ($0.attributes["name"] == "fixed-layout" && $0.attributes["content"] == "true") }) else {
            throw EPUBImportError.unsupported
        }
        // Keep the v1 hash inputs byte-for-byte, including empty fields and repeated credits.
        narrationIdentity = Edition.NarrationIdentity(
            title: metadata.descendants("title").first?.trimmedText ?? "Untitled",
            author: metadata.descendants("creator").map(\.trimmedText).joined(separator: ", "),
            language: metadata.descendants("language").first?.trimmedText ?? "und"
        )
        let credits = EPUBMetadata(metadata)
        title = credits.title
        author = credits.author
        language = credits.language
        information = credits.information
        progression = order.attributes["page-progression-direction"] == "rtl" ? "rtl" : "ltr"

        var byID: [String: PublicationItem] = [:]
        var byPath: [String: PublicationItem] = [:]
        for node in manifest.elements where node.name == "item" {
            guard let id = node.attributes["id"], let reference = node.attributes["href"],
                  let mime = node.attributes["media-type"], let local = resolveEPUBPath(reference, from: path) else { continue }
            let item = PublicationItem(id: id, path: local, mediaType: mime.lowercased(),
                                       properties: Set((node.attributes["properties"] ?? "").split(whereSeparator: \.isWhitespace)))
            guard byID.updateValue(item, forKey: id) == nil else { throw EPUBImportError.malformed }
            byPath[local] = item
        }
        items = byPath
        let refs = order.elements.filter { $0.name == "itemref" }
        guard refs.count <= 1024 else { throw EPUBImportError.oversized }
        var linear: [PublicationItem] = []
        var auxiliary: [PublicationItem] = []
        var documentPaths: Set<String> = []
        for ref in refs {
            guard let id = ref.attributes["idref"], let item = byID[id] else { throw EPUBImportError.malformed }
            let isLinear = ref.attributes["linear"]?.lowercased() != "no"
            guard ["application/xhtml+xml", "text/html"].contains(item.mediaType),
                  !(ref.attributes["properties"] ?? "").contains("layout-pre-paginated") else {
                if isLinear { throw EPUBImportError.unsupported }
                continue
            }
            guard documentPaths.insert(item.path).inserted else { throw EPUBImportError.malformed }
            if isLinear { linear.append(item) } else { auxiliary.append(item) }
        }
        guard !linear.isEmpty else { throw EPUBImportError.malformed }
        spine = linear
        auxiliaryDocuments = auxiliary
        var cover = byPath.values.filter { $0.properties.contains("cover-image") }.map(\.path).sorted()
        if let id = meta.first(where: { $0.attributes["name"] == "cover" })?.attributes["content"], let item = byID[id] {
            cover.append(item.path)
        }
        coverImages = Set(cover)
        var jackets = Targets()
        func recordCover(_ local: String, fragment: String?) {
            if byPath[local]?.mediaType.hasPrefix("image/") == true {
                cover.append(local)
            } else {
                jackets.record(local, fragment: fragment)
            }
        }
        // Opening galleries are front matter for the reader but can be valid listening art.
        var excluded = Targets()
        var notices = Targets()
        for ref in package.descendants("reference") {
            guard let type = ref.attributes["type"], let link = ref.attributes["href"],
                  let local = resolveEPUBPath(link, from: path) else { continue }
            let fragment = URLComponents(string: link)?.fragment
            if ["cover","title-page","toc","loi","front-matter"].contains(type) {
                excluded.record(local, fragment: fragment)
            }
            if type == "title-page" || EPUBOpening.noticeTypes.contains(type[...]) {
                notices.record(local, fragment: fragment)
            }
            if type == "cover" { recordCover(local, fragment: fragment) }
        }
        var labels: [String: String] = [:]
        var displayLabels: [String: String] = [:]
        var contents: EPUBContents?
        let nav = byPath.values.first { $0.properties.contains("nav") }
        if let nav {
            let document = try await parseEPUBXML(archive.read(nav.path))
            if let list = EPUBContents.tocList(document) {
                contents = EPUBContents(document: nav.path, entries: EPUBContents.navEntries(list))
            }
            for section in document.descendants("nav") {
                let isContents = section.epubTypes.contains("toc")
                for link in section.descendants("a") {
                    guard let ref = link.attributes["href"], let local = resolveEPUBPath(ref, from: nav.path) else { continue }
                    // Keep the original heading and artwork rules for previously imported books.
                    if section.attributes["epub:type"] == "toc", labels[local] == nil { labels[local] = link.trimmedText }
                    if isContents, displayLabels[local] == nil {
                        let title = EPUBContents.navigationTitle(link)
                        if !title.isEmpty { displayLabels[local] = title }
                    }
                    let types = link.epubTypes
                    if !types.isDisjoint(with: ["cover","titlepage","toc","loi","frontmatter"]) {
                        excluded.record(local, fragment: URLComponents(string: ref)?.fragment)
                    }
                    if !types.isDisjoint(with: EPUBOpening.noticeTypes) {
                        notices.record(local, fragment: URLComponents(string: ref)?.fragment)
                    }
                    if types.contains("cover") { recordCover(local, fragment: URLComponents(string: ref)?.fragment) }
                }
            }
            excluded.documents.insert(nav.path)
        }
        let declaredNCX = order.attributes["toc"].flatMap { byID[$0] }
        let ncxType = "application/x-dtbncx+xml"
        if contents == nil, let ncx = declaredNCX?.mediaType == ncxType ? declaredNCX
            : byPath.values.first(where: { $0.mediaType == ncxType }) {
            // A supplementary NCX may be missing or unreadable in an otherwise readable EPUB 3.
            let document: EPUBElement?
            if nav == nil { document = try await parseEPUBXML(archive.read(ncx.path)) }
            else { document = try? await parseEPUBXML(archive.read(ncx.path)) }
            if let map = document?.descendants("navmap").first {
                contents = EPUBContents(document: ncx.path, entries: EPUBContents.ncxEntries(map))
            }
            if nav == nil, let document {
                for point in document.descendants("navpoint") {
                    if let ref = point.elements.first(where: { $0.name == "content" })?.attributes["src"],
                       let local = resolveEPUBPath(ref, from: ncx.path), labels[local] == nil {
                        labels[local] = point.elements.first(where: { $0.name == "navlabel" })?.trimmedText
                    }
                }
            }
        }
        self.contents = contents
        indexingTitles = labels
        navigationTitles = displayLabels
        frontMatter = excluded
        self.notices = notices
        coverDocuments = jackets
        coverCandidates = cover
        var fonts: Set<String> = []
        if archive.entries["META-INF/encryption.xml"] != nil {
            let encryption = try await parseEPUBXML(archive.read("META-INF/encryption.xml"))
            let encrypted = encryption.descendants("encrypteddata")
            guard !encrypted.isEmpty else { throw EPUBImportError.encrypted }
            for node in encrypted {
                guard let method = node.descendants("encryptionmethod").first?.attributes["Algorithm"],
                      ["http://www.idpf.org/2008/embedding", "http://ns.adobe.com/pdf/enc#RC"].contains(method),
                      let uri = node.descendants("cipherreference").first?.attributes["URI"],
                      let local = resolveEPUBPath(uri, from: ""), let item = byPath[local], item.isFont
                else { throw EPUBImportError.encrypted }
                fonts.insert(local)
            }
        }
        obfuscated = fonts
    }
}

extension PublicationItem {
    var isFont: Bool {
        mediaType.hasPrefix("font/") || ["application/font-woff","application/vnd.ms-opentype",
                                         "application/x-font-ttf","application/font-sfnt"].contains(mediaType)
    }
}
