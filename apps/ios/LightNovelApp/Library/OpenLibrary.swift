import Foundation
import ImageIO
import UniformTypeIdentifiers

/// User-initiated catalog searches. The transport only accepts a confirmed query
/// or an integer cover ID, never an EPUB, an edition's passages or its local URL.
enum OpenLibrary {
    struct Match: Identifiable {
        let id: String
        let title: String
        let author: String
        let information: BookInformation
        let coverID: Int?
        var missingPrinting = false

        func fillingGaps(in book: ShelfBook) -> ShelfBook {
            var result = book
            result.workID = id
            if result.title.isEmpty || result.title == "Untitled" { result.title = title }
            if (result.author.isEmpty || result.learnedAuthor) && !author.isEmpty { result.author = author }
            for key in [\BookInformation.subtitle, \.series, \.volume, \.publisher, \.published, \.isbn] {
                if result.information[keyPath: key].isEmpty {
                    result.information[keyPath: key] = information[keyPath: key]
                }
            }
            if result.information.subjects.isEmpty { result.information.subjects = information.subjects }
            return result
        }

        fileprivate func score(for book: ShelfBook, targetISBN: String?) -> Int {
            let info = book.information
            var score = 0
            if let targetISBN, targetISBN == BookInformation.isbnKey(information.isbn) { score += 100 }
            if book.title.catalogKey == title.catalogKey { score += 12 }
            if !book.author.isEmpty && book.author.catalogKey == author.catalogKey { score += 6 }
            if !info.series.isEmpty && info.series.catalogKey == information.series.catalogKey { score += 5 }
            if !info.volume.isEmpty && !information.volume.isEmpty { score += info.volume == information.volume ? 8 : -24 }
            return score
        }
    }

    private struct Page<T: Decodable>: Decodable { let docs: [T] }
    private struct Work: Decodable {
        let key: String?
        let title, subtitle: String?
        let author_name, subject, series_name, series_position: [String]?
        let cover_i: Int?
        let editions: Page<EditionRecord>?
    }
    private struct EditionRecord: Decodable {
        let title, subtitle: String?
        let publisher, isbn, language: [String]?
        let cover_i: Int?
        let publish_date: Dates?

        struct Dates: Decodable {
            let first: String?
            init(from decoder: Decoder) throws {
                let container = try decoder.singleValueContainer()
                first = (try? container.decode([String].self))?.first ?? (try? container.decode(String.self))
            }
        }
    }

