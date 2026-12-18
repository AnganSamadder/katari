import CryptoKit
import Darwin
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
        struct Identity: Codable {
            let editionID: String?
            let bookTitle: String
            let chapter: Int
            let chapterTitle: String?
        }
        let identity: Identity?
    }

    private var permissionRevision = UUID()
    private var change = 0
    let directory: URL
    private let limit: Int
    private var changingPermission = false

    init(directory: URL, byteLimit: Int = 96_000_000) {
        self.directory = directory
        self.limit = byteLimit
    }

    private var ledger: URL { directory.deletingLastPathComponent().appending(path: "authorization.json") }
    var retentionAllowed: Bool { PremiumLocalBudget.permitsSavedPlayback(at: ledger) }

    func setRetention(_ allowed: Bool) async throws {
        guard !changingPermission else { throw PremiumReservationError.busy }
        guard ledger.resolvingSymlinksInPath().standardizedFileURL.path == ledger.standardizedFileURL.path else {
            throw PremiumReservationError.storage
        }
        changingPermission = true
        defer { changingPermission = false }
        if allowed && purgeRequested { try purgeConfirmedDownloads() }
        try await PremiumRequestReservations.shared.setRetention(allowed, at: ledger)
        permissionRevision = UUID()
        change += 1
        if !allowed { try purgeConfirmedDownloads() }
    }

    private var stage: URL { directory.deletingLastPathComponent().appending(path: "OfflineSave-v1") }
    private var purgeRequested: Bool { PremiumLocalBudget.needsDownloadPurge(at: ledger) }

    private func discardStaging() throws {
        guard stage.deletingLastPathComponent().resolvingSymlinksInPath().path == stage.deletingLastPathComponent().path else {
            throw PremiumReservationError.storage
        }
        do { try FileManager.default.removeItem(at: stage) }
        catch CocoaError.fileNoSuchFile {}
    }

    private func purgeConfirmedDownloads() throws {
        try discardStaging()
        try remove(listedClips())
    }

    func recoverInterruptedChanges() throws {
        // After interruption the live directory is always a complete snapshot.
        // Discard the unpublished or replaced copy, and finish a confirmed opt-out.
        try discardStaging()
        if purgeRequested { try remove(listedClips()) }
    }

    func clips() throws -> [Clip] {
        try recoverInterruptedChanges()
        return try listedClips()
    }

    private func listedClips() throws -> [Clip] {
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
                permissionRevision = UUID()
                change += 1
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
                continue
            }
        }
    }

    private struct SavedAlignment: Codable {
        let duration: Double
        let bytes: Int
        let indices: [PremiumNarrationClip.Timing]
        let identity: Metadata.Identity?
        let sha256: Data?

        func matches(_ audio: Data) -> Bool {
            guard audio.count == bytes else { return false }
            // Older downloads still undergo duration, alignment and decoder validation.
            guard let sha256 else { return true }
            return Data(SHA256.hash(data: audio)) == sha256
        }
    }

    private var permitsPlayback: Bool {
        !changingPermission && (try? hasDirectory()) == true && retentionAllowed
    }

    private func savedAudio(key: String, chunk: PremiumChapterQuote.Chunk, editionID: String) -> (audio: PremiumStoredClip.SavedAudio, unnamedMetadata: Data?)? {
        let folder = directory.appending(path: key)
        guard let flags = try? folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
              flags.isDirectory == true, flags.isSymbolicLink != true,
              let metadata = Self.bytes(at: folder.appending(path: "alignment.json"), limit: 1_000_000),
              let saved = try? JSONDecoder().decode(SavedAlignment.self, from: metadata),
              saved.identity?.editionID == nil || saved.identity?.editionID == editionID,
              (1...8_000_000).contains(saved.bytes),
              let audio = Self.bytes(at: folder.appending(path: "audio"), limit: saved.bytes),
              saved.matches(audio),
              let verified = PremiumStoredClip.SavedAudio(audio, duration: saved.duration, timings: saved.indices, chunk: chunk) else { return nil }
        return (verified, saved.identity == nil ? metadata : nil)
    }

    func savedRequestIDs() -> Set<String> {
        guard permitsPlayback,
              let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else { return [] }
        return Set(names.filter { $0.utf8.count == 64 })
    }

    func verifiedSizes(for quote: PremiumChapterQuote, excluding sessionKeys: Set<String>) throws -> [String: Int] {
        guard sessionKeys.count < quote.chunks.count, permitsPlayback else { return [:] }
        var sizes: [String: Int] = [:]
        for (key, chunk) in zip(quote.requestIDs, quote.chunks) where !sessionKeys.contains(key) {
            try Task.checkCancellation()
            sizes[key] = savedAudio(key: key, chunk: chunk, editionID: quote.editionID)?.audio.bytes.count
        }
        return sizes
    }

    /// Only playable downloads selected for a preview or a chapter replay gain eviction priority.
    func recordPlayback(for quote: PremiumChapterQuote, requests: Set<String>, pinned: Pinned?) throws {
        guard permitsPlayback else { return }
        let now = Date()
        for (key, chunk) in zip(quote.requestIDs, quote.chunks) where requests.contains(key) {
            try Task.checkCancellation()
            let folder = directory.appending(path: key)
            guard folder.resolvingSymlinksInPath().path == folder.path else { continue }
            // Pinning already validated the saved audio. Session-only hits and intervening
            // changes to the download store need a fresh check of the durable counterpart.
            if pinned?.revision != change || pinned?.files[key] == nil {
                guard savedAudio(key: key, chunk: chunk, editionID: quote.editionID) != nil else { continue }
            }
            try? FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: folder.path)
        }
    }

    struct Pinned: Sendable {
        let files: [String: PremiumStoredClip]
        fileprivate let revision: Int
    }

    func pinnedClips(for quote: PremiumChapterQuote, excluding sessionKeys: Set<String>, firstOnly: Bool,
                     workspace: PremiumAudioWorkspace = .shared) async throws -> Pinned {
        guard sessionKeys.count < quote.chunks.count, permitsPlayback else { return Pinned(files: [:], revision: change) }
        let started = change
        var files: [String: PremiumStoredClip] = [:]
        for (key, chunk) in zip(quote.requestIDs, quote.chunks) {
            try Task.checkCancellation()
            if sessionKeys.contains(key) {
                if firstOnly { break }
                continue
            }
            guard let saved = savedAudio(key: key, chunk: chunk, editionID: quote.editionID) else { continue }
            let temporary = try await workspace.makeDirectory()
            do {
                try Task.checkCancellation()
                // The workspace hop can let a deletion or a storage preference change finish.
                guard started == change, permitsPlayback else {
                    try? FileManager.default.removeItem(at: temporary)
                    return Pinned(files: [:], revision: change)
                }
                files[key] = try PremiumStoredClip.pin(saved.audio, requestID: key, editionID: quote.editionID, directory: temporary)
                if !firstOnly, let metadata = saved.unnamedMetadata {
                    identify(metadata, audio: saved.audio.bytes, in: directory.appending(path: key), for: quote)
                }
            } catch {
                try? FileManager.default.removeItem(at: temporary)
                throw error
            }
            if firstOnly { break }
        }
        guard started == change, permitsPlayback else { return Pinned(files: [:], revision: change) }
        return Pinned(files: files, revision: started)
    }

    /// Preserve older alignment fields. A label is optional, including on a read-only volume.
    private func identify(_ metadata: Data, audio: Data, in folder: URL, for quote: PremiumChapterQuote) {
        let url = folder.appending(path: "alignment.json")
        // Only label the same durable clip we verified before awaiting the temporary workspace.
        guard folder.resolvingSymlinksInPath().path == folder.path,
              Self.bytes(at: url, limit: 1_000_000) == metadata,
              Self.bytes(at: folder.appending(path: "audio"), limit: audio.count) == audio,
              var fields = try? JSONSerialization.jsonObject(with: metadata) as? [String: Any] else { return }
        var identity: [String: Any] = ["editionID": quote.editionID, "bookTitle": quote.bookTitle, "chapter": quote.chapter]
        identity["chapterTitle"] = quote.title
        fields["identity"] = identity
        guard let updated = try? JSONSerialization.data(withJSONObject: fields), updated.count <= 1_000_000 else { return }
        try? updated.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    struct ChapterSave: Equatable, Sendable {
        let quote: PremiumChapterQuote
        fileprivate let revision: Int
        fileprivate let keys: [String]
    }

    func storageApproval(for quote: PremiumChapterQuote, sessionKeys: Set<String>) throws -> ChapterSave? {
        guard !changingPermission, retentionAllowed, quote.missingIndices.isEmpty, !sessionKeys.isEmpty else { return nil }
        let saved = try verifiedSizes(for: quote, excluding: [])
        let missing = quote.requestIDs.filter { saved[$0] == nil }
        guard !missing.isEmpty, Set(missing).isSubset(of: sessionKeys),
              saved.allSatisfy({ quote.cachedBytesByRequest[$0.key] == $0.value }) else { return nil }
        return ChapterSave(quote: quote, revision: change, keys: missing)
    }

    struct GenerationSave: Sendable {
        let quote: PremiumChapterQuote
        fileprivate let revision: UUID
    }

    func generationSave(for quote: PremiumChapterQuote) -> GenerationSave? {
        guard !changingPermission, retentionAllowed, !quote.missingIndices.isEmpty, !quote.hasRecordedAttempt else { return nil }
        return GenerationSave(quote: quote, revision: permissionRevision)
    }

    func validate(_ approval: GenerationSave, for quote: PremiumChapterQuote, ledgerURL: URL) throws {
        try checkPermission(for: approval)
        guard ledgerURL.standardizedFileURL == ledger.standardizedFileURL,
              approval.quote == quote, approval.quote.requestIDs == quote.requestIDs else { throw PremiumReservationError.stale }
        // Reject known storage conflicts before any of this chapter's text is submitted.
        let manager = FileManager.default
        let occupied: Set<String>
        do {
            try prepareDirectory()
            try recoverInterruptedChanges()
            occupied = Set(try manager.contentsOfDirectory(atPath: directory.path))
        } catch {
            throw PremiumReservationError.storage
        }
        guard quote.cachedByteCount <= limit, manager.isWritableFile(atPath: directory.path),
              manager.isWritableFile(atPath: directory.deletingLastPathComponent().path) else { throw PremiumReservationError.storage }
        for (key, chunk) in zip(quote.requestIDs, quote.chunks) where occupied.contains(key) {
            guard let bytes = savedAudio(key: key, chunk: chunk, editionID: quote.editionID)?.audio.bytes.count else {
                throw PremiumReservationError.storage
            }
            guard quote.cachedBytesByRequest[key] == bytes else { throw PremiumReservationError.stale }
        }
    }

    func checkPermission(for approval: GenerationSave) throws {
        guard !changingPermission, retentionAllowed, approval.revision == permissionRevision else { throw PremiumReservationError.stale }
    }

    func save(_ file: PremiumStoredClip, chunk: PremiumChapterQuote.Chunk, approval: GenerationSave) throws {
        try Task.checkCancellation()
        let quote = approval.quote
        try checkPermission(for: approval)
        guard quote.chunks.contains(chunk), file.editionID == quote.editionID,
              file.requestID == chunk.requestID(editionID: quote.editionID, language: quote.language, voice: quote.voice, model: quote.model)
        else { throw PremiumReservationError.stale }
        if savedAudio(key: file.requestID, chunk: chunk, editionID: quote.editionID) != nil { return }
        try publish(for: quote, sizes: [file.requestID: file.clip.byteCount], files: [file.requestID: file])
    }

    func save(_ approval: ChapterSave, files: [String: PremiumStoredClip]) throws {
        let quote = approval.quote
        guard try storageApproval(for: quote, sessionKeys: Set(files.keys)) == approval else { throw PremiumReservationError.stale }
        let keys = Set(approval.keys)
        try publish(for: quote, sizes: quote.cachedBytesByRequest.filter { keys.contains($0.key) }, files: files)
    }

    private func prepareDirectory() throws {
        guard directory.resolvingSymlinksInPath().path == directory.path else { throw PremiumReservationError.storage }
        let manager = FileManager.default
        if try !hasDirectory() { try manager.createDirectory(at: directory, withIntermediateDirectories: true) }
        var excluded = directory
        var attributes = URLResourceValues()
        attributes.isExcludedFromBackup = true
        try excluded.setResourceValues(attributes)
    }

    private func publish(for quote: PremiumChapterQuote, sizes: [String: Int], files: [String: PremiumStoredClip]) throws {
        try prepareDirectory()
        let manager = FileManager.default
        let existing = try clips()
        let identity = Metadata.Identity(editionID: quote.editionID, bookTitle: quote.bookTitle,
                                         chapter: quote.chapter, chapterTitle: quote.title)
        let protected = Set(quote.requestIDs)
        var removed: Set<String> = []
        let evictable = existing.reversed().filter { !protected.contains($0.id) }
        var total = sizes.values.reduce(0, +) + existing.reduce(0) { $0 + ($1.bytes ?? 0) }
        for clip in evictable where total > limit {
            removed.insert(clip.id)
            total -= clip.bytes ?? 0
        }

        guard total <= limit else { throw PremiumReservationError.storage }

        try manager.createDirectory(at: stage, withIntermediateDirectories: false)
        defer { try? discardStaging() }
        var stagingRoot = stage
        var attributes = URLResourceValues()
        attributes.isExcludedFromBackup = true
        try stagingRoot.setResourceValues(attributes)
        // Build the next directory beside the current one. Any read, copy or write failure
        // leaves the live chapter and older downloads intact.
        let contents = try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        for entry in contents {
            try Task.checkCancellation()
            let id = entry.lastPathComponent
            guard sizes[id] == nil else { throw PremiumReservationError.storage }
            if !removed.contains(id) { try manager.copyItem(at: entry, to: stage.appending(path: id)) }
        }
        for (key, chunk) in zip(quote.requestIDs, quote.chunks) where sizes[key] != nil {
            try Task.checkCancellation()
            guard let file = files[key], file.requestID == key, file.editionID == quote.editionID,
                  let bytes = file.clip.verifiedBytes(for: chunk), sizes[key] == bytes.count,
                  (1...8_000_000).contains(bytes.count) else { throw PremiumReservationError.stale }
            let metadata = SavedAlignment(duration: file.clip.duration, bytes: bytes.count, indices: file.clip.timings,
                                          identity: identity, sha256: Data(SHA256.hash(data: bytes)))
            let encoded = try JSONEncoder().encode(metadata)
            guard encoded.count <= 1_000_000 else { throw PremiumReservationError.storage }
            let folder = stage.appending(path: key)
            try manager.createDirectory(at: folder, withIntermediateDirectories: false)
            let protection: Data.WritingOptions = [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
            try bytes.write(to: folder.appending(path: "audio"), options: protection)
            try encoded.write(to: folder.appending(path: "alignment.json"), options: protection)
        }
        try Task.checkCancellation()
        guard retentionAllowed, renamex_np(stage.path, directory.path, UInt32(RENAME_SWAP)) == 0 else {
            throw PremiumReservationError.storage
        }
        change += 1
    }

    private func hasDirectory() throws -> Bool {
        do {
            // The store outlives a particular folder, including a repaired root or a directory swap.
            var current = directory
            current.removeAllCachedResourceValues()
            let values = try current.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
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
