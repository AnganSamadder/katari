import CryptoKit
import Foundation
#if !READER_QA
import Security
#endif

protocol AudiobookTransport: Sendable {
    func request(_ route: String, body: Data) async throws -> Data
}

protocol PremiumArchiveTransport: Sendable {
    var origin: URL { get }
    func accountID() throws -> String
    func request(_ route: String, body: Data, owner: String?) async throws -> Data
}

struct AudiobookHTTP: AudiobookTransport, PremiumArchiveTransport {
    let origin: URL

    static var configured: AudiobookHTTP? {
        #if READER_QA
        return nil
        #else
        let process = ProcessInfo.processInfo
        guard NSClassFromString("XCTestCase") == nil,
              !isSynthetic(arguments: process.arguments, environment: process.environment),
              let value = Bundle.main.object(forInfoDictionaryKey: "KatariAudiobookURL") as? String,
              let origin = serviceOrigin(value) else { return nil }
        return AudiobookHTTP(origin: origin)
        #endif
    }

    static func isSynthetic(arguments: [String], environment: [String: String]) -> Bool {
        arguments.contains { $0.hasPrefix("--qa-") || $0.hasSuffix("-qa") } ||
        environment.keys.contains { $0.hasPrefix("XCTest") || $0.hasPrefix("KATARI_QA_") } ||
        environment["XCODE_RUNNING_FOR_PREVIEWS"] == "1"
    }

    // Use one Keychain identity for equivalent spellings of an HTTPS origin.
    static func serviceOrigin(_ value: String) -> URL? {
        let raw = value.lowercased()
        guard raw.range(of: #"\Ahttps://[a-z0-9.-]+(?::[0-9]{1,5})?/?\z"#, options: .regularExpression) != nil,
              var components = URLComponents(string: raw), let host = components.host,
              !host.hasPrefix("."), !host.hasSuffix("."), !host.contains(".."),
              (1...65535).contains(components.port ?? 443) else { return nil }
        components.path = ""
        if components.port == 443 { components.port = nil }
        return components.url
    }

    #if READER_QA
    private let fixtureProtocol: URLProtocol.Type

    init(fixtureProtocol: URLProtocol.Type) {
        self.fixtureProtocol = fixtureProtocol
        origin = URL(string: "katari-audiobook-fixture://service.invalid")!
    }

    private func key() throws -> String { String(repeating: "0123456789abcdef", count: 4) }
    #else
    private func key() throws -> String {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "dev.local.lightnovel.reader.audiobooks.v1",
            kSecAttrAccount as String: origin.absoluteString,
            kSecAttrSynchronizable as String: true
        ]
        var lookup = query
        lookup[kSecReturnData as String] = true
        var result: CFTypeRef?
        var status = SecItemCopyMatching(lookup as CFDictionary, &result)
        if status == errSecItemNotFound {
            var item = query
            // Continue to fetch new parts while the phone is locked after the first unlock.
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            item[kSecValueData as String] = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
            let added = SecItemAdd(item as CFDictionary, nil)
            // Concurrent first requests must use the stored winner. Never replace a funded account.
            guard added == errSecSuccess || added == errSecDuplicateItem else { throw AudiobookServiceError.unavailable }
            status = SecItemCopyMatching(lookup as CFDictionary, &result)
        }
        guard status == errSecSuccess, let data = result as? Data, data.count == 32 else {
            throw AudiobookServiceError.unavailable
        }
        return data.map { String(format: "%02x", $0) }.joined()
    }
    #endif

    func accountID() throws -> String {
        AudiobookSelection.digest(try key())
    }

    func request(_ route: String, body: Data) async throws -> Data {
        try await request(route, body: body, owner: nil)
    }

    func request(_ route: String, body: Data, owner: String?) async throws -> Data {
        try Task.checkCancellation()
        guard route.range(of: #"\A[a-zA-Z0-9_-]+\z"#, options: .regularExpression) != nil,
              !route.hasPrefix("archive") || owner != nil else {
            throw AudiobookServiceError.unavailable
        }
        var request = URLRequest(url: origin.appending(path: "v1/audiobooks/\(route)"))
        request.httpMethod = "POST"
        request.httpBody = body
        request.httpShouldHandleCookies = false
        request.setValue(route == "archive" ? "application/octet-stream" : "application/json", forHTTPHeaderField: "Content-Type")
        // Check the exact Keychain value used on the wire, even if it changed since preflight.
        let credential = try key()
        if let owner, AudiobookSelection.digest(credential) != owner { throw AudiobookServiceError.service("wrong_account") }
        request.setValue(credential, forHTTPHeaderField: "X-Katari-Key")
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        #if READER_QA
        config.protocolClasses = [fixtureProtocol]
        #endif
        let (stream, result) = AsyncStream<Result<Data, AudiobookServiceError>>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let delegate = AudiobookResponse(route: route, result: result)
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: request)
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            task.resume()
            var iterator = stream.makeAsyncIterator()
            let response = await iterator.next()
            try Task.checkCancellation()
            guard let response else { throw AudiobookServiceError.unavailable }
            return try response.get()
        } onCancel: {
            task.cancel()
        }
    }
}

// One task per session. Only URLSession's serial delegate queue touches the buffer.
private final class AudiobookResponse: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let route: String
    private let result: AsyncStream<Result<Data, AudiobookServiceError>>.Continuation
    private var success = false
    private var limit = 0
    private var body = Data()

    init(route: String, result: AsyncStream<Result<Data, AudiobookServiceError>>.Continuation) {
        self.route = route
        self.result = result
    }

    private func finish(_ response: Result<Data, AudiobookServiceError>) {
        result.yield(response)
        result.finish()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        finish(.failure(.invalidResponse))
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 || (400...599).contains(http.statusCode) else {
            finish(.failure(.invalidResponse))
            completionHandler(.cancel)
            return
        }
        success = http.statusCode == 200
        let expected: String
        switch success ? route : "" {
        case "audio": expected = "audio/wav"; limit = 10_000_000
        case "archiveAudio": expected = "audio/mpeg"; limit = 8_000_000
        default: expected = "application/json"; limit = 4 * 1024 * 1024
        }
        guard http.mimeType == expected, http.expectedContentLength <= Int64(limit) else {
            finish(.failure(.invalidResponse))
            completionHandler(.cancel)
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard data.count <= limit - body.count else {
            finish(.failure(.invalidResponse))
            dataTask.cancel()
            return
        }
        body.append(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        struct Failure: Decodable { let error: String }
        if error != nil {
            finish(.failure(.unavailable))
        } else if success && !body.isEmpty {
            finish(.success(body))
        } else if !success, let code = try? JSONDecoder().decode(Failure.self, from: body).error,
                  code != "archive_deleted" || (task.response as? HTTPURLResponse)?.statusCode == 409,
                  code.range(of: #"\A[a-z][a-z0-9_]{0,63}\z"#, options: .regularExpression) != nil {
            finish(.failure(.service(code)))
        } else {
            finish(.failure(.invalidResponse))
        }
    }
}
