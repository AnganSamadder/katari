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
            let editionID: String?
            let bookTitle: String
            let chapter: Int
            let chapterTitle: String?
        }
        let identity: Identity?
    }

    private var change = 0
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
                change += 1
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
                continue
            }
        }
    }

    private struct SavedAlignment: Decodable {
        let duration: Double
        let bytes: Int
        let indices: [PremiumNarrationClip.Timing]
        let identity: Metadata.Identity?
    }

    func savedClips(for quote: PremiumChapterQuote, excluding sessionKeys: Set<String>,
                    workspace: PremiumAudioWorkspace = .shared) async throws -> [String: PremiumStoredClip] {
        let ledger = directory.deletingLastPathComponent().appending(path: "authorization.json")
        guard sessionKeys.count < quote.chunks.count, PremiumLocalBudget.permitsSavedPlayback(at: ledger),
              try hasDirectory() else { return [:] }
        let started = change
        var files: [String: PremiumStoredClip] = [:]
        for (key, chunk) in zip(quote.requestIDs, quote.chunks) where !sessionKeys.contains(key) {
            try Task.checkCancellation()
            let folder = directory.appending(path: key)
            guard let flags = try? folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                  flags.isDirectory == true, flags.isSymbolicLink != true,
                  let metadata = Self.bytes(at: folder.appending(path: "alignment.json"), limit: 1_000_000),
                  let saved = try? JSONDecoder().decode(SavedAlignment.self, from: metadata),
                  saved.identity?.editionID == nil || saved.identity?.editionID == quote.editionID,
                  (1...8_000_000).contains(saved.bytes),
                  let audio = Self.bytes(at: folder.appending(path: "audio"), limit: saved.bytes),
                  audio.count == saved.bytes else { continue }
            let temporary = try await workspace.makeDirectory()
            do {
                try Task.checkCancellation()
                files[key] = try PremiumStoredClip.restore(audio, duration: saved.duration, timings: saved.indices,
                                                           chunk: chunk, requestID: key, editionID: quote.editionID,
                                                           directory: temporary)
            } catch {
                try? FileManager.default.removeItem(at: temporary)
                if error is PremiumAudioError { continue }
                throw error
            }
        }
        guard started == change, PremiumLocalBudget.permitsSavedPlayback(at: ledger) else { return [:] }
        return files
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
        guard let data = bytes(at: folder.appending(path: "alignment.json"), limit: 1_000_000) else { return nil }
        return (try? JSONDecoder().decode(Metadata.self, from: data))?.identity
    }

    private static func bytes(at url: URL, limit: Int) -> Data? {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              values.isRegularFile == true, values.isSymbolicLink != true, let size = values.fileSize, size <= limit,
              let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: limit + 1), data.count == size else { return nil }
        return data
    }
}
