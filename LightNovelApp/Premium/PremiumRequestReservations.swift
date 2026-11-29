import Foundation

enum PremiumReservationError: Error, Equatable {
    case busy, stale, previousAttempt, budgetExceeded, storage
}

/// Only a definitive rejection before provider acceptance allows the reservation to be released.
enum PremiumDispatchError: Error {
    case notAccepted
}

actor PremiumRequestReservations {
    static let shared = PremiumRequestReservations()
    private var activeFiles: Set<URL> = []
    private init() {}

    /// The caller supplies current authorization and an adapter that submits one request.
    /// A response or ambiguous failure keeps the attempt on disk, including after cancellation or relaunch.
    func submit<Response: Sendable>(
        approved: PremiumChapterQuote, edition: Edition, ledger: URL,
        checkAuthorization: @MainActor @Sendable () throws -> Void,
        dispatch: @Sendable (PremiumChapterQuote.Chunk) async throws -> Response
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
        let current = try await PremiumChapterQuote.estimate(edition: edition, position: approved.passages.lowerBound,
                                                             voice: approved.voice, model: approved.model, history: history)
        guard !current.hasRecordedAttempt else { throw PremiumReservationError.previousAttempt }
        guard current == approved else { throw PremiumReservationError.stale }
        guard approved.microdollars <= remaining else { throw PremiumReservationError.budgetExceeded }

        var responses: [Response] = []
        for chunk in approved.chunks {
            try Task.checkCancellation()
            try await checkAuthorization()
            let id = chunk.requestID(edition: edition, voice: approved.voice, model: approved.model)
            let cost = chunk.characters * approved.model.microdollarsPerCharacter
            snapshot = try update(file, expected: snapshot, requestID: id, cost: cost, reserving: true)
            do {
                try Task.checkCancellation()
                try await checkAuthorization()
                try Task.checkCancellation()
            } catch {
                _ = try update(file, expected: snapshot, requestID: id, cost: cost, reserving: false)
                throw error
            }
            do {
                responses.append(try await dispatch(chunk))
            } catch PremiumDispatchError.notAccepted where !Task.isCancelled {
                _ = try update(file, expected: snapshot, requestID: id, cost: cost, reserving: false)
                throw PremiumDispatchError.notAccepted
            } catch {
                try Task.checkCancellation()
                throw error
            }
            try Task.checkCancellation()
        }
        return responses
    }

    /// Compare and update under the same file coordination claim. Preserve unrelated authorization fields.
    private func update(_ file: URL, expected: Data?, requestID: String, cost: Int, reserving: Bool) throws -> Data {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        var coordinationError: NSError?
        var outcome: Result<Data, Error>?
        NSFileCoordinator().coordinate(writingItemAt: file, options: [], error: &coordinationError) { coordinated in
            outcome = Result {
                guard try PremiumLocalBudget.contents(at: coordinated) == expected else { throw PremiumReservationError.stale }
                guard case let .available(remaining, history) = try PremiumLocalBudget.decoded(expected) else {
                    throw PremiumReservationError.storage
                }
                var fields: [String: Any] = ["consent": false, "retain": false]
                if let expected {
                    guard let saved = try JSONSerialization.jsonObject(with: expected) as? [String: Any] else {
                        throw PremiumReservationError.storage
                    }
                    fields = saved
                }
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
