import Foundation
import XCTest
@testable import LightNovelApp

final class AudiobookImportTests: XCTestCase {
    private struct Audition: Decodable {
        struct Paragraph: Decodable {
            struct Span: Decodable { let spoken: String }
            let spans: [Span]
            var text: String { spans.map(\.spoken).joined() }
        }
        let base: [Paragraph]
        let insertion: Paragraph
    }

    private func resource(_ name: String, _ ext: String) throws -> URL {
        try XCTUnwrap(Bundle(for: Self.self).url(forResource: name, withExtension: ext))
    }

    private func imported(_ name: String) async throws -> Edition {
        let staging = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: staging) }
        return try await EPUBImporter().prepare(source: resource(name, "epub"), in: staging)
    }

    func testOriginalAndRevisedEPUBsKeepSpokenFingerprintsAcrossMetadataAndRuby() async throws {
        let data = try Data(contentsOf: resource("expected-roles", "json"))
        let expected = try JSONDecoder().decode([String: Audition].self, from: data)
        for language in ["en", "ja"] {
            let key = try XCTUnwrap(expected[language])
            let original = try await imported("PaperFerry-\(language)")
            let revised = try await imported("PaperFerry-\(language)-revised")
            let before = try AudiobookSelection(edition: original, range: original.passages.indices)
            let after = try AudiobookSelection(edition: revised, range: revised.passages.indices)
            XCTAssertNotEqual(original.id, revised.id)
            XCTAssertNotEqual(before.work, after.work)
            XCTAssertEqual(before.language, language)
            XCTAssertEqual(after.language, language)
            let spoken = key.base.map(\.text).joined().filter { !$0.isWhitespace }
            XCTAssertTrue(before.texts.joined().filter { !$0.isWhitespace }.hasSuffix(spoken))
            let inserted = try XCTUnwrap(after.texts.firstIndex(of: key.insertion.text))
            XCTAssertEqual(after.passages[inserted].count, language == "en" ? 28 : 9)
            var remainder = after.passages
            remainder.remove(at: inserted)
            XCTAssertEqual(before.passages, remainder)
            if language == "ja" {
                let lantern = try XCTUnwrap(original.passages.first { $0.anchor.quote.contains("提灯") })
                XCTAssertTrue(lantern.spokenText.contains("ちょうちん"))
            }
        }
    }
}
