import XCTest
@testable import LightNovelApp

@MainActor
final class PremiumConnectionTests: XCTestCase {
    private final class Vault: PremiumKeyVault {
        var saved: String?
        var fails = false
        var permission = false

        func storedCloudTextPermission() throws -> Bool? {
            if fails { throw PremiumConnectionError.storage }
            return saved == nil ? nil : permission
        }

        func save(_ key: String) throws {
            if fails { throw PremiumConnectionError.storage }
            saved = key
            permission = false
        }

        func setCloudTextAllowed(_ allowed: Bool) throws {
            guard saved != nil, !fails else { throw PremiumConnectionError.storage }
            permission = allowed
        }

        func remove() throws {
            if fails { throw PremiumConnectionError.storage }
            saved = nil
            permission = false
        }
    }

    func testRevocationPreventsReturningAnAlreadyPreparedNarrationResult() async throws {
        let connection = PremiumConnection(vault: Vault()) { _ in }
        try await connection.connect("fixture")
        try connection.setCloudTextAllowed(true)
        do {
            _ = try await connection.duringNarration {
                try connection.setCloudTextAllowed(false)
                return "prepared"
            }
            XCTFail("Returned a result after revocation")
        } catch is CancellationError {}
    }

    func testRejectedCredentialStaysDisconnectedWhenKeychainCleanupFailsAndAfterRestart() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let marker = root.appending(path: "rejected-credential")
        let vault = Vault()
        let connection = PremiumConnection(vault: vault, revocationFile: marker) { _ in }
        try await connection.connect("fixture")
        try connection.setCloudTextAllowed(true)
        vault.fails = true
        try connection.rejectCredential(removeStoredKey: true)
        vault.fails = false
        XCTAssertEqual(vault.saved, "fixture")
        XCTAssertTrue(vault.permission)
        connection.refresh()
        XCTAssertEqual(connection.status, .disconnected)
        let reopened = PremiumConnection(vault: vault, revocationFile: marker) { _ in }
        XCTAssertEqual(reopened.status, .disconnected)
        XCTAssertFalse(reopened.allowsCloudText)
        vault.fails = true
        XCTAssertThrowsError(try reopened.disconnect())
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
        vault.fails = false
        try reopened.disconnect()
        XCTAssertNil(vault.saved)
        XCTAssertFalse(vault.permission)
        XCTAssertFalse(reopened.allowsCloudText)
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
        try await reopened.connect("replacement")
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
        XCTAssertEqual(vault.saved, "replacement")
        XCTAssertFalse(reopened.allowsCloudText)
    }

    func testSavesOnlyValidatedKeysAndRestoresDisconnection() async throws {
        let vault = Vault()
        var attempts: [String] = []
        let connection = PremiumConnection(vault: vault) { key in
            attempts.append(key)
            guard key == "fixture" else { throw PremiumConnectionError.denied }
        }
        for key in [" ", "line\nbreak", String(repeating: "a", count: 513), "rejected"] {
            do { try await connection.connect(key); XCTFail("Unexpected connection") }
            catch PremiumConnectionError.denied {}
            XCTAssertNil(vault.saved)
        }
        XCTAssertEqual(attempts, ["rejected"])
        try await connection.connect("  fixture\n")
        XCTAssertEqual(vault.saved, "fixture")
        let reopened = PremiumConnection(vault: vault) { _ in XCTFail("Unexpected revalidation") }
        XCTAssertEqual(reopened.status, .connected)
        try reopened.disconnect()
        XCTAssertNil(vault.saved)
        connection.refresh()
        XCTAssertEqual(connection.status, .disconnected)
    }

    func testVaultErrorsKeepTheDisplayedConnectionConsistent() async throws {
        let vault = Vault()
        let connection = PremiumConnection(vault: vault) { _ in }
        vault.fails = true
        do { try await connection.connect("fixture"); XCTFail("Unexpected save") }
        catch PremiumConnectionError.storage {}
        XCTAssertNil(vault.saved)
        XCTAssertEqual(connection.status, .disconnected)
        connection.refresh()
        XCTAssertEqual(connection.status, .storageUnavailable)
        vault.fails = false
        connection.refresh()
        try await connection.connect("fixture")
        vault.fails = true
        XCTAssertThrowsError(try connection.disconnect())
        XCTAssertEqual(connection.status, .connected)
        XCTAssertEqual(vault.saved, "fixture")
    }

    func testCloudTextPermissionRequiresAKeyAndIsRevokedOnDisconnect() async throws {
        let vault = Vault()
        let connection = PremiumConnection(vault: vault) { _ in }
        XCTAssertThrowsError(try connection.setCloudTextAllowed(true))
        try await connection.connect("fixture")
        XCTAssertFalse(connection.allowsCloudText)
        try connection.setCloudTextAllowed(true)
        let reopened = PremiumConnection(vault: vault) { _ in }
        XCTAssertTrue(reopened.allowsCloudText)
        try reopened.setCloudTextAllowed(false)
        connection.refresh()
        XCTAssertFalse(connection.allowsCloudText)
        try connection.setCloudTextAllowed(true)
        vault.fails = true
        XCTAssertThrowsError(try connection.setCloudTextAllowed(false))
        XCTAssertEqual(connection.status, .storageUnavailable)
        XCTAssertTrue(vault.permission)
        vault.fails = false
        connection.refresh()
        XCTAssertTrue(connection.allowsCloudText)
        try connection.disconnect()
        XCTAssertFalse(connection.allowsCloudText)
        try await connection.connect("replacement")
        XCTAssertFalse(connection.allowsCloudText)
        XCTAssertFalse(vault.permission)
    }

    func testAlreadyCanceledTaskDoesNotStartValidation() async throws {
        let vault = Vault()
        let connection = PremiumConnection(vault: vault) { _ in XCTFail("Canceled before validation") }
        let attempt = Task { @MainActor in try await connection.connect("fixture") }
        attempt.cancel()
        do { try await attempt.value; XCTFail("Unexpected connection") }
        catch is CancellationError {}
        XCTAssertNil(vault.saved)
        XCTAssertFalse(connection.validating)
    }

    func testCancellationAndDuplicateSubmissionWhileValidating() async throws {
        let vault = Vault()
        var finish: CheckedContinuation<Void, Never>?
        let connection = PremiumConnection(vault: vault) { _ in
            await withCheckedContinuation { finish = $0 }
        }
        let first = Task { try await connection.connect("fixture") }
        while finish == nil { await Task.yield() }
        do { try await connection.connect("second"); XCTFail("Unexpected duplicate validation") }
        catch PremiumConnectionError.unavailable {}
        first.cancel()
        finish?.resume()
        do { try await first.value; XCTFail("Unexpected save after cancellation") }
        catch is CancellationError {}
        XCTAssertNil(vault.saved)
        XCTAssertFalse(connection.validating)
        XCTAssertEqual(connection.status, .disconnected)
    }
}
