import Foundation

enum PremiumArchiveError: Error {
    case unavailable, storage
}

/// A pending file is the exact request body. Replaying it never needs an EPUB, a provider key or a narration request.
actor PremiumArchive {
    private let service: any PremiumArchiveTransport
    private let root: URL
    private var draining: Task<Void, Never>?

    init(service: any PremiumArchiveTransport, root: URL) {
        self.service = service
        self.root = root
    }

    struct Creation: Sendable {
        fileprivate let archive: PremiumArchive
        fileprivate let owner: String
        fileprivate let id = UUID().uuidString.lowercased()
        fileprivate let quote: PremiumChapterQuote
        fileprivate let work: String
        fileprivate let indices: [Int]

        func enqueue(chunk: PremiumChapterQuote.Chunk, audio: Data, duration: Double, starts: [Double]) async throws {
            try await archive.enqueue(self, chunk: chunk, audio: audio, duration: duration, starts: starts)
        }
    }

    private func directory(_ owner: String) throws -> URL {
        let scope = AudiobookSelection.digest("\(service.origin.absoluteString)\n\(owner)")
        var directory = root.appending(path: scope, directoryHint: .isDirectory)
        guard directory.resolvingSymlinksInPath().path == directory.path else { throw PremiumArchiveError.storage }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try directory.setResourceValues(values)
        return directory
    }

    func begin(quote: PremiumChapterQuote, edition: Edition) async throws -> Creation {
        try await begin(quote: quote, edition: edition, indices: quote.missingIndices)
    }

    private func begin(quote: PremiumChapterQuote, edition: Edition, indices: [Int]) async throws -> Creation {
        struct Status: Decodable { let enabled: Bool; let owner: String }
        do {
            let owner = try service.accountID()
            guard !indices.isEmpty, edition.id == quote.editionID,
                  edition.id.range(of: #"\A[0-9a-f]{64}\z"#, options: .regularExpression) != nil else {
                throw PremiumArchiveError.unavailable
            }
            let data = try await service.request("archiveStatus", body: Data("{}".utf8), owner: owner)
            let status = try JSONDecoder().decode(Status.self, from: data)
            guard status.enabled, status.owner == owner, try service.accountID() == owner else {
                throw PremiumArchiveError.unavailable
            }
            let folder = try directory(owner)
            guard FileManager.default.isWritableFile(atPath: folder.path) else { throw PremiumArchiveError.unavailable }
            return Creation(archive: self, owner: owner, quote: quote, work: AudiobookSelection.workID(edition), indices: indices)
        } catch {
            try Task.checkCancellation()
            throw PremiumArchiveError.unavailable
        }
    }

    private struct Header: Codable {
        struct Voice: Codable { let roleId: String; let voiceId: String }
        let consent, source, creation: String
        let index, count: Int
        let edition, work, language, title, model: String
        let first, scalarOffset: Int
        let hashes: [String]
        let starts: [Double]
        let duration: Double
        let voices: [Voice]
        let sha256: String
        let request: String?
    }

    private func enqueue(_ creation: Creation, chunk: PremiumChapterQuote.Chunk, audio: Data,
                         duration: Double, starts: [Double]) throws {
        let quote = creation.quote
        let selected = creation.indices
        guard let index = selected.firstIndex(where: { quote.chunks[$0] == chunk }),
              (1...8_000_000).contains(audio.count), starts.count == chunk.passageTexts.count else {
            throw PremiumArchiveError.storage
        }
        let language = quote.language.replacingOccurrences(of: "_", with: "-").lowercased()
        let valid = language.utf8.count <= 32 && language.range(of: #"\A[a-z]{2,8}(?:-[a-z0-9]{1,8})*\z"#, options: .regularExpression) != nil
        let title = String(decoding: quote.bookTitle.utf16.prefix(512), as: UTF16.self)
        let header = Header(consent: "private-archive-v1", source: "iphone", creation: creation.id,
                            index: index, count: selected.count, edition: quote.editionID, work: creation.work,
                            language: valid ? language : "und", title: title, model: quote.model.rawValue,
                            first: chunk.passages.lowerBound, scalarOffset: chunk.scalarOffset,
                            hashes: chunk.passageTexts.map(AudiobookSelection.digest), starts: starts, duration: duration,
                            voices: [.init(roleId: "narrator", voiceId: quote.voice)], sha256: AudiobookSelection.digest(audio),
                            request: quote.requestIDs[selected[index]])
        let json = try JSONEncoder().encode(header)
        guard json.count <= 256 * 1024 else { throw PremiumArchiveError.storage }
        var body = withUnsafeBytes(of: UInt32(json.count).littleEndian) { Data($0) }
        body.append(json)
        body.append(audio)

        let folder = try directory(creation.owner)
        let file = folder.appending(path: "\(creation.id).\(index).\(checksum(body, folder: folder))")
        try body.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        startRetry()
    }

    // Bind the entire envelope to the original service and owner, including across a restart.
    private func checksum(_ body: Data, folder: URL) -> String {
        AudiobookSelection.digest(folder.lastPathComponent + AudiobookSelection.digest(body))
    }

    private func pending(_ owner: String) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: directory(owner), includingPropertiesForKeys: nil,
                                                    options: .skipsHiddenFiles).sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    func pendingCount() throws -> Int {
        try pending(service.accountID()).count
    }

    func retry() async {
        guard FileManager.default.fileExists(atPath: root.path) else { return }
        startRetry()
        await draining?.value
    }

    private func startRetry() {
        guard draining == nil else { return }
        draining = Task { await drain() }
    }

    private func drain() async {
        defer { draining = nil }
        guard let owner = try? service.accountID() else { return }
        // New clips can arrive while awaiting a receipt. Visit each pending file once per pass.
        var attempted = Set<URL>()
        while let files = try? pending(owner) {
            let remaining = files.filter { !attempted.contains($0) }
            if remaining.isEmpty { break }
            for file in remaining {
                attempted.insert(file)
                do {
                    try await upload(file, owner: owner)
                    try FileManager.default.removeItem(at: file)
                } catch AudiobookServiceError.service("archive_deleted") {
                    // Another device deleted this creation. The service has tombstoned it.
                    try? FileManager.default.removeItem(at: file)
                } catch {
                    continue
                }
            }
        }
    }

    private func upload(_ file: URL, owner: String) async throws {
        struct Receipt: Decodable {
            let archived: Bool
            let sha256, creation: String
            let index: Int
        }
        let fields = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard fields.isRegularFile == true, fields.isSymbolicLink == false, let size = fields.fileSize,
              (5...8_262_148).contains(size), file.resolvingSymlinksInPath().path == file.path else {
            throw PremiumArchiveError.storage
        }
        let body = try Data(contentsOf: file)
        guard body.count == size else { throw PremiumArchiveError.storage }
        let end = 4 + Int(UInt32(littleEndian: body.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }))
        guard end < body.count, end <= 4 + 256 * 1024 else { throw PremiumArchiveError.storage }
        let header = try JSONDecoder().decode(Header.self, from: body[4..<end])
        let digest = checksum(body, folder: file.deletingLastPathComponent())
        guard file.lastPathComponent == "\(header.creation).\(header.index).\(digest)" else { throw PremiumArchiveError.storage }
        let response = try await service.request("archive", body: body, owner: owner)
        let receipt = try JSONDecoder().decode(Receipt.self, from: response)
        guard receipt.archived, receipt.sha256 == header.sha256, receipt.creation == header.creation,
              receipt.index == header.index else { throw AudiobookServiceError.invalidResponse }
    }

    private struct Match: Decodable {
        let request, creation, edition, model, voice, sha256: String
        let index, first, scalarOffset: Int
        let hashes: [String]
        let starts: [Double]
        let duration: Double
    }

    private func matches(_ requests: [String], owner: String) async throws -> [Match] {
        struct Results: Decodable { let clips: [Match] }
        let body = try JSONEncoder().encode(["requests": requests])
        let result = try await service.request("archiveMatch", body: body, owner: owner)
        return try JSONDecoder().decode(Results.self, from: result).clips
    }

    /// A separate approval covers previously saved personal clips for just this chapter.
    func backUpSaved(_ quote: PremiumChapterQuote, edition: Edition, files: [String: PremiumStoredClip]) async throws -> Int {
        let owner = try service.accountID()
        let ids = quote.requestIDs
        let cached = quote.chunks.indices.filter { quote.cachedRequestIDs.contains(ids[$0]) }
        guard !cached.isEmpty, quote.editionID == edition.id, cached.allSatisfy({ files[ids[$0]] != nil })
        else { throw PremiumArchiveError.unavailable }
        await retry()
        guard try pending(owner).isEmpty else { throw PremiumArchiveError.unavailable }
        let known = try await matches(cached.map { ids[$0] }, owner: owner)
        let selected = cached.filter { i in
            !known.contains { $0.request == ids[i] && $0.sha256 == files[ids[i]]?.clip.sha256 }
        }
        guard !selected.isEmpty else { return 0 }
        let creation = try await begin(quote: quote, edition: edition, indices: selected)
        guard creation.owner == owner else { throw PremiumArchiveError.unavailable }
        for index in selected {
            try Task.checkCancellation()
            let chunk = quote.chunks[index]
            guard let file = files[ids[index]], file.requestID == ids[index], file.editionID == edition.id,
                  let data = file.clip.verifiedBytes(for: chunk) else { throw PremiumArchiveError.storage }
            try enqueue(creation, chunk: chunk, audio: data, duration: file.clip.duration, starts: file.clip.timings.map(\.start))
        }
        return selected.count
    }

    /// Only an explicit reader action sends these request fingerprints. No text or provider key is needed.
    func restore(_ quote: PremiumChapterQuote) async throws -> [PremiumStoredClip] {
        struct Fetch: Encodable { let creation: String; let index: Int }
        let ids = quote.requestIDs
        let missing = quote.missingIndices
        guard !missing.isEmpty else { return [] }
        let owner = try service.accountID()
        let matches = try await matches(missing.map { ids[$0] }, owner: owner)
        var files: [PremiumStoredClip] = []
        var received = Set<String>()
        for match in matches {
            try Task.checkCancellation()
            guard let i = missing.first(where: { ids[$0] == match.request }), received.insert(match.request).inserted,
                  match.edition == quote.editionID, match.model == quote.model.rawValue, match.voice == quote.voice,
                  UUID(uuidString: match.creation) != nil, (0..<3000).contains(match.index) else {
                throw AudiobookServiceError.invalidResponse
            }
            let chunk = quote.chunks[i]
            guard match.first == chunk.passages.lowerBound, match.scalarOffset == chunk.scalarOffset,
                  match.hashes == chunk.passageTexts.map(AudiobookSelection.digest),
                  match.starts.count == chunk.passages.count else { throw AudiobookServiceError.invalidResponse }
            let fetch = try JSONEncoder().encode(Fetch(creation: match.creation, index: match.index))
            let audio = try await service.request("archiveAudio", body: fetch, owner: owner)
            let timings = zip(chunk.passages, match.starts).map { PremiumNarrationClip.Timing(passage: $0, start: $1) }
            guard audio.count <= 8_000_000, AudiobookSelection.digest(audio) == match.sha256,
                  let saved = PremiumStoredClip.SavedAudio(audio, duration: match.duration, timings: timings, chunk: chunk)
            else { throw AudiobookServiceError.invalidResponse }
            let directory = try await PremiumAudioWorkspace.shared.makeDirectory()
            do {
                files.append(try PremiumStoredClip.pin(saved, requestID: match.request, editionID: match.edition, directory: directory))
            } catch {
                try? FileManager.default.removeItem(at: directory)
                throw error
            }
        }
        try Task.checkCancellation()
        guard try service.accountID() == owner else { throw PremiumArchiveError.unavailable }
        return files
    }

    struct Item: Decodable, Identifiable, Sendable {
        let creation, source, title: String
        let model, voice: String?
        let first: Int?
        let count, saved: Int
        let updated: Double
        var id: String { creation }
    }

    struct Page: Sendable {
        let owner: String
        let items: [Item]
        let next: String?
    }

    func list(after page: Page? = nil) async throws -> Page {
        struct Response: Decodable { let items: [Item]; let next: String? }
        let owner = try page?.owner ?? service.accountID()
        let body = try JSONEncoder().encode(["cursor": page?.next])
        let response = try await service.request("archiveList", body: body, owner: owner)
        let result = try JSONDecoder().decode(Response.self, from: response)
        guard try service.accountID() == owner else { throw PremiumArchiveError.unavailable }
        return Page(owner: owner, items: result.items, next: result.next)
    }

    func delete(_ item: Item, owner: String) async throws {
        let body = try JSONEncoder().encode(["creation": item.creation])
        let response = try await service.request("archiveDelete", body: body, owner: owner)
        guard try JSONDecoder().decode([String: String].self, from: response).isEmpty else {
            throw AudiobookServiceError.invalidResponse
        }
        for file in try pending(owner) where file.lastPathComponent.hasPrefix(item.creation + ".") {
            try FileManager.default.removeItem(at: file)
        }
    }
}
