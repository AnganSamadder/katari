import Foundation

/// Parse a Shelf search once, even if the library contains hundreds of books.
struct ShelfQuery {
    let words: [String]
    let isbn: String?
    private(set) var volume: String?
    private(set) var otherWords: [String]

    init(_ input: String) {
        words = input.split(whereSeparator: \.isWhitespace).map(String.init)
        otherWords = words
        isbn = input.isEmpty ? nil : BookInformation.isbnKey(input)
        for (index, word) in words.enumerated() {
            if let number = BookInformation.volumeMarker(word) {
                volume = number
                otherWords.remove(at: index)
                return
            }
            if index > 0, let number = BookInformation.volumeMarker(words[index - 1] + " " + word) {
                volume = number
                otherWords.removeSubrange((index - 1)...index)
                return
            }
        }
        // "High Tide 2" is a useful shorthand. Keep numbers in the rest of a
        // title (such as "86 Eighty-Six") and publication years searchable.
        if words.count > 1, let last = words.last, let number = BookInformation.normalizedVolume(last),
           number.split(separator: ".")[0].count <= 3 {
            volume = number
            otherWords.removeLast()
        }
    }
}

struct ShelfBook: Identifiable {
    let edition: Edition
    var title: String
    var author: String {
        // An explicit edit or a confirmed catalog credit replaces the suggestion,
        // even when the spelling is identical.
        didSet { learnedAuthor = false }
    }
    var information: BookInformation
    var id: String { edition.id }
    var language: String { String(edition.language.lowercased().prefix { $0 != "-" && $0 != "_" }) }
    var pairing: String?
    var workID: String?
    private(set) var learnedAuthor = false
    private(set) var seriesHeading: String?

    init(_ edition: Edition) {
        self.edition = edition
        title = edition.title
        author = edition.author
        information = edition.information ?? BookInformation()
    }

    var languageName: String {
        Locale.current.localizedString(forLanguageCode: language) ?? edition.language
    }

    func shelfTitle(under heading: String?) -> (title: String, caption: String, accessibility: String) {
        let series = information.series
        let volume = information.volume
        let parsed = BookInformation.numberedTitle(title)
        let separateSeries = !series.isEmpty && !title.localizedStandardContains(series)
        let separateVolume = !volume.isEmpty && parsed?.volume != volume
        let shorten = parsed?.isTrailing == true && parsed?.series == series && parsed?.volume == volume
        let label = [separateSeries && series != heading ? series : "", shorten || separateVolume ? "Vol. \(volume)" : ""]
            .filter { !$0.isEmpty }.joined(separator: " · ")
        let spoken = [title, separateSeries ? series : "", separateVolume ? "Volume \(volume)" : "", author, languageName]
            .filter { !$0.isEmpty }.joined(separator: ", ")
        return (shorten ? series : title, label, spoken)
    }

    var titleSortKey: String { title == edition.title ? information.titleFileAs ?? title : title }
    var authorSortKey: String { author == edition.author ? information.authorFileAs ?? author : author }

    /// Only infer a missing credit when the user's other volumes agree. Never write
    /// this inference to the publisher's record or carry it across languages.
    private static func completingAuthors(in books: [Self]) -> [Self] {
        let series = books.map { $0.information.series.catalogKey }
        var credits: [String: Set<String>] = [:]
        for (book, name) in zip(books, series) where !name.isEmpty && !book.author.isEmpty {
            credits[book.language + ":" + name, default: []].insert(book.author)
        }
        return zip(books, series).map { book, name in
            guard book.author.isEmpty, let found = credits[book.language + ":" + name],
                  found.count == 1, let author = found.first else { return book }
            var completed = book
            completed.author = author
            completed.learnedAuthor = true
            return completed
        }
    }

    private struct SeriesID: Hashable {
        let language: String
        let key: String
    }

    /// A pairing or a confirmed catalog work can teach another volume the
    /// series' translated name. Require unambiguous agreement in both directions.
    private static func translations(in books: [Self]) -> [SeriesID: [String: String]] {
        var works: [String: [Self]] = [:]
        for book in books where !book.information.series.isEmpty && !book.information.volume.isEmpty {
            if let pairing = book.pairing {
                if pairing != book.id { works["pair:" + pairing, default: []].append(book) }
            } else if let work = book.workID {
                works["work:" + work, default: []].append(book)
            }
        }
        var links: [SeriesID: [String: Set<String>]] = [:]
        for editions in works.values where editions.count > 1 {
            guard Set(editions.map(\.information.volume)).count == 1 else { continue }
            for book in editions where book.language != "und" {
                for partner in editions where partner.language != book.language && partner.language != "und" {
                    links[book.seriesID, default: [:]][partner.language, default: []].insert(partner.information.series)
                }
            }
        }
        var result: [SeriesID: [String: String]] = [:]
        for (source, partners) in links {
            for (language, names) in partners where names.count == 1 {
                guard let name = names.first,
                      links[SeriesID(language: language, key: name.catalogKey)]?[source.language]?.count == 1 else { continue }
                result[source, default: [:]][language] = name
            }
        }
        return result
    }

