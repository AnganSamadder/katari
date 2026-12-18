import Foundation
#if !READER_QA
import Network
#endif

enum PremiumTransportError: Error {
    case offline, uncertain, responseTooLarge
}

/// Each URLSession uses its own delegate and serial delegate queue.
private final class NarrationResponse: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let result: AsyncThrowingStream<Data, Error>.Continuation
    private var receivedOK = false
    private var body = Data()

    init(_ result: AsyncThrowingStream<Data, Error>.Continuation) { self.result = result }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        result.finish(throwing: PremiumTransportError.uncertain)
        task.cancel()
        return nil
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let error: Error
        switch (response as? HTTPURLResponse)?.statusCode {
        case 200 where response.expectedContentLength <= Int64(PremiumNarrationClip.maximumResponseBytes):
            receivedOK = true
            completionHandler(.allow)
            return
        case 200: error = PremiumTransportError.responseTooLarge
        case 401, 403: error = PremiumDispatchError.accessDenied
        case 402, 429: error = PremiumDispatchError.quotaLimited
        default: error = PremiumTransportError.uncertain
        }
        result.finish(throwing: error)
        completionHandler(.cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard receivedOK else { return }
        guard data.count <= PremiumNarrationClip.maximumResponseBytes - body.count else {
            receivedOK = false
            result.finish(throwing: PremiumTransportError.responseTooLarge)
            dataTask.cancel()
            return
        }
        body.append(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if receivedOK, error == nil {
            result.yield(body)
            result.finish()
        } else {
            result.finish(throwing: PremiumTransportError.uncertain)
        }
    }
}

struct ElevenLabsNarration {
    private let archive: PremiumArchive?
    #if READER_QA
    private let fixtureProtocol: URLProtocol.Type
    init(fixtureProtocol: URLProtocol.Type, archive: PremiumArchive? = nil) {
        self.fixtureProtocol = fixtureProtocol
        self.archive = archive
    }
    #else
    private init(archive: PremiumArchive) { self.archive = archive }

    @MainActor static func generate(approved: PremiumChapterQuote, edition: Edition,
                                    saving: PremiumDownloads.GenerationSave? = nil,
                                    didStart: @escaping @MainActor @Sendable () -> Void = {},
                                    checkSelection: @escaping @MainActor @Sendable () throws -> Void) async throws -> PremiumGeneratedChapter {
        // The environment is disabled for test runners and synthetic launches in Release.
        guard let connection = PremiumEnvironment.connection else { throw PremiumConnectionError.unavailable }
        guard let archive = PremiumEnvironment.archive else { throw PremiumArchiveError.unavailable }
        try checkSelection()
        guard connection.status == .connected, connection.allowsCloudText else { throw PremiumConnectionError.unavailable }
        let revision = connection.authorizationRevision
        let vault = KeychainPremiumVault()
        let monitor = NWPathMonitor()
        defer { monitor.cancel() }
        let (updates, ready) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        monitor.pathUpdateHandler = { _ in ready.yield(()); ready.finish() }
        monitor.start(queue: DispatchQueue(label: "Katari.NarrationConnectivity"))
        var iterator = updates.makeAsyncIterator()
        let first: Void? = await iterator.next()
        try Task.checkCancellation()
        guard first != nil, connection.authorizationRevision == revision else { throw PremiumConnectionError.unavailable }
        return try await Self(archive: archive).generate(approved: approved, edition: edition, connection: connection,
                                         ledger: PremiumEnvironment.budgetURL, keyWithConsent: { try vault.authorizedNarrationKey() },
                                         isOffline: { monitor.currentPath.status == .unsatisfied }, saving: saving, didStart: didStart, checkSelection: checkSelection)
    }
    #endif

    @MainActor func generate(approved: PremiumChapterQuote, edition: Edition, connection: PremiumConnection,
                             ledger: URL, keyWithConsent: @escaping @MainActor @Sendable () throws -> String,
                             isOffline: @escaping @MainActor @Sendable () -> Bool,
                             saving: PremiumDownloads.GenerationSave? = nil,
                             didStart: @escaping @MainActor @Sendable () -> Void = {},
                             checkSelection: @escaping @MainActor @Sendable () throws -> Void) async throws -> PremiumGeneratedChapter {
        try checkSelection()
        guard connection.status == .connected, connection.allowsCloudText else { throw PremiumConnectionError.unavailable }
        let revision = connection.authorizationRevision
        guard !isOffline() else { throw PremiumTransportError.offline }
        let approvedKey = try keyWithConsent()
        let credentialRevision = connection.credentialRevision
        do {
            return try await connection.duringNarration { [self] in
                let creation = try await archive?.begin(quote: approved, edition: edition)
                return try await PremiumGeneratedChapter.generate(approved: approved, edition: edition, ledger: ledger,
                                                              cache: connection.sessionAudio, saving: saving, creation: creation, checkAuthorization: {
                    try checkSelection()
                    guard connection.authorizationRevision == revision, connection.status == .connected,
                          connection.allowsCloudText else { throw PremiumConnectionError.unavailable }
                }) { chunk in
                    guard !isOffline() else { throw PremiumTransportError.offline }
                    let key = try keyWithConsent()
                    guard key == approvedKey else { throw PremiumConnectionError.unavailable }
                    let request = try start(chunk: chunk, voice: approved.voice, model: approved.model, key: key)
                    didStart()
                    return request
                }
            }
        } catch PremiumDispatchError.accessDenied {
            if connection.credentialRevision == credentialRevision {
                let currentKey = try? keyWithConsent()
                if currentKey == approvedKey || currentKey == nil {
                    try connection.rejectCredential(removeStoredKey: currentKey == approvedKey)
                }
            }
            throw PremiumDispatchError.accessDenied
        }
    }

    @MainActor func start(chunk: PremiumChapterQuote.Chunk, voice: String, model: PremiumModel, key: String) throws -> Task<Data, Error> {
        guard PremiumChapterQuote.isValidVoice(voice) else { throw PremiumQuoteError.invalidVoice }
        guard (1...512).contains(key.utf8.count), key.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw PremiumConnectionError.unavailable
        }
        let url = URL(string: "https://api.elevenlabs.io/v1/text-to-speech/\(voice)/with-timestamps?output_format=mp3_44100_128")!
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.httpMethod = "POST"
        request.setValue(key, forHTTPHeaderField: "xi-api-key")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpShouldHandleCookies = false
        request.httpBody = try JSONEncoder().encode(["text": chunk.text, "model_id": model.rawValue])

        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        #if READER_QA
        // A fixture that declines a request must never fall through to an external host.
        let fixtureURL = URL(string: "katari-narration-fixture://api.elevenlabs.io" + url.path + "?" + (url.query ?? ""))!
        request.url = fixtureURL
        config.protocolClasses = [fixtureProtocol]
        #endif
        let (stream, result) = AsyncThrowingStream<Data, Error>.makeStream()
        let session = URLSession(configuration: config, delegate: NarrationResponse(result), delegateQueue: nil)
        let transport = session.dataTask(with: request)
        transport.resume()
        session.finishTasksAndInvalidate()
        return Task {
            try await withTaskCancellationHandler {
                var iterator = stream.makeAsyncIterator()
                if let response = try await iterator.next() { return response }
                try Task.checkCancellation()
                throw PremiumTransportError.uncertain
            } onCancel: {
                transport.cancel()
            }
        }
    }
}
