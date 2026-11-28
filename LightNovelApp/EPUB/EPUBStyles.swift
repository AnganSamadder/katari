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

    /// Unquoted URL tokens can contain literal brackets and comment markers.
    private static func unquotedURLEnd(in source: String, after opening: String.Index) -> String.Index? {
        var index = opening
        while index < source.endIndex && source[index].isWhitespace {
            source.formIndex(after: &index)
        }
        guard index < source.endIndex, source[index] != "\"", source[index] != "'" else { return nil }
        while index < source.endIndex {
            let char = source[index]
            source.formIndex(after: &index)
            if char == ")" { break }
            if char == "\\", index < source.endIndex { source.formIndex(after: &index) }
        }
        return index
    }

    /// Return complete, flat CSS blocks. Statement at-rules and nested blocks
    /// are discarded as units so their contents cannot become top-level rules.
    private static func flatRules(in source: String) -> [(String, String)] {
        var rules: [(String, String)] = []
        var token = ""
        var selector = ""
        var braces = 0
        var nested = false
        var groups = 0
        var quote: Character?
        var index = source.startIndex
        while index < source.endIndex {
            let char = source[index]
            source.formIndex(after: &index)
            if char == "\\" {
                token.append(char)
                if index < source.endIndex {
                    token.append(source[index])
                    source.formIndex(after: &index)
                }
            } else if let closing = quote {
                token.append(char)
                if char == closing { quote = nil }
            } else if char == "\"" || char == "'" {
                token.append(char)
                quote = char
            } else if char == "/", index < source.endIndex, source[index] == "*" {
                source.formIndex(after: &index)
                guard let end = source[index...].range(of: "*/") else { break }
                index = end.upperBound
            } else if char == "(", token.suffix(3).lowercased() == "url",
                      let end = unquotedURLEnd(in: source, after: index) {
                token.append(char)
                token += source[index..<end]
                index = end
            } else if char == "(" || char == "[" {
                groups += 1
                token.append(char)
            } else if char == ")" || char == "]" {
                groups = max(0, groups - 1)
                token.append(char)
            } else if groups == 0 && char == "{" {
                if braces == 0 { selector = token.trimmingCharacters(in: .whitespacesAndNewlines) }
                else { nested = true }
                braces += 1
                token = ""
            } else if groups == 0 && char == "}" {
                if braces == 1 {
                    if !nested { rules.append((selector, token)) }
                    nested = false
                }
                braces = max(0, braces - 1)
                token = ""
            } else if groups == 0 && braces == 0 && char == ";" {
                token = ""
            } else {
                token.append(char)
            }
        }
        return rules
    }

    static func sheet(_ input: String, at document: String, fonts: [String: String]) -> String {
        flatRules(in: input).compactMap { selector, body -> String? in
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