    private var seriesID: SeriesID { SeriesID(language: language, key: information.series.catalogKey) }

    static func completed(_ source: [Self]) -> [Self] {
        let titles = translations(in: source)
        let books = completingAuthors(in: source)
        if titles.isEmpty { return books }
        let preferred = Locale.current.language.languageCode?.identifier ?? "en"
        return books.map { book in
            guard var names = titles[book.seriesID] else { return book }
            var result = book
            result.information.alternateSeries += names.values.sorted()
            names[book.language] = book.information.series
            result.seriesHeading = names[preferred] ?? names["en"] ?? names.values.min()
            return result
        }
    }

    func matches(_ query: ShelfQuery) -> Bool {
        if query.words.isEmpty { return true }
        let info = information
        if let isbn = query.isbn, isbn == BookInformation.isbnKey(info.isbn) {
            return true
        }
        if let volume = query.volume, !info.volume.isEmpty, info.volume != volume { return false }
        let terms = info.volume.isEmpty ? query.words : query.otherWords
        if terms.isEmpty { return true }
        var values = [title, author, info.series, info.volume, info.subtitle, info.publisher,
                      info.published, info.isbn, info.illustrators, info.translators, languageName, info.summary]
        if !info.volume.isEmpty { values += ["Vol. \(info.volume)", "Volume \(info.volume)", "第\(info.volume)巻"] }
        values += info.alternateTitles + info.alternateAuthors + info.alternateSeries
        values += info.contributors + info.subjects + info.identifiers + info.relatedTitles
        values += [info.titleFileAs, info.authorFileAs, info.source, info.publicationType].compactMap { $0 }
        return terms.allSatisfy { word in
            return values.contains { $0.localizedStandardContains(word) }
        }
    }

    fileprivate var keys: Set<String> {
        if let pairing { return ["manual:\(pairing)"] }
        let number = information.volume
        var keys = Set<String>()
        if let workID { keys.insert("work:\(workID)") }
        for title in [title] + information.alternateTitles where title.caseInsensitiveCompare("Untitled") != .orderedSame {
            let key = title.catalogKey
            if !key.isEmpty { keys.insert("title:\(number):\(key)") }
        }
        guard !number.isEmpty else { return keys }
        for series in [information.series] + information.alternateSeries where !series.isEmpty {
            let key = "series:\(number):"
            let name = series.catalogKey
            if !name.isEmpty { keys.insert(key + name) }
            // Titles with a Latin prefix and a katakana word often keep the same
            // distinctive masthead but localize the subtitle after it.
            if let range = series.range(of: #"^[a-zA-Z]{1,16}[:：][\p{Katakana}ー]+"#, options: .regularExpression),
               let romanized = String(series[range]).applyingTransform(.toLatin, reverse: false) {
                keys.insert(key + romanized.catalogKey)
            } else if let range = series.range(of: #"^[a-zA-Z]{1,16}[:：][a-zA-Z]{2,}(?=\s+[-–—])"#, options: .regularExpression) {
                keys.insert(key + String(series[range]).catalogKey)
            }
        }
        return keys
    }

    fileprivate func compatible(with other: Self) -> Bool {
        if let pairing { return other.pairing == pairing }
        guard language != other.language, language != "und", other.language != "und" else { return false }
        if !information.volume.isEmpty, !other.information.volume.isEmpty, information.volume != other.information.volume {
            return false
        }
        if let workID, let otherID = other.workID { return workID == otherID }
        if author.isEmpty || other.author.isEmpty { return true }
        let lhs = ([author] + information.alternateAuthors).map(\.catalogKey)
        let rhs = ([other.author] + other.information.alternateAuthors).map(\.catalogKey)
        if !Set(lhs).isDisjoint(with: rhs) { return true }
        // Different scripts are not evidence of conflicting author credits.
        return author.containsJapaneseScript != other.author.containsJapaneseScript
    }
}

struct ShelfVolume: Identifiable {
    var books: [ShelfBook]
    var id: String { books.map(\.id).min() ?? "" }
    private var number: Double {
        books.lazy.compactMap { Double($0.information.volume) }.first ?? .infinity
    }

