import Foundation
import Observation

enum PremiumConnectionError: LocalizedError {
    case denied, unavailable, storage

    var errorDescription: String? {
        switch self {
        case .denied: "The provider rejected the key. Check the key and its permissions."
        case .unavailable: "Key validation could not finish. Try connecting again."
        case .storage: "The saved key could not be accessed. Try again."
        }
    }
}

protocol PremiumKeyVault {
    func read() throws -> String?
    func save(_ key: String) throws
    func remove() throws
}

@MainActor @Observable
final class PremiumConnection {
    enum Status { case disconnected, connected, storageUnavailable }
    private(set) var status = Status.disconnected
    private(set) var validating = false
    private let vault: any PremiumKeyVault
    private let validate: (String) async throws -> Void

    init(vault: any PremiumKeyVault, validate: @escaping (String) async throws -> Void) {
        self.vault = vault
        self.validate = validate
        refresh()
    }

    func refresh() {
        do { status = try vault.read() == nil ? .disconnected : .connected }
        catch { status = .storageUnavailable }
    }

    func connect(_ input: String) async throws {
        guard !validating, status == .disconnected else { throw PremiumConnectionError.unavailable }
        let key = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, key.utf8.count <= 512, key.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw PremiumConnectionError.denied
        }
        validating = true
        defer { validating = false }
        try Task.checkCancellation()
        try await validate(key)
        try Task.checkCancellation()
        try vault.save(key)
        status = .connected
    }

    func disconnect() throws {
        guard !validating else { throw PremiumConnectionError.unavailable }
        try vault.remove()
        status = .disconnected
    }
}

#if READER_QA
final class FixturePremiumVault: PremiumKeyVault {
    private var key: String?
    func read() -> String? { key }
    func save(_ key: String) { self.key = key }
    func remove() { key = nil }
}
#endif
