import Foundation
import SwiftUI
import WebKit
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

    #if READER_QA
    @MainActor
    func testTimedRecordingFollowsPrintedJapaneseThenClearsOnPause() async throws {
        let suite = UUID().uuidString
        let root = FileManager.default.temporaryDirectory.appending(path: suite, directoryHint: .isDirectory)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let oldFollow = UserDefaults.standard.object(forKey: "reading.follow")
        UserDefaults.standard.set(true, forKey: "reading.follow")
        defer {
            UserDefaults.standard.set(oldFollow, forKey: "reading.follow")
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let store = try LibraryStore(root: root, importer: EPUBImporter())
        let edition = try await store.importBook(resource("PaperFerry-ja", "epub")).edition
        let index = try XCTUnwrap(edition.passages.firstIndex { $0.anchor.quote.contains("提灯") })
        let selection = try AudiobookSelection(edition: edition, range: edition.passages.indices)
        XCTAssertTrue(selection.texts[index].contains("ちょうちん"))
        let api = AudiobookAPI(service: AudiobookFixture())
        let quote = try await api.quote(selection)
        let status = try await api.start(selection, quote: quote, request: UUID().uuidString)
        let library = AudiobookLibrary(defaults: defaults, files: AudiobookFiles(directory: root.appending(path: "Audio")))
        try library.record(status, offset: 0, edition: edition)
        let entry = try XCTUnwrap(library.entries(for: edition).first)
        let playback = BookPlaybackSession()
        let player = playback.prepare(edition, store: store, privateLockScreen: true)
        player.seek(to: index)
        player.setRate(0.5)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let host = UIHostingController(rootView: EPUBReader(edition: edition, store: store, openingPosition: index,
                                                            mode: .constant(.illustrated), playback: playback))
        window.rootViewController = host
        window.isHidden = false
        defer { playback.close(); window.isHidden = true; window.rootViewController = nil }
        func expectMark(_ quote: String, line: UInt = #line) async throws {
            let deadline = ContinuousClock.now + .seconds(8)
            var mark: String?
            repeat {
                if let page = VisiblePassage.settledPage(in: host.view) {
                    mark = try? await page.evaluateJavaScript("""
                        document.katariFollowDocumentID == null ? null :
                            Array.from(CSS.highlights.get('katari-current') ?? [], String).join('')
                        """) as? String
                    if mark == quote { return }
                }
                try await Task.sleep(for: .milliseconds(40))
            } while ContinuousClock.now < deadline
            XCTAssertEqual(mark, quote, line: line)
        }
        try await expectMark("")
        let loader = library.loader(entry, edition: edition, api: api)
        let (buffer, release) = AsyncStream<Void>.makeStream()
        player.useAudiobook { passage in
            for await _ in buffer {}
            return try await loader(passage)
        }
        // A pending audio download can be paused, but must not paint the passage as spoken.
        for _ in 0..<5 {
            try await Task.sleep(for: .milliseconds(60))
            XCTAssertTrue(player.isPlaying && player.isLoadingAudiobook)
            try await expectMark("")
        }
        release.finish()
        try await expectMark(edition.passages[index].anchor.quote)
        XCTAssertTrue(player.isUsingAudiobook && player.isPlaying)
        try await expectMark(edition.passages[index + 1].anchor.quote)
        player.pause()
        XCTAssertEqual(player.position, index + 1)
        try await expectMark("")
    }
    #endif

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
