#if READER_QA
import Foundation

/// Local audio for exercising explicit chapter approval in QA builds.
enum PremiumTestNarration {
    // A new QA process starts offline for two explicit approvals, then recovers.
    @MainActor private static var offlineAttemptsRemaining = CommandLine.arguments.contains("--qa-offline-first-two-approvals") ? 2 : 0

    @MainActor static func generate(approved: PremiumChapterQuote, edition: Edition, connection: PremiumConnection,
                                     saving: PremiumDownloads.GenerationSave? = nil,
                                     didStart: @escaping @MainActor @Sendable () -> Void,
                                     checkSelection: @escaping @MainActor @Sendable () throws -> Void) async throws -> PremiumGeneratedChapter {
        guard CommandLine.arguments.contains("--premium-qa"), PremiumEnvironment.budgetURL.isFileURL else {
            throw PremiumConnectionError.unavailable
        }
        return try await connection.duringNarration {
            try await PremiumGeneratedChapter.generate(approved: approved, edition: edition, ledger: PremiumEnvironment.budgetURL,
                                                       cache: connection.sessionAudio, saving: saving, checkAuthorization: checkSelection) { chunk in
                if offlineAttemptsRemaining > 0 {
                    offlineAttemptsRemaining -= 1
                    throw PremiumTransportError.offline
                }
                didStart()
                return Task {
                    if CommandLine.arguments.contains("--qa-reject-second-narration"), approved.cachedRequestIDs.isEmpty,
                       approved.chunks.dropFirst().first == chunk { throw PremiumDispatchError.quotaLimited }
                    if CommandLine.arguments.contains("--qa-delay-narration-response") {
                        try await Task.sleep(for: .seconds(30))
                    }
                    return try await response(for: chunk)
                }
            }
        }
    }

    @concurrent static func response(for chunk: PremiumChapterQuote.Chunk) async throws -> Data {
        try Task.checkCancellation()
        let seconds = 18
        let samples = seconds * 8_000
        var wave = Data("RIFF".utf8)
        func append<T: FixedWidthInteger>(_ value: T) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { wave.append(contentsOf: $0) }
        }
        append(UInt32(36 + samples * 2))
        wave.append(contentsOf: "WAVEfmt ".utf8)
        append(UInt32(16)); append(UInt16(1)); append(UInt16(1))
        append(UInt32(8_000)); append(UInt32(16_000)); append(UInt16(2)); append(UInt16(16))
        wave.append(contentsOf: "data".utf8)
        append(UInt32(samples * 2))
        for index in 0..<samples { append(Int16(sin(Double(index) * .pi * 880 / 8_000) * 600)) }
        let tokens = chunk.text.unicodeScalars.map(String.init)
        let stride = Double(seconds) * 0.8 / Double(tokens.count)
        let starts = tokens.indices.map { Double($0) * stride }
        return try JSONSerialization.data(withJSONObject: [
            "audio_base64": wave.base64EncodedString(),
            "alignment": ["characters": tokens, "character_start_times_seconds": starts,
                          "character_end_times_seconds": starts.map { $0 + stride }]
        ])
    }
}
#endif
