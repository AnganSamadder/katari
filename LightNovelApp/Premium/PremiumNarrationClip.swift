import AVFoundation
import CryptoKit
import Foundation

enum PremiumAudioError: Error {
    case malformedResponse
}

struct PremiumNarrationClip: Sendable {
    struct Timing: Equatable, Codable, Sendable {
        enum CodingKeys: String, CodingKey { case passage = "index", start }
        let passage: Int
        let start: Double
    }

    let url: URL
    let duration: Double
    let timings: [Timing]
    let byteCount: Int
    private let digest: SHA256.Digest
    var sha256: String { digest.map { String(format: "%02x", $0) }.joined() }
    fileprivate let backupFailed: Bool

    @concurrent func canReplay(for chunk: PremiumChapterQuote.Chunk) async -> Bool {
        verifiedBytes(for: chunk) != nil
    }

    func verifiedBytes(for chunk: PremiumChapterQuote.Chunk) -> Data? {
        guard timings.map(\.passage) == Array(chunk.passages),
              let file = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? file.close() }
        guard let bytes = try? file.read(upToCount: byteCount + 1), bytes.count == byteCount,
              SHA256.hash(data: bytes) == digest, let player = try? AVAudioPlayer(data: bytes),
              abs(player.duration - duration) < 0.05, player.prepareToPlay() else { return nil }
        return bytes
    }

    private struct Alignment: Decodable {
        let characters: [String]
        let character_start_times_seconds: [Double]
        let character_end_times_seconds: [Double]

        func timings(for chunk: PremiumChapterQuote.Chunk, duration: Double) -> [Timing]? {
            let starts = character_start_times_seconds, ends = character_end_times_seconds
            guard characters.count == starts.count, characters.count == ends.count,
                  characters.count <= chunk.characters, !characters.contains(""),
                  characters.joined().utf8.elementsEqual(chunk.text.utf8) else { return nil }

            var timestamps: [Int: Double] = [:]
            var offset = 0, previousStart = 0.0, previousEnd = 0.0
            for i in characters.indices {
                let start = starts[i], end = ends[i]
                guard start.isFinite, end.isFinite, start >= previousStart, end >= max(start, previousEnd),
                      start < duration, end <= duration + 0.05 else { return nil }
                timestamps[offset] = start
                offset += characters[i].utf8.count
                previousStart = start
                previousEnd = end
            }
            var timings: [Timing] = []
            var boundary = 0
            for (passage, text) in zip(chunk.passages, chunk.passageTexts) {
                guard let start = timestamps[boundary], timings.last.map({ $0.start < start }) ?? true else { return nil }
                timings.append(Timing(passage: passage, start: start))
                boundary += text.utf8.count + 1
            }
            return timings
        }
    }

    private struct Response: Decodable {
        let audio: Data
        let alignment: Alignment?
        let normalized: Alignment?

        enum CodingKeys: String, CodingKey { case audio_base64, alignment, normalized_alignment }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            audio = try values.decode(Data.self, forKey: .audio_base64)
            alignment = try? values.decode(Alignment.self, forKey: .alignment)
            normalized = try? values.decode(Alignment.self, forKey: .normalized_alignment)
        }
    }

    static let maximumResponseBytes = 12_000_000

    @concurrent static func prepare(_ data: Data, for chunk: PremiumChapterQuote.Chunk, in directory: URL,
                                    creation: PremiumArchive.Creation? = nil) async throws -> Self {
        if creation == nil { try Task.checkCancellation() }
        guard data.count <= maximumResponseBytes, let result = try? JSONDecoder().decode(Response.self, from: data),
              !result.audio.isEmpty, result.audio.count <= 8_000_000,
              let player = try? AVAudioPlayer(data: result.audio), player.duration.isFinite,
              player.duration > 0, player.prepareToPlay() else { throw PremiumAudioError.malformedResponse }
        let duration = player.duration
        let timings: [Timing]
        if let verified = result.alignment?.timings(for: chunk, duration: duration)
            ?? result.normalized?.timings(for: chunk, duration: duration) {
            timings = verified
        } else if chunk.passages.count == 1 {
            timings = [Timing(passage: chunk.passages.lowerBound, start: 0)]
        } else {
            throw PremiumAudioError.malformedResponse
        }
        // Once a paid response has arrived, finish its durable handoff even if the reader stops the chapter.
        var backupFailed = false
        if let creation {
            do {
                try await creation.enqueue(chunk: chunk, audio: result.audio, duration: duration, starts: timings.map(\.start))
            } catch {
                // Preserve the playable copy and any approved download before stopping further spend.
                backupFailed = true
            }
        } else {
            try Task.checkCancellation()
        }
        return try store(result.audio, duration: duration, timings: timings, directory: directory, backupFailed: backupFailed)
    }

    fileprivate static func store(_ bytes: Data, duration: Double, timings: [Timing], directory: URL, backupFailed: Bool = false) throws -> Self {
        let url = directory.appending(path: UUID().uuidString)
        try bytes.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        return Self(url: url, duration: duration, timings: timings, byteCount: bytes.count, digest: SHA256.hash(data: bytes),
                    backupFailed: backupFailed)
    }
}

/// The app owns one workspace per process. Clear previous session audio at launch.
actor PremiumAudioWorkspace {
    static let shared = PremiumAudioWorkspace(temporaryRoot: FileManager.default.temporaryDirectory)
    private let root: URL
    private var prepared = false

    init(temporaryRoot: URL) {
        root = temporaryRoot.appending(path: "KatariGeneratedChapters-v1", directoryHint: .isDirectory)
    }

    func prepareSession() throws {
        guard !prepared else { return }
        do { try FileManager.default.removeItem(at: root) }
        catch CocoaError.fileNoSuchFile {}
        prepared = true
    }

    func makeDirectory() throws -> URL {
        try prepareSession()
        let manager = FileManager.default
        let directory = root.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }
}

