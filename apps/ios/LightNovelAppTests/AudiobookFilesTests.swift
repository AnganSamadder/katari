import CryptoKit
import XCTest
@testable import LightNovelApp

final class AudiobookFilesTests: XCTestCase {
    private func directory() -> URL {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private var edition: Edition {
        let passages = (0..<5).map { index in
            Passage(anchor: BookAnchor(editionID: "book", href: "one", spineIndex: 0, selector: "#p\(index)",
                                       offset: 0, length: 1, quote: "\(index)"), spokenText: "\(index)")
        }
        return Edition(id: "book", title: "Book", author: "", language: "en", chapters: [], passages: passages, artwork: [])
    }

    private func wave(frames: Int = 24_000) -> Data {
        var bytes = NarrationFixtureAudio.wave(samples: frames)
        // The existing 8 kHz fixture uses the same mono PCM layout.
        bytes.replaceSubrange(24..<32, with: [0xc0, 0x5d, 0, 0, 0x80, 0xbb, 0, 0])
        return bytes
    }

    private func part(_ data: Data, first: Int = 0, starts: [Int] = [0], frames: Int = 24_000) -> AudiobookPart {
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return AudiobookPart(id: "part-\(first)", sha256: digest, frames: frames, first: first, starts: starts)
    }

    func testChapterCombinesSavedAndStreamedPartsAndPinsOnlyForPlayback() async throws {
        let root = directory()
        let first = wave(), second = wave(frames: 12_000)
        let saved = part(first, first: 1, starts: [0, 6_000])
        let streamed = part(second, first: 3, frames: 12_000)
        try await AudiobookFiles(directory: root).save(saved, data: first)

        let files = AudiobookFiles(directory: root)
        let chapter = try await files.chapter(edition: edition, parts: [saved, streamed], offset: 1) { id in
            XCTAssertEqual(id, streamed.id)
            return second
        }
        XCTAssertEqual(chapter.editionID, edition.id)
        XCTAssertEqual(chapter.clips.map(\.duration), [1, 0.5])
        XCTAssertEqual(chapter.clips.map(\.timings), [
            [.init(passage: 2, start: 0), .init(passage: 3, start: 0.25)],
            [.init(passage: 4, start: 0)]
        ])
        let size = try await files.storedBytes()
        XCTAssertEqual(size, first.count)
        try await files.removeAll()
        let remaining = try await files.storedBytes()
        XCTAssertEqual(remaining, 0)
        XCTAssertEqual(try chapter.clips.map { try Data(contentsOf: $0.url) }, [first, second])
    }

    func testInvalidTimelineOrBoundsRejectTheWholeChapterBeforeFetching() async throws {
        let files = AudiobookFiles(directory: directory())
        let data = wave(), first = part(data)
        let cases: [([AudiobookPart], Int)] = [
            ([], 0), ([first, first], 0), ([first, part(data, first: 2)], 0),
            ([part(data, starts: [])], 0), ([part(data, starts: [1])], 0),
            ([part(data, starts: [0, 1, 1])], 0), ([part(data, starts: [0, 24_000])], 0),
            ([part(data, first: -1)], 0), ([part(data, first: .max)], 1),
            ([part(data, frames: .max)], 0), ([part(data, frames: 0)], 0),
            ([first], -1), ([first], .max), ([part(data, first: 3, starts: [0, 1])], 1)
        ]
        for (parts, offset) in cases {
            do {
                _ = try await files.chapter(edition: edition, parts: parts, offset: offset) { _ in
                    XCTFail("Fetched audio for an invalid chapter")
                    return data
                }
                XCTFail("Accepted an invalid passage range or timeline")
            } catch PremiumAudioError.malformedResponse {}
        }
    }

    func testSaveAndStreamRejectMismatchedDigestFrameCountAndFormat() async throws {
        let files = AudiobookFiles(directory: directory())
        let data = wave(), wrongRate = NarrationFixtureAudio.wave(samples: 24_000)
        var edited = data
        edited[44] ^= 1
        var invalid = [(part(data), edited), (part(data, frames: 23_999), data), (part(wrongRate), wrongRate)]
        for position in [4, 20, 22, 28, 32, 34, 40] {
            var malformed = data
            malformed[position] ^= 1
            invalid.append((part(malformed), malformed))
        }
        for (part, bytes) in invalid {
            do {
                try await files.save(part, data: bytes)
                XCTFail("Stored invalid audio")
            } catch PremiumAudioError.malformedResponse {}
            do {
                _ = try await files.chapter(edition: edition, parts: [part], offset: 0) { _ in bytes }
                XCTFail("Played invalid audio")
            } catch PremiumAudioError.malformedResponse {}
        }
        let stored = try await files.storedBytes()
        XCTAssertEqual(stored, 0)
    }

    func testCorruptDownloadFallsBackToVerifiedStreamWithoutResaving() async throws {
        let root = directory(), data = wave()
        let files = AudiobookFiles(directory: root), descriptor = part(data)
        try await files.save(descriptor, data: data)
        var damaged = data
        damaged[44] ^= 1
        let url = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).first)
        try damaged.write(to: url)
        let chapter = try await files.chapter(edition: edition, parts: [descriptor], offset: 0) { _ in data }
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(chapter.clips.first).url), data)
        let saved = await files.contains(descriptor)
        XCTAssertFalse(saved)
    }

    func testLimitCountsDigestsOnceAndNeverEvictsAnExistingDownload() async throws {
        let data = wave(), other = wave(frames: 12_000)
        let files = AudiobookFiles(directory: directory(), byteLimit: data.count)
        let first = part(data), next = part(other, frames: 12_000)
        try await files.save(first, data: data)
        try await files.save(part(data, first: 2), data: data)
        do {
            try await files.save(next, data: other)
            XCTFail("Exceeded the download limit")
        } catch CocoaError.fileWriteOutOfSpace {}
        let hit = try await files.fileData(first)
        XCTAssertEqual(hit, data)
        try await files.remove([first, first])
        try await files.save(next, data: other)
        let stored = try await files.storedBytes()
        XCTAssertEqual(stored, other.count)
    }

    func testWipeDuringFetchInvalidatesThePendingChapter() async throws {
        let files = AudiobookFiles(directory: directory()), data = wave()
        do {
            _ = try await files.chapter(edition: edition, parts: [part(data)], offset: 0) { _ in
                try await files.removeAll()
                return data
            }
            XCTFail("Published a stale chapter after clearing downloads")
        } catch is CancellationError {}
    }

    func testCancelledDownloadCannotSaveAfterWipe() async throws {
        let files = AudiobookFiles(directory: directory()), data = wave()
        let descriptor = part(data)
        let (response, continuation) = AsyncStream<Void>.makeStream()
        let download = Task {
            var iterator = response.makeAsyncIterator()
            _ = await iterator.next()
            try await files.save(descriptor, data: data)
        }
        try await files.removeAll()
        download.cancel()
        continuation.finish()
        do {
            try await download.value
            XCTFail("Saved a cancelled download")
        } catch is CancellationError {}
        let size = try await files.storedBytes()
        XCTAssertEqual(size, 0)
    }

    func testStorageFollowsCanonicalOriginAndSeparatesQA() {
        let first = AudiobookFiles.storageRoot(service: "https://example.org", qa: false)
        XCTAssertEqual(first, AudiobookFiles.storageRoot(service: "HTTPS://EXAMPLE.ORG:443/", qa: false))
        XCTAssertNotEqual(first, AudiobookFiles.storageRoot(service: "https://example.org:8443/", qa: false))
        XCTAssertNotEqual(first, AudiobookFiles.storageRoot(service: "https://example.org", qa: true))
        XCTAssertNotEqual(first, AudiobookFiles.storageRoot(service: nil, qa: false))
    }

    func testPreflightCountsUniqueMissingBytesAndRejectsLicensedStorage() async throws {
        let data = wave(), other = wave(frames: 12_000)
        let first = part(data), second = part(other, frames: 12_000)
        let files = AudiobookFiles(directory: directory(), byteLimit: data.count + other.count)
        try await files.save(first, data: data)
        try await files.checkCapacity(for: [first, first, second, second])
        let third = wave(frames: 12_001)
        do {
            try await files.checkCapacity(for: [part(third, frames: 12_001)])
            XCTFail("Preflight ignored unrelated saved bytes")
        } catch CocoaError.fileWriteOutOfSpace {}
        var licensed = first
        licensed.licensed = true
        do {
            try await files.save(licensed, data: data)
            XCTFail("A licensed recording was retained")
        } catch AudiobookServiceError.service("access_denied") {}
        let hit = await files.contains(licensed)
        XCTAssertFalse(hit)
    }
}
