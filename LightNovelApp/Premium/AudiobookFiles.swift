import CryptoKit
import Foundation

struct AudiobookPart: Codable, Sendable, Equatable {
    let id: String
    let sha256: String
    let frames: Int
    let first: Int
    let starts: [Int]
    var licensed: Bool? = nil

    func validate() throws {
        guard !id.isEmpty, sha256.utf8.count == 64,
              sha256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              first >= 0, first <= Int.max - starts.count,
              frames > 0, frames <= (10_000_000 - 44) / 2,
              starts.first == 0, starts.last.map({ $0 < frames }) == true,
              zip(starts, starts.dropFirst()).allSatisfy({ $0 < $1 }) else {
            throw PremiumAudioError.malformedResponse
        }
    }

    /// The service emits a canonical 44-byte PCM header with no ancillary chunks.
    fileprivate func matches(_ data: Data) -> Bool {
        guard data.count == 44 + frames * 2 else { return false }
        var header = Data("RIFF".utf8)
        func append<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { header.append(contentsOf: $0) }
        }
        append(UInt32(data.count - 8))
        header.append(contentsOf: "WAVEfmt ".utf8)
        append(UInt32(16)) // fmt size
        append(UInt16(1))  // PCM
        append(UInt16(1))  // mono
        append(UInt32(24_000))
        append(UInt32(48_000))
        append(UInt16(2))  // bytes per frame
        append(UInt16(16)) // bits per sample
        header.append(contentsOf: "data".utf8)
        append(UInt32(frames * 2))
        return data.starts(with: header) && SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() == sha256
    }
}

