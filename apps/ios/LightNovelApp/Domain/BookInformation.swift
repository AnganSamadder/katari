import Foundation

/// Publication facts are independent of the rendition and the reader's saved locations.
struct BookInformation: Codable, Hashable, Sendable {
    var publisherTitle: String?
    var subtitle = ""
    var series = ""
    var volume = ""
    var publisher = ""
    var published = ""
    var isbn = ""
    var illustrators = ""
    var translators = ""
    var contributors: [String] = []
    var subjects: [String] = []
    var summary = ""
    var rights = ""
    var identifiers: [String] = []
    var alternateTitles: [String] = []
    var alternateAuthors: [String] = []
    var alternateSeries: [String] = []
    var relatedTitles: [String] = []
    var titleFileAs: String?
    var authorFileAs: String?
    var publicationType: String?
    var source: String?

    mutating func inferSeries(from title: String, filename: String? = nil) {
        guard series.isEmpty || volume.isEmpty else { return }
        if let parsed = Self.numberedTitle(title) {
            if series.isEmpty { series = parsed.series }
            if volume.isEmpty { volume = parsed.volume }
            return
        }
        // Some publishers split “Volume 3” into the subtitle. A matching
        // filename is the last resort; a download counter like “(1)” is not a volume.
        guard volume.isEmpty else { return }
        let expected = series.isEmpty ? title : series
        let candidates = [subtitle.isEmpty ? nil : title + " " + subtitle, filename]
        for candidate in candidates.compactMap({ $0 }) {
            guard let parsed = Self.numberedTitle(candidate, explicitOnly: true),
                  !expected.catalogKey.isEmpty, parsed.series.catalogKey == expected.catalogKey else { continue }
            series = expected
            volume = parsed.volume
            return
        }
    }

    // A series number is explicit or at a title boundary. A random number inside a title
    // (or a four-digit year at the end) is not evidence of a volume.
    private static let numbering = [
        #"(?i)(?:^|[\s,.:\-–—(\[])(?:vol(?:ume)?\.?|book|v\.?|#)\s*([0-9]{1,4}(?:\.[0-9]{1,3})?)(?=$|[\s:,.)\]\-–—])"#,
        #"第?\s*([0-9]{1,3}(?:\.[0-9]{1,3})?|[一二三四五六七八九十百]{1,5})\s*巻"#,
        #"[\[(]\s*([0-9]{1,3}(?:\.[0-9]{1,3})?)\s*[\])]$"#,
        #"(?:\s+|(?<=[\p{Han}\p{Hiragana}\p{Katakana}]))([0-9]{1,3}(?:\.[0-9]{1,3})?)$"#
    ].compactMap { try? NSRegularExpression(pattern: $0) }

    static func numberedTitle(_ raw: String, explicitOnly: Bool = false) -> (series: String, volume: String, isTrailing: Bool)? {
        let title = String(raw.prefix(512)).folding(options: .widthInsensitive, locale: nil)
        let range = NSRange(title.startIndex..., in: title)
        for pattern in numbering.prefix(explicitOnly ? 2 : numbering.count) {
            guard let match = pattern.firstMatch(in: title, range: range),
                  let number = Range(match.range(at: 1), in: title),
                  let marker = Range(match.range, in: title) else { continue }
            let value = String(title[number])
            guard let volume = normalizedVolume(value) ?? japaneseNumber(value) else { continue }
            let series = title[..<marker.lowerBound].trimmingCharacters(in: CharacterSet(charactersIn: " ,.:(["))
                .replacingOccurrences(of: #"\s+[-–—]$"#, with: "", options: .regularExpression)
            if !series.isEmpty {
                // A subtitle can end in digits too. Only the matched volume
                // itself may move out of the title and into the Shelf caption.
                let trailing = raw.dropFirst(512).isEmpty && title[marker.upperBound...].allSatisfy {
                    $0.isWhitespace || $0 == ")" || $0 == "]"
                }
                return (series, volume, trailing)
            }
        }
        return nil
    }

    /// Use the same English and Japanese volume markers for import and search.
    /// A partial match here would turn the title "Book 2 Go" into a filter.
    static func volumeMarker(_ text: String) -> String? {
        let token = text.folding(options: .widthInsensitive, locale: nil)
        let range = NSRange(token.startIndex..., in: token)
        for pattern in numbering.prefix(2) {
            guard let match = pattern.firstMatch(in: token, range: range), match.range == range,
                  let capture = Range(match.range(at: 1), in: token) else { continue }
            let value = String(token[capture])
            return normalizedVolume(value) ?? japaneseNumber(value)
        }
        return nil
    }

    static func japaneseNumber(_ text: String) -> String? {
        let digits = Array("一二三四五六七八九")
        var total = 0, digit = 0, lastUnit = 1000
        for char in text {
            if let index = digits.firstIndex(of: char), digit == 0 {
                digit = index + 1
            } else {
                let unit = char == "百" ? 100 : char == "十" ? 10 : 0
                guard unit > 0, unit < lastUnit else { return nil }
                total += max(digit, 1) * unit
                lastUnit = unit
                digit = 0
            }
        }
        return String(total + digit)
    }

    static func normalizedVolume(_ value: String) -> String? {
        let number = value.folding(options: .widthInsensitive, locale: nil).trimmingCharacters(in: .whitespacesAndNewlines)
        guard number.range(of: #"^[0-9]{1,5}(?:\.[0-9]{1,4})?$"#, options: .regularExpression) != nil,
              let value = Decimal(string: number, locale: Locale(identifier: "en_US_POSIX")) else { return nil }
        return NSDecimalNumber(decimal: value).stringValue
    }

    static func isbn(_ raw: String) -> String? {
        let digits = raw.uppercased().replacingOccurrences(of: #"^(?:URN:)?ISBN(?:-1[03])?\s*:?\s*"#,
                                                           with: "", options: .regularExpression)
            .filter { !$0.isWhitespace && $0 != "-" }
        guard [10, 13].contains(digits.count) else { return nil }
        var sum = 0
        for (i, character) in digits.enumerated() {
            if digits.count == 10, i == 9, character == "X" {
                sum += 10
            } else {
                guard character.isASCII, let number = character.wholeNumberValue else { return nil }
                sum += number * (digits.count == 10 ? 10 - i : (i.isMultiple(of: 2) ? 1 : 3))
            }
        }
        if digits.count == 10 { return sum % 11 == 0 ? digits : nil }
        return (digits.hasPrefix("978") || digits.hasPrefix("979")) && sum % 10 == 0 ? digits : nil
    }

    /// A ten-digit ISBN and its 978 equivalent share the same nine payload digits.
    static func isbnKey(_ raw: String) -> String? {
        guard let digits = isbn(raw) else { return nil }
        return (digits.count == 10 ? "978" : "") + digits.dropLast()
    }
}

extension String {
    var catalogKey: String {
        folding(options: [.caseInsensitive, .widthInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
            .filter { $0.isLetter || $0.isNumber }
    }
}
