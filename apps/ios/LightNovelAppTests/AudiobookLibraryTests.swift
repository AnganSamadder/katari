import CryptoKit
import XCTest
@testable import LightNovelApp

@MainActor final class AudiobookLibraryTests: XCTestCase {
    private actor Service: AudiobookTransport {
        let status: AudiobookStatus
        let audio: Data
        let beforeResponse: @Sendable () async -> Void
        var calls: [String] = []
        private var authorized = true
        var receipt: Data?
        var receiptRequest: [String: String]?

        init(_ status: AudiobookStatus, audio: Data, beforeResponse: @escaping @Sendable () async -> Void = {}) {
            self.status = status
            self.audio = audio
            self.beforeResponse = beforeResponse
        }

        func request(_ route: String, body: Data) async throws -> Data {
            calls.append(route)
            await beforeResponse()
            if route == "start" { throw AudiobookServiceError.unavailable }
            if route == "receipt", let receipt {
                receiptRequest = try JSONDecoder().decode([String: String].self, from: body)
                return receipt
            }
            if route == "status" { return try JSONEncoder().encode(status) }
            if route == "authorize" {
                guard authorized else { throw AudiobookServiceError.service("access_denied") }
                return Data("{}".utf8)
            }
            guard route == "audio" else { throw AudiobookServiceError.invalidResponse }
            return audio
        }

        func respondToReceipt(_ data: Data) { receipt = data }
        func revoke() { authorized = false }
    }

    private let edition: Edition = {
        let passages = (0..<4).map { index in
            Passage(anchor: BookAnchor(editionID: "edition", href: "one", spineIndex: 0, selector: "#p\(index)",
                                       offset: 0, length: 1, quote: "\(index)"), spokenText: "Private text")
        }
        return Edition(id: "edition", title: "Book", author: "", language: "en", chapters: [], passages: passages, artwork: [])
    }()

    private let audio: Data = {
        var data = NarrationFixtureAudio.wave(samples: 24_000)
        data.replaceSubrange(24..<32, with: [0xc0, 0x5d, 0, 0, 0x80, 0xbb, 0, 0])
        return data
    }()

    private func status(_ id: String, shared: Bool = false, completed: Int = 2, mixed: Bool = false) -> AudiobookStatus {
        let sha = SHA256.hash(data: audio).map { String(format: "%02x", $0) }.joined()
        let parts = (0..<completed).map {
            AudiobookPart(id: "part\($0)", sha256: sha, frames: 24_000, first: $0, starts: [0], licensed: mixed ? $0 == 0 : nil)
        }
        return AudiobookStatus(id: id, state: completed == 2 ? "ready" : "running", total: 2, completed: completed,
                               credits: 2, used: completed, shared: shared, narrator: nil, parts: parts, error: nil, recommended: false)
    }

