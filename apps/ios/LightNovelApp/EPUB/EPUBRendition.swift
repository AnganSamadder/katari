import Foundation
import ImageIO
import ReadiumZIPFoundation
import UniformTypeIdentifiers

struct RenditionAsset {
    let filename: String
    let mime: String
}

final class EPUBRendition {
    let archive: EPUBArchive
    let output: Archive
    let files: EditionFiles
    let package: EPUBPackage
    let links: [String: String]
    var images: [String: RenditionAsset] = [:]
    private(set) var largeImages: Set<String> = []
    var fonts: [String: String] = [:]
    var assets: [RenditionAsset] = []
    private var missingImages: Set<String> = []
    private var styleCache: [String: String] = [:]
    private var bytesWritten = 0

    init(archive: EPUBArchive, output: Archive, files: EditionFiles, package: EPUBPackage) {
        self.archive = archive
        self.output = output
        self.files = files
        self.package = package
        links = Dictionary(uniqueKeysWithValues: package.documents.enumerated().map { ($1.path, "Text/ch-\($0 + 1).xhtml") })
    }

    private func writeAsset(_ asset: RenditionAsset, data: Data) async throws {
        bytesWritten += data.count
        guard bytesWritten <= 384 * 1024 * 1024 else { throw EPUBImportError.oversized }
        try await output.writeEPUBMember("Assets/" + asset.filename, data, compress: false)
        assets.append(asset)
    }

    func prepareFonts() async throws {
        for item in package.items.values.sorted(by: { $0.path < $1.path })
            where item.isFont && !package.obfuscated.contains(item.path) && archive.entries[item.path] != nil {
            let data = try await archive.read(item.path, limit: 12 * 1024 * 1024)
            let ext: String
            switch Array(data.prefix(4)) {
            case [0x00, 0x01, 0x00, 0x00]: ext = "ttf"
            case Array("OTTO".utf8): ext = "otf"
            case Array("wOFF".utf8): ext = "woff"
            case Array("wOF2".utf8): ext = "woff2"
            default: continue
            }
            let asset = RenditionAsset(filename: "font-\(fonts.count + 1).\(ext)", mime: "font/\(ext)")
            try await writeAsset(asset, data: data)
            fonts[item.path] = asset.filename
        }
    }