/// Only an explicit save retains audio. Playback owns independent temporary copies.
actor AudiobookFiles {
    static func storageRoot(service: String?, qa: Bool) -> URL {
        let base = URL.applicationSupportDirectory.resolvingSymlinksInPath().appending(path: "Audiobooks-v2", directoryHint: .isDirectory)
        let partition: String
        if qa {
            partition = "QA"
        } else if let service, let origin = AudiobookHTTP.serviceOrigin(service) {
            partition = SHA256.hash(data: Data(origin.absoluteString.utf8)).map { String(format: "%02x", $0) }.joined()
        } else {
            partition = "Unconfigured"
        }
        return base.appending(path: partition, directoryHint: .isDirectory)
    }

    static let root: URL = {
        #if READER_QA
        let directory = storageRoot(service: nil, qa: true)
        if CommandLine.arguments.contains("--qa-reset-library") { try? FileManager.default.removeItem(at: directory) }
        return directory
        #else
        return storageRoot(service: Bundle.main.object(forInfoDictionaryKey: "KatariAudiobookURL") as? String, qa: false)
        #endif
    }()

    static let shared = AudiobookFiles(directory: root.appending(path: "Downloads", directoryHint: .isDirectory))

    private let directory: URL
    private let byteLimit: Int
    private var revision = UUID()

    init(directory: URL, byteLimit: Int = 1_500_000_000) {
        self.directory = directory.deletingLastPathComponent().resolvingSymlinksInPath()
            .appending(path: directory.lastPathComponent, directoryHint: .isDirectory)
        self.byteLimit = max(0, byteLimit)
    }

    func chapter(edition: Edition, parts: [AudiobookPart], offset: Int, useDownloads: Bool = true,
                 fetch: @Sendable (String) async throws -> Data) async throws -> PremiumGeneratedChapter {
        try Task.checkCancellation()
        guard var next = parts.first?.first, offset >= 0 else { throw PremiumAudioError.malformedResponse }
        // Check the entire range before fetching anything. Each part's clock starts at zero.
        for part in parts {
            try part.validate()
            guard part.first == next else { throw PremiumAudioError.malformedResponse }
            next += part.starts.count
            guard next <= edition.passages.count - offset else { throw PremiumAudioError.malformedResponse }
        }

        let started = revision
        var files: [PremiumStoredClip] = []
        for part in parts {
            let data: Data
            if useDownloads, part.licensed != true, let saved = try fileData(part) {
                data = saved
            } else {
                data = try await fetch(part.id)
                try Task.checkCancellation()
                guard started == revision else { throw CancellationError() }
                guard part.matches(data) else { throw PremiumAudioError.malformedResponse }
            }
            let first = part.first + offset
            let range = first...(first + part.starts.count - 1)
            let chunk = PremiumChapterQuote.Chunk(passages: range, passageTexts: edition.passages[range].map(\.spokenText))
            let timings = zip(range, part.starts).map { PremiumNarrationClip.Timing(passage: $0, start: Double($1) / 24_000) }
            guard let audio = PremiumStoredClip.SavedAudio(data, duration: Double(part.frames) / 24_000,
                                                           timings: timings, chunk: chunk) else {
                throw PremiumAudioError.malformedResponse
            }
            let temporary = try await PremiumAudioWorkspace.shared.makeDirectory()
            do {
                try Task.checkCancellation()
                guard started == revision else { throw CancellationError() }
                files.append(try PremiumStoredClip.pin(audio, requestID: part.id, editionID: edition.id, directory: temporary))
            } catch {
                try? FileManager.default.removeItem(at: temporary)
                throw error
            }
        }
        try Task.checkCancellation()
        return PremiumGeneratedChapter(editionID: edition.id, files: files)
    }

    func contains(_ part: AudiobookPart) -> Bool {
        (try? fileData(part)) != nil
    }

    func fileData(_ part: AudiobookPart) throws -> Data? {
        try Task.checkCancellation()
        try part.validate()
        guard part.licensed != true else { return nil }
        let url = directory.appending(path: part.sha256)
        let size = 44 + part.frames * 2
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true, values.fileSize == size,
              url.resolvingSymlinksInPath().path == url.path,
              let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: size + 1), part.matches(data) else { return nil }
        return data
    }

    func save(_ part: AudiobookPart, data: Data) throws {
        try Task.checkCancellation()
        try part.validate()
        guard part.licensed != true else { throw AudiobookServiceError.service("access_denied") }
        guard part.matches(data) else { throw PremiumAudioError.malformedResponse }
        try checkDirectory()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var root = directory
        var attributes = URLResourceValues()
        attributes.isExcludedFromBackup = true
        try root.setResourceValues(attributes)
        guard try storedBytes(excluding: [part.sha256]) <= byteLimit - data.count else {
            throw CocoaError(.fileWriteOutOfSpace)
        }
        try Task.checkCancellation()
        try data.write(to: directory.appending(path: part.sha256), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    func remove(_ parts: [AudiobookPart]) throws {
        guard !parts.isEmpty else { return }
        try checkDirectory()
        for part in parts { try part.validate() }
        revision = UUID()
        for part in parts {
            do { try FileManager.default.removeItem(at: directory.appending(path: part.sha256)) }
            catch CocoaError.fileNoSuchFile {}
        }
    }

    func removeAll() throws {
        revision = UUID()
        try checkDirectory()
        do { try FileManager.default.removeItem(at: directory) }
        catch CocoaError.fileNoSuchFile {}
    }

    func storedBytes() throws -> Int {
        try checkDirectory()
        return try storedBytes(excluding: [])
    }

    /// Count each target once, including replacements for corrupt files already on disk.
    func checkCapacity(for parts: [AudiobookPart]) throws {
        try checkDirectory()
        var remaining = byteLimit
        var digests = Set<String>()
        for part in parts {
            try Task.checkCancellation()
            try part.validate()
            guard part.licensed != true else { throw AudiobookServiceError.service("access_denied") }
            if digests.insert(part.sha256).inserted { remaining -= 44 + part.frames * 2 }
        }
        guard remaining >= 0, try storedBytes(excluding: digests) <= remaining else {
            throw CocoaError(.fileWriteOutOfSpace)
        }
    }

    private func storedBytes(excluding digests: Set<String>) throws -> Int {
        let urls: [URL]
        do {
            urls = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey])
        } catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile {
            return 0
        }
        var total = 0
        for url in urls where !digests.contains(url.lastPathComponent) {
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            if values.isRegularFile == true { total += values.fileSize ?? 0 }
        }
        return total
    }

    private func checkDirectory() throws {
        guard directory.resolvingSymlinksInPath().path == directory.path else { throw CocoaError(.fileReadUnknown) }
    }
}
