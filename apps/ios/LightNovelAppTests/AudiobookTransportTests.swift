#if READER_QA
import Foundation
import Testing
@testable import LightNovelApp

struct AudiobookTransportTests {
    private let service = AudiobookHTTP(fixtureProtocol: AudiobookFixture.self)

    private func send(_ scenario: String, route: String = "account") async throws -> Data {
        try await service.request(route, body: JSONEncoder().encode(["fixture": scenario]))
    }

    @Test func configurationRejectsNonOriginsAndCanonicalizesAccountScope() {
        #expect(AudiobookHTTP.configured == nil)
        #expect(AudiobookHTTP.serviceOrigin("HTTPS://BOOKS.INVALID:443/")?.absoluteString == "https://books.invalid")
        #expect(AudiobookHTTP.serviceOrigin("https://books.invalid:8443")?.port == 8443)
        for invalid in ["", "$(AUDIOBOOK_URL)", "http://books.invalid", "https://", "https://books.invalid//",
                        "https://user@books.invalid", "https://books.invalid?q=1", "https://books.invalid#fragment",
                        "https://books.invalid:0", "https://books.invalid:65536", "https://books.invalid/v1",
                        "https://books.invalid%2Fpath", "https://books.invalid\n"] {
            #expect(AudiobookHTTP.serviceOrigin(invalid) == nil)
        }
    }

    @Test func syntheticLaunchesDisableTheLiveService() {
        #expect(AudiobookHTTP.isSynthetic(arguments: ["Katari"], environment: [:]) == false)
        for flag in ["--premium-qa", "--qa-reset-library", "--qa-library", "--audiobook-qa"] {
            #expect(AudiobookHTTP.isSynthetic(arguments: ["Katari", flag], environment: [:]))
        }
        for name in ["XCTestConfigurationFilePath", "XCTestBundlePath", "XCTestSessionIdentifier",
                     "KATARI_QA_NARRATION_RUN", "XCODE_RUNNING_FOR_PREVIEWS"] {
            #expect(AudiobookHTTP.isSynthetic(arguments: [], environment: [name: "1"]))
        }
    }

    @Test func accountIsTheDigestOfTheTransmittedHexKey() async throws {
        #expect(try service.accountID() == "a8ae6e6ee929abea3afcfc5258c8ccd6f85273e0d4626d26c7279f3250f77c8e")
        let response = try await send("account")
        #expect(response == Data(#"{"credits":20}"#.utf8))
        for route in ["", "../other", "audio?foo", "audio%2Fpart", "a/b", "//elsewhere.invalid"] {
            await #expect(throws: AudiobookServiceError.unavailable) { try await send("account", route: route) }
        }
    }