    static func matches(in data: Data, for book: ShelfBook, requestedISBN: String? = nil) throws -> [Match] {
        let page = try JSONDecoder().decode(Page<Work>.self, from: data)
        let language = book.language == "und" ? nil : Locale.canonicalLanguageIdentifier(from: book.language)
        let target = BookInformation.isbnKey(book.information.isbn) ?? requestedISBN.flatMap(BookInformation.isbnKey)
        func sameLanguage(_ item: EditionRecord) -> Bool {
            guard let language else { return false }
            return item.language?.contains { Locale.canonicalLanguageIdentifier(from: $0) == language } == true
        }
        var seen: Set<String> = []
        let results = page.docs.prefix(12).compactMap { work -> Match? in
            guard let key = work.key, key.range(of: #"^(?:/works/)?OL[0-9]+W$"#, options: .regularExpression) != nil,
                  let id = key.split(separator: "/").last.map(String.init), seen.insert(id).inserted else { return nil }
            let editions = work.editions?.docs ?? []
            let eligible = editions.filter { item in
                if language != nil, let codes = item.language, !codes.isEmpty, !sameLanguage(item) { return false }
                guard let target else { return true }
                return item.isbn?.contains { BookInformation.isbnKey($0) == target } == true
            }
            // No work-level publisher, date, ISBN or cover can identify a conflicting printing.
            let local = eligible.first(where: sameLanguage) ?? eligible.first
            guard let title = local?.title ?? work.title, !title.isEmpty else { return nil }
            var info = BookInformation()
            info.subtitle = local?.subtitle ?? work.subtitle ?? ""
            // Series belong to the work. Multiple name and position arrays
            // don't establish which edition belongs at which index.
            if let names = work.series_name, names.count == 1, let series = names.first {
                info.series = series.trimmingCharacters(in: .whitespacesAndNewlines)
                if !info.series.isEmpty, let positions = work.series_position, positions.count == 1 {
                    info.volume = BookInformation.normalizedVolume(positions[0]) ?? ""
                }
            }
            info.inferSeries(from: title)
            info.publisher = local?.publisher?.first ?? ""
            info.published = local?.publish_date?.first ?? ""
            let codesForEdition = local?.isbn?.compactMap(BookInformation.isbn) ?? []
            info.isbn = codesForEdition.first { BookInformation.isbnKey($0) == target }
                ?? codesForEdition.first { $0.count == 13 } ?? codesForEdition.first ?? ""
            info.subjects = Array((work.subject ?? []).prefix(12))
            let cover = local?.cover_i ?? (editions.isEmpty && target == nil ? work.cover_i : nil)
            return Match(id: id, title: title, author: work.author_name?.joined(separator: ", ") ?? "",
                         information: info, coverID: cover.flatMap { $0 > 0 ? $0 : nil },
                         missingPrinting: target != nil && local == nil)
        }
        return results.sorted { $0.score(for: book, targetISBN: target) > $1.score(for: book, targetISBN: target) }
    }

    static func searchURL(titleOrISBN: String, author: String, language: String? = nil) throws -> URL {
        let title = titleOrISBN.trimmingCharacters(in: .whitespacesAndNewlines)
        let author = author.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { throw URLError(.badURL) }
        var query: [URLQueryItem] = []
        if let isbn = BookInformation.isbn(title) {
            query.append(URLQueryItem(name: "q", value: "isbn:" + isbn))
        } else {
            query.append(URLQueryItem(name: "title", value: String(title.prefix(256))))
            if !author.isEmpty { query.append(URLQueryItem(name: "author", value: String(author.prefix(128)))) }
        }
        if let language, language.count == 2, language.allSatisfy({ $0.isASCII && $0.isLetter }) {
            query.append(URLQueryItem(name: "lang", value: language))
        }
        let fields = "key,title,subtitle,author_name,cover_i,subject,series_name,series_position,editions,editions.title,editions.subtitle,editions.language,editions.isbn,editions.publisher,editions.publish_date,editions.cover_i"
        query += [URLQueryItem(name: "limit", value: "8"), URLQueryItem(name: "fields", value: fields)]
        var components = URLComponents()
        components.scheme = "https"
        components.host = "openlibrary.org"
        components.path = "/search.json"
        components.queryItems = query
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let url = components.url else { throw URLError(.badURL) }
        return url
    }

    static func search(titleOrISBN: String, author: String, for book: ShelfBook) async throws -> [Match] {
        let url = try searchURL(titleOrISBN: titleOrISBN, author: author, language: book.language)
        let data = try await Transport.shared.fetch(url, limit: 1_500_000)
        return try matches(in: data, for: book, requestedISBN: titleOrISBN.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private struct RedirectRefused: Error {}

    static func validate(_ response: URLResponse, limit: Int) throws {
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        if [301, 302, 303, 307, 308].contains(http.statusCode) { throw RedirectRefused() }
        guard http.statusCode == 200, response.expectedContentLength <= limit else { throw URLError(.badServerResponse) }
    }

    static func coverBytes(_ id: Int, fetch: (URL) async throws -> Data) async throws -> Data {
        func image(_ size: String) throws -> URL {
            guard id > 0, let url = URL(string: "https://covers.openlibrary.org/b/id/\(id)-\(size).jpg?default=false")
            else { throw URLError(.badURL) }
            return url
        }
        do {
            return try await fetch(image("L"))
        } catch is RedirectRefused {
            // Large jackets may redirect to an archive host. Ask the same
            // cover service for its medium copy without following Location.
            try Task.checkCancellation()
            return try await fetch(image("M"))
        }
    }

    static func cover(_ id: Int) async throws -> Data {
        let data = try await coverBytes(id) { try await Transport.shared.fetch($0, limit: 4_000_000) }
        let image = try ArtImageLoader.thumbnail(data: data, pixels: 768)
        let output = NSMutableData()
        guard let target = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw URLError(.cannotDecodeContentData)
        }
        CGImageDestinationAddImage(target, image, [kCGImageDestinationLossyCompressionQuality: 0.86] as CFDictionary)
        guard CGImageDestinationFinalize(target) else { throw URLError(.cannotDecodeContentData) }
        return output as Data
    }

    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? { nil }
    }

    private actor Transport {
        static let shared = Transport()
        private var lastRequest: ContinuousClock.Instant?

        func fetch(_ url: URL, limit: Int) async throws -> Data {
            #if READER_QA
            if CommandLine.arguments.contains("--qa-library") || CommandLine.arguments.contains("--qa-reset-library") {
                guard url.host == "openlibrary.org", let fixture = ProcessInfo.processInfo.environment["KATARI_QA_CATALOG_JSON"]
                else { throw URLError(.notConnectedToInternet) }
                return Data(fixture.utf8)
            }
            #endif
            while let lastRequest, lastRequest + .seconds(1) > .now {
                try await Task.sleep(until: lastRequest + .seconds(1), clock: .continuous)
            }
            try Task.checkCancellation()
            lastRequest = .now
            let config = URLSessionConfiguration.ephemeral
            config.urlCache = nil
            config.urlCredentialStorage = nil
            config.httpCookieStorage = nil
            config.timeoutIntervalForResource = 20
            let session = URLSession(configuration: config, delegate: NoRedirects(), delegateQueue: nil)
            defer { session.invalidateAndCancel() }
            let (bytes, response) = try await session.bytes(from: url)
            try OpenLibrary.validate(response, limit: limit)
            var data = Data()
            for try await byte in bytes {
                guard data.count < limit else { throw URLError(.dataLengthExceedsMaximum) }
                data.append(byte)
            }
            return data
        }
    }
}
