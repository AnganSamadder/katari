#if READER_QA
import Foundation
import Testing
@testable import LightNovelApp

actor ArchiveFixture: PremiumArchiveTransport {
    enum Mode { case disabled, wrongOwner, offline, badReceipt, deleted, accepted, wrongEdition, corrupted }
    let origin: URL
    let account: String
    var mode: Mode
    private(set) var uploads = [Data]()
    private(set) var deletions = [String]()

    init(_ mode: Mode, origin: String = "https://service.invalid", account: String = String(repeating: "a", count: 64)) {
        self.mode = mode
        self.origin = URL(string: origin)!
        self.account = account
    }

    nonisolated func accountID() -> String { account }

    func setMode(_ mode: Mode) { self.mode = mode }

    static func split(_ body: Data) throws -> (header: [String: Any], audio: Data) {
        let count = Int(body[0]) + 256 * Int(body[1]) + 65_536 * Int(body[2]) + 16_777_216 * Int(body[3])
        let metadata = try JSONSerialization.jsonObject(with: body[4..<(4 + count)])
        return (try #require(metadata as? [String: Any]), Data(body.dropFirst(4 + count)))
    }

    func request(_ route: String, body: Data, owner: String?) async throws -> Data {
        guard owner == account else { throw AudiobookServiceError.service("wrong_account") }
        switch route {
        case "archiveStatus":
            #expect(body == Data("{}".utf8))
            return try JSONSerialization.data(withJSONObject: ["enabled": mode != .disabled,
                                                               "owner": mode == .wrongOwner ? "other" : account])
        case "archive":
            uploads.append(body)
            if mode == .offline { throw AudiobookServiceError.unavailable }
            if mode == .deleted { throw AudiobookServiceError.service("archive_deleted") }
            let header = try Self.split(body).header
            var receipt = header.filter { ["creation", "index", "sha256"].contains($0.key) }
            receipt["archived"] = true
            if mode == .badReceipt { receipt["sha256"] = String(repeating: "0", count: 64) }
            return try JSONSerialization.data(withJSONObject: receipt)
        case "archiveHistory":
            let keys = try uploads.compactMap { try Self.split($0).header["request"] as? String }
            return try JSONEncoder().encode(["requests": keys])
        case "archiveMatch":
            let wanted = try JSONDecoder().decode([String: [String]].self, from: body)
            var results = [[String: Any]]()
            var keys = Set(wanted["requests"] ?? [])
            for upload in uploads {
                var meta = try Self.split(upload).header
                guard let key = meta["request"] as? String, keys.remove(key) != nil else { continue }
                meta["voice"] = (meta["voices"] as? [[String: String]])?.first?["voiceId"]
                if mode == .wrongEdition { meta["edition"] = String(repeating: "c", count: 64) }
                results.append(meta)
            }
            return try JSONSerialization.data(withJSONObject: ["clips": results])
        case "archiveAudio":
            let query = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
            let matches = try uploads.map(Self.split).filter {
                $0.header["creation"] as? String == query["creation"] as? String &&
                $0.header["index"] as? Int == query["index"] as? Int
            }
            let original = try #require(matches.first)
            return mode == .corrupted ? original.audio + Data([1]) : original.audio
        case "archiveList":
            let cursor = try JSONSerialization.jsonObject(with: body) as? [String: Any]
            #expect(cursor?["cursor"] is NSNull)
            let first = try #require(uploads.first)
            let header = try Self.split(first).header
            var item = header.filter { ["creation", "source", "title", "count"].contains($0.key) }
            item["saved"] = 1
            item["updated"] = 1_800_000_000_000
            return try JSONSerialization.data(withJSONObject: ["items": [item], "next": NSNull()])
        case "archiveDelete":
            if mode == .offline { throw AudiobookServiceError.unavailable }
            let request = try JSONDecoder().decode([String: String].self, from: body)
            deletions.append(try #require(request["creation"]))
            return Data("{}".utf8)
        default:
            Issue.record("Unexpected route \(route)")
            throw AudiobookServiceError.invalidResponse
        }
    }
}

struct PremiumArchiveTests {
    private let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
    private let audio = Data([0xff, 0xfb, 0x90, 0x64, 0, 12, 0, 80])

    private func book() -> Edition {
        let id = String(repeating: "b", count: 64)
        let lines = [String(repeating: "x", count: 1_200) + "Secret line", "Next line"]
        let passages = lines.map { text in
            Passage(anchor: BookAnchor(editionID: id, href: "path.xhtml", spineIndex: 0, selector: "p",
                                       offset: 0, length: 1, quote: text), spokenText: text)
        }
        return Edition(id: id, title: "Test book", author: "Unaired author", language: "en_US",
                       chapters: [], passages: passages, artwork: [])
    }

    @Test func retriesExactEnvelopeBoundToOriginalAccountAndOriginAfterRestart() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let service = ArchiveFixture(.offline)
        let archive = PremiumArchive(service: service, root: root)
        let edition = book()
        let first = try await PremiumChapterQuote.estimate(edition: edition, position: 0, voice: "VoiceA", model: .flash)
        let quote = try await PremiumChapterQuote.estimate(edition: edition, position: 0, voice: "VoiceA", model: .flash,
                                                          cachedBytesByRequest: [first.requestIDs[0]: 10])
        let creation = try await archive.begin(quote: quote, edition: edition)
        try await creation.enqueue(chunk: quote.chunks[1], audio: audio, duration: 2, starts: [0, 1.2])
        await archive.retry()
        #expect(try await archive.queue().pendingCount == 1)
        let original = try #require(await service.uploads.first)
        let envelope = try ArchiveFixture.split(original)
        #expect(envelope.audio == audio)
        let header = envelope.header
        #expect(Set(header.keys) == ["consent", "source", "creation", "index", "count", "edition", "work", "language",
                                     "title", "model", "first", "scalarOffset", "hashes", "starts", "duration", "voices", "sha256", "request"])
        #expect(header["request"] as? String == quote.requestIDs[1])
        #expect(header["consent"] as? String == "private-archive-v1")
        #expect(header["source"] as? String == "iphone")
        #expect(header["index"] as? Int == 0)
        #expect(header["count"] as? Int == 1)
        #expect(header["first"] as? Int == 0)
        #expect(header["scalarOffset"] as? Int == 1_200)
        #expect(header["language"] as? String == "en-us")
        #expect(header["model"] as? String == "eleven_flash_v2_5")
        #expect(header["voices"] as? [[String: String]] == [["roleId": "narrator", "voiceId": "VoiceA"]])
        #expect(header["work"] as? String == AudiobookSelection.workID(edition))
        #expect(header["hashes"] as? [String] == ["Secret line", "Next line"].map(AudiobookSelection.digest))
        #expect(header["starts"] as? [Double] == [0, 1.2])
        #expect(header["sha256"] as? String == AudiobookSelection.digest(audio))
        for privateValue in ["Secret line", "Next line", "Unaired author", "path.xhtml", service.account] {
            #expect(original.range(of: Data(privateValue.utf8)) == nil)
        }

        for foreign in [ArchiveFixture(.accepted, origin: "https://other.invalid"),
                        ArchiveFixture(.accepted, account: String(repeating: "c", count: 64))] {
            let other = PremiumArchive(service: foreign, root: root)
            await other.retry()
            #expect(try await other.queue().pendingCount == 0)
            #expect(await foreign.uploads.isEmpty)
        }
        let reopened = PremiumArchive(service: service, root: root)
        await service.setMode(.badReceipt)
        await reopened.retry()
        #expect(try await reopened.queue().pendingCount == 1)
        await service.setMode(.accepted)
        await reopened.retry()
        #expect(try await reopened.queue().pendingCount == 0)
        #expect(await service.uploads.allSatisfy { $0 == original })
    }

    @MainActor @Test(arguments: [false, true])
    func aFreshPhoneRecoversTheExactHistoricalExcerptWithoutChangingItsSpendingHistory(sharedPrefix: Bool) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let service = ArchiveFixture(.accepted)
        let archive = PremiumArchive(service: service, root: root.appending(path: "Outbox"))
        var edition = book()
        edition.passages[0].spokenText = "One."
        edition.passages[1].spokenText = "Two."
        if sharedPrefix {
            var first = edition.passages[0]
            first.spokenText = String(repeating: "x", count: 1200)
            edition.passages.insert(first, at: 0)
        }
        let last = edition.passages.count - 1
        let excerpt = PremiumChapterQuote.Chunk(passages: last...last, passageTexts: ["Two."])
        let id = excerpt.requestID(editionID: edition.id, language: edition.language, voice: "A", model: .flash)
        let historic = try await PremiumChapterQuote.estimate(edition: edition, position: 0, voice: "A", model: .flash,
                                                              history: .init(attempts: [id], excerptAttempts: [id]))
        #expect(historic.chunks.count == last + 1)
        let creation = try await archive.begin(quote: historic, edition: edition)
        for chunk in historic.chunks {
            try await creation.enqueue(chunk: chunk, audio: NarrationFixtureAudio.wave(), duration: 1, starts: [0])
        }
        await archive.retry()
        let downloads = PremiumDownloads(directory: root.appending(path: "Downloads"))
        try await downloads.setRetention(true)
        let ledger = root.appending(path: "authorization.json")
        let before = try Data(contentsOf: ledger)
        let session = PremiumSessionAudio(downloads: downloads)
        let current = try await session.estimate(edition: edition, position: 0, voice: "A", model: .flash, history: .init())
        #expect(current.chunks.count == last)
        let result = try await archive.restoreChapter(current, edition: edition)
        #expect(result.requested == last + 1)
        #expect(result.clips.count == last + 1)
        for clip in result.clips { session.remember(clip) }
        let restored = try await session.estimate(edition: edition, position: 0, voice: "A", model: .flash, history: .init())
        #expect(restored.requestIDs == historic.requestIDs)
        #expect(restored.microdollars == 0)
        let approval = try #require(try await session.storageApproval(for: restored))
        try await session.save(approval)
        let reopened = PremiumSessionAudio(downloads: downloads)
        let saved = try await reopened.estimate(edition: edition, position: 0, voice: "A", model: .flash, history: .init())
        #expect(saved.missingIndices.isEmpty)
        #expect(try Data(contentsOf: ledger) == before)
        edition.passages[last].spokenText = "Different."
        let changed = try await reopened.estimate(edition: edition, position: 0, voice: "A", model: .flash, history: .init())
        #expect(changed.microdollars > 0)
        #expect(try await archive.restoreChapter(changed, edition: edition).clips.isEmpty)
    }

    @Test func offlineCancellationSurvivesRestartWithoutUploadingThePendingAudio() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let service = ArchiveFixture(.offline)
        let archive = PremiumArchive(service: service, root: root)
        let edition = book()
        let quote = try await PremiumChapterQuote.estimate(edition: edition, position: 0, voice: "A", model: .flash)
        let creation = try await archive.begin(quote: quote, edition: edition)
        try await creation.enqueue(chunk: quote.chunks[0], audio: audio, duration: 2, starts: [0])
        await archive.retry()
        let queue = try await archive.queue()
        let item = try #require(queue.items.first)
        #expect(item.title == "Test book")
        #expect(item.count == 1)
        let attempts = await service.uploads.count
        await #expect(throws: PremiumArchiveError.deletionPending) {
            try await archive.delete(item.id, owner: queue.owner)
        }
        #expect(try await archive.queue().pendingCount == 0)
        let reopened = PremiumArchive(service: service, root: root)
        #expect(try await reopened.queue().deletions == 1)
        await service.setMode(.accepted)
        await reopened.retry()
        #expect(try await reopened.queue().deletions == 0)
        #expect(await service.uploads.count == attempts)
        #expect(await service.deletions == [item.id])
    }

    @Test func confirmedDeletionAndRemoteTombstonesStopPendingRetries() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let service = ArchiveFixture(.badReceipt)
        let archive = PremiumArchive(service: service, root: root)
        let edition = book()
        let quote = try await PremiumChapterQuote.estimate(edition: edition, position: 0, voice: "VoiceA", model: .flash)
        let creation = try await archive.begin(quote: quote, edition: edition)
        try await creation.enqueue(chunk: quote.chunks[0], audio: audio, duration: 2, starts: [0])
        await archive.retry()
        let page = try await archive.list()
        let item = try #require(page.items.first)
        #expect(item.title == "Test book")
        #expect(item.saved == 1)
        #expect(item.count == 2)
        try await archive.delete(item.creation, owner: page.owner)
        #expect(await service.deletions == [item.creation])
        #expect(try await archive.queue().pendingCount == 0)
        await service.setMode(.deleted)
        try await creation.enqueue(chunk: quote.chunks[1], audio: audio, duration: 2, starts: [0, 1])
        await archive.retry()
        #expect(try await archive.queue().pendingCount == 0)
        let count = await service.uploads.count
        await archive.retry()
        #expect(await service.uploads.count == count)
    }
}
#endif
