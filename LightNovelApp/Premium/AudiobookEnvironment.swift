import Foundation

enum AudiobookEnvironment {
    static let api: AudiobookAPI? = {
        #if READER_QA
        guard CommandLine.arguments.contains("--audiobook-qa") else { return nil }
        return AudiobookAPI(service: AudiobookFixture())
        #else
        return AudiobookHTTP.configured.map { AudiobookAPI(service: $0) }
        #endif
    }()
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
        case .chapter: return edition.spokenRange(containing: position)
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

extension AudiobookStatus {
    var isActive: Bool { state == "queued" || state == "running" }
}