    private func store() throws -> (UserDefaults, AudiobookFiles) {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let root = FileManager.default.temporaryDirectory.appending(path: suite, directoryHint: .isDirectory)
        addTeardownBlock {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        return (defaults, AudiobookFiles(directory: root))
    }

    func testSelectionSurvivesNewJobAndRelaunchAndRefreshesOnlyPastKnownProgress() async throws {
        let (defaults, files) = try store()
        let library = AudiobookLibrary(defaults: defaults, files: files)
        try library.record(status("first", completed: 1), offset: 1, edition: edition)
        let first = try XCTUnwrap(library.entries(for: edition).first)
        library.select(first, edition: edition)
        try library.record(status("second", completed: 0), offset: 0, edition: edition)
        let reopened = AudiobookLibrary(defaults: defaults, files: files)
        XCTAssertEqual(reopened.selected(for: edition), first)
        XCTAssertEqual(reopened.entries(for: edition).map(\.id), ["second", "first"])

        let service = Service(status("first"), audio: audio)
        let timing = reopened.timing(for: first)
        XCTAssertNil(timing(0))
        XCTAssertEqual(timing(1), 0.0..<1.0)
        XCTAssertNil(timing(2))
        let loader = reopened.loader(first, edition: edition, api: AudiobookAPI(service: service))
        let outside = try await loader(0)
        XCTAssertNil(outside)
        let known = try await loader(1)
        XCTAssertEqual(known?.clips.first?.timings.first?.passage, 1)
        let next = try await loader(2)
        XCTAssertEqual(next?.clips.first?.timings.first?.passage, 2)
        XCTAssertEqual(timing(2), 0.0..<1.0)
        XCTAssertNil(timing(3))
        let calls = await service.calls
        XCTAssertEqual(calls, ["audio", "status", "audio"])
        XCTAssertEqual(reopened.selected(for: edition)?.status.completed, 2)
        reopened.deselect(edition)
        XCTAssertNil(AudiobookLibrary(defaults: defaults, files: files).selected(for: edition))
    }

    func testPrivatePlaybackFetchesTheNextPartOnceAndDropsItAfterRemoval() async throws {
        let (defaults, files) = try store()
        let library = AudiobookLibrary(defaults: defaults, files: files)
        let ready = status("ready")
        try library.record(ready, offset: 1, edition: edition)
        let entry = try XCTUnwrap(library.entries(for: edition).first)
        let service = Service(ready, audio: audio)
        let load = library.loader(entry, edition: edition, api: AudiobookAPI(service: service))
        _ = try await load(1)
        let deadline = ContinuousClock.now + .seconds(2)
        while await service.calls.count < 2, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        let prefetched = await service.calls
        XCTAssertEqual(prefetched, ["audio", "audio"])
        let next = try await load(2)
        XCTAssertEqual(next?.clips.first?.timings.first?.passage, 2)
        let afterPlayback = await service.calls
        XCTAssertEqual(afterPlayback, prefetched)
        _ = try await load(1)
        await library.remove(entry, edition: edition)
        let removed = try await load(2)
        XCTAssertNil(removed)
    }

    func testSharedAudioAlwaysReauthorizesAndBypassesIdenticalPersonalDownload() async throws {
        let (defaults, files) = try store()
        let library = AudiobookLibrary(defaults: defaults, files: files)
        let shared = status("shared", shared: true)
        let service = Service(shared, audio: audio)
        let api = AudiobookAPI(service: service)
        try library.record(shared, offset: 1, edition: edition)
        let entry = try XCTUnwrap(library.entries(for: edition).first)
        try await files.save(try XCTUnwrap(shared.parts.first), data: audio)
        do {
            try await library.download(entry, api: api) { _ in }
            XCTFail("Downloaded a shared audiobook")
        } catch AudiobookServiceError.service("access_denied") {}
        let offline = try await library.loader(entry, edition: edition, api: nil)(1)
        XCTAssertNil(offline)
        let online = library.loader(entry, edition: edition, api: api)
        _ = try await online(1)
        _ = try await online(2)
        let calls = await service.calls
        XCTAssertEqual(calls, ["status", "audio", "status", "audio", "authorize"])
    }

    func testPreparedCatalogAudioNeedsFreshPermissionAtPlayback() async throws {
        let (defaults, files) = try store()
        let library = AudiobookLibrary(defaults: defaults, files: files)
        let catalog = status("stream", shared: true)
        try library.record(catalog, offset: 0, edition: edition)
        let entry = try XCTUnwrap(library.entries(for: edition).first)
        let service = Service(catalog, audio: audio)
        let load = library.loader(entry, edition: edition, api: AudiobookAPI(service: service))
        _ = try await load(0)
        let deadline = ContinuousClock.now + .seconds(2)
        while await service.calls.count < 4, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        let prepared = await service.calls
        XCTAssertEqual(prepared, ["status", "audio", "status", "audio"])
        await service.revoke()
        do {
            _ = try await load(1)
            XCTFail("Played a prepared part after its grant ended")
        } catch AudiobookServiceError.service("access_denied") {}
        let calls = await service.calls
        XCTAssertEqual(calls, prepared + ["authorize"])
        let bytes = try await files.storedBytes()
        XCTAssertEqual(bytes, 0)
    }

    func testPersonalDownloadsWorkOfflineAndKeepSharedBytesUntilLastReferenceIsRemoved() async throws {
        let (defaults, files) = try store()
        let library = AudiobookLibrary(defaults: defaults, files: files)
        let service = Service(status("one"), audio: audio)
        let api = AudiobookAPI(service: service)
        var other = edition
        other.id = "other"
        try library.record(status("one"), offset: 1, edition: edition)
        try library.record(status("two"), offset: 0, edition: other)
        let one = try XCTUnwrap(library.entries(for: edition).first)
        let two = try XCTUnwrap(library.entries(for: other).first)
        var progress: [Int] = []
        try await library.download(one, api: api) { progress.append($0) }
        XCTAssertEqual(progress, [1, 2])
        try await library.download(two, api: api) { _ in }
        let calls = await service.calls
        XCTAssertEqual(calls, ["audio"])
        let reopened = AudiobookLibrary(defaults: defaults, files: files)
        await reopened.removeDownload(one)
        XCTAssertFalse(reopened.hasDownload(one))
        let saved = await reopened.downloaded(two)
        XCTAssertTrue(saved)
        let chapter = try await reopened.loader(two, edition: other, api: nil)(1)
        XCTAssertEqual(chapter?.clips.first?.timings.first?.passage, 1)
        reopened.select(two, edition: other)
        await reopened.removeEdition(other)
        XCTAssertEqual(reopened.entries(for: other), [two])
        XCTAssertNil(reopened.selected(for: other))
        XCTAssertFalse(reopened.hasDownload(two))
        let remaining = try await files.storedBytes()
        XCTAssertEqual(remaining, 0)
    }

    func testDeletingDuringUncooperativeDownloadCannotRecreateFilesOrHistory() async throws {
        let (defaults, files) = try store()
        let library = AudiobookLibrary(defaults: defaults, files: files)
        let job = status("one")
        try library.record(job, offset: 1, edition: edition)
        let entry = try XCTUnwrap(library.entries(for: edition).first)
        library.select(entry, edition: edition)
        let service = Service(job, audio: audio) {
            await library.removeAll()
        }
        do {
            try await library.download(entry, api: AudiobookAPI(service: service)) { _ in XCTFail("Reported stale progress") }
            XCTFail("Late audio was saved after wiping")
        } catch is CancellationError {}
        let reopened = AudiobookLibrary(defaults: defaults, files: files)
        XCTAssertNil(reopened.selected(for: edition))
        XCTAssertTrue(reopened.entries(for: edition).isEmpty)
        let remaining = try await files.storedBytes()
        XCTAssertEqual(remaining, 0)
    }

    func testInvalidBoundsAndLateProgressCannotReplaceTheSelectedJob() throws {
        let (defaults, files) = try store()
        let library = AudiobookLibrary(defaults: defaults, files: files)
        XCTAssertThrowsError(try library.record(status("one"), offset: .max, edition: edition))
        XCTAssertThrowsError(try library.record(status("one"), offset: -1, edition: edition))
        try library.record(status("one"), offset: 1, edition: edition)
        let entry = try XCTUnwrap(library.entries(for: edition).first)
        library.select(entry, edition: edition)
        try library.record(status("one", completed: 1), offset: 1, edition: edition)
        XCTAssertThrowsError(try library.record(status("one", shared: true), offset: 1, edition: edition))
        for index in 0..<15 { try library.record(status("job\(index)"), offset: 0, edition: edition) }
        XCTAssertEqual(library.selected(for: edition), entry)
        XCTAssertEqual(library.entries(for: edition).count, 16)
        let reopened = AudiobookLibrary(defaults: defaults, files: files)
        XCTAssertEqual(reopened.entries(for: edition), library.entries(for: edition))
    }

    func testLateStatusCannotRestoreAJobRemovedDuringPlayback() async throws {
        let (defaults, files) = try store()
        let library = AudiobookLibrary(defaults: defaults, files: files)
        let book = edition
        try library.record(status("one", completed: 0), offset: 1, edition: book)
        let entry = try XCTUnwrap(library.entries(for: book).first)
        let service = Service(status("one"), audio: audio) {
            await library.remove(entry, edition: book)
        }
        let load = library.loader(entry, edition: book, api: AudiobookAPI(service: service))
        do {
            _ = try await load(1)
            XCTFail("A delayed response restored a deleted audiobook")
        } catch is CancellationError {}
        let calls = await service.calls
        XCTAssertEqual(calls, ["status"])
        XCTAssertTrue(library.entries(for: book).isEmpty)
    }

    func testPartialSharedPlaybackAndPaidGapAfterCatalogRevocation() async throws {
        let (defaults, files) = try store()
        let library = AudiobookLibrary(defaults: defaults, files: files)
        let partial = status("one", shared: true, completed: 1, mixed: true)
        try library.record(partial, offset: 1, edition: edition)
        let entry = try XCTUnwrap(library.entries(for: edition).first)
        let active = Service(partial, audio: audio)
        let initial = try await library.loader(entry, edition: edition, api: AudiobookAPI(service: active))(1)
        XCTAssertEqual(initial?.clips.first?.timings.first?.passage, 1)
        var revoked = status("one", shared: true, mixed: true)
        revoked.catalogUnavailable = true
        let service = Service(revoked, audio: audio)
        let load = library.loader(entry, edition: edition, api: AudiobookAPI(service: service))
        let blocked = try await load(1)
        XCTAssertNil(blocked)
        let paid = try await load(2)
        XCTAssertEqual(paid?.clips.first?.timings.first?.passage, 2)
        let calls = await service.calls
        XCTAssertEqual(calls, ["status", "status", "audio"])
        let bytes = try await files.storedBytes()
        XCTAssertEqual(bytes, 0)
    }

    func testOfflineLimitRejectsBeforeNetworkOrRegisteringDownload() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let files = AudiobookFiles(directory: root.appending(path: "downloads"), byteLimit: audio.count - 1)
        let library = AudiobookLibrary(directory: root.appending(path: "library"), files: files)
        let job = status("one")
        try library.record(job, offset: 0, edition: edition)
        let entry = try XCTUnwrap(library.entries(for: edition).first)
        let service = Service(job, audio: audio)
        do {
            try await library.download(entry, api: AudiobookAPI(service: service)) { _ in }
            XCTFail("Accepted an oversized download")
        } catch CocoaError.fileWriteOutOfSpace {}
        XCTAssertFalse(library.hasDownload(entry))
        let calls = await service.calls
        XCTAssertTrue(calls.isEmpty)
    }

