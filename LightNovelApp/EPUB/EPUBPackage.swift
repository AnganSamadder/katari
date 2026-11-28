import Foundation

struct PublicationItem {
    let id: String
    let path: String
    let mediaType: String
    let properties: Set<Substring>
}

struct EPUBPackage {
    let title: String
    let author: String
    let language: String
    let progression: String
    let spine: [PublicationItem]
    let auxiliaryDocuments: [PublicationItem]
    var documents: [PublicationItem] { spine + auxiliaryDocuments }
    let items: [String: PublicationItem]
    let titles: [String: String]
    let frontMatter: Set<String>
    let coverImages: Set<String>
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
        title = metadata.descendants("title").first?.trimmedText ?? "Untitled"
        author = metadata.descendants("creator").map(\.trimmedText).joined(separator: ", ")
        language = metadata.descendants("language").first?.trimmedText ?? "und"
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
        var cover = Set(byPath.values.filter { $0.properties.contains("cover-image") }.map(\.path))
        if let id = meta.first(where: { $0.attributes["name"] == "cover" })?.attributes["content"], let item = byID[id] {
            cover.insert(item.path)
        }
        coverImages = cover
        var excluded: Set<String> = []
        for ref in package.descendants("reference") where ["cover","title-page","toc","loi","front-matter"].contains(ref.attributes["type"]) {
            if let link = ref.attributes["href"], let local = resolveEPUBPath(link, from: path) { excluded.insert(local) }
        }
        var labels: [String: String] = [:]
        if let nav = byPath.values.first(where: { $0.properties.contains("nav") }) {
            let document = try await parseEPUBXML(archive.read(nav.path))
            for section in document.descendants("nav") {
                for link in section.descendants("a") {
                    guard let ref = link.attributes["href"], let local = resolveEPUBPath(ref, from: nav.path) else { continue }
                    if section.attributes["epub:type"] == "toc", labels[local] == nil { labels[local] = link.trimmedText }
                    if ["cover","titlepage","toc","loi","frontmatter"].contains(link.attributes["epub:type"]) { excluded.insert(local) }
                }
            }
            excluded.insert(nav.path)
        } else if let ncx = byPath.values.first(where: { $0.mediaType == "application/x-dtbncx+xml" }) {
            let document = try await parseEPUBXML(archive.read(ncx.path))
            for point in document.descendants("navpoint") {
                if let ref = point.elements.first(where: { $0.name == "content" })?.attributes["src"],
                   let local = resolveEPUBPath(ref, from: ncx.path), labels[local] == nil {
                    labels[local] = point.elements.first(where: { $0.name == "navlabel" })?.trimmedText
                }
            }
        }
        titles = labels
        frontMatter = excluded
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
