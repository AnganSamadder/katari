import CryptoKit
import Foundation

enum PremiumModel: String, Sendable {
    case flash = "eleven_flash_v2_5"
    case multilingual = "eleven_multilingual_v2"

    var microdollarsPerCharacter: Int { self == .flash ? 40 : 80 }
}

enum PremiumQuoteError: LocalizedError {
    case invalidVoice, unavailable, chapterLimit, overlappingAttempts

    var errorDescription: String? {
        switch self {
        case .invalidVoice: "Enter a provider voice ID of 1–64 letters (A–Z, a–z) or digits in Premium voice settings."
        case .unavailable: "This chapter has no complete narration estimate."
        case .overlappingAttempts: "Previous narration requests overlap. Use device voice to continue."
        case .chapterLimit: "This chapter exceeds the limit of 14,400 characters or 12 requests. Use device voice to continue."
        }
    }
}

struct PremiumChapterQuote: Equatable, Sendable {
    struct Chunk: Equatable, Sendable {
        let passages: ClosedRange<Int>
        let passageTexts: [String]
        var text: String { passageTexts.joined(separator: "\n") }
        var scalarOffset = 0
        var characters: Int { text.unicodeScalars.count }

        func requestID(editionID: String, language: String, voice: String, model: PremiumModel) -> String {
            let indices = passages.map(String.init).joined(separator: ",")
            var parts = ["elevenlabs", "v1", "default-settings", editionID, model.rawValue, voice,
                         language, indices, text]
            if scalarOffset > 0 { parts.append(String(scalarOffset)) }
            let payload = parts.map { "\($0.utf8.count):\($0)" }.joined()
            return SHA256.hash(data: Data(payload.utf8)).map { String(format: "%02x", $0) }.joined()
        }
    }

    let editionID: String
    let bookTitle: String
    let language: String
    let hasRecordedAttempt: Bool
    let chapter: Int
    let title: String?
    let passages: Range<Int>
    let chunks: [Chunk]
    let voice: String
    let model: PremiumModel
    let cachedBytesByRequest: [String: Int]
    var cachedByteCount: Int { cachedBytesByRequest.values.reduce(0, +) }
    var cachedRequestIDs: Set<String> { Set(cachedBytesByRequest.keys) }
    var missingIndices: [Int] {
        if cachedBytesByRequest.isEmpty { return Array(chunks.indices) }
        return requestIDs.enumerated().compactMap { cachedBytesByRequest[$0.element] != nil ? nil : $0.offset }
    }
    var characters: Int { missingIndices.reduce(0) { $0 + chunks[$1].characters } }
    // Bind the exact UTF-8 payloads once, after resolving historical chunk boundaries.
    private let resolvedRequestIDs: [String]
    var requestIDs: [String] { resolvedRequestIDs }
    var microdollars: Int { characters * model.microdollarsPerCharacter }

