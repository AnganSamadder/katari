import Foundation

/// Saved clips from the on-device Premium-v1 Downloads directory.
actor PremiumDownloads {
    struct Clip: Identifiable, Equatable, Sendable {
        let id: String
        let book: String
        let chapter: String
        let date: Date
        let bytes: Int?
    }

    private struct Metadata: Decodable {
        struct Identity: Decodable {
            let bookTitle: String
            let chapter: Int
            let chapterTitle: String?
        }
        let identity: Identity?
    }

    let directory: URL
    init(directory: URL) { self.directory = directory }

    func clips() throws -> [Clip] {
        guard try hasDirectory() else { return [] }
        let urls = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil, options: [])
        return try urls.compactMap { try clip(at: $0) }.sorted { ($0.date, $0.id) > ($1.date, $1.id) }
    }

    /// A confirmation covers only the clips the reader saw. A refreshed or newly added clip is kept.
    func remove(_ selected: [Clip]) throws {
        guard try hasDirectory() else { return }
        for expected in selected {
            guard Self.isClipFolder(expected.id) else { throw CocoaError(.fileWriteInvalidFileName) }
            let url = directory.appending(path: expected.id)
            do {
                guard try clip(at: url) == expected else { throw CocoaError(.fileWriteFileExists) }
                try FileManager.default.removeItem(at: url)
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
                continue
            }
        }
    }

    private func hasDirectory() throws -> Bool {
        do {
            let values = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard values.isDirectory == true, values.isSymbolicLink != true,
                  directory.resolvingSymlinksInPath().path == directory.path else { throw CocoaError(.fileReadUnknown) }
            return true
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return false
        }
    }

    private static func isClipFolder(_ id: String) -> Bool {
        // The previous writer staged a download in .<UUID> before moving it to its request hash.
        if id.hasPrefix(".") {
            return id.utf8.count == 37 && UUID(uuidString: String(id.dropFirst())) != nil
        }
        return id.utf8.count == 64 && id.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private func clip(at folder: URL) throws -> Clip? {
        guard Self.isClipFolder(folder.lastPathComponent) else { return nil }
        let values = try folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey])
        guard values.isDirectory == true, values.isSymbolicLink != true, let date = values.contentModificationDate else { return nil }
        let identity = Self.identity(in: folder)
        let audio = try? folder.appending(path: "audio").resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        let bytes = audio?.isRegularFile == true && audio?.isSymbolicLink != true ? audio?.fileSize : nil
        let chapter = identity.map { item in
            if let title = item.chapterTitle, !title.isEmpty { return "Chapter \(item.chapter) · \(title)" }
            return "Chapter \(item.chapter)"
        }
        return Clip(id: folder.lastPathComponent, book: identity?.bookTitle ?? (folder.lastPathComponent.hasPrefix(".") ? "Incomplete download" : "Unknown book"),
                    chapter: chapter ?? "Unknown chapter", date: date, bytes: bytes)
    }

    private static func identity(in folder: URL) -> Metadata.Identity? {
        let url = folder.appending(path: "alignment.json")
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              values.isRegularFile == true, values.isSymbolicLink != true, let size = values.fileSize, size <= 1_000_000,
              let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 1_000_001), data.count <= 1_000_000 else { return nil }
        return (try? JSONDecoder().decode(Metadata.self, from: data))?.identity
    }
}
