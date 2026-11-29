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
        if voice == "Hold" {
            NotificationCenter.default.post(name: .init("KatariFixtureStarted"), object: nil)
            return
        }
        if voice == "Redirect" {
            let destination = URL(string: "katari-narration-fixture://unexpected.invalid/redirected")!
            let redirect = HTTPURLResponse(url: url, statusCode: 307, httpVersion: "HTTP/1.1",
                                           headerFields: ["Location": destination.absoluteString])!
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: destination), redirectResponse: redirect)
            return
        }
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
        } else if voice == "Approved" {
            let json = try! JSONEncoder().encode(["audio_base64": NarrationFixtureAudio.wave().base64EncodedString()])
            client?.urlProtocol(self, didLoad: json)
        } else {
            client?.urlProtocol(self, didLoad: Data("synthetic ".utf8))
            client?.urlProtocol(self, didLoad: Data("response".utf8))
        }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {
        if request.url?.pathComponents.contains("Hold") == true {
            NotificationCenter.default.post(name: .init("KatariFixtureStopped"), object: nil)
        }
    }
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

    func testStopsAtRedirectWithoutWaitingForTheRequestTimeout() async throws {
        let clock = ContinuousClock(), started = ContinuousClock.now
        do { _ = try await send("Redirect"); XCTFail("Followed a redirected POST") }
        catch PremiumTransportError.uncertain {}
        XCTAssertLessThan(started.duration(to: clock.now), .seconds(5))
    }

    func testRejectsOversizedResponseBothWithAndWithoutDeclaredLength() async throws {
        for voice in ["LongHeader", "LargeBody"] {
            do { _ = try await send(voice); XCTFail("Expected response limit") }
            catch PremiumTransportError.responseTooLarge {}
        }
    }

    private func book() -> Edition {
        let anchor = BookAnchor(editionID: "demo", href: "one", spineIndex: 0, selector: "p", offset: 0, length: 1, quote: "a")
        return Edition(id: "demo", title: "Demo", author: "", language: "en",
                           chapters: [BookChapter(href: "one", title: "One", firstPassage: 0)],
                           passages: [Passage(anchor: anchor, spokenText: "a")], artwork: [])
    }

    func testCancellationStopsTheURLSessionTask() async throws {
        let started = expectation(forNotification: .init("KatariFixtureStarted"), object: nil)
        let stopped = expectation(forNotification: .init("KatariFixtureStopped"), object: nil)
        let task = try adapter.start(chunk: chunk, voice: "Hold", model: .flash, key: "fixture-key")
        await fulfillment(of: [started], timeout: 5)
        task.cancel()
        do { _ = try await task.value; XCTFail("Cancelled transport returned data") }
        catch is CancellationError {}
        await fulfillment(of: [stopped], timeout: 5)
    }

    func testPreflightOfflineAndLossOfConnectivityBeforeStartAreRetryable() async throws {
        let book = book(), root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let ledger = root.appending(path: "authorization.json")
        let quote = try await PremiumChapterQuote.estimate(edition: book, position: 0, voice: "Approved", model: .flash)
        let connection = PremiumConnection(vault: FixturePremiumVault()) { _ in }
        try await connection.connect("fixture-key")
        try connection.setCloudTextAllowed(true)
        for initiallyOffline in [true, false] {
            do {
                _ = try await adapter.generate(approved: quote, edition: book, connection: connection, ledger: ledger,
                                               keyWithConsent: { "fixture-key" }, isOffline: {
                    initiallyOffline || FileManager.default.fileExists(atPath: ledger.path)
                }, checkSelection: {})
                XCTFail("Offline request started")
            } catch PremiumTransportError.offline {}
            let balance = await PremiumLocalBudget.read(from: ledger)
            XCTAssertEqual(balance, .available(microdollars: 1_000_000))
        }
        let chapter = try await adapter.generate(approved: quote, edition: book, connection: connection, ledger: ledger,
                                                 keyWithConsent: { "fixture-key" }, isOffline: { false }, checkSelection: {})
        XCTAssertEqual(chapter.clips.first?.duration ?? 0, 1, accuracy: 0.02)
        let clip = try XCTUnwrap(chapter.clips.first)
        XCTAssertEqual(try Data(contentsOf: clip.url), NarrationFixtureAudio.wave())
    }

    func testWithdrawingConsentCancelsTheActiveTransferAndKeepsItsReservation() async throws {
        let book = book(), root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let ledger = root.appending(path: "authorization.json")
        let connection = PremiumConnection(vault: FixturePremiumVault()) { _ in }
        try await connection.connect("fixture-key")
        try connection.setCloudTextAllowed(true)
        let quote = try await PremiumChapterQuote.estimate(edition: book, position: 0, voice: "Hold", model: .flash)
        let started = expectation(forNotification: .init("KatariFixtureStarted"), object: nil)
        let stopped = expectation(forNotification: .init("KatariFixtureStopped"), object: nil)
        let job = Task {
            try await adapter.generate(approved: quote, edition: book, connection: connection, ledger: ledger,
                                       keyWithConsent: { "fixture-key" }, isOffline: { false }, checkSelection: {})
        }
        await fulfillment(of: [started], timeout: 5)
        try connection.setCloudTextAllowed(false)
        do { _ = try await job.value; XCTFail("Completed after revocation") }
        catch is CancellationError {}
        await fulfillment(of: [stopped], timeout: 5)
        let balance = await PremiumLocalBudget.read(from: ledger)
        XCTAssertEqual(balance, .available(microdollars: 999_960, history: .init(attempts: Set(quote.requestIDs))))
        XCTAssertFalse(connection.allowsCloudText)
    }

    func testDenialDoesNotRemoveAReplacementCredential() async throws {
        let book = book(), root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let connection = PremiumConnection(vault: FixturePremiumVault()) { _ in }
        try await connection.connect("fixture-key")
        try connection.setCloudTextAllowed(true)
        let quote = try await PremiumChapterQuote.estimate(edition: book, position: 0, voice: "401", model: .flash)
        var reads = 0
        do {
            _ = try await adapter.generate(approved: quote, edition: book, connection: connection,
                                           ledger: root.appending(path: "authorization.json"), keyWithConsent: {
                reads += 1
                return reads <= 2 ? "fixture-key" : "replacement"
            }, isOffline: { false }, checkSelection: {})
            XCTFail("Expected denial")
        } catch PremiumDispatchError.accessDenied {}
        XCTAssertEqual(connection.status, .connected)
        XCTAssertTrue(connection.allowsCloudText)
    }

    func testGenerationKeepsOrReleasesReservationAndDisconnectsOnlyTheRejectedCredential() async throws {
        let book = book()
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
                                               keyWithConsent: { "fixture-key" }, isOffline: { false }, checkSelection: {})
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
