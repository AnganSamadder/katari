import Foundation
import libxml2

enum EPUBContent {
    case text(String)
    case element(EPUBElement)
}

final class EPUBElement {
    let name: String
    var attributes: [String: String]
    let declaredEPUBType: String?
    /// Package references apply to one occurrence, never to every copy of an image asset.
    var isNoticeTarget = false
    var children: [EPUBContent] = []
    init(_ name: String, _ attributes: [String: String] = [:], declaredEPUBType: String? = nil) {
        self.name = name
        self.attributes = attributes
        self.declaredEPUBType = declaredEPUBType
    }

    var epubTypes: Set<Substring> {
        Set((declaredEPUBType ?? attributes["epub:type"] ?? "").lowercased().split(whereSeparator: \.isWhitespace))
    }

    var roles: [Substring] {
        (attributes["role"] ?? "").lowercased().split(whereSeparator: \.isWhitespace)
    }

    var excludesArtworkByRole: Bool {
        roles.contains("doc-cover") || roles.first == "presentation" || roles.first == "none"
    }

    var startsFigure: Bool {
        name == "figure" || epubTypes.contains("z3998:illustration") ||
            (attributes["class"] ?? "").lowercased().split { !$0.isLetter }.contains { ["illustration", "plate", "figure"].contains($0) }
    }

    var elements: [EPUBElement] {
        children.compactMap { if case let .element(node) = $0 { return node }; return nil }
    }
    func descendants(_ name: String) -> [EPUBElement] {
        var result: [EPUBElement] = []
        func visit(_ node: EPUBElement) {
            if node.name == name { result.append(node) }
            for child in node.elements { visit(child) }
        }
        visit(self)
        return result
    }
    var text: String {
        children.map { switch $0 { case let .text(s): return s; case let .element(e): return e.text } }.joined()
    }
    var trimmedText: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
}

private final class MarkupParser: NSObject, XMLParserDelegate {
    let document = EPUBElement("")
    var stack: [EPUBElement] = []
    var epubPrefixes: [Set<String>] = []
    var nodes = 0
    var exceeded = false

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes: [String: String]) {
        nodes += 1
        guard stack.count < 72, nodes < 100_000, attributes.count <= 96 else {
            exceeded = true
            parser.abortParsing()
            return
        }
        var prefixes = epubPrefixes.last ?? []
        for (key, value) in attributes where key.hasPrefix("xmlns:") {
            let prefix = String(key.dropFirst(6))
            if value == "http://www.idpf.org/2007/ops" { prefixes.insert(prefix) }
            else { prefixes.remove(prefix) }
        }
        epubPrefixes.append(prefixes)
        let type = prefixes.lazy.compactMap { attributes[$0 + ":type"] }.first
        let node = EPUBElement(String(elementName.split(separator: ":").last ?? "").lowercased(), attributes, declaredEPUBType: type)
        (stack.last ?? document).children.append(.element(node))
        stack.append(node)
    }
    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        _ = stack.popLast()
        _ = epubPrefixes.popLast()
    }
    func parser(_ parser: XMLParser, foundCharacters string: String) { stack.last?.children.append(.text(string)) }
    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        if let text = String(data: CDATABlock, encoding: .utf8) { stack.last?.children.append(.text(text)) }
    }
}

func parseEPUBXML(_ data: Data) throws -> EPUBElement {
    // Decode before checking declarations, including UTF-16 publications. Never load a publisher DTD.
    let encoding: String.Encoding = data.starts(with: [0xff, 0xfe]) || data.starts(with: [0xfe, 0xff]) ? .utf16 : .utf8
    guard var text = String(data: data, encoding: encoding), !text.contains("\0"),
          text.range(of: "<!ENTITY", options: .caseInsensitive) == nil else { throw EPUBImportError.malformed }
    text = text.replacingOccurrences(of: #"^\uFEFF?\s*<\?xml\s+[^?]*\?>"#, with: "", options: .regularExpression)
    text = text.replacingOccurrences(of: #"<!DOCTYPE\s+[^<>\[\]]*>"#, with: "", options: [.regularExpression, .caseInsensitive])
    guard text.range(of: "<!DOCTYPE", options: .caseInsensitive) == nil else { throw EPUBImportError.malformed }
    if text.contains("&") {
        // XHTML 1.x names come from libxml's built-in table. Keep literal XML sections untouched.
        let entities = #/(?s:<!--.*?-->|<!\[CDATA\[.*?\]\]>|<\?.*?\?>)|&([A-Za-z][A-Za-z0-9]{0,31});/#
        text = text.replacing(entities) { match in
            guard let name = match.1, let entity = htmlEntityLookup(String(name)) else { return String(match.0) }
            return "&#\(entity.pointee.value);"
        }
    }
    let parser = XMLParser(data: Data(text.utf8))
    let delegate = MarkupParser()
    parser.delegate = delegate
    parser.shouldResolveExternalEntities = false
    parser.externalEntityResolvingPolicy = .never
    guard parser.parse(), parser.parserError == nil, let root = delegate.document.elements.first else {
        throw delegate.exceeded ? EPUBImportError.oversized : EPUBImportError.malformed
    }
    return root
}

func xmlEscape(_ value: String) -> String {
    // A literal carriage return would be normalized on the next XHTML parse, shifting indexed offsets.
    value.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
        .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
        .replacingOccurrences(of: "\r", with: "&#13;", options: .literal)
}