    func image(at path: String, optionalJacket: Bool = false) async throws -> RenditionAsset? {
        if let image = images[path] { return image }
        guard !missingImages.contains(path), let item = package.items[path], item.mediaType.hasPrefix("image/"),
              item.mediaType != "image/svg+xml", archive.entries[path] != nil else { return nil }
        let data: Data
        do {
            data = try await archive.read(path, limit: 32 * 1024 * 1024)
        } catch where optionalJacket && !(error is CancellationError) {
            try Task.checkCancellation()
            missingImages.insert(path)
            return nil
        }
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let type = CGImageSourceGetType(source) as String?, ["public.png", "public.jpeg", "com.compuserve.gif", "org.webmproject.webp"].contains(type),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = properties[kCGImagePropertyPixelWidth] as? Int, let h = properties[kCGImagePropertyPixelHeight] as? Int,
              (1...32768).contains(w), (1...32768).contains(h), w * h <= 40_000_000,
              let pixels = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 3072
              ] as CFDictionary) else { missingImages.insert(path); return nil }
        // Re-encode a single bounded frame and discard arbitrary embedded metadata.
        let jpeg = type == UTType.jpeg.identifier
        let asset = RenditionAsset(filename: "plate-\(images.count + 1).\(jpeg ? "jpg" : "png")", mime: jpeg ? "image/jpeg" : "image/png")
        let encoded = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(encoded, (jpeg ? UTType.jpeg : UTType.png).identifier as CFString, 1, nil)
        else { throw EPUBImportError.malformed }
        CGImageDestinationAddImage(dest, pixels, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { missingImages.insert(path); return nil }
        try await writeAsset(asset, data: encoded as Data)
        try (encoded as Data).write(to: files.resources.appendingPathComponent(asset.filename))
        images[path] = asset
        if min(w, h) >= 160, max(w, h) >= 280, max(w, h) <= min(w, h) * 4 {
            largeImages.insert(asset.filename)
        }
        return asset
    }

    /// Consult only the publication's local resources, never a random interior illustration.
    func jacket(marked: String?) async throws -> String? {
        let named = package.items.values.filter { item in
            guard item.mediaType.hasPrefix("image/") else { return false }
            let stem = ((item.path as NSString).lastPathComponent as NSString).deletingPathExtension.lowercased()
            return ["cover", "frontcover", "cover-image", "表紙"].contains(stem) || item.id.lowercased() == "cover"
        }.map(\.path).sorted()
        for candidates in [package.coverCandidates, named] {
            for path in candidates.prefix(4) {
                try Task.checkCancellation()
                if let image = images[path] { return image.filename }
                // An optional, off-spine asset may be absent or corrupt.
                guard let entry = archive.entries[path], entry.uncompressedSize <= 32 * 1024 * 1024 else { continue }
                if let asset = try await image(at: path, optionalJacket: true) { return asset.filename }
            }
            if let marked { return marked }
        }
        return nil
    }

    func styles(for root: EPUBElement, at path: String) async throws -> String {
        var css = ""
        for node in root.elements.first(where: { $0.name == "head" })?.elements ?? [] {
            if node.name == "style" { css += EPUBStyles.sheet(node.text, at: path, fonts: fonts) }
            if node.name == "link", (node.attributes["rel"] ?? "").lowercased().split(separator: " ").contains("stylesheet"),
               let ref = node.attributes["href"], let local = resolveEPUBPath(ref, from: path),
               package.items[local]?.mediaType == "text/css", archive.entries[local] != nil {
                if styleCache[local] == nil {
                    let data = try await archive.read(local, limit: 512 * 1024)
                    styleCache[local] = EPUBStyles.sheet(String(decoding: data, as: UTF8.self), at: local, fonts: fonts)
                }
                css += styleCache[local] ?? ""
            }
            guard css.utf8.count <= 1024 * 1024 else { throw EPUBImportError.oversized }
        }
        return css + """

            img { max-width: 100%; height: auto; }
            span[data-katari-svg-fallback]::before { content: attr(aria-label); }
            """
    }

    private static let allowed = Set("body section article main header footer aside nav address div p h1 h2 h3 h4 h5 h6 figure figcaption blockquote pre code q em strong b i u s small sup sub cite abbr bdi bdo span ruby rb rt rp rtc br wbr hr ol ul li dl dt dd a table caption thead tbody tfoot tr th td".split(separator: " ").map(String.init))
    private static let removed = Set("script style head template noscript iframe frame frameset object embed audio video canvas form input button textarea select link base meta math foreignobject".split(separator: " ").map(String.init))

    func sanitize(_ node: EPUBElement, at path: String, ariaHiddenAncestor: Bool = false) async throws -> EPUBElement? {
        try Task.checkCancellation()
        guard !Self.removed.contains(node.name), node.attributes["hidden"] == nil else { return nil }
        var attrs = node.attributes.filter { ["id","class","lang","xml:lang","dir","title","epub:type","role","colspan","rowspan","start","aria-label","aria-hidden"].contains($0.key) }
        if let type = node.declaredEPUBType { attrs["epub:type"] = type }
        if let raw = node.attributes["style"] {
            let safe = EPUBStyles.declarations(raw)
            if !safe.isEmpty { attrs["style"] = safe }
        }
        let ariaHidden = ariaHiddenAncestor || node.attributes["aria-hidden"]?.lowercased() == "true"
        let noticeIDs = package.notices.fragments[path]
        func marksNotice(_ element: EPUBElement) -> Bool {
            guard let id = element.attributes["id"] else { return false }
            return noticeIDs?.contains(id) == true
        }
        if node.name == "img" || node.name == "svg" {
            let ref = node.name == "img" ? node.attributes["src"] : node.descendants("image").first.flatMap { $0.attributes["href"] ?? $0.attributes["xlink:href"] }
            let alt: String
            if node.name == "svg" {
                // Publishers may name a nested image or group instead of the outer SVG.
                alt = [node.attributes["alt"], node.attributes["aria-label"]]
                    .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty }
                    ?? node.descendants("title").lazy.map(\.trimmedText).first { !$0.isEmpty } ?? ""
            } else {
                alt = node.attributes["alt"] ?? node.attributes["aria-label"] ?? node.descendants("title").first?.trimmedText ?? ""
            }
            guard let ref, let local = resolveEPUBPath(ref, from: path), let image = try await image(at: local) else {
                if node.name == "svg" {
                    let roles = node.roles
                    // A later fallback role must not erase a publisher's named group or fragment.
                    guard !ariaHidden, roles.first != "presentation", roles.first != "none" else { return nil }
                    if alt.isEmpty {
                        let described = node.attributes["aria-describedby"]?.contains { !$0.isWhitespace } == true
                            || node.descendants("desc").contains { !$0.trimmedText.isEmpty }
                        guard described || roles.contains("img") else { return nil }
                        // CSS displays the label without adding a text node to the passage offsets.
                        attrs["role"] = "img"
                        attrs["title"] = nil
                        attrs["aria-label"] = "Illustration unavailable"
                        attrs["data-katari-svg-fallback"] = ""
                        return EPUBElement("span", attrs)
                    }
                }
                guard !alt.isEmpty else { return nil }
                let replacement = EPUBElement("span", attrs)
                replacement.children = [.text(alt)]
                return replacement
            }
            var notice = marksNotice(node)
            if node.name == "svg" {
                // Keep the exact target role when a nested SVG reference becomes one raster.
                let coverIDs = package.coverDocuments.fragments[path]
                let frontIDs = package.frontMatter.fragments[path]
                var types = node.epubTypes
                func collectRoles(_ element: EPUBElement) {
                    if element.roles.contains("doc-cover") || element.epubTypes.contains("cover") {
                        types.insert("cover")
                    }
                    if let id = element.attributes["id"], frontIDs?.contains(id) == true {
                        types.insert(coverIDs?.contains(id) == true ? "cover" : "frontmatter")
                    }
                    if marksNotice(element) { notice = true }
                    for child in element.elements { collectRoles(child) }
                }
                collectRoles(node)
                if types != node.epubTypes { attrs["epub:type"] = types.sorted().joined(separator: " ") }
            }
            attrs["src"] = "../Assets/" + image.filename
            attrs["alt"] = alt
            let imageNode = EPUBElement("img", attrs)
            imageNode.isNoticeTarget = notice
            return imageNode
        }
        if node.name == "a", let ref = node.attributes["href"], let local = resolveEPUBPath(ref, from: path),
           let target = links[local], let components = URLComponents(string: ref) {
            attrs["href"] = String(target.dropFirst("Text/".count)) + (components.percentEncodedFragment.map { "#" + $0 } ?? "")
        }
        let clean = EPUBElement(Self.allowed.contains(node.name) ? node.name : "span", attrs)
        clean.isNoticeTarget = marksNotice(node)
        for child in node.children {
            switch child {
            case let .text(text): clean.children.append(.text(text))
            case let .element(element):
                if let safe = try await sanitize(element, at: path, ariaHiddenAncestor: ariaHidden) { clean.children.append(.element(safe)) }
            }
        }
        return clean
    }
}

func renderEPUBElement(_ node: EPUBElement) -> String {
    let attrs = node.attributes.keys.sorted().map { " \($0)=\"\(xmlEscape(node.attributes[$0]!))\"" }.joined()
    if ["img","br","hr","wbr"].contains(node.name) { return "<\(node.name)\(attrs)/>" }
    let children = node.children.map { child in
        switch child { case let .text(text): return xmlEscape(text); case let .element(e): return renderEPUBElement(e) }
    }.joined()
    return "<\(node.name)\(attrs)>\(children)</\(node.name)>"
}
