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
        let text: String
        var characters: Int { text.unicodeScalars.count }
    }

    let chapter: Int
    let title: String?
    let passages: Range<Int>
    let chunks: [Chunk]
    let voice: String
    let model: PremiumModel
    var characters: Int { chunks.reduce(0) { $0 + $1.characters } }
    var microdollars: Int { characters * model.microdollarsPerCharacter }

    @concurrent static func estimate(edition: Edition, position: Int, voice: String, model: PremiumModel) async throws -> Self {
        try Task.checkCancellation()
        guard (1...64).contains(voice.utf8.count), voice.utf8.allSatisfy({
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
        }) else { throw PremiumQuoteError.invalidVoice }

        let chapter = edition.spokenChapterIndex(at: position)
        guard let range = edition.spokenRange(containing: position), chapter != nil || edition.chapters.isEmpty else {
            throw PremiumQuoteError.unavailable
        }

        var chunks: [Chunk] = []
        var text = ""
        var size = 0
        var firstPassage = range.lowerBound
        var lastPassage = firstPassage
        func flush() throws {
            guard size > 0 else { return }
            guard chunks.count < 12 else { throw PremiumQuoteError.chapterLimit }
            chunks.append(Chunk(passages: firstPassage...lastPassage, text: text))
            text = ""
            size = 0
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
                if size > 0 { text.append("\n"); size += 1 }
                text += passage
                size += length
            } else {
                for character in passage {
                    let width = character.unicodeScalars.count
                    guard width <= 1_200 else { throw PremiumQuoteError.chapterLimit }
                    if size + width > 1_200 {
                        try flush()
                        firstPassage = index
                    }
                    text.append(character)
                    size += width
                }
            }
        }
        try flush()
        return Self(chapter: (chapter ?? 0) + 1, title: chapter.map { edition.chapters[$0].title },
                    passages: range, chunks: chunks, voice: voice, model: model)
    }
}