    static func isValidVoice(_ voice: String) -> Bool {
        (1...64).contains(voice.utf8.count) && voice.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
        }
    }

    @concurrent static func estimate(edition: Edition, position: Int, voice: String, model: PremiumModel,
                                     history: PremiumAttemptHistory = .init(), cachedBytesByRequest: [String: Int] = [:]) async throws -> Self {
        try Task.checkCancellation()
        guard isValidVoice(voice) else { throw PremiumQuoteError.invalidVoice }

        let chapter = edition.spokenChapterIndex(at: position)
        guard let range = edition.spokenRange(containing: position), chapter != nil || edition.chapters.isEmpty else {
            throw PremiumQuoteError.unavailable
        }

        let language = edition.narrationSource.language
        func key(_ chunk: Chunk) -> String {
            chunk.requestID(editionID: edition.id, language: language, voice: voice, model: model)
        }
        let excerptKeys = history.attempts.intersection(history.excerptAttempts)
        let regular = try makeChunks(in: range, edition: edition)
        var chunks = try recoveringExcerpts(in: range, edition: edition, regular: regular, excerptKeys: excerptKeys, key: key)
        var requestIDs = chunks.map(key)
        var possibleAttempts = Set(requestIDs)
        if !excerptKeys.isEmpty { possibleAttempts.formUnion(regular.map(key)) }
        // A trailing empty spine item used to separate the chapter's final spoken passage.
        if !history.attempts.isEmpty, let chapter, chapter + 1 < edition.chapters.count,
           range.upperBound == edition.passages.count, range.count > 1 {
            var split: [Chunk] = []
            for bounds in [range.dropLast(), range.suffix(1)] {
                let original = try makeChunks(in: bounds, edition: edition)
                possibleAttempts.formUnion(original.map(key))
                split += try recoveringExcerpts(in: bounds, edition: edition, regular: original, excerptKeys: excerptKeys, key: key)
            }
            let splitIDs = split.map(key)
            let splitKeys = Set(splitIDs)
            possibleAttempts.formUnion(splitKeys)
            if !history.attempts.isDisjoint(with: splitKeys.subtracting(requestIDs)) {
                chunks = split
                requestIDs = splitIDs
            }
        }
        guard chunks.count <= 12 else { throw PremiumQuoteError.chapterLimit }
        let attempted = !history.attempts.subtracting(cachedBytesByRequest.keys).isDisjoint(with: possibleAttempts)
        let quote = Self(editionID: edition.id, bookTitle: edition.narrationTitle, language: language, hasRecordedAttempt: attempted, chapter: (chapter ?? 0) + 1, title: chapter.map { edition.chapters[$0].title },
                    passages: range, chunks: chunks, voice: voice, model: model, cachedBytesByRequest: cachedBytesByRequest,
                    resolvedRequestIDs: requestIDs)
        guard quote.cachedRequestIDs.isSubset(of: quote.requestIDs) else { throw PremiumReservationError.stale }
        return quote
    }

    // Reconstruct legacy excerpt/spine boundaries from the EPUB itself. A set
    // of hashes can suggest a layout, never authorize an incomplete paid job.
    func historicalLayout(in edition: Edition, requests: Set<String>) async throws -> (quote: Self, history: PremiumAttemptHistory)? {
        guard edition.id == editionID, !requests.isEmpty else { return nil }
        let current = Set(requestIDs)
        let excerpts = requests.subtracting(current)
        guard !excerpts.isEmpty else { return nil }
        // A regular cached prefix can overlap an earlier excerpt. Establish
        // the earlier layout first, then reuse only identical requests.
        let history = PremiumAttemptHistory(attempts: requests, excerptAttempts: excerpts)
        do {
            var other = try await Self.estimate(edition: edition, position: passages.lowerBound, voice: voice, model: model,
                                                history: history)
            let ids = Set(other.requestIDs)
            guard other.passages == passages, ids != current, ids.isSubset(of: requests) else { return nil }
            let shared = cachedBytesByRequest.filter { ids.contains($0.key) }
            if !shared.isEmpty {
                other = try await Self.estimate(edition: edition, position: passages.lowerBound, voice: voice, model: model,
                                                history: history, cachedBytesByRequest: shared)
            }
            return (other, history)
        } catch is PremiumQuoteError { return nil }
    }

    private static func makeChunks(in range: Range<Int>, edition: Edition) throws -> [Chunk] {
        var chunks: [Chunk] = []
        var parts: [String] = []
        var size = 0
        var firstPassage = range.lowerBound
        var lastPassage = firstPassage
        var scalarOffset = 0
        func flush() throws {
            guard size > 0 else { return }
            guard chunks.count < 12 else { throw PremiumQuoteError.chapterLimit }
            chunks.append(Chunk(passages: firstPassage...lastPassage, passageTexts: parts, scalarOffset: scalarOffset))
            parts.removeAll(keepingCapacity: true)
            size = 0
            scalarOffset = 0
        }

        for index in range {
            try Task.checkCancellation()
            let passage = edition.passages[index].spokenText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !passage.isEmpty else { throw PremiumQuoteError.unavailable }
            let length = passage.unicodeScalars.count
            guard length <= 14_400 else { throw PremiumQuoteError.chapterLimit }
            if size > 0 && size + 1 + length > 1_200 { try flush() }
            if size == 0 { firstPassage = index }
            lastPassage = index
            if length <= 1_200 {
                if size > 0 { size += 1 }
                parts.append(passage)
                size += length
            } else {
                var piece = ""
                for character in passage {
                    let width = character.unicodeScalars.count
                    guard width <= 1_200 else { throw PremiumQuoteError.chapterLimit }
                    if size + width > 1_200 {
                        parts = [piece]
                        piece = ""
                        let nextOffset = scalarOffset + size
                        try flush()
                        scalarOffset = nextOffset
                        firstPassage = index
                    }
                    piece.append(character)
                    size += width
                }
                parts = [piece]
            }
        }
        try flush()
        return chunks
    }

    private static func recoveringExcerpts(in range: Range<Int>, edition: Edition, regular: [Chunk],
                                           excerptKeys: Set<String>, key: (Chunk) -> String) throws -> [Chunk] {
        guard !excerptKeys.isEmpty else { return regular }
        var chunks: [Chunk] = []
        var cursor = range.lowerBound
        for start in range {
            try Task.checkCancellation()
            var lines: [String] = []
            var count = 0
            for passage in edition.passages[start..<range.upperBound].prefix(12) {
                let line = passage.spokenText.trimmingCharacters(in: .whitespacesAndNewlines)
                let size = line.unicodeScalars.count + 1
                guard passage.anchor.href == edition.passages[start].anchor.href, !line.isEmpty,
                      count + size <= 1_200, line.utf8.count <= 4_800 else { break }
                lines.append(line)
                count += size
            }
            guard !lines.isEmpty else { continue }
            let end = start + lines.count
            let excerpt = Chunk(passages: start...(end - 1), passageTexts: lines)
            guard excerptKeys.contains(key(excerpt)) else { continue }
            guard start >= cursor else { throw PremiumQuoteError.overlappingAttempts }
            chunks += try makeChunks(in: cursor..<start, edition: edition)
            chunks.append(excerpt)
            guard chunks.count <= 12 else { throw PremiumQuoteError.chapterLimit }
            cursor = end
        }
        guard !chunks.isEmpty else { return regular }
        return chunks + (try makeChunks(in: cursor..<range.upperBound, edition: edition))
    }
}
