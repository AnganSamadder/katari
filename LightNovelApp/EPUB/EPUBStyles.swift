import Foundation

/// Keep ordinary reflow typography and writing directions. Resource-bearing CSS is
/// rebuilt only for local, validated font assets. No publisher at-rules are copied.
enum EPUBStyles {
    private static let properties: Set<String> = [
        "font-family","font-size","font-style","font-weight","font-variant","line-height","letter-spacing",
        "word-spacing","text-indent","text-align","text-transform","text-decoration","text-orientation",
        "text-combine-upright","-webkit-text-combine","writing-mode","-webkit-writing-mode","direction",
        "white-space","vertical-align","ruby-position","-webkit-ruby-position","list-style-type",
        "margin","margin-top","margin-bottom","margin-left","margin-right","margin-inline","margin-block",
        "padding","padding-top","padding-bottom","padding-left","padding-right","break-before","break-after",
        "page-break-before","page-break-after","max-width","max-height","width","height","float","clear"
    ]

    static func declarations(_ input: String) -> String {
        input.split(separator: ";").compactMap { field -> String? in
            let parts = field.split(separator: ":", maxSplits: 1)
            guard parts.count == 2 else { return nil }
            let name = parts[0].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let value = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
            guard properties.contains(name), value.count <= 160, !value.isEmpty,
                  value.range(of: #"^[\p{L}\p{N}\s%.,'"_-]+$"#, options: .regularExpression) != nil else { return nil }
            return "\(name): \(value)"
        }.joined(separator: "; ")
    }

    static func sheet(_ input: String, at document: String, fonts: [String: String]) -> String {
        let source = input.replacingOccurrences(of: #"/\*[\s\S]*?\*/"#, with: "", options: .regularExpression)
        let rules = source.split(separator: "}")
        return rules.compactMap { rule -> String? in
            let pieces = rule.split(separator: "{", omittingEmptySubsequences: false)
            guard pieces.count == 2 else { return nil }
            let selector = pieces[0].trimmingCharacters(in: .whitespacesAndNewlines)
            let body = String(pieces[1])
            var style = declarations(body)
            if selector.lowercased() == "@font-face" {
                guard let range = body.range(of: #"(?i)url\(\s*['"]?[^()'"]+?['"]?\s*\)"#, options: .regularExpression),
                      let opening = body[range].firstIndex(of: "(") else { return nil }
                let ref = body[body.index(after: opening)..<body.index(before: range.upperBound)]
                    .trimmingCharacters(in: CharacterSet(charactersIn: " \"'\t\n\r"))
                guard let local = resolveEPUBPath(ref, from: document), let font = fonts[local] else { return nil }
                style += "; src: url('../Assets/\(font)')"
            } else {
                guard selector.count <= 250, !selector.isEmpty,
                      selector.range(of: #"^[\p{L}\p{N}\s.,#*>+~:_-]+$"#, options: .regularExpression) != nil else { return nil }
            }
            return style.isEmpty ? nil : "\(selector) { \(style) }"
        }.joined(separator: "\n")
    }
}
