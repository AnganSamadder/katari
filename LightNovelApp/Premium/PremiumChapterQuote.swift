import CryptoKit
import Foundation

enum PremiumModel: String, Sendable {
    case flash = "eleven_flash_v2_5"
    case multilingual = "eleven_multilingual_v2"

    var microdollarsPerCharacter: Int { self == .flash ? 40 : 80 }
}

enum PremiumQuoteError: LocalizedError {
    case invalidVoice, unavailable, chapterLimit

    var errorDescription: String? {
        switch self {
        case .invalidVoice: "Enter a provider voice ID of 1–64 letters (A–Z, a–z) or digits in Premium voice settings."
        case .unavailable: "This chapter has no complete narration estimate."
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
    var requestIDs: [String] {
        chunks.map { $0.requestID(editionID: editionID, language: language, voice: voice, model: model) }
    }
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

        let regular = try makeChunks(in: range, edition: edition)
        var chunks = regular
        var split: [Chunk] = []
        // Some older imports treated the last passage before a trailing empty spine item as a separate chapter.
        if !history.attempts.isEmpty, let chapter, chapter + 1 < edition.chapters.count,
           range.upperBound == edition.passages.count, range.count > 1 {
            let last = range.upperBound - 1
            split = try makeChunks(in: range.lowerBound..<last, edition: edition) + makeChunks(in: last..<range.upperBound, edition: edition)
            func key(_ chunk: Chunk) -> String {
                chunk.requestID(editionID: edition.id, language: edition.language, voice: voice, model: model)
            }
            let oldAttempts = history.attempts.subtracting(regular.map(key))
            if split.contains(where: { oldAttempts.contains(key($0)) }) {
                guard split.count <= 12 else { throw PremiumQuoteError.chapterLimit }
                chunks = split
            }
        }
        var missingHistory = history
        missingHistory.attempts.subtract(cachedBytesByRequest.keys)
        let attempted = try hasAttempt(in: range, chunks: regular, split: split, edition: edition,
                                       voice: voice, model: model, history: missingHistory)
        let quote = Self(editionID: edition.id, language: edition.language, hasRecordedAttempt: attempted, chapter: (chapter ?? 0) + 1, title: chapter.map { edition.chapters[$0].title },
                    passages: range, chunks: chunks, voice: voice, model: model, cachedBytesByRequest: cachedBytesByRequest)
        guard quote.cachedRequestIDs.isSubset(of: quote.requestIDs) else { throw PremiumReservationError.stale }
        return quote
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

    private static func hasAttempt(in range: Range<Int>, chunks: [Chunk], split: [Chunk], edition: Edition,
                                   voice: String, model: PremiumModel, history: PremiumAttemptHistory) throws -> Bool {
        guard !history.attempts.isEmpty else { return false }
        func matches(_ chunk: Chunk, keys: Set<String>) -> Bool {
            keys.contains(chunk.requestID(editionID: edition.id, language: edition.language, voice: voice, model: model))
        }
        if chunks.contains(where: { matches($0, keys: history.attempts) }) { return true }

        // The excerpt format took at most 12 passages from a selected position within one source document.
        let excerptKeys = history.attempts.intersection(history.excerptAttempts)
        func matchesExcerpt(in bounds: Range<Int>) throws -> Bool {
            guard !excerptKeys.isEmpty else { return false }
            for start in bounds {
                try Task.checkCancellation()
                var lines: [String] = []
                var count = 0
                for passage in edition.passages[start..<bounds.upperBound].prefix(12) {
                    let line = passage.spokenText.trimmingCharacters(in: .whitespacesAndNewlines)
                    let size = line.unicodeScalars.count + 1
                    guard passage.anchor.href == edition.passages[start].anchor.href, !line.isEmpty,
                          count + size <= 1_200, line.utf8.count <= 4_800 else { break }
                    lines.append(line)
                    count += size
                }
                if !lines.isEmpty {
                    let excerpt = Chunk(passages: start...(start + lines.count - 1), passageTexts: lines)
                    if matches(excerpt, keys: excerptKeys) { return true }
                }
            }
            return false
        }
        if try matchesExcerpt(in: range) { return true }

        guard !split.isEmpty else { return false }
        let prefix = range.dropLast()
        if split.contains(where: { matches($0, keys: history.attempts) }) { return true }
        // Only starts within 12 passages of the old boundary can yield a different excerpt.
        return try matchesExcerpt(in: prefix.suffix(12))
    }
}
