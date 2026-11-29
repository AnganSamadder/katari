import Observation

/// Holds completed chapters for this app session. Each active player also owns its files.
@MainActor @Observable
final class PremiumSessionAudio {
    private var chapters: [PremiumGeneratedChapter] = []
    private let byteLimit: Int
    private(set) var revision = 0

    init(byteLimit: Int = 96_000_000) {
        self.byteLimit = byteLimit
    }

    func containsEdition(_ editionID: String) -> Bool {
        chapters.contains { $0.editionID == editionID }
    }

    func remember(_ chapter: PremiumGeneratedChapter) {
        func size(_ item: PremiumGeneratedChapter) -> Int { item.clips.reduce(0) { $0 + $1.byteCount } }
        guard size(chapter) <= byteLimit else { return }
        chapters.removeAll { $0.requestIDs == chapter.requestIDs }
        chapters.append(chapter)
        var total = chapters.reduce(0) { $0 + size($1) }
        while total > byteLimit { total -= size(chapters.removeFirst()) }
        revision += 1
    }

    func replay(_ quote: PremiumChapterQuote) async throws -> PremiumGeneratedChapter? {
        let keys = quote.requestIDs
        guard let chapter = chapters.first(where: { $0.requestIDs == keys }) else { return nil }
        let valid = try await chapter.canReplay(quote)
        try Task.checkCancellation()
        guard let index = chapters.firstIndex(where: { $0 === chapter }) else { return nil }
        guard valid else {
            chapters.remove(at: index)
            revision += 1
            return nil
        }
        return chapter
    }
}
