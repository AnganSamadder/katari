#if READER_QA
import Foundation
import XCTest
@testable import LightNovelApp

private final class NarrationFixtureProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { request.url?.scheme == "katari-narration-fixture" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, url.host == "api.elevenlabs.io", url.pathComponents.count == 5,
              url.pathComponents[1...2] == ["v1", "text-to-speech"], url.lastPathComponent == "with-timestamps",
              url.query == "output_format=mp3_44100_128", request.httpMethod == "POST",
              request.value(forHTTPHeaderField: "xi-api-key") == "fixture-key",
              request.value(forHTTPHeaderField: "Content-Type") == "application/json",
              request.value(forHTTPHeaderField: "Cookie") == nil else {
            XCTFail("Unexpected narration request or redirect")
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let voice = url.pathComponents[3]
        let status = Int(voice) ?? 200
        if voice == "Lost" {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        if voice == "Golden" {
            var payload = request.httpBody
            if payload == nil, let stream = request.httpBodyStream {
                stream.open()
                defer { stream.close() }
                var bytes = Data(), buffer = [UInt8](repeating: 0, count: 256)
                while true {
                    let n = stream.read(&buffer, maxLength: buffer.count)
                    if n <= 0 { break }
                    bytes.append(contentsOf: buffer.prefix(n))
                }
                payload = bytes
            }
            let fields = payload.flatMap { try? JSONDecoder().decode([String: String].self, from: $0) }
            XCTAssertEqual(fields, ["model_id": "eleven_multilingual_v2", "text": "承認した声"])
        }
        let headers = voice == "LongHeader" ? ["Content-Length": "12000001"] : [:]
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if voice == "LargeBody" {
            let block = Data(repeating: 0, count: 1_000_001)
            for _ in 0..<12 { client?.urlProtocol(self, didLoad: block) }
        } else {
            client?.urlProtocol(self, didLoad: Data("synthetic ".utf8))
            client?.urlProtocol(self, didLoad: Data("response".utf8))
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@MainActor
final class ElevenLabsNarrationTests: XCTestCase {
    private let adapter = ElevenLabsNarration(fixtureProtocol: NarrationFixtureProtocol.self)
    private let chunk = PremiumChapterQuote.Chunk(passages: 0...0, passageTexts: ["承認した声"])

    private func send(_ voice: String) async throws -> Data {
        try await adapter.start(chunk: chunk, voice: voice, model: .multilingual, key: "fixture-key").value
    }

    func testSendsOnlyApprovedTextAndModelAndCollectsResponseBytes() async throws {
        let data = try await send("Golden")
        XCTAssertEqual(String(decoding: data, as: UTF8.self), "synthetic response")
        for invalid in ["bad/id", "a?b", String(repeating: "a", count: 65)] {
            XCTAssertThrowsError(try adapter.start(chunk: chunk, voice: invalid, model: .flash, key: "fixture-key"))
        }
        XCTAssertThrowsError(try adapter.start(chunk: chunk, voice: "V", model: .flash, key: "bad\nkey"))
    }

    func testDefinitiveRejectionsRemainDistinctFromAmbiguousFailures() async throws {
        for voice in ["401", "403"] {
            do { _ = try await send(voice); XCTFail("Expected denial") }
            catch PremiumDispatchError.accessDenied {}
        }
        for voice in ["402", "429"] {
            do { _ = try await send(voice); XCTFail("Expected quota failure") }
            catch PremiumDispatchError.quotaLimited {}
        }
        for voice in ["302", "500", "Lost"] {
            do { _ = try await send(voice); XCTFail("Expected uncertain outcome") }
            catch PremiumTransportError.uncertain {}
        }
    }

    func testRejectsOversizedResponseBothWithAndWithoutDeclaredLength() async throws {
        for voice in ["LongHeader", "LargeBody"] {
            do { _ = try await send(voice); XCTFail("Expected response limit") }
            catch PremiumTransportError.responseTooLarge {}
        }
    }

    func testGenerationKeepsOrReleasesReservationAndDisconnectsOnlyTheRejectedCredential() async throws {
        let anchor = BookAnchor(editionID: "demo", href: "one", spineIndex: 0, selector: "p", offset: 0, length: 1, quote: "a")
        let book = Edition(id: "demo", title: "Demo", author: "", language: "en",
                           chapters: [BookChapter(href: "one", title: "One", firstPassage: 0)],
                           passages: [Passage(anchor: anchor, spokenText: "a")], artwork: [])
        for voice in ["401", "429", "Lost", "Malformed"] {
            let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let ledger = root.appending(path: "authorization.json")
            let connection = PremiumConnection(vault: FixturePremiumVault()) { _ in }
            try await connection.connect("fixture-key")
            try connection.setCloudTextAllowed(true)
            let quote = try await PremiumChapterQuote.estimate(edition: book, position: 0, voice: voice, model: .flash)
            do {
                _ = try await adapter.generate(approved: quote, edition: book, connection: connection, ledger: ledger,
                                               keyWithConsent: { "fixture-key" }, checkSelection: {})
                XCTFail("Unexpected audio")
            } catch PremiumDispatchError.accessDenied { XCTAssertEqual(voice, "401") }
            catch PremiumDispatchError.quotaLimited { XCTAssertEqual(voice, "429") }
            catch PremiumTransportError.uncertain { XCTAssertEqual(voice, "Lost") }
            catch PremiumAudioError.malformedResponse { XCTAssertEqual(voice, "Malformed") }
            let balance = await PremiumLocalBudget.read(from: ledger)
            let released = ["401", "429"].contains(voice)
            XCTAssertEqual(balance, .available(microdollars: released ? 1_000_000 : 999_960,
                                               history: .init(attempts: released ? [] : Set(quote.requestIDs))))
            XCTAssertEqual(connection.status, voice == "401" ? .disconnected : .connected)
        }
    }
}
#endif
