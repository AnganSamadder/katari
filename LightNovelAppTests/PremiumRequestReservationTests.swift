import XCTest
@testable import LightNovelApp

final class PremiumRequestReservationTests: XCTestCase {
    private enum FixtureError: Error { case interrupted, revoked }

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
            let key = chunk.requestID(edition: book, voice: "V", model: .flash)
            let balance = await PremiumLocalBudget.read(from: file)
            XCTAssertEqual(balance, .available(microdollars: 1_000_000 - approved.microdollars,
                                               history: .init(attempts: [key])))
            do {
                _ = try await service.submit(approved: approved, edition: book, ledger: file, checkAuthorization: {}) { _ in
                    XCTFail("Concurrent request dispatched")
                }
                XCTFail("Concurrent submission accepted")
            } catch PremiumReservationError.busy {}
            return chunk.text
        }
        XCTAssertEqual(replies, ["First request"])
        do {
            _ = try await service.submit(approved: approved, edition: book, ledger: file, checkAuthorization: {}) { _ in
                XCTFail("Duplicate request dispatched")
            }
            XCTFail("Accepted durable duplicate")
        } catch PremiumReservationError.previousAttempt {}
    }

    func testRejectedSecondRequestReleasesOnlyItsReservationAndPreservesLegacyFields() async throws {
        let file = try file(), book = edition([String(repeating: "a", count: 1_200), "Two"])
        try Data(#"{"spent":80,"attempts":["old"],"retain":true,"consent":true,"extra":{"keep":7}}"#.utf8).write(to: file)
        let approved = try await quote(book)
        do {
            _ = try await PremiumRequestReservations.shared.submit(approved: approved, edition: book, ledger: file,
                                                                   checkAuthorization: {}) { chunk in
                if chunk.text == "Two" { throw PremiumDispatchError.notAccepted }
                return chunk.text
            }
            XCTFail("Expected rejection")
        } catch PremiumDispatchError.notAccepted {}
        let first = approved.chunks[0].requestID(edition: book, voice: "V", model: .flash)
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
                    throw PremiumDispatchError.notAccepted
                }
                XCTFail("Expected rejection")
            } catch PremiumDispatchError.notAccepted {}
            let balance = await PremiumLocalBudget.read(from: file)
            XCTAssertEqual(balance, .available(microdollars: 1_000_000))
            let retry = Task {
                _ = try await PremiumRequestReservations.shared.submit(approved: approved, edition: book, ledger: file,
                                                                       checkAuthorization: {}) { _ in
                    if cancelDuringDispatch {
                        withUnsafeCurrentTask { $0?.cancel() }
                        throw PremiumDispatchError.notAccepted
                    }
                    throw FixtureError.interrupted
                }
            }
            do { try await retry.value; XCTFail("Expected interruption") }
            catch is CancellationError { XCTAssertTrue(cancelDuringDispatch) }
            catch FixtureError.interrupted { XCTAssertFalse(cancelDuringDispatch) }
            do {
                _ = try await PremiumRequestReservations.shared.submit(approved: approved, edition: book, ledger: file,
                                                                       checkAuthorization: {}) { _ in XCTFail("Retried uncertain request") }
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
                                                                   checkAuthorization: {}) { _ in XCTFail("Wrong edition") }
            XCTFail("Expected stale approval")
        } catch PremiumReservationError.stale {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        let legacy = approved.chunks[1].requestID(edition: book, voice: "V", model: .flash)
        for (json, expected) in [
            (#"{"consent":false,"retain":false,"spent":951999,"attempts":[]}"#, PremiumReservationError.budgetExceeded),
            (#"{"consent":false,"retain":false,"spent":80,"attempts":["\#(legacy)"]}"#, .previousAttempt),
            (#"{"consent":false,"retain":false,"spent":-1,"attempts":[]}"#, .storage)
        ] {
            let bytes = Data(json.utf8)
            try bytes.write(to: file)
            do {
                _ = try await PremiumRequestReservations.shared.submit(approved: approved, edition: book, ledger: file,
                                                                       checkAuthorization: {}) { _ in XCTFail("Unexpected dispatch") }
                XCTFail("Expected preflight failure")
            } catch let error as PremiumReservationError { XCTAssertEqual(error, expected) }
            XCTAssertEqual(try Data(contentsOf: file), bytes)
        }
    }

    func testPermissionLossAfterReservationReleasesBeforeDispatch() async throws {
        let file = try file(), book = edition(), approved = try await quote(book)
        do {
            _ = try await PremiumRequestReservations.shared.submit(approved: approved, edition: book, ledger: file,
                                                                   checkAuthorization: {
                if FileManager.default.fileExists(atPath: file.path) { throw FixtureError.revoked }
            }) { _ in XCTFail("Dispatched after revocation") }
            XCTFail("Expected revocation")
        } catch FixtureError.revoked {}
        let balance = await PremiumLocalBudget.read(from: file)
        XCTAssertEqual(balance, .available(microdollars: 1_000_000))
    }
}
