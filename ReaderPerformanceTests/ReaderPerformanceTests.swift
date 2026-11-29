import Foundation
import XCTest
@testable import LightNovelApp

final class ReaderPerformanceTests: XCTestCase {
    @MainActor
    func testRealImportAndReopen() async throws {
        let fixture = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "HarborPerformance", withExtension: "epub"))
        let bytes = try XCTUnwrap(fixture.resourceValues(forKeys: [.fileSizeKey]).fileSize)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let clock = ContinuousClock()
        var first: [Double] = []
        var repeatImports: [Double] = []
        defer {
            attach("first import", samples: first, bytes: bytes)
            attach("repeat import into fresh libraries", samples: repeatImports, bytes: bytes)
        }

        for iteration in 0...20 {
            let directory = root.appendingPathComponent(String(iteration))
            defer { try? FileManager.default.removeItem(at: directory) }
            let store = try LibraryStore(root: directory, importer: EPUBImporter())
            let start = clock.now
            let (edition, duplicate) = try await store.importBook(fixture)
            let elapsed = start.duration(to: clock.now).components
            let milliseconds = Double(elapsed.seconds) * 1_000 + Double(elapsed.attoseconds) / 1e15
            if iteration == 0 { first.append(milliseconds) }
            else { repeatImports.append(milliseconds) }

            XCTAssertFalse(duplicate)
            XCTAssertEqual(edition.title, "Harbor Performance Fixture")
            let chapter = try XCTUnwrap(edition.chapters.last)
            guard edition.chapters.count == 10, edition.passages.indices.contains(chapter.firstPassage) else {
                XCTFail("Expected the ten-chapter performance EPUB")
                return
            }
            XCTAssertGreaterThan(chapter.firstPassage, 0)
            XCTAssertTrue(store.setPosition(chapter.firstPassage, in: edition))
            let reopened = try LibraryStore(root: directory, importer: EPUBImporter())
            XCTAssertEqual(reopened.editions, [edition])
            XCTAssertEqual(reopened.position(in: edition), chapter.firstPassage)
            XCTAssertEqual(try Data(contentsOf: reopened.files(for: edition).original),
                           try Data(contentsOf: fixture))
            XCTAssertTrue(FileManager.default.isReadableFile(atPath: reopened.files(for: edition).rendition.path))
        }
    }

    private func attach(_ name: String, samples: [Double], bytes: Int) {
        let sorted = samples.sorted()
        let rank = Int(ceil(Double(sorted.count) * 0.95))
        let p95 = rank > 0 ? String(format: "%.2f", sorted[rank - 1]) : "unavailable"
        let attachment = XCTAttachment(string: "Fixture bytes: \(bytes)\nSamples: \(samples.count)\np95 ms: \(p95)\nRaw ms: \(samples)")
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