/// The session cache and any active chapter share ownership of this immutable file.
final class PremiumStoredClip: Sendable {
    let requestID: String
    let editionID: String
    let clip: PremiumNarrationClip

    private init(requestID: String, editionID: String, clip: PremiumNarrationClip) {
        self.requestID = requestID
        self.editionID = editionID
        self.clip = clip
    }

    deinit { try? FileManager.default.removeItem(at: clip.url.deletingLastPathComponent()) }

    struct SavedAudio: Sendable {
        let bytes: Data
        let duration: Double
        let timings: [PremiumNarrationClip.Timing]

        init?(_ bytes: Data, duration: Double, timings: [PremiumNarrationClip.Timing], chunk: PremiumChapterQuote.Chunk) {
            guard duration.isFinite, duration > 0, timings.map(\.passage) == Array(chunk.passages),
                  timings.allSatisfy({ $0.start.isFinite && $0.start >= 0 && $0.start < duration }),
                  zip(timings, timings.dropFirst()).allSatisfy({ $0.start < $1.start }),
                  let player = try? AVAudioPlayer(data: bytes), player.duration.isFinite,
                  abs(player.duration - duration) < 0.05, let last = timings.last, last.start < player.duration,
                  player.prepareToPlay() else { return nil }
            self.bytes = bytes
            self.duration = player.duration
            self.timings = timings
        }
    }

    /// Own a temporary copy so deleting a download cannot interrupt an already selected chapter.
    static func pin(_ saved: SavedAudio, requestID: String, editionID: String, directory: URL) throws -> PremiumStoredClip {
        let clip = try PremiumNarrationClip.store(saved.bytes, duration: saved.duration, timings: saved.timings, directory: directory)
        return PremiumStoredClip(requestID: requestID, editionID: editionID, clip: clip)
    }

    @concurrent static func prepare(_ bytes: Data, for chunk: PremiumChapterQuote.Chunk, quote: PremiumChapterQuote,
                                    workspace: PremiumAudioWorkspace, creation: PremiumArchive.Creation? = nil) async throws -> PremiumStoredClip {
        let directory = try await workspace.makeDirectory()
        do {
            let clip = try await PremiumNarrationClip.prepare(bytes, for: chunk, in: directory, creation: creation)
            let id = chunk.requestID(editionID: quote.editionID, language: quote.language, voice: quote.voice, model: quote.model)
            return PremiumStoredClip(requestID: id, editionID: quote.editionID, clip: clip)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }
}

final class PremiumGeneratedChapter: Sendable {
    let editionID: String
    let clips: [PremiumNarrationClip]
    private let files: [PremiumStoredClip]

    init(editionID: String, files: [PremiumStoredClip]) {
        self.editionID = editionID
        self.files = files
        clips = files.map(\.clip)
    }

    @concurrent static func generate(
        approved: PremiumChapterQuote, edition: Edition, ledger: URL,
        workspace: PremiumAudioWorkspace = .shared, cache: PremiumSessionAudio? = nil,
        saving: PremiumDownloads.GenerationSave? = nil,
        creation: PremiumArchive.Creation? = nil,
        checkAuthorization: @MainActor @Sendable () throws -> Void,
        startRequest: @MainActor @Sendable (PremiumChapterQuote.Chunk) throws -> Task<Data, Error>
    ) async throws -> PremiumGeneratedChapter {
        try Task.checkCancellation()
        let pinned = try await cache?.verifiedClips(for: approved, promote: true) ?? [:]
        guard pinned.mapValues({ $0.clip.byteCount }) == approved.cachedBytesByRequest else { throw PremiumReservationError.stale }
        let checkStorage: (@Sendable () async throws -> Void)?
        let didPrepare: (@Sendable (PremiumChapterQuote.Chunk, PremiumStoredClip) async throws -> Void)?
        if let saving {
            guard let cache else { throw PremiumReservationError.storage }
            let store = try await cache.storage(for: saving, quote: approved, ledger: ledger)
            checkStorage = { try await store.checkPermission(for: saving) }
            didPrepare = { chunk, file in try await store.save(file, chunk: chunk, approval: saving) }
        } else {
            checkStorage = nil
            didPrepare = nil
        }
        let files = try await PremiumRequestReservations.shared.submit(approved: approved, edition: edition, ledger: ledger,
                                                                       pinned: pinned, checkAuthorization: checkAuthorization,
                                                                       checkStorage: checkStorage, didPrepare: { chunk, file in
            try await didPrepare?(chunk, file)
            if file.clip.backupFailed && pinned[file.requestID] == nil { throw PremiumArchiveError.storage }
        }) { chunk in
            let request = try startRequest(chunk)
            return Task {
                try await withTaskCancellationHandler {
                    let bytes: Data
                    do { bytes = try await request.value }
                    catch {
                        if request.isCancelled { throw CancellationError() }
                        throw error
                    }
                    guard creation != nil || !request.isCancelled else { throw CancellationError() }
                    let file = try await PremiumStoredClip.prepare(bytes, for: chunk, quote: approved, workspace: workspace,
                                                                 creation: creation)
                    cache?.remember(file)
                    return file
                } onCancel: {
                    request.cancel()
                }
            }
        }
        try Task.checkCancellation()
        return PremiumGeneratedChapter(editionID: edition.id, files: files)
    }
}
