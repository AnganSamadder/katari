import Foundation

struct PremiumAttemptHistory: Equatable, Sendable {
    var attempts: Set<String> = []
    var excerptAttempts: Set<String> = []
}

enum PremiumLocalBudget: Equatable, Sendable {
    case available(microdollars: Int, history: PremiumAttemptHistory = .init())
    case unavailable

    static let limit = 1_000_000

    // Decode the historical authorization record before presenting its balance.
    private struct Record: Decodable {
        let consent: Bool
        let retain: Bool
        let credentialRevoked: Bool?
        let pendingDownloadPurge: Bool?
        let excerptAttempts: Set<String>?
        let spent: Int
        let attempts: Set<String>
    }

    private static func record(_ bytes: Data) throws -> Record {
        let record = try JSONDecoder().decode(Record.self, from: bytes)
        guard (0...limit).contains(record.spent) else { throw PremiumReservationError.storage }
        return record
    }

    static func permitsSavedPlayback(at file: URL) -> Bool {
        guard file.isFileURL, let bytes = try? contents(at: file) else { return false }
        return (try? record(bytes).retain) == true
    }

    static func needsDownloadPurge(at file: URL) -> Bool {
        guard file.isFileURL, let bytes = try? contents(at: file), let saved = try? record(bytes) else { return false }
        return !saved.retain && saved.pendingDownloadPurge == true
    }

    static func decoded(_ bytes: Data?) throws -> Self {
        guard let bytes else { return .available(microdollars: limit) }
        let record = try record(bytes)
        let history = PremiumAttemptHistory(attempts: record.attempts,
                                           excerptAttempts: record.excerptAttempts ?? record.attempts)
        return .available(microdollars: limit - record.spent, history: history)
    }

    static func contents(at url: URL) throws -> Data? {
        do { return try Data(contentsOf: url) }
        catch CocoaError.fileReadNoSuchFile { return nil }
    }

    @concurrent static func read(from file: URL) async -> Self {
        do { return try decoded(contents(at: file)) }
        catch { return .unavailable }
    }
}