    func testStaleSharedStatusDoesNotAuthorizeEarlierPart() async throws {
        let (defaults, files) = try store()
        let library = AudiobookLibrary(defaults: defaults, files: files)
        try library.record(status("one", shared: true, mixed: true), offset: 1, edition: edition)
        let entry = try XCTUnwrap(library.entries(for: edition).first)
        let stale = Service(status("one", shared: true, completed: 1, mixed: true), audio: audio)
        let result = try await library.loader(entry, edition: edition, api: AudiobookAPI(service: stale))(1)
        XCTAssertNil(result)
        let calls = await stale.calls
        XCTAssertEqual(calls, ["status"])
    }

    func testUnreadableMetadataBlocksSubmittingAndPreservesPriorData() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let files = AudiobookFiles(directory: folder.appending(path: "downloads"))
        let library = AudiobookLibrary(directory: folder, files: files)
        try library.record(status("original"), offset: 0, edition: edition)
        let indexes = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        let data = Data("invalid".utf8)
        for url in indexes { try data.write(to: url) }
        let reopened = AudiobookLibrary(directory: folder, files: files)
        let service = Service(status("one"), audio: audio)
        let selection = try AudiobookSelection(edition: edition, range: 1..<3)
        let quote = AudiobookQuote(token: String(repeating: "a", count: 64), credits: 2, balance: 4, total: 2,
                                   reused: 0, shared: false, available: true, narrator: nil, popular: nil, voices: [])
        do {
            try await reopened.submit(selection, quote: quote, edition: edition, api: AudiobookAPI(service: service))
            XCTFail("Submitted without a durable receipt")
        } catch CocoaError.fileReadCorruptFile {}
        let calls = await service.calls
        XCTAssertTrue(calls.isEmpty)
        for url in indexes { XCTAssertEqual(try Data(contentsOf: url), data) }
    }

    func testLostStartSurvivesPurgeAndShelfRemovalThenRecoversWithoutResubmission() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let files = AudiobookFiles(directory: root.appending(path: "downloads"))
        let folder = root.appending(path: "library", directoryHint: .isDirectory)
        let library = AudiobookLibrary(directory: folder, files: files)
        let job = status("original")
        let service = Service(job, audio: audio)
        let api = AudiobookAPI(service: service)
        try library.record(job, offset: 0, edition: edition)
        let entry = try XCTUnwrap(library.entries(for: edition).first)
        library.select(entry, edition: edition)
        try await library.download(entry, api: api) { _ in }
        let selection = try AudiobookSelection(edition: edition, range: 1..<3)
        let quote = AudiobookQuote(token: String(repeating: "a", count: 64), credits: 2, balance: 4, total: 2,
                                   reused: 0, shared: false, available: true, narrator: nil, popular: nil, voices: [])
        do {
            try await library.submit(selection, quote: quote, edition: edition, api: api)
            XCTFail("Expected a lost response")
        } catch AudiobookServiceError.unavailable {}
        let pending = try XCTUnwrap(library.pending(for: edition))
        await library.purgeDownloads()
        let reopened = AudiobookLibrary(directory: folder, files: files)
        XCTAssertEqual(reopened.pending(for: edition), pending)
        XCTAssertEqual(reopened.selected(for: edition), entry)
        XCTAssertFalse(reopened.hasDownload(entry))
        let bytes = try await files.storedBytes()
        XCTAssertEqual(bytes, 0)
        await reopened.removeEdition(edition)
        let reimported = AudiobookLibrary(directory: folder, files: files)
        XCTAssertNil(reimported.selected(for: edition))
        XCTAssertEqual(reimported.entries(for: edition), [entry])
        XCTAssertEqual(reimported.pending(for: edition), pending)
        await service.respondToReceipt(Data("{}".utf8))
        do {
            try await reimported.recover(edition: edition, api: api)
            XCTFail("A malformed response cleared the receipt")
        } catch AudiobookServiceError.invalidResponse {}
        XCTAssertEqual(reimported.pending(for: edition), pending)
        let active = status("recovered", completed: 1)
        await service.respondToReceipt(try JSONEncoder().encode(["status": active]))
        try await reimported.recover(edition: edition, api: api)
        let final = AudiobookLibrary(directory: folder, files: files)
        XCTAssertNil(final.pending(for: edition))
        XCTAssertEqual(final.entries(for: edition), [.init(status: active, offset: 1), entry])
        let calls = await service.calls
        let receipt = await service.receiptRequest
        XCTAssertEqual(calls, ["audio", "start", "receipt", "receipt"])
        XCTAssertEqual(receipt, ["request": pending.request, "token": pending.token])
        for url in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
            XCTAssertFalse(try String(decoding: Data(contentsOf: url), as: UTF8.self).contains("Private text"))
        }
    }
}
