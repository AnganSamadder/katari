import Observation

/// Verified clips remain available for the session, including after a later request fails.
@MainActor @Observable
final class PremiumSessionAudio {
    private var files: [PremiumStoredClip] = []
    private let byteLimit: Int
    private(set) var revision = 0

    init(byteLimit: Int = 96_000_000) {
        self.byteLimit = byteLimit
    }

    func containsEdition(_ editionID: String) -> Bool {
        files.contains { $0.editionID == editionID }
    }

    func remember(_ file: PremiumStoredClip) {
        guard file.clip.byteCount <= byteLimit else { return }
        files.removeAll { $0.requestID == file.requestID }
        files.append(file)
        var total = files.reduce(0) { $0 + $1.clip.byteCount }
        while total > byteLimit { total -= files.removeFirst().clip.byteCount }
        revision += 1
    }

    func verifiedClips(for quote: PremiumChapterQuote) async throws -> [String: PremiumStoredClip] {
        var hits: [String: PremiumStoredClip] = [:]
        for (key, chunk) in zip(quote.requestIDs, quote.chunks) {
            guard let file = files.first(where: { $0.requestID == key }) else { continue }
            let valid = await file.clip.canReplay(for: chunk)
            try Task.checkCancellation()
            guard let index = files.firstIndex(where: { $0 === file }) else { continue }
            if valid { hits[key] = file }
            else {
                files.remove(at: index)
                revision += 1
            }
        }
        return hits
    }

    func estimate(edition: Edition, position: Int, voice: String, model: PremiumModel,
                  history: PremiumAttemptHistory) async throws -> PremiumChapterQuote {
        let quote = try await PremiumChapterQuote.estimate(edition: edition, position: position, voice: voice, model: model, history: history)
        let hits = try await verifiedClips(for: quote)
        guard !hits.isEmpty else { return quote }
        return try await PremiumChapterQuote.estimate(edition: edition, position: position, voice: voice, model: model,
                                                     history: history, cachedRequestIDs: Set(hits.keys))
    }

    func replay(_ quote: PremiumChapterQuote) async throws -> PremiumGeneratedChapter? {
        let hits = try await verifiedClips(for: quote)
        let ordered = quote.requestIDs.compactMap { hits[$0] }
        guard ordered.count == quote.chunks.count else { return nil }
        return PremiumGeneratedChapter(editionID: quote.editionID, files: ordered)
    }
}
