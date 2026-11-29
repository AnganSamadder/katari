import Observation

/// Verified clips remain available for the session, including after a later request fails.
@MainActor @Observable
final class PremiumSessionAudio {
    private var files: [PremiumStoredClip] = []
    private let downloads: PremiumDownloads?
    private let byteLimit: Int
    private(set) var revision = 0

    init(byteLimit: Int = 96_000_000, downloads: PremiumDownloads? = nil) {
        self.downloads = downloads
        self.byteLimit = byteLimit
    }

    func remember(_ file: PremiumStoredClip) {
        guard file.clip.byteCount <= byteLimit else { return }
        files.removeAll { $0.requestID == file.requestID }
        files.append(file)
        var total = files.reduce(0) { $0 + $1.clip.byteCount }
        while total > byteLimit { total -= files.removeFirst().clip.byteCount }
        revision += 1
    }

    func verifiedClips(for quote: PremiumChapterQuote, promote: Bool = false) async throws -> [String: PremiumStoredClip] {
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
        let saved = try await downloads?.savedClips(for: quote, excluding: Set(hits.keys)) ?? [:]
        try Task.checkCancellation()
        // Other lookups or inserts may have evicted earlier hits while later files were validated.
        let current = files.filter { hits[$0.requestID] === $0 }
        if promote && !current.isEmpty {
            let keys = Set(current.map(\.requestID))
            files.removeAll { keys.contains($0.requestID) }
            files.append(contentsOf: current)
        }
        return saved.merging(current.map { ($0.requestID, $0) }) { _, session in session }
    }

    func estimate(edition: Edition, position: Int, voice: String, model: PremiumModel,
                  history: PremiumAttemptHistory) async throws -> PremiumChapterQuote {
        let quote = try await PremiumChapterQuote.estimate(edition: edition, position: position, voice: voice, model: model, history: history)
        let hits = try await verifiedClips(for: quote)
        guard !hits.isEmpty else { return quote }
        return try await PremiumChapterQuote.estimate(edition: edition, position: position, voice: voice, model: model,
                                                     history: history, cachedBytesByRequest: hits.mapValues { $0.clip.byteCount })
    }

    func sample(_ quote: PremiumChapterQuote) async throws -> PremiumStoredClip? {
        let hits = try await verifiedClips(for: quote, promote: true)
        return quote.requestIDs.lazy.compactMap { hits[$0] }.first
    }

    func replay(_ quote: PremiumChapterQuote) async throws -> PremiumGeneratedChapter? {
        let hits = try await verifiedClips(for: quote, promote: true)
        let ordered = quote.requestIDs.compactMap { hits[$0] }
        guard ordered.count == quote.chunks.count else { return nil }
        return PremiumGeneratedChapter(editionID: quote.editionID, files: ordered)
    }
}
