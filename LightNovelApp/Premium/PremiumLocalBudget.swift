import Foundation

enum PremiumLocalBudget: Equatable, Sendable {
    case available(microdollars: Int)
    case unavailable

    private static let limit = 1_000_000

    // Decode the historical authorization record before presenting its balance.
    private struct Record: Decodable {
        let consent: Bool
        let retain: Bool
        let credentialRevoked: Bool?
        let excerptAttempts: Set<String>?
        let spent: Int
        let attempts: Set<String>
    }

    @concurrent static func read(from file: URL) async -> Self {
        do {
            let bytes = try Data(contentsOf: file)
            let record = try JSONDecoder().decode(Record.self, from: bytes)
            guard (0...limit).contains(record.spent) else { return .unavailable }
            return .available(microdollars: limit - record.spent)
        } catch CocoaError.fileReadNoSuchFile {
            return .available(microdollars: limit)
        } catch {
            return .unavailable
        }
    }
}
