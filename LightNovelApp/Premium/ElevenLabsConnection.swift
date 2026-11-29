#if !READER_QA
import Foundation
import Security

struct KeychainPremiumVault: PremiumKeyVault {
    var account = "elevenlabs"

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "dev.local.lightnovel.reader.premium",
         kSecAttrAccount as String: account]
    }

    func storedCloudTextPermission() throws -> Bool? {
        var attributes = query
        attributes[kSecReturnAttributes as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(attributes as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let item = result as? [String: Any] else { throw PremiumConnectionError.storage }
        return (item[kSecAttrGeneric as String] as? Data) == Data([1])
    }

    /// Read consent and credential from one Keychain result immediately before a narration request.
    func authorizedNarrationKey() throws -> String {
        var attributes = query
        attributes[kSecReturnAttributes as String] = true
        attributes[kSecReturnData as String] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(attributes as CFDictionary, &result)
        guard status == errSecSuccess, let item = result as? [String: Any],
              (item[kSecAttrGeneric as String] as? Data) == Data([1]),
              let data = item[kSecValueData as String] as? Data,
              let key = String(data: data, encoding: .utf8), !key.isEmpty else { throw PremiumConnectionError.unavailable }
        return key
    }

    func save(_ key: String) throws {
        let value = [kSecValueData as String: Data(key.utf8), kSecAttrGeneric as String: Data([0])]
        let status = SecItemUpdate(query as CFDictionary, value as CFDictionary)
        if status == errSecItemNotFound {
            var attributes = query.merging(value) { _, new in new }
            attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            guard SecItemAdd(attributes as CFDictionary, nil) == errSecSuccess else {
                throw PremiumConnectionError.storage
            }
        } else if status != errSecSuccess {
            throw PremiumConnectionError.storage
        }
    }

    func setCloudTextAllowed(_ allowed: Bool) throws {
        let update = [kSecAttrGeneric as String: Data([allowed ? 1 : 0])]
        guard SecItemUpdate(query as CFDictionary, update as CFDictionary) == errSecSuccess else {
            throw PremiumConnectionError.storage
        }
    }

    func remove() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw PremiumConnectionError.storage }
    }
}

private final class RejectRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? { nil }
}

enum ElevenLabsConnection {
    static func validate(_ key: String) async throws {
        let url = URL(string: "https://api.elevenlabs.io/v1/user/subscription")!
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.setValue(key, forHTTPHeaderField: "xi-api-key")
        request.httpShouldHandleCookies = false
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.urlCredentialStorage = nil
        let session = URLSession(configuration: config, delegate: RejectRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let response: URLResponse
        do { (_, response) = try await session.bytes(for: request) }
        catch {
            try Task.checkCancellation()
            throw PremiumConnectionError.unavailable
        }
        switch (response as? HTTPURLResponse)?.statusCode {
        case 200: return
        case 401, 403: throw PremiumConnectionError.denied
        default: throw PremiumConnectionError.unavailable
        }
    }
}
#endif
