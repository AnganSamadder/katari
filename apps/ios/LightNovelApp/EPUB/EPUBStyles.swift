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

    private static let cssNewlines: Set<Character> = ["\n", "\r", "\r\n", "\u{C}"]
    private static let cssWhitespace = cssNewlines.union([" ", "\t"])

    private static func isNameCharacter(_ char: Character) -> Bool {
        !char.isASCII || char.isLetter || char.isNumber || char == "_" || char == "-"
    }

    /// CSS function names can contain literal escapes or up to six hex digits per escape.
    private static func consumeName(in source: String, from start: String.Index) -> (end: String.Index, isURL: Bool) {
        var index = start
        let expected: [UInt8] = [117, 114, 108] // ASCII "url"
        var matched = 0
        func match(_ ascii: UInt8?) {
            guard matched < expected.count, let ascii, ascii | 0x20 == expected[matched] else {
                matched = expected.count + 1
                return
            }
            matched += 1
        }
        while index < source.endIndex {
            let char = source[index]
            if isNameCharacter(char) {
                source.formIndex(after: &index)
                match(char.asciiValue)
            } else if char == "\\" {
                source.formIndex(after: &index)
                guard index < source.endIndex else { break }
                var value = 0
                var digits = 0
                while digits < 6, index < source.endIndex, source[index].isASCII,
                      let digit = source[index].hexDigitValue {
                    digits += 1
                    value = value * 16 + digit
                    source.formIndex(after: &index)
                }
                if digits == 0 {
                    match(source[index].asciiValue)
                    source.formIndex(after: &index)
                } else {
                    match(UInt8(exactly: value))
                    if index < source.endIndex, cssWhitespace.contains(source[index]) {
                        source.formIndex(after: &index)
                    }
                }
            } else {
                break
            }
        }
        return (index, matched == expected.count)
    }

    /// Unquoted URL tokens can contain literal brackets and comment markers.
    private static func unquotedURLEnd(in source: String, after opening: String.Index) -> String.Index? {
        var index = opening
        while index < source.endIndex && cssWhitespace.contains(source[index]) {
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
            if quote != nil && char == "\\" {
                token.append(char)
                if index < source.endIndex {
                    token.append(source[index])
                    source.formIndex(after: &index)
                }
            } else if let closing = quote {
                token.append(char)
                if char == closing || cssNewlines.contains(char) { quote = nil }
            } else if char == "\"" || char == "'" {
                token.append(char)
                quote = char
            } else if char == "/", index < source.endIndex, source[index] == "*" {
                source.formIndex(after: &index)
                guard let end = source[index...].range(of: "*/") else { break }
                index = end.upperBound
            } else if isNameCharacter(char) || char == "\\" {
                let start = source.index(before: index)
                let name = consumeName(in: source, from: start)
                index = name.end
                if name.isURL, index < source.endIndex, source[index] == "(",
                   let end = unquotedURLEnd(in: source, after: source.index(after: index)) {
                    index = end
                }
                token += source[start..<index]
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
