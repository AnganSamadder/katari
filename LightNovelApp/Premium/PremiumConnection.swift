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
    /// nil when no credential exists. Older credentials have permission off.
    func storedCloudTextPermission() throws -> Bool?
    func save(_ key: String) throws
    func setCloudTextAllowed(_ allowed: Bool) throws
    func remove() throws
}

@MainActor @Observable
final class PremiumConnection {
    let sessionAudio: PremiumSessionAudio
    enum Status { case disconnected, connected, storageUnavailable }
    private(set) var status = Status.disconnected
    private(set) var validating = false
    private(set) var allowsCloudText = false
    private(set) var authorizationRevision = UUID()
    private(set) var credentialRevision = UUID()
    @ObservationIgnored private var narrationCancellations: [UUID: () -> Void] = [:]
    private let revocationFile: URL?
    private(set) var rejectedCredential = false
    private let vault: any PremiumKeyVault
    private let validate: (String) async throws -> Void

    init(vault: any PremiumKeyVault, revocationFile: URL? = nil, downloads: PremiumDownloads? = nil, validate: @escaping (String) async throws -> Void) {
        sessionAudio = PremiumSessionAudio(downloads: downloads)
        self.revocationFile = revocationFile
        self.vault = vault
        self.validate = validate
        refresh()
    }

    func duringNarration<T: Sendable>(_ operation: @escaping @MainActor @Sendable () async throws -> T) async throws -> T {
        try Task.checkCancellation()
        let id = UUID()
        let task = Task { try await operation() }
        narrationCancellations[id] = { task.cancel() }
        defer { narrationCancellations.removeValue(forKey: id) }
        let result = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
        guard !task.isCancelled else { throw CancellationError() }
        try Task.checkCancellation()
        return result
    }

    private func authorizationChanged() {
        authorizationRevision = UUID()
        for cancel in narrationCancellations.values { cancel() }
    }

    func refresh() {
        authorizationChanged()
        do {
            if let revocationFile, !rejectedCredential {
                do { _ = try Data(contentsOf: revocationFile); rejectedCredential = true }
                catch CocoaError.fileReadNoSuchFile {}
            }
            if rejectedCredential {
                status = .disconnected
                allowsCloudText = false
                return
            }
            let permission = try vault.storedCloudTextPermission()
            status = permission == nil ? .disconnected : .connected
            allowsCloudText = permission ?? false
        } catch {
            status = .storageUnavailable
            allowsCloudText = false
        }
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
        credentialRevision = UUID()
        if let revocationFile {
            do { try FileManager.default.removeItem(at: revocationFile) }
            catch CocoaError.fileNoSuchFile {}
        }
        rejectedCredential = false
        authorizationChanged()
        status = .connected
        allowsCloudText = false
    }

    func setCloudTextAllowed(_ allowed: Bool) throws {
        guard status == .connected else { throw PremiumConnectionError.unavailable }
        do { try vault.setCloudTextAllowed(allowed) }
        catch {
            refresh()
            throw error
        }
        if allowsCloudText != allowed { authorizationChanged() }
        allowsCloudText = allowed
    }

    /// Fence the denied authorization before attempted Keychain cleanup. A new validated connection clears the marker.
    func rejectCredential(removeStoredKey: Bool) throws {
        rejectedCredential = true
        credentialRevision = UUID()
        status = .disconnected
        allowsCloudText = false
        authorizationChanged()
        var markerError: Error?
        if let revocationFile {
            do {
                try FileManager.default.createDirectory(at: revocationFile.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data().write(to: revocationFile, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            } catch { markerError = error }
        }
        if removeStoredKey {
            try? vault.setCloudTextAllowed(false)
            do { try vault.remove(); return }
            catch { if revocationFile == nil { throw error } }
        }
        if let markerError { throw markerError }
    }

    func disconnect() throws {
        guard !validating else { throw PremiumConnectionError.unavailable }
        try vault.remove()
        credentialRevision = UUID()
        authorizationChanged()
        allowsCloudText = false
        status = .disconnected
    }
}

#if READER_QA
final class FixturePremiumVault: PremiumKeyVault {
    private var permission: Bool?
    func storedCloudTextPermission() -> Bool? { permission }
    func save(_ key: String) { permission = false }
    func setCloudTextAllowed(_ allowed: Bool) throws {
        guard permission != nil else { throw PremiumConnectionError.storage }
        permission = allowed
    }
    func remove() { permission = nil }
}
#endif
