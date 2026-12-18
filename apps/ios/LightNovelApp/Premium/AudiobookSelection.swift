import CryptoKit
import Foundation

struct AudiobookSelection: Sendable, Equatable {
    struct Fingerprint: Codable, Sendable, Equatable {
        let hash: String
        let count: Int
    }

    let range: Range<Int>
    let work: String
    let language: String
    let title: String
    let texts: [String]
    let model: String
    let narrator: String?
    let chapters: [Int]
    let passages: [Fingerprint]

    init(edition: Edition, range: Range<Int>, model: String = "gpt-6.3-astra", narrator: String? = nil) throws {
        func serviceLanguage(_ tag: String) -> String? {
            let code = tag.replacingOccurrences(of: "_", with: "-").lowercased()
            guard code.range(of: #"\A[a-z]{2}(?:-[a-z0-9]{1,8})*\z"#, options: .regularExpression) != nil else { return nil }
            return String(code.prefix(2))
        }
        // Orders are indexed by both work and language. Only fall back to the
        // improved tag when the old importer could never have submitted it.
        guard range.lowerBound >= 0, range.upperBound <= edition.passages.count, !range.isEmpty,
              let language = serviceLanguage(edition.narrationSource.language) ?? serviceLanguage(edition.language),
              ["gpt-6.3-astra", "gpt-6.2-sol"].contains(model),
              narrator.map(AudiobookVoice.validID) ?? true else { throw AudiobookServiceError.service("invalid_input") }
        guard range.count <= 30_000 else { throw AudiobookServiceError.service("too_large") }

        var chapters = [Int]()
        var texts = [String]()
        var passages = [Fingerprint]()
        var total = 0
        var nextChapter = range.lowerBound
        for index in range {
            try Task.checkCancellation()
            let text = edition.passages[index].spokenText
            let count = text.unicodeScalars.count
            guard count <= 1_600, total + count <= 750_000 else { throw AudiobookServiceError.service("too_large") }
            guard text.contains(where: { !$0.isWhitespace }) else { throw AudiobookServiceError.service("invalid_input") }
            if index == nextChapter {
                chapters.append(index - range.lowerBound)
                nextChapter = edition.spokenChapterEnd(at: index) ?? range.upperBound
            }
            total += count
            texts.append(text)
            passages.append(Fingerprint(hash: Self.digest(text), count: count))
        }

        work = Self.workID(edition)
        self.range = range
        self.language = language
        title = edition.narrationTitle
        self.texts = texts
        self.model = model
        self.narrator = narrator
        self.chapters = chapters
        self.passages = passages
    }

    // Only work metadata is normalized. Audio reuse requires byte-exact spoken text.
    static func workID(_ edition: Edition) -> String {
        func normalized(_ value: String) -> String {
            value.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased().precomposedStringWithCanonicalMapping
        }
        let source = edition.narrationSource
        return digest("katari-work-v1\n\(normalized(source.title))\n\(normalized(source.author))")
    }

    private static let hex = Array("0123456789abcdef".utf8)

    static func digest(_ value: String) -> String {
        digest(Data(value.utf8))
    }

    static func digest(_ data: Data) -> String {
        var bytes = [UInt8]()
        bytes.reserveCapacity(64)
        for byte in SHA256.hash(data: data) {
            bytes.append(hex[Int(byte >> 4)])
            bytes.append(hex[Int(byte & 15)])
        }
        return String(decoding: bytes, as: UTF8.self)
    }
}

struct AudiobookVoice: Codable, Sendable, Equatable {
    let voiceId: String
    let style: String

    static func validID(_ value: String) -> Bool {
        value.range(of: #"\A[a-zA-Z0-9_-]{1,80}\z"#, options: .regularExpression) != nil
    }
}

extension Edition {
    /// Keep production clips small at document boundaries, but let a listener
    /// ask for a whole chapter or seek across the publisher's page breaks.
    var audiobookChapterStarts: [Int] {
        if let starts = contentsStarts {
            if starts.count > 1 { return starts }
            // Without a useful contents list, the chapter menu may still recover
            // numbered headings across several otherwise anonymous documents.
            let recovered = listeningChapters.map(\.start)
            return recovered.count > 1 ? recovered : []
        }
        // Pre-contents indexes hold the resolved titles only. In a book with
        // numbered chapter headings, ignore running titles and section numbers.
        let headings = chapters.filter {
            $0.title.range(of: #"(?i)^\s*chapter\s+\d+\b"#, options: .regularExpression) != nil
        }
        guard headings.count >= 2 else { return [] }
        return chapters.compactMap { chapter in
            let label = chapter.title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !label.isEmpty, !title.lowercased().hasPrefix(label.lowercased()),
                  label.range(of: #"(?i)^(section\s+)?\d+$"#, options: .regularExpression) == nil
            else { return nil }
            return spokenStart(for: chapter)
        }
    }

    func audiobookRange(containing position: Int) -> Range<Int>? {
        guard passages.indices.contains(position) else { return nil }
        let starts = audiobookChapterStarts
        guard !starts.isEmpty else { return spokenRange(containing: position) }
        let start = starts.last(where: { $0 <= position }) ?? 0
        let end = starts.first(where: { $0 > position }) ?? passages.count
        return max(0, start)..<min(passages.count, end)
    }
}

enum AudiobookScope: String, CaseIterable, Identifiable {
    case preview = "Preview"
    case chapter = "Chapter"
    case book = "Book"
    var id: Self { self }

    func range(_ edition: Edition, at position: Int) -> Range<Int>? {
        guard edition.passages.indices.contains(position) else { return nil }
        switch self {
        case .book: return edition.passages.indices
        case .chapter: return edition.audiobookRange(containing: position)
        case .preview:
            guard let end = edition.spokenChapterEnd(at: position) else { return nil }
            var index = position, size = 0
            while index < end, index - position < 16 {
                let length = edition.passages[index].spokenText.unicodeScalars.count
                if index > position, size + length > 540 { break }
                size += length
                index += 1
            }
            return position..<index
        }
    }
}

enum AudiobookServiceError: Error, LocalizedError, Equatable {
    case service(String), unavailable, invalidResponse

    var errorDescription: String? {
        switch self {
        case .service("insufficient_credits"): return "You need more credits for this audiobook."
        case .service("catalog_unavailable"): return "The voice catalog is unavailable right now."
        case .service("stale"): return "This preview has changed. Review it again before continuing."
        case .service("access_denied"): return "This audiobook isn’t available to your account."
        case .service("invalid_input"): return "The service couldn’t process this request."
        case .service("no_speech"): return "This selection contains only punctuation. Choose a passage with words to narrate."
        case .service("not_ready"): return "This audiobook isn’t ready yet."
        case .service("too_large"): return "This request is too large for the audiobook service."
        case .service("unknown_outcome"): return "The service couldn’t confirm the result. Check the status before trying again."
        case .service("busy"), .service("rate_limited"): return "The audiobook service is busy. Try again later."
        case .service("disabled"): return "Audiobooks are disabled right now."
        case .service("store_unavailable"): return "Audiobook purchases are unavailable right now."
        case .service("wrong_account"): return "This purchase belongs to a different audiobook account."
        case .service("invalid_transaction"): return "The service couldn’t verify this purchase."
        case .invalidResponse: return "The audiobook service returned an unexpected response."
        default: return "The audiobook service is unavailable right now."
        }
    }
}