    @Test func privateAudioRequiresTheRightMediaTypeAndAccount() async throws {
        let owner = try service.accountID()
        let body = Data(#"{"fixture":"mp3"}"#.utf8)
        let bytes = try await service.request("archiveAudio", body: body, owner: owner)
        #expect(bytes == Data([255, 251, 144, 0]))
        await #expect(throws: AudiobookServiceError.invalidResponse) {
            try await service.request("archiveAudio", body: Data(#"{"fixture":"account"}"#.utf8), owner: owner)
        }
        await #expect(throws: AudiobookServiceError.unavailable) {
            try await service.request("archiveAudio", body: body)
        }
    }

    @Test func binaryUploadRequiresTheApprovedIdentityAndRefusesRedirects() async throws {
        let owner = try service.accountID()
        let body = Data(#"{"fixture":"account"}"#.utf8)
        await #expect(throws: AudiobookServiceError.unavailable) {
            try await service.request("archive", body: body)
        }
        await #expect(throws: AudiobookServiceError.service("wrong_account")) {
            try await service.request("archive", body: body, owner: String(repeating: "0", count: 64))
        }
        let ack = try await service.request("archive", body: body, owner: owner)
        #expect(ack == Data(#"{"credits":20}"#.utf8))
        await #expect(throws: AudiobookServiceError.invalidResponse) {
            try await service.request("archive", body: Data(#"{"fixture":"redirect"}"#.utf8), owner: owner)
        }
        await #expect(throws: AudiobookServiceError.invalidResponse) {
            try await service.request("archive", body: Data(#"{"fixture":"unexpectedDelete"}"#.utf8), owner: owner)
        }
        await #expect(throws: AudiobookServiceError.service("archive_deleted")) {
            try await service.request("archive", body: Data(#"{"fixture":"deleted"}"#.utf8), owner: owner)
        }
    }

    @Test func errorsRetainServiceCodesWithoutShowingServerText() async throws {
        let expected = AudiobookServiceError.service("insufficient_credits")
        await #expect(throws: expected) { try await send("credits", route: "audio") }
        #expect(expected.localizedDescription.contains("insufficient_credits") == false)
        #expect(AudiobookServiceError.service("private_detail").localizedDescription.contains("private_detail") == false)
        await #expect(throws: AudiobookServiceError.unavailable) { try await send("offline") }
        for scenario in ["malformed", "redirect", "partial", "empty", "wrongType"] {
            await #expect(throws: AudiobookServiceError.invalidResponse) { try await send(scenario) }
        }
        await #expect(throws: AudiobookServiceError.invalidResponse) { try await send("wrongType", route: "audio") }
    }

    @Test func enforcesDeclaredAndStreamedLimitsIncludingErrorsOnAudioRoute() async throws {
        for (route, limit) in [("account", 4 * 1024 * 1024), ("audio", 10_000_000)] {
            let response = try await send("exact", route: route)
            #expect(response.count == limit)
            for scenario in ["largeHeader", "largeStream"] {
                await #expect(throws: AudiobookServiceError.invalidResponse) { try await send(scenario, route: route) }
            }
        }
        await #expect(throws: AudiobookServiceError.invalidResponse) { try await send("largeError", route: "audio") }
    }

    @Test(.timeLimit(.minutes(1))) func cancellationStopsAnActiveRequest() async {
        var events = AudiobookFixture.lifecycle.stream.makeAsyncIterator()
        let task = Task { try await send("hold") }
        #expect(await events.next() == "started")
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(await events.next() == "stopped")
    }
}

private final class AudiobookFixture: URLProtocol {
    static let lifecycle = AsyncStream<String>.makeStream(bufferingPolicy: .bufferingOldest(2))
    private var holding = false

    override class func canInit(with request: URLRequest) -> Bool { request.url?.scheme == "katari-audiobook-fixture" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    private func payload() -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var bytes = [UInt8](repeating: 0, count: 128)
        let count = stream.read(&bytes, maxLength: bytes.count)
        return count > 0 ? Data(bytes.prefix(count)) : nil
    }

    override func startLoading() {
        guard let url = request.url, url.host == "service.invalid",
              ["/v1/audiobooks/account", "/v1/audiobooks/audio", "/v1/audiobooks/archive", "/v1/audiobooks/archiveAudio"].contains(url.path), url.query == nil,
              request.httpMethod == "POST", request.value(forHTTPHeaderField: "Content-Type") ==
                (url.lastPathComponent == "archive" ? "application/octet-stream" : "application/json"),
              request.value(forHTTPHeaderField: "xi-api-key") == nil,
              request.value(forHTTPHeaderField: "X-Katari-Key") == String(repeating: "0123456789abcdef", count: 4),
              request.value(forHTTPHeaderField: "Cookie") == nil,
              let data = payload(), let scenario = try? JSONDecoder().decode([String: String].self, from: data)["fixture"] else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let audio = url.lastPathComponent == "audio"
        let limit = audio ? 10_000_000 : 4 * 1024 * 1024
        var headers = ["Content-Type": audio ? "audio/wav" : "application/json; charset=utf-8"]
        var status = 200
        var body = Data(#"{"credits":20}"#.utf8)
        switch scenario {
        case "mp3":
            headers["Content-Type"] = "audio/mpeg"
            body = Data([255, 251, 144, 0])
        case "hold":
            holding = true
            Self.lifecycle.continuation.yield("started")
            return
        case "offline":
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        case "redirect":
            let target = URL(string: "katari-audiobook-fixture://other.invalid/redirect")!
            let response = HTTPURLResponse(url: url, statusCode: 307, httpVersion: "HTTP/1.1",
                                           headerFields: ["Location": target.absoluteString])!
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: target), redirectResponse: response)
            return
        case "credits", "largeError":
            status = 402
            headers["Content-Type"] = "application/json"
            body = Data(#"{"error":"insufficient_credits"}"#.utf8)
            if scenario == "largeError" { headers["Content-Length"] = "4194305" }
        case "deleted", "unexpectedDelete":
            status = scenario == "deleted" ? 409 : 500
            body = Data(#"{"error":"archive_deleted"}"#.utf8)
        case "malformed":
            status = 500
            body = Data(#"{"error":"private server message"}"#.utf8)
        case "partial": status = 206
        case "empty": body = Data()
        case "wrongType": headers["Content-Type"] = audio ? "application/json" : "audio/wav"
        case "largeHeader": headers["Content-Length"] = String(limit + 1)
        case "exact", "largeStream": body = Data(repeating: 32, count: limit)
        default: break
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        if scenario == "largeStream" { client?.urlProtocol(self, didLoad: Data([0])) }
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {
        if holding { Self.lifecycle.continuation.yield("stopped") }
    }
}
#endif
