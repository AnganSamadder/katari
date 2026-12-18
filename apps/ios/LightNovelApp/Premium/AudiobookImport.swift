import CryptoKit
import Foundation

enum AudiobookImportError: LocalizedError {
    case invalid, mismatch, storage

    var errorDescription: String? {
        switch self {
        case .invalid: "Choose a complete .katariaudio recording from Katari on your Mac."
        case .mismatch: "This recording doesn’t match the book. Open the same EPUB you used on your Mac."
        case .storage: "There isn’t enough room for this recording. Remove offline audio or record a shorter selection."
        }
    }
}

/// Only the portable timeline crosses the file boundary. Account IDs, grants and
/// job state never come from a recording.
struct AudiobookImport: Decodable {
    private struct Part: Decodable {
        let sha256: String
        let frames: Int
        let first: Int
        let starts: [Int]
    }

    private let editionID: String
    private let offset: Int
    private let model: String
    private let passageHashes: [String]
    private let parts: [Part]
    private let cast: [AudiobookStatus.Role]?

    static let prefix = "mac:"
    private static let magic = Data("KatariAudio1\n".utf8)
    private static let headerLimit = 4 * 1024 * 1024

    @concurrent static func stage(_ source: URL, edition: Edition, directory: URL, byteLimit: Int) async throws -> AudiobookLibrary.Entry {
        try Task.checkCancellation()
        guard source.isFileURL, source.pathExtension.lowercased() == "katariaudio" else { throw AudiobookImportError.invalid }
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        var coordinationError: NSError?
        var result: Result<AudiobookLibrary.Entry, Error>?
        NSFileCoordinator().coordinate(readingItemAt: source, options: [], error: &coordinationError) { local in
            result = Result {
                try read(local, edition: edition, directory: directory, byteLimit: byteLimit)
            }
        }
        try Task.checkCancellation()
        if let coordinationError { throw coordinationError }
        guard let result else { throw AudiobookImportError.invalid }
        return try result.get()
    }

    private static func read(_ url: URL, edition: Edition, directory: URL, byteLimit: Int) throws -> AudiobookLibrary.Entry {
        let info = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard info.isRegularFile == true, info.isSymbolicLink == false, let size = info.fileSize else {
            throw AudiobookImportError.invalid
        }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        func readBytes(_ count: Int) throws -> Data {
            try Task.checkCancellation()
            guard let bytes = try file.read(upToCount: count), bytes.count == count else { throw AudiobookImportError.invalid }
            return bytes
        }

        guard try readBytes(magic.count) == magic else { throw AudiobookImportError.invalid }
        let length = try readBytes(4).withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self))) }
        guard (1...headerLimit).contains(length) else { throw AudiobookImportError.invalid }
        let header = try readBytes(length)
        guard !header.contains(0), String(data: header, encoding: .utf8) != nil,
              let manifest = try? JSONDecoder().decode(Self.self, from: header) else { throw AudiobookImportError.invalid }
        let entry = try manifest.entry(id: prefix + digest(header), edition: edition)
        let bytes = entry.status.parts.reduce(0) { $0 + 44 + $1.frames * 2 }
        guard bytes == size - magic.count - 4 - length else { throw AudiobookImportError.invalid }
        guard bytes <= byteLimit else { throw AudiobookImportError.storage }

        for part in entry.status.parts {
            try autoreleasepool {
                let data = try readBytes(44 + part.frames * 2)
                guard part.matches(data) else { throw AudiobookImportError.invalid }
                try data.write(to: directory.appending(path: part.storageKey), options: .completeFileProtectionUntilFirstUserAuthentication)
            }
        }
        guard try file.read(upToCount: 1)?.isEmpty != false else { throw AudiobookImportError.invalid }
        return entry
    }

    private func entry(id: String, edition: Edition) throws -> AudiobookLibrary.Entry {
        let count = passageHashes.count
        guard editionID == edition.id, offset >= 0, count <= edition.passages.count - offset else {
            throw AudiobookImportError.mismatch
        }
        try Task.checkCancellation()
        let selection: AudiobookSelection
        do {
            selection = try AudiobookSelection(edition: edition, range: offset..<(offset + count), model: model)
        } catch is CancellationError { throw CancellationError() }
        catch { throw AudiobookImportError.invalid }
        guard selection.passages.map(\.hash) == passageHashes else { throw AudiobookImportError.mismatch }
        guard parts.count <= count else { throw AudiobookImportError.invalid }
        let timeline = try parts.map { part in
            try Task.checkCancellation()
            guard part.first >= 0, part.starts.count <= count - part.first else { throw AudiobookImportError.invalid }
            let hashes = passageHashes[part.first..<(part.first + part.starts.count)]
            return AudiobookPart(id: Self.partID(first: part.first, hashes: hashes), sha256: part.sha256,
                                 frames: part.frames, first: part.first, starts: part.starts)
        }
        let status = AudiobookStatus(id: id, state: "ready", total: count, completed: count, credits: 0, used: 0,
                                     shared: false, narrator: nil, parts: timeline, error: nil, recommended: false, cast: cast)
        do { try status.validate() }
        catch { throw AudiobookImportError.invalid }
        return AudiobookLibrary.Entry(status: status, offset: offset)
    }

    // A new rendition can change the speech for the same EPUB. Keep a compact
    // fingerprint of each part's ordered, fixed-width hashes for playback.
    static func partID(first: Int, hashes: some Sequence<String>) -> String {
        "\(prefix)\(first):" + digest(Data(hashes.joined(separator: "").utf8))
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
