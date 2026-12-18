import XCTest
@testable import LightNovelApp

final class OpenLibraryTests: XCTestCase {
    private let response = Data("""
        {"docs":[
        {"key":"/works/OL8W","title":"The Crossing, Vol. 2","author_name":["Other"],"cover_i":7},
        {"key":"/works/OL9W","title":"The Crossing, Vol. 1","author_name":["Aki Mori"],"subject":["Rivers","Travel"],
         "publisher":["Wrong work-level publisher"], "isbn":["0000000001"], "first_publish_year":1900,
         "editions":{"docs":[{"key":"/books/OL99M","title":"The Crossing, Vol. 1","publisher":["North Press"],
              "publish_date":["2024-04-01"],"language":["eng"],"isbn":["9780306406157"],"cover_i":135}]}},
        {"key":"https://example.com/OL99M","title":"Malformed item"}]}
        """.utf8)

    private func book() -> ShelfBook {
        ShelfBook(Edition(id: "private-id", title: "My edited title", author: "My credit", language: "en",
                          chapters: [], passages: [], artwork: [],
                          information: BookInformation(publisher: "Publisher from the EPUB", isbn: "9780306406157")))
    }

    func testPrefersEquivalentISBNOverFirstOrTranslatedEditionAndRejectsConflictingFacts() throws {
        let data = Data("""
        {"docs":[
          {"key":"OL5W","title":"A Ferry","cover_i":30,"editions":{"docs":[
            {"language":["eng"],"isbn":["9780140328721"],"publisher":["Other printing"],"cover_i":18},
            {"language":["jpn"],"isbn":["9780306406157"],"publisher":["Translation"]},
            {"language":["eng"],"isbn":["0306406152"],"publisher":["River Press"],"cover_i":17}]}},
          {"key":"OL6W","title":"My edited title","cover_i":23,"editions":{"docs":[
            {"language":["eng"],"isbn":["9780140328721"],"publisher":["Conflicting printing"]}]}}
        ]}
        """.utf8)
        let matches = try OpenLibrary.matches(in: data, for: book())
        XCTAssertEqual(matches.map(\.id), ["OL5W", "OL6W"])
        XCTAssertEqual(matches.first?.information.publisher, "River Press")
        XCTAssertEqual(matches.first?.coverID, 17)
        XCTAssertEqual(matches.last?.information.publisher, "")
        XCTAssertEqual(matches.last?.information.isbn, "")
        XCTAssertNil(matches.last?.coverID)
    }

    func testTypedISBNSelectsAndRanksTheMatchingPrintingWithoutOverridingLocalISBN() throws {
        let data = Data("""
        {"docs":[
          {"key":"OL4W","title":"My edited title","cover_i":37,"editions":{"docs":[
            {"language":["eng"],"isbn":["9780140328721"],"publisher":["Other"],"cover_i":38}]}},
          {"key":"OL7W","title":"River","editions":{"docs":[
            {"language":["eng"],"isbn":["9780140328721"],"publisher":["First"],"cover_i":14},
            {"language":["eng"],"isbn":["0306406152"],"publisher":["Second"],"cover_i":18}]}}
        ]}
        """.utf8)
        var copy = book()
        copy.information = BookInformation()
        let results = try OpenLibrary.matches(in: data, for: copy, requestedISBN: "978-0-306-40615-7")
        let best = try XCTUnwrap(results.first)
        XCTAssertEqual(best.id, "OL7W")
        XCTAssertEqual(best.information.publisher, "Second")
        XCTAssertEqual(best.coverID, 18)
        XCTAssertFalse(best.missingPrinting)
        XCTAssertEqual(best.fillingGaps(in: copy).information.isbn, "0306406152")
        let other = try XCTUnwrap(results.first { $0.id == "OL4W" })
        XCTAssertTrue(other.missingPrinting)
        XCTAssertTrue(other.information.isbn.isEmpty)
        XCTAssertTrue(other.information.publisher.isEmpty)
        XCTAssertNil(other.coverID)
        let conflicting = try OpenLibrary.matches(in: data, for: book(), requestedISBN: "9780140328721")
        XCTAssertEqual(conflicting.first?.coverID, 18)
    }

