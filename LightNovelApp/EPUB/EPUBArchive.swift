import CryptoKit
import Foundation
import ReadiumZIPFoundation

enum EPUBImportError: LocalizedError {
    case malformed, unsupported, encrypted, oversized, empty
    var errorDescription: String? {
        switch self {
        case .malformed: return "This EPUB is damaged or incomplete."
        case .unsupported: return "This book uses an unsupported layout or format. Choose a reflowable EPUB."
        case .encrypted: return "This EPUB is encrypted. Choose a DRM-free copy."
        case .oversized: return "This EPUB exceeds the supported import limits."
        case .empty: return "This EPUB has no readable text in its reading order."
        }
    }
}

struct EPUBArchive {
    static let fileLimit = 256 * 1024 * 1024
    let archive: Archive
    let entries: [String: Entry]

    /// ZIPFoundation reads its whole central directory before returning entries.
    /// Check the classic ZIP directory bounds before asking it to allocate or iterate.
    init(url: URL) async throws {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        guard data.count <= Self.fileLimit else { throw EPUBImportError.oversized }
        func unsigned(_ offset: Int, _ count: Int) -> Int {
            (0..<count).reduce(0) { $0 | (Int(data[offset + $1]) << (8 * $1)) }
        }
        guard data.count >= 22, let end = data.range(of: Data([0x50, 0x4b, 5, 6]), options: .backwards,
                in: max(0, data.count - 65557)..<data.count)?.lowerBound,
              end + 22 <= data.count, end + 22 + unsigned(end + 20, 2) == data.count,
              unsigned(end + 4, 4) == 0, unsigned(end + 8, 2) == unsigned(end + 10, 2),
              end < 20 || unsigned(end - 20, 4) != 0x07064b50 else { throw EPUBImportError.malformed }
        let count = unsigned(end + 10, 2)
        guard (1...4096).contains(count) else { throw EPUBImportError.oversized }
        let directoryStart = unsigned(end + 16, 4)
        var cursor = directoryStart
        guard cursor + unsigned(end + 12, 4) == end else { throw EPUBImportError.malformed }
        for _ in 0..<count {
            guard cursor + 46 <= end, unsigned(cursor, 4) == 0x02014b50 else { throw EPUBImportError.malformed }
            guard unsigned(cursor + 8, 2) & 1 == 0 else { throw EPUBImportError.encrypted }
            let local = unsigned(cursor + 42, 4)
            guard local + 30 <= directoryStart, unsigned(local, 4) == 0x04034b50,
                  unsigned(cursor + 34, 2) == 0, unsigned(cursor + 28, 2) <= 1024,
                  unsigned(cursor + 24, 4) <= 48 * 1024 * 1024 else { throw EPUBImportError.malformed }
            let dataStart = local + 30 + unsigned(local + 26, 2) + unsigned(local + 28, 2)
            let compressed = unsigned(cursor + 20, 4)
            guard dataStart + compressed <= directoryStart,
                  unsigned(local + 8, 2) == unsigned(cursor + 10, 2),
                  unsigned(local + 8, 2) != 0 || compressed == unsigned(cursor + 24, 4)
            else { throw EPUBImportError.malformed }
            cursor += 46 + unsigned(cursor + 28, 2) + unsigned(cursor + 30, 2) + unsigned(cursor + 32, 2)
        }
        guard cursor == end else { throw EPUBImportError.malformed }

        archive = try await Archive(url: url, accessMode: .read)
        let members = try await archive.entries()
        guard members.count == count else { throw EPUBImportError.malformed }
        var files: [String: Entry] = [:]
        var size: UInt64 = 0
        for entry in members {
            let path = entry.path
            guard !path.hasPrefix("/"), !path.contains("\\"), !path.contains(":"),
                  !path.split(separator: "/").contains(where: { $0 == ".." || $0 == "." }),
                  !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
                  entry.type != .symlink else { throw EPUBImportError.malformed }
            guard entry.type == .file else { continue }
            guard entry.uncompressedSize <= 48 * 1024 * 1024 else { throw EPUBImportError.oversized }
            size += entry.uncompressedSize
            guard size <= 768 * 1024 * 1024 else { throw EPUBImportError.oversized }
            guard files.updateValue(entry, forKey: path) == nil else { throw EPUBImportError.malformed }
        }
        entries = files
    }

    func read(_ path: String, limit: Int = 4 * 1024 * 1024) async throws -> Data {
        guard let entry = entries[path] else { throw EPUBImportError.malformed }
        guard entry.uncompressedSize <= limit else { throw EPUBImportError.oversized }
        let buffer = EntryBuffer(limit: Int(entry.uncompressedSize))
        let checksum = try await archive.extract(entry) { chunk in
            try Task.checkCancellation()
            try await buffer.append(chunk)
        }
        let data = await buffer.data
        guard checksum == entry.checksum, data.count == entry.uncompressedSize else { throw EPUBImportError.malformed }
        return data
    }

    static func copySource(_ source: URL, to original: URL) throws -> String {
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        var coordinationError: NSError?
        var result: Result<String, Error>?
        NSFileCoordinator().coordinate(readingItemAt: source, options: [], error: &coordinationError) { local in
            result = Result {
                let reader = try FileHandle(forReadingFrom: local)
                defer { try? reader.close() }
                try Data().write(to: original, options: .withoutOverwriting)
                let writer = try FileHandle(forWritingTo: original)
                defer { try? writer.close() }
                var size = 0
                var sha = SHA256()
                while let chunk = try reader.read(upToCount: 256 * 1024), !chunk.isEmpty {
                    try Task.checkCancellation()
                    size += chunk.count
                    guard size <= fileLimit else { throw EPUBImportError.oversized }
                    try writer.write(contentsOf: chunk)
                    sha.update(data: chunk)
                }
                return sha.finalize().map { String(format: "%02x", $0) }.joined()
            }
        }
        if let coordinationError { throw coordinationError }
        guard let result else { throw EPUBImportError.malformed }
        return try result.get()
    }
}

private actor EntryBuffer {
    let limit: Int
    var data = Data()
    init(limit: Int) { self.limit = limit }
    func append(_ chunk: Data) throws {
        guard chunk.count <= limit - data.count else { throw EPUBImportError.oversized }
        data.append(chunk)
    }
}

extension Archive {
    func writeEPUBMember(_ path: String, _ data: Data, compress: Bool = true) async throws {
        try await addEntry(with: path, type: .file, uncompressedSize: Int64(data.count),
                           compressionMethod: compress ? .deflate : .none) { offset, length in
            try Task.checkCancellation()
            return data.subdata(in: Int(offset)..<(Int(offset) + length))
        }
    }
}

/// Resolves a publication URL exactly once, confined to archive member names. Never a filesystem URL.
func resolveEPUBPath(_ reference: String, from document: String) -> String? {
    guard let components = URLComponents(string: reference), components.scheme == nil, components.host == nil,
          components.query == nil, !reference.hasPrefix("/"), !reference.contains("\\"),
          let path = components.percentEncodedPath.removingPercentEncoding, !path.contains("\\"),
          !path.hasPrefix("/"), !path.contains(":"), !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    else { return nil }
    if path.isEmpty { return document }
    var stack = document.split(separator: "/").dropLast().map(String.init)
    for part in path.split(separator: "/") {
        if part == "." { continue }
        if part == ".." {
            guard !stack.isEmpty else { return nil }
            stack.removeLast()
        } else { stack.append(String(part)) }
    }
    return stack.joined(separator: "/")
}
