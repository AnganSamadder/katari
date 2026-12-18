import Foundation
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

    private func sessionClips(for quote: PremiumChapterQuote, promote: Bool = false) async throws -> [String: PremiumStoredClip] {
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
        // Other lookups or inserts may have evicted earlier hits while later files were validated.
        let current = files.filter { hits[$0.requestID] === $0 }
        if promote && !current.isEmpty {
            let keys = Set(current.map(\.requestID))
            files.removeAll { keys.contains($0.requestID) }
            files.append(contentsOf: current)
        }
        return Dictionary(uniqueKeysWithValues: current.map { ($0.requestID, $0) })
    }

    private func lookup(for quote: PremiumChapterQuote, promote: Bool, firstOnly: Bool) async throws
        -> (hits: [String: PremiumStoredClip], pinned: PremiumDownloads.Pinned?) {
        let session = try await sessionClips(for: quote, promote: promote)
        let pinned = try await downloads?.pinnedClips(for: quote, excluding: Set(session.keys), firstOnly: firstOnly)
        try Task.checkCancellation()
        let current = files.filter { session[$0.requestID] === $0 }
        let hits = (pinned?.files ?? [:]).merging(current.map { ($0.requestID, $0) }) { _, temporary in temporary }
        return (hits, pinned)
    }

    func verifiedClips(for quote: PremiumChapterQuote, promote: Bool = false) async throws -> [String: PremiumStoredClip] {
        try await lookup(for: quote, promote: promote, firstOnly: false).hits
    }

    private func verifiedSizes(for quote: PremiumChapterQuote) async throws -> [String: Int] {
        let session = try await sessionClips(for: quote)
        let saved = try await downloads?.verifiedSizes(for: quote, excluding: Set(session.keys)) ?? [:]
        let current = files.filter { session[$0.requestID] === $0 }
        return saved.merging(current.map { ($0.requestID, $0.clip.byteCount) }) { _, temporary in temporary }
    }

    func estimate(edition: Edition, position: Int, voice: String, model: PremiumModel,
                  history: PremiumAttemptHistory) async throws -> PremiumChapterQuote {
        let quote = try await PremiumChapterQuote.estimate(edition: edition, position: position, voice: voice, model: model, history: history)
        let sizes = try await verifiedSizes(for: quote)
        if sizes.count < quote.chunks.count {
            var keys = await downloads?.savedRequestIDs() ?? []
            keys.formUnion(files.filter { $0.editionID == edition.id }.map(\.requestID))
            if let old = try await quote.historicalLayout(in: edition, requests: keys) {
                let hits = try await verifiedSizes(for: old.quote)
                if hits.count == old.quote.chunks.count {
                    return try await PremiumChapterQuote.estimate(edition: edition, position: position, voice: voice, model: model,
                                                                 history: old.history, cachedBytesByRequest: hits)
                }
            }
        }
        guard !sizes.isEmpty else { return quote }
        return try await PremiumChapterQuote.estimate(edition: edition, position: position, voice: voice, model: model,
                                                     history: history, cachedBytesByRequest: sizes)
    }

    func storageApproval(for quote: PremiumChapterQuote) async throws -> PremiumDownloads.ChapterSave? {
        guard quote.missingIndices.isEmpty else { return nil }
        let keys = Set(files.map(\.requestID)).intersection(quote.requestIDs)
        return try await downloads?.storageApproval(for: quote, sessionKeys: keys)
    }

    func generationSave(for quote: PremiumChapterQuote) async -> PremiumDownloads.GenerationSave? {
        await downloads?.generationSave(for: quote)
    }

    func storage(for approval: PremiumDownloads.GenerationSave, quote: PremiumChapterQuote, ledger: URL) async throws -> PremiumDownloads {
        guard let downloads else { throw PremiumReservationError.storage }
        try await downloads.validate(approval, for: quote, ledgerURL: ledger)
        return downloads
    }

    func save(_ approval: PremiumDownloads.ChapterSave) async throws {
        guard let downloads else { throw PremiumReservationError.storage }
        let verified = try await sessionClips(for: approval.quote)
        try await downloads.save(approval, files: verified)
        revision += 1
    }

    func sample(_ quote: PremiumChapterQuote) async throws -> PremiumStoredClip? {
        let (hits, pinned) = try await lookup(for: quote, promote: true, firstOnly: true)
        guard let first = quote.requestIDs.lazy.compactMap({ hits[$0] }).first else { return nil }
        try await downloads?.recordPlayback(for: quote, requests: [first.requestID], pinned: pinned)
        return first
    }

    func replay(_ quote: PremiumChapterQuote) async throws -> PremiumGeneratedChapter? {
        let (hits, pinned) = try await lookup(for: quote, promote: true, firstOnly: false)
        let ordered = quote.requestIDs.compactMap { hits[$0] }
        guard ordered.count == quote.chunks.count else { return nil }
        try await downloads?.recordPlayback(for: quote, requests: Set(hits.keys), pinned: pinned)
        return PremiumGeneratedChapter(editionID: quote.editionID, files: ordered)
    }
}