    func testCoverUsesTheSameCatalogHostWhenLargeImageWouldRedirect() async throws {
        var requests: [String] = []
        let result = try await OpenLibrary.coverBytes(135) { url in
            requests.append(url.absoluteString)
            let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: requests.count == 1 ? 302 : 200,
                httpVersion: nil, headerFields: ["Location": "https://other.example/cover"]))
            try OpenLibrary.validate(response, limit: 4_000_000)
            return Data([42])
        }
        XCTAssertEqual(requests, ["https://covers.openlibrary.org/b/id/135-L.jpg?default=false",
                                  "https://covers.openlibrary.org/b/id/135-M.jpg?default=false"])
        XCTAssertEqual(result, Data([42]))
    }

    func testCoverStopsAfterOneFallbackAndDoesNotRetryOrdinaryFailures() async {
        for (code, expected) in [(302, 2), (404, 1), (429, 1)] {
            var requests = 0
            do {
                _ = try await OpenLibrary.coverBytes(135) { url in
                    requests += 1
                    let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: code, httpVersion: nil, headerFields: nil))
                    try OpenLibrary.validate(response, limit: 4_000_000)
                    return Data()
                }
                XCTFail("Unsuccessful image response should not be accepted")
            } catch {
                XCTAssertEqual(requests, expected)
            }
        }
    }

    func testSelectionFillsOnlyGapsAndUsesEditionFacts() throws {
        let original = book()
        let results = try OpenLibrary.matches(in: response, for: original)
        XCTAssertEqual(results.count, 2)
        let best = try XCTUnwrap(results.first)
        XCTAssertEqual(best.id, "OL9W")
        XCTAssertEqual(best.coverID, 135)
        let edited = best.fillingGaps(in: original)
        XCTAssertEqual(edited.title, original.title)
        XCTAssertEqual(edited.author, original.author)
        XCTAssertEqual(edited.information.publisher, "Publisher from the EPUB")
        XCTAssertEqual(edited.information.published, "2024-04-01")
        XCTAssertEqual(edited.information.series, "The Crossing")
        XCTAssertEqual(edited.information.volume, "1")
        XCTAssertEqual(edited.information.subjects, ["Rivers", "Travel"])
        XCTAssertEqual(edited.workID, "OL9W")
    }

    func testOnlyTheConfirmedQueryIsSentAndRequestsNeverContainBookData() throws {
        let query = try OpenLibrary.searchURL(titleOrISBN: "Ferry & Water", author: "林", language: "ja")
        let fields = try XCTUnwrap(URLComponents(url: query, resolvingAgainstBaseURL: false)?.queryItems)
        XCTAssertEqual(query.scheme, "https")
        XCTAssertEqual(query.host, "openlibrary.org")
        XCTAssertEqual(fields.first { $0.name == "title" }?.value, "Ferry & Water")
        XCTAssertEqual(fields.first { $0.name == "author" }?.value, "林")
        XCTAssertEqual(fields.first { $0.name == "lang" }?.value, "ja")
        let isbn = try OpenLibrary.searchURL(titleOrISBN: "978-0-306-40615-7", author: "Private credit")
        XCTAssertFalse(isbn.absoluteString.contains("Private"))
        XCTAssertTrue(isbn.absoluteString.contains("9780306406157"))
        XCTAssertThrowsError(try OpenLibrary.searchURL(titleOrISBN: "   ", author: "林"))
    }

    func testOfficialSeriesFieldsSupplyTheNumberWithoutMixingMultipleSeries() throws {
        let data = Data("""
        {"docs":[
            {"key":"OL8W","title":"Sunrise","series_name":["Tides"],"series_position":["02.50"]},
            {"key":"OL9W","title":"Sunset","series_name":["Tides","River Tales"],"series_position":["6","1"]}
        ]}
        """.utf8)
        let matches = try OpenLibrary.matches(in: data, for: book())
        let facts = try XCTUnwrap(matches.first { $0.id == "OL8W" }?.information)
        XCTAssertEqual(facts.series, "Tides")
        XCTAssertEqual(facts.volume, "2.5")
        let other = try XCTUnwrap(matches.first { $0.id == "OL9W" }?.information)
        XCTAssertEqual(other.series, "")
        XCTAssertEqual(other.volume, "")
        let query = try OpenLibrary.searchURL(titleOrISBN: "Sunrise", author: "")
        let fields = URLComponents(url: query, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "fields" }
        let names = Set(try XCTUnwrap(fields?.value).split(separator: ","))
        XCTAssertTrue(names.isSuperset(of: ["series_name", "series_position", "editions.language"]))
        XCTAssertFalse(names.contains("editions.series"))
    }

    func testEquivalentLibraryLanguageCodesKeepMatchingPublisherAndJacketTogether() throws {
        let data = Data("""
        {"docs":[{"key":"OL2W","title":"Sunrise","editions":{"docs":[
          {"language":["eng"],"publisher":["Other Press"],"cover_i":11},
          {"language":["fre"],"publisher":["Rivière"],"cover_i":17}
        ]}}]}
        """.utf8)
        let shelf = ShelfBook(Edition(id: "fr", title: "Aube", author: "", language: "fr-CA",
                                     chapters: [], passages: [], artwork: []))
        let match = try XCTUnwrap(OpenLibrary.matches(in: data, for: shelf).first)
        XCTAssertEqual(match.information.publisher, "Rivière")
        XCTAssertEqual(match.coverID, 17)
    }
}