    struct Group: Identifiable {
        let id: String
        let name: String?
        let volumes: [ShelfVolume]
    }

    /// Resolve editions before sorting, so a translation never consumes a second
    /// slot in a series or changes which volume the reader last opened.
    static func sections(_ source: [ShelfBook], sort: ShelfSort, members: Set<String>? = nil,
                         search: String = "") -> [Group] {
        let rows = grouped(source, search: search, members: members)
        guard !rows.isEmpty else { return [] }
        func precedes(_ lhs: Self, _ rhs: Self) -> Bool {
            let a = lhs.books[0], b = rhs.books[0]
            if sort == .series, lhs.number != rhs.number { return lhs.number < rhs.number }
            return a.titleSortKey.localizedStandardCompare(b.titleSortKey) == .orderedAscending
        }
        if sort == .recent || sort == .title {
            return [Group(id: sort.rawValue, name: nil, volumes: sort == .title ? rows.sorted(by: precedes) : rows)]
        }
        // A series should not split in two when the last-opened edition of
        // volume one is English and the last-opened edition of two is Japanese.
        let preferred = Locale.current.language.languageCode?.identifier ?? "en"
        func headingBook(_ row: Self) -> ShelfBook? {
            let named = row.books.filter { sort == .author ? !$0.author.isEmpty : !$0.information.series.isEmpty }
            return named.first { $0.language == preferred } ?? named.first { $0.language == "en" }
                ?? named.min { $0.language < $1.language }
        }
        func heading(_ row: Self) -> String {
            if sort == .author { return headingBook(row)?.author ?? "" }
            return row.books.compactMap(\.seriesHeading).first ?? headingBook(row)?.information.series ?? ""
        }
        let groups = Dictionary(grouping: rows) { heading($0).catalogKey }
        func sortKey(_ group: Group) -> String {
            if sort == .author, let row = group.volumes.first, let book = headingBook(row) {
                return book.authorSortKey
            }
            return group.name ?? ""
        }
        return groups.map { key, items in
            Group(id: key, name: key.isEmpty ? "Other books" : heading(items[0]), volumes: items.sorted(by: precedes))
        }.sorted {
            if $0.id.isEmpty != $1.id.isEmpty { return !$0.id.isEmpty }
            return sortKey($0).localizedStandardCompare(sortKey($1)) == .orderedAscending
        }
    }

    static func grouped(_ source: [ShelfBook], search: String = "", members: Set<String>? = nil) -> [Self] {
        let books = ShelfBook.completed(source).filter { members?.contains($0.id) ?? true }
        var rows: [Self] = []
        let keys = books.map(\.keys)
        var candidates: [String: [Int]] = [:]
        for index in keys.indices {
            for key in keys[index] { candidates[key, default: []].append(index) }
        }
        // An alternate title can connect two translations encountered earlier.
        // Resolve the entire group before applying the user's display order.
        var visited = Set<Int>()
        var groups: [Int: [Int]] = [:]
        for start in books.indices where visited.insert(start).inserted {
            var members = [start]
            var cursor = 0
            while cursor < members.count {
                let index = members[cursor]
                cursor += 1
                for key in keys[index] {
                    guard let matches = candidates.removeValue(forKey: key), matches.count > 1 else { continue }
                    if books[index].pairing == nil, Set(matches.map { books[$0].language }).count != matches.count {
                        continue // Multiple copies in the same language are ambiguous.
                    }
                    for match in matches where visited.insert(match).inserted { members.append(match) }
                }
            }
            let compatible = books[start].pairing != nil || members.enumerated().allSatisfy { offset, index in
                members.prefix(offset).allSatisfy { books[index].compatible(with: books[$0]) }
            }
            if compatible { groups[start] = members.sorted() }
            else { for index in members { groups[index] = [index] } }
        }
        for index in books.indices {
            if let members = groups[index] { rows.append(Self(books: members.map { books[$0] })) }
        }
        guard !search.isEmpty else { return rows }
        let query = ShelfQuery(search)
        return rows.compactMap { row in
            guard let match = row.books.firstIndex(where: { $0.matches(query) }) else { return nil }
            var result = row
            result.books.swapAt(0, match)
            return result
        }
    }
}

private extension String {
    var containsJapaneseScript: Bool {
        range(of: #"[\p{Hiragana}\p{Katakana}\p{Han}]"#, options: .regularExpression) != nil
    }
}
