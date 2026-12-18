#if READER_QA
import CryptoKit
import Foundation

/// A past partial backup. The settings flow must work even without a provider key.
actor PrivateBackupFixture: PremiumArchiveTransport {
    let origin = URL(string: "https://backups.invalid")!
    private var deleted = false
    nonisolated func accountID() -> String { String(repeating: "a", count: 64) }

    func request(_ route: String, body: Data, owner: String?) async throws -> Data {
        guard owner == accountID() else { throw AudiobookServiceError.invalidResponse }
        switch route {
        case "archiveMatch":
            return Data(#"{"clips":[]}"#.utf8)
        case "archiveHistory":
            return Data(#"{"requests":[]}"#.utf8)
        case "archiveList":
            if deleted { return Data(#"{"items":[],"next":null}"#.utf8) }
            return Data(#"""
            {"items":[{"creation":"ca5f292d-9b5d-47c7-bd6b-5aae742d4d57","source":"iphone","title":"The Paper Ferry",
            "voice":"FixtureVoice","model":"eleven_flash_v2_5","first":3,"saved":1,"count":2,"updated":1800000000000}],"next":null}
            """#.utf8)
        case "archiveDelete":
            guard try JSONDecoder().decode([String: String].self, from: body)["creation"] == "ca5f292d-9b5d-47c7-bd6b-5aae742d4d57"
            else { throw AudiobookServiceError.invalidResponse }
            deleted = true
            return Data("{}".utf8)
        default: throw AudiobookServiceError.invalidResponse
        }
    }
}

/// Local-only, silent recordings for exercising the app's consent, transport and playback flow.
actor AudiobookFixture: AudiobookTransport {
    private struct Query: Decodable {
        let passages: [AudiobookSelection.Fingerprint]
        let narrator: String?
        let approved: Bool?
        let texts: [String]?
        let maxCredits: Int?
    }
    private var jobs: [String: AudiobookStatus] = [:]
    private var audio: [String: Data] = [:]

    func request(_ route: String, body: Data) async throws -> Data {
        let encoder = JSONEncoder()
        if route == "account" {
            return Data(#"{"balance":999999,"appAccountToken":"12345678-1234-4234-9234-123456789012","products":[]}"#.utf8)
        }
        if route == "quote" || route == "start" {
            let query = try JSONDecoder().decode(Query.self, from: body)
            let total = query.passages.count
            let shared = CommandLine.arguments.contains("--qa-audiobook-catalog")
            let credits = shared ? 0 : query.passages.reduce(0) { $0 + $1.count }
            if route == "quote" {
                guard query.texts == nil else { throw AudiobookServiceError.invalidResponse }
                return try encoder.encode(AudiobookQuote(
                    token: String(repeating: "a", count: 64), credits: credits, balance: 999_999, total: total,
                    reused: shared ? total : 0, shared: shared, available: true, narrator: query.narrator,
                    popular: nil, voices: [AudiobookVoice(voiceId: "a", style: "Warm and reflective"),
                                           AudiobookVoice(voiceId: "b", style: "Crisp and bright")]
                ))
            }
            guard query.approved == true, query.maxCredits == credits,
                  shared ? query.texts == nil : query.texts?.count == total else {
                throw AudiobookServiceError.invalidResponse
            }
            let id = UUID().uuidString
            var parts = [AudiobookPart]()
            for first in stride(from: 0, to: total, by: 16) {
                let partID = UUID().uuidString
                let count = min(16, total - first)
                let frames = 24_000 * count
                let wav = Self.wave(frames: frames)
                let digest = SHA256.hash(data: wav).map { String(format: "%02x", $0) }.joined()
                audio[partID] = wav
                parts.append(AudiobookPart(id: partID, sha256: digest, frames: frames, first: first,
                                           starts: (0..<count).map { $0 * 24_000 }))
            }
            let status = AudiobookStatus(id: id, state: "ready", total: total, completed: total,
                                         credits: credits, used: credits, shared: shared, narrator: query.narrator ?? "a",
                                         parts: parts, error: nil, recommended: false,
                                         contribution: nil, cast: [
                                            .init(id: "narrator", name: "Narrator", voice: query.narrator == "b" ? "Crisp and bright" : "Warm and reflective")
                                         ])
            jobs[id] = status
            return try encoder.encode(status)
        }
        struct Command: Decodable {
            let id: String
            let recommend: Bool?
            let enabled: Bool?
            let consent: String?
        }
        let command = try JSONDecoder().decode(Command.self, from: body)
        if route == "audio", let bytes = audio[command.id] { return bytes }
        if route == "authorize", audio[command.id] != nil { return Data("{}".utf8) }
        guard var job = jobs[command.id] else { throw AudiobookServiceError.service("access_denied") }
        switch route {
        case "delete":
            jobs[command.id] = nil
            for part in job.parts { audio[part.id] = nil }
        case "vote":
            job.recommended = command.recommend == true
            if job.shared && CommandLine.arguments.contains("--qa-audiobook-expire-on-vote") {
                job.catalogUnavailable = true
            }
            jobs[command.id] = job
        case "contribute":
            guard !job.shared, command.enabled == false, command.consent == "reader-stream-v1" else {
                throw AudiobookServiceError.invalidResponse
            }
            job.contribution = nil
            jobs[command.id] = job
            return try encoder.encode(job)
        case "status":
            return try encoder.encode(job)
        default: throw AudiobookServiceError.invalidResponse
        }
        return Data("{}".utf8)
    }

    private static func wave(frames: Int) -> Data {
        var file = Data("RIFF".utf8)
        func write<T: FixedWidthInteger>(_ n: T) {
            withUnsafeBytes(of: n.littleEndian) { file.append(contentsOf: $0) }
        }
        write(UInt32(36 + frames * 2))
        file.append(Data("WAVEfmt ".utf8))
        write(UInt32(16)); write(UInt16(1)); write(UInt16(1))
        write(UInt32(24_000)); write(UInt32(48_000)); write(UInt16(2)); write(UInt16(16))
        file.append(Data("data".utf8))
        write(UInt32(frames * 2))
        file.append(Data(count: frames * 2))
        return file
    }
}
#endif
