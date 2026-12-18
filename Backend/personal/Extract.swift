import Foundation

// The personal companion reads this pipe in memory. It never needs the source archive
// or a second copy of the book in a working directory after the importer returns.
private struct Transcript: Encodable {
    struct Edges: Encodable {
        let previous: String?
        let next: String?
    }
    let editionID: String
    let offset: Int
    let title: String
    let work: String
    let language: String
    let model: String
    let passages: [AudiobookSelection.Fingerprint]
    let chapters: [Int]
    let edges: Edges
    let texts: [String]
}

@main private struct Extract {
    static func main() async {
        guard isatty(STDOUT_FILENO) == 0, CommandLine.arguments.count == 5 else { exit(2) }
        do {
            let args = CommandLine.arguments
            let manager = FileManager.default
            let staging = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try manager.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            defer { try? manager.removeItem(at: staging) }
            let edition = try await EPUBImporter().prepare(source: URL(fileURLWithPath: args[1]), in: staging)
            guard let scope = AudiobookScope.allCases.first(where: { $0.rawValue.lowercased() == args[2] }),
                  let from = Int(args[3]), from >= 0, scope != .book || from == 0 else { throw AudiobookServiceError.service("invalid_input") }
            let position = from > 0 ? from - 1 : (scope == .preview ? audition(in: edition) : 0)
            guard let range = scope.range(edition, at: position) else { throw AudiobookServiceError.service("invalid_input") }
            let selection = try AudiobookSelection(edition: edition, range: range, model: args[4])
            // Detect changed speaker attributions outside a preview without exporting their prose.
            func neighbor(_ index: Int) throws -> String? {
                guard scope == .preview, edition.passages.indices.contains(index),
                      edition.spokenRange(containing: position)?.contains(index) == true else { return nil }
                return try AudiobookSelection(edition: edition, range: index..<(index + 1)).passages.first?.hash
            }
            let edges = try Transcript.Edges(previous: neighbor(range.lowerBound - 1), next: neighbor(range.upperBound))
            let transcript = Transcript(editionID: edition.id, offset: range.lowerBound, title: selection.title,
                work: selection.work, language: selection.language, model: selection.model, passages: selection.passages,
                chapters: selection.chapters, edges: edges, texts: selection.texts)
            try FileHandle.standardOutput.write(contentsOf: JSONEncoder().encode(transcript))
        } catch {
            // The importer can include private file paths or excerpts in diagnostics.
            FileHandle.standardError.write(Data("Check the EPUB, range and narration limits.\n".utf8))
            exit(1)
        }
    }

    // Skip title pages when possible. Quotation marks suggest a useful audition,
    // while speaker attribution remains the director's job.
    private static func audition(in edition: Edition) -> Int {
        var firstProse: Int?
        var start = 0
        while let end = edition.spokenChapterEnd(at: start) {
            defer { start = end }
            let passages = edition.passages[start..<end]
            guard passages.reduce(0, { $0 + $1.spokenText.utf8.count }) >= 1_200 else { continue }
            func quoted(_ passage: Passage) -> Bool { passage.spokenText.contains(where: "“\"「『«".contains) }
            let candidates = passages.indices.filter { quoted(edition.passages[$0]) }
            let prose = passages.firstIndex { $0.spokenText.count > 12 && !quoted($0) }
            firstProse = firstProse ?? prose
            guard candidates.count >= 2 else { continue }
            for index in candidates.dropLast() {
                let lower = max(index - 6, start)
                for mark in lower...index {
                    let first = edition.passages[mark]
                    guard first.spokenText.count > 12, !quoted(first),
                          let sample = AudiobookScope.preview.range(edition, at: mark), sample.contains(index) else { continue }
                    let selection = edition.passages[sample]
                    if selection.filter(quoted).count >= 2,
                       selection.reduce(0, { $0 + $1.spokenText.unicodeScalars.count }) >= 420,
                       selection.allSatisfy({ $0.spokenText.contains(where: \.isLetter) }) { return mark }
                }
            }
        }
        return firstProse ?? 0
    }
}
