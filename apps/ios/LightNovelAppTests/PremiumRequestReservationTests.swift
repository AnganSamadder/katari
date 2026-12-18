import XCTest
@testable import LightNovelApp

final class PremiumRequestReservationTests: XCTestCase {
    private enum FixtureError: Error { case interrupted, revoked }

    private static func unexpectedDispatch(_ reason: String) -> Task<Void, Error> {
        XCTFail(reason)
        return Task {}
    }

    private func file() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root.appending(path: "authorization.json")
    }

    private func edition(_ lines: [String] = ["First request"]) -> Edition {
        let passages = lines.enumerated().map { i, text in
            Passage(anchor: BookAnchor(editionID: "book", href: "one", spineIndex: 0, selector: "#p\(i)",
                                       offset: 0, length: 1, quote: text), spokenText: text)
        }
        return Edition(id: "book", title: "Book", author: "", language: "en",
                       chapters: [BookChapter(href: "one", title: "One", firstPassage: 0)], passages: passages, artwork: [])
    }

    private func quote(_ book: Edition) async throws -> PremiumChapterQuote {
        try await PremiumChapterQuote.estimate(edition: book, position: 0, voice: "V", model: .flash)
    }

    func testReservationIsVisibleBeforeDispatchAndPersistsForTheNextCaller() async throws {
        let file = try file(), book = edition()
        let approved = try await quote(book)
        let service = PremiumRequestReservations.shared
        let replies = try await service.submit(approved: approved, edition: book, ledger: file, checkAuthorization: {}) { chunk in
            return Task {
                let key = approved.requestIDs[0]
                let balance = await PremiumLocalBudget.read(from: file)
                XCTAssertEqual(balance, .available(microdollars: 1_000_000 - approved.microdollars,
                                                   history: .init(attempts: [key])))
                do {
                    _ = try await service.submit(approved: approved, edition: book, ledger: file, checkAuthorization: {}) { _ in
                        Self.unexpectedDispatch("Concurrent request dispatched")
                    }
                    XCTFail("Concurrent submission accepted")
                } catch PremiumReservationError.busy {}
                return chunk.text
            }
        }
        XCTAssertEqual(replies, ["First request"])
        do {
            _ = try await service.submit(approved: approved, edition: book, ledger: file, checkAuthorization: {}) { _ in
                Self.unexpectedDispatch("Duplicate request dispatched")
            }
            XCTFail("Accepted durable duplicate")
        } catch PremiumReservationError.previousAttempt {}
    }

    func testReimportWithInferredLanguageCannotDispatchAnOlderPaidRequestAgain() async throws {
        let file = try file()
        var old = edition()
        old.language = "und"
        let approved = try await quote(old)
        let service = PremiumRequestReservations.shared
        _ = try await service.submit(approved: approved, edition: old, ledger: file, checkAuthorization: {}) { _ in
            Task { "first take" }
        }
        var updated = old
        updated.narrationIdentity = old.narrationSource
        updated.language = "en"
        let repeatQuote = try await quote(updated)
        do {
            _ = try await service.submit(approved: repeatQuote, edition: updated, ledger: file, checkAuthorization: {}) { _ in
                Self.unexpectedDispatch("Inferred language allowed a second paid request")
            }
            XCTFail("The earlier request should still be reserved")
        } catch PremiumReservationError.previousAttempt {}
    }

    func testRejectedSecondRequestReleasesOnlyItsReservationAndPreservesLegacyFields() async throws {
        let file = try file(), book = edition([String(repeating: "a", count: 1_200), "Two"])
        try Data(#"{"spent":80,"attempts":["old"],"retain":true,"consent":true,"extra":{"keep":7}}"#.utf8).write(to: file)
        let approved = try await quote(book)
        do {
            _ = try await PremiumRequestReservations.shared.submit(approved: approved, edition: book, ledger: file,
                                                                   checkAuthorization: {}) { chunk in
                Task {
                    if chunk.text == "Two" { throw PremiumDispatchError.notAccepted }
                    return chunk.text
                }
            }
            XCTFail("Expected rejection")
        } catch PremiumDispatchError.notAccepted {}
        let first = approved.requestIDs[0]
        let balance = await PremiumLocalBudget.read(from: file)
        XCTAssertEqual(balance, .available(microdollars: 1_000_000 - 80 - 1_200 * 40,
                                           history: .init(attempts: ["old", first], excerptAttempts: ["old"])))
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        XCTAssertEqual(fields["extra"] as? [String: Int], ["keep": 7])
        XCTAssertEqual(fields["retain"] as? Bool, true)
        XCTAssertEqual(fields["consent"] as? Bool, true)
    }

    func testDefiniteRejectionPermitsRetryWhileUncertainOutcomeAndCancellationFenceIt() async throws {
        let book = edition(), approved = try await quote(book)
        for cancelDuringDispatch in [false, true] {
            let file = try file()
            do {
                _ = try await PremiumRequestReservations.shared.submit(approved: approved, edition: book, ledger: file,
                                                                       checkAuthorization: {}) { _ in
                    Task<Void, Error> { throw PremiumDispatchError.notAccepted }
                }
                XCTFail("Expected rejection")
            } catch PremiumDispatchError.notAccepted {}
            let balance = await PremiumLocalBudget.read(from: file)
            XCTAssertEqual(balance, .available(microdollars: 1_000_000))
            let retry = Task {
                _ = try await PremiumRequestReservations.shared.submit(approved: approved, edition: book, ledger: file,
                                                                       checkAuthorization: {}) { _ in
                    Task<Void, Error> {
                        if cancelDuringDispatch {
                            withUnsafeCurrentTask { $0?.cancel() }
                            throw PremiumDispatchError.notAccepted
                        }
                        throw FixtureError.interrupted
                    }
                }
            }
            do { try await retry.value; XCTFail("Expected interruption") }
            catch is CancellationError { XCTAssertTrue(cancelDuringDispatch) }
            catch FixtureError.interrupted { XCTAssertFalse(cancelDuringDispatch) }
            do {
                _ = try await PremiumRequestReservations.shared.submit(approved: approved, edition: book, ledger: file,
                                                                       checkAuthorization: {}) { _ in Self.unexpectedDispatch("Retried uncertain request") }
                XCTFail("Expected durable fence")
            } catch PremiumReservationError.previousAttempt {}
        }
    }

    func testPreflightRejectsStaleEditionLegacyAttemptCorruptionAndWholeChapterOverBudget() async throws {
        let book = edition([String(repeating: "a", count: 1_200), "Two"]), approved = try await quote(book)
        let file = try file()
        var other = book
        other.id = "other"
        do {
            _ = try await PremiumRequestReservations.shared.submit(approved: approved, edition: other, ledger: file,
                                                                   checkAuthorization: {}) { _ in Self.unexpectedDispatch("Wrong edition") }
            XCTFail("Expected stale approval")
        } catch PremiumReservationError.stale {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        let legacy = approved.requestIDs[1]
        for (json, expected) in [
            (#"{"consent":false,"retain":false,"spent":951999,"attempts":[]}"#, PremiumReservationError.budgetExceeded),
            (#"{"consent":false,"retain":false,"spent":80,"attempts":["\#(legacy)"]}"#, .previousAttempt),
            (#"{"consent":false,"retain":false,"spent":-1,"attempts":[]}"#, .storage)
        ] {
            let bytes = Data(json.utf8)
            try bytes.write(to: file)
            do {
                _ = try await PremiumRequestReservations.shared.submit(approved: approved, edition: book, ledger: file,
                                                                       checkAuthorization: {}) { _ in Self.unexpectedDispatch("Unexpected dispatch") }
                XCTFail("Expected preflight failure")
            } catch let error as PremiumReservationError { XCTAssertEqual(error, expected) }
            XCTAssertEqual(try Data(contentsOf: file), bytes)
        }
    }

    func testCanonicallyEquivalentChangesToTextLanguageOrEditionInvalidateApproval() async throws {
        let file = try file()
        let composed = "\u{e9}", decomposed = "e\u{301}"
        var original = edition([composed])
        original.id = composed
        original.language = composed
        let approved = try await quote(original)
        var textChanged = original, languageChanged = original, idChanged = original
        textChanged.passages[0].spokenText = decomposed
        languageChanged.language = decomposed
        idChanged.id = decomposed
        for changed in [textChanged, languageChanged, idChanged] {
            do {
                _ = try await PremiumRequestReservations.shared.submit(approved: approved, edition: changed, ledger: file,
                                                                       checkAuthorization: {}) { _ in Self.unexpectedDispatch("Stale payload dispatched") }
                XCTFail("Accepted different UTF-8 request")
            } catch PremiumReservationError.stale {}
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    @MainActor func testChangedLedgerSurvivesAStaleReservation() async throws {
        let file = try file(), book = edition(), approved = try await quote(book)
        let replacement = Data(#"{"consent":false,"retain":true,"spent":80,"attempts":["earlier"]}"#.utf8)
        var checks = 0
        do {
            _ = try await PremiumRequestReservations.shared.submit(approved: approved, edition: book, ledger: file,
                                                                   checkAuthorization: {
                checks += 1
                if checks == 2 { try replacement.write(to: file, options: .atomic) }
            }) { _ in Self.unexpectedDispatch("Dispatched against a replaced ledger") }
            XCTFail("Expected stale reservation")
        } catch PremiumReservationError.stale {}
        XCTAssertEqual(try Data(contentsOf: file), replacement)
    }

    func testCancellingCallerCancelsStartedOperationAndLeavesReservation() async throws {
        let file = try file(), book = edition(), approved = try await quote(book)
        let (starts, started) = AsyncStream<Void>.makeStream()
        let caller = Task {
            defer { started.finish() }
            return try await PremiumRequestReservations.shared.submit(approved: approved, edition: book, ledger: file,
                                                                      checkAuthorization: {}) { _ in
                started.yield(())
                return Task {
                    try await Task.sleep(for: .seconds(5))
                    XCTFail("Started operation did not receive caller cancellation")
                }
            }
        }
        var iterator = starts.makeAsyncIterator()
        let didStart: Void? = await iterator.next()
        XCTAssertNotNil(didStart)
        caller.cancel()
        do { _ = try await caller.value; XCTFail("Expected cancellation") }
        catch is CancellationError {}
        let balance = await PremiumLocalBudget.read(from: file)
        XCTAssertEqual(balance, .available(microdollars: 1_000_000 - approved.microdollars,
                                           history: .init(attempts: Set(approved.requestIDs))))
    }

    func testPermissionLossAfterReservationReleasesBeforeDispatch() async throws {
        let file = try file(), book = edition(), approved = try await quote(book)
        do {
            _ = try await PremiumRequestReservations.shared.submit(approved: approved, edition: book, ledger: file,
                                                                   checkAuthorization: {
                if FileManager.default.fileExists(atPath: file.path) { throw FixtureError.revoked }
            }) { _ in Self.unexpectedDispatch("Dispatched after revocation") }
            XCTFail("Expected revocation")
        } catch FixtureError.revoked {}
        let balance = await PremiumLocalBudget.read(from: file)
        XCTAssertEqual(balance, .available(microdollars: 1_000_000))
    }
}
