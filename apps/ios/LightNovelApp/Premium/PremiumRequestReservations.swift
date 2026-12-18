import Foundation

enum PremiumReservationError: Error, Equatable {
    case busy, stale, previousAttempt, budgetExceeded, storage
}

/// Only a definitive rejection before provider acceptance allows the reservation to be released.
enum PremiumDispatchError: Error {
    case notAccepted, accessDenied, quotaLimited
}

actor PremiumRequestReservations {
    static let shared = PremiumRequestReservations()
    private var activeFiles: Set<URL> = []
    private init() {}

    /// The adapter must start the request synchronously on the main actor and return a task for its result.
    /// Throw synchronously only if the request has not started.
    /// This keeps the last permission check and the start in one uninterrupted actor turn.
    /// A response or ambiguous failure keeps the attempt on disk, including after cancellation or relaunch.
    func submit<Response: Sendable>(
        approved: PremiumChapterQuote, edition: Edition, ledger: URL, pinned: [String: Response] = [:],
        checkAuthorization: @MainActor @Sendable () throws -> Void,
        checkStorage: (@Sendable () async throws -> Void)? = nil,
        didPrepare: (@Sendable (PremiumChapterQuote.Chunk, Response) async throws -> Void)? = nil,
        startDispatch: @MainActor @Sendable (PremiumChapterQuote.Chunk) throws -> Task<Response, Error>
    ) async throws -> [Response] {
        guard ledger.isFileURL else { throw PremiumReservationError.storage }
        let file = ledger.standardizedFileURL
        guard activeFiles.insert(file).inserted else { throw PremiumReservationError.busy }
        defer { activeFiles.remove(file) }

        try Task.checkCancellation()
        try await checkAuthorization()
        var snapshot = try PremiumLocalBudget.contents(at: file)
        guard case let .available(remaining, history) = try PremiumLocalBudget.decoded(snapshot) else {
            throw PremiumReservationError.storage
        }
        guard Set(pinned.keys) == approved.cachedRequestIDs else { throw PremiumReservationError.stale }
        let current = try await PremiumChapterQuote.estimate(edition: edition, position: approved.passages.lowerBound,
                                                             voice: approved.voice, model: approved.model, history: history,
                                                             cachedBytesByRequest: approved.cachedBytesByRequest)
        guard !current.hasRecordedAttempt else { throw PremiumReservationError.previousAttempt }
        // Swift String equality permits different UTF-8 representations. Bind approval to the exact provider payloads.
        let requestIDs = approved.requestIDs
        guard current == approved, current.requestIDs == requestIDs else { throw PremiumReservationError.stale }
        guard approved.microdollars <= remaining else { throw PremiumReservationError.budgetExceeded }

        var responses: [Response] = []
        for (chunk, id) in zip(approved.chunks, requestIDs) {
            try Task.checkCancellation()
            try await checkAuthorization()
            try await checkStorage?()
            if let hit = pinned[id] {
                try await didPrepare?(chunk, hit)
                responses.append(hit)
                continue
            }
            let cost = chunk.characters * approved.model.microdollarsPerCharacter
            snapshot = try update(file, expected: snapshot, requestID: id, cost: cost, reserving: true)
            let operation: Task<Response, Error>
            do {
                operation = try await MainActor.run {
                    try checkAuthorization()
                    try Task.checkCancellation()
                    return try startDispatch(chunk)
                }
            } catch {
                _ = try update(file, expected: snapshot, requestID: id, cost: cost, reserving: false)
                throw error
            }
            let response: Response
            do {
                response = try await withTaskCancellationHandler {
                    try await operation.value
                } onCancel: {
                    operation.cancel()
                }
                guard !operation.isCancelled else { throw CancellationError() }
            } catch let rejection as PremiumDispatchError where !Task.isCancelled && !operation.isCancelled {
                _ = try update(file, expected: snapshot, requestID: id, cost: cost, reserving: false)
                throw rejection
            } catch {
                if operation.isCancelled { throw CancellationError() }
                try Task.checkCancellation()
                throw error
            }
            try Task.checkCancellation()
            try await didPrepare?(chunk, response)
            responses.append(response)
        }
        return responses
    }

    func setRetention(_ allowed: Bool, at file: URL) throws {
        guard !activeFiles.contains(file.standardizedFileURL) else { throw PremiumReservationError.busy }
        let snapshot = try PremiumLocalBudget.contents(at: file)
        _ = try mutate(file, expected: snapshot) { fields, _, _ in
            fields["retain"] = allowed
            fields["pendingDownloadPurge"] = allowed ? nil : true
        }
    }

    /// Compare and update under the same file coordination claim. Preserve unrelated authorization fields.
    private func update(_ file: URL, expected: Data?, requestID: String, cost: Int, reserving: Bool) throws -> Data {
        try mutate(file, expected: expected) { fields, remaining, history in
            var attempts = history.attempts
            let spent = PremiumLocalBudget.limit - remaining
            if reserving {
                guard attempts.insert(requestID).inserted else { throw PremiumReservationError.previousAttempt }
                guard cost <= remaining else { throw PremiumReservationError.budgetExceeded }
                fields["spent"] = spent + cost
            } else {
                guard attempts.remove(requestID) != nil, cost <= spent else { throw PremiumReservationError.storage }
                fields["spent"] = spent - cost
            }
            fields["attempts"] = attempts.sorted()
            // Older records inferred excerpt history from attempts. Freeze that set before adding a chapter request.
            fields["excerptAttempts"] = history.excerptAttempts.sorted()
        }
    }

    private func mutate(_ file: URL, expected: Data?,
                        apply: (inout [String: Any], Int, PremiumAttemptHistory) throws -> Void) throws -> Data {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        var coordinationError: NSError?
        var outcome: Result<Data, Error>?
        NSFileCoordinator().coordinate(writingItemAt: file, options: [], error: &coordinationError) { coordinated in
            outcome = Result {
                guard try PremiumLocalBudget.contents(at: coordinated) == expected else { throw PremiumReservationError.stale }
                guard case let .available(remaining, history) = try PremiumLocalBudget.decoded(expected) else {
                    throw PremiumReservationError.storage
                }
                var fields: [String: Any] = ["consent": false, "retain": false, "spent": 0, "attempts": [String]()]
                if let expected {
                    guard let saved = try JSONSerialization.jsonObject(with: expected) as? [String: Any] else {
                        throw PremiumReservationError.storage
                    }
                    fields = saved
                }
                try apply(&fields, remaining, history)
                let data = try JSONSerialization.data(withJSONObject: fields, options: .sortedKeys)
                try data.write(to: coordinated, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                return data
            }
        }
        if let coordinationError { throw coordinationError }
        guard let outcome else { throw PremiumReservationError.storage }
        return try outcome.get()
    }
}
