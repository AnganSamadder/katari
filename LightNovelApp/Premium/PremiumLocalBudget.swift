import Foundation

enum PremiumLocalBudget: Equatable, Sendable {
    case available(microdollars: Int)
    case unavailable

    private static let limit = 1_000_000

    private struct Record: Decodable {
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
