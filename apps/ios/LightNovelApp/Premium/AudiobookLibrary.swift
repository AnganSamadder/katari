import CryptoKit
import Foundation
import Observation

@MainActor @Observable
final class AudiobookLibrary {
    static let shared: AudiobookLibrary = {
        let root = AudiobookFiles.root
        adoptLocalImports(at: root)
        return AudiobookLibrary(directory: root.appending(path: "Library", directoryHint: .isDirectory), files: .shared)
    }()

    // A build without a service can only import from Mac. On first configuration
    // keep its verified local library together. Never merge two service accounts.
    static func adoptLocalImports(at root: URL) {
        let manager = FileManager.default
        let local = root.deletingLastPathComponent().appending(path: "Unconfigured", directoryHint: .isDirectory)
        guard root.lastPathComponent.range(of: #"\A[0-9a-f]{64}\z"#, options: .regularExpression) != nil,
              !manager.fileExists(atPath: root.path), manager.fileExists(atPath: local.path),
              local.resolvingSymlinksInPath().path == local.path else { return }
        let library = AudiobookLibrary(directory: local.appending(path: "Library"),
                                       files: AudiobookFiles(directory: local.appending(path: "Downloads")))
        let ids = library.index.ids
        guard library.readable, !ids.isEmpty, library.index.pending.isEmpty,
              library.index.downloads.isSubset(of: ids), Set(library.index.selected.values).isSubset(of: ids),
              ids.allSatisfy({ $0.hasPrefix(AudiobookImport.prefix) && (try? library.status($0)) != nil }) else { return }
        try? manager.moveItem(at: local, to: root)
    }

    struct Entry: Codable, Sendable, Equatable, Identifiable {
        let status: AudiobookStatus
        let offset: Int
        var id: String { status.id }
        var isImported: Bool { id.hasPrefix(AudiobookImport.prefix) }
    }

    struct Pending: Codable, Sendable, Equatable {
        let request: String
        let token: String
        let offset: Int
        let total: Int
        let credits: Int
    }

    // Only references and receipts belong in the small atomic index. Each job's potentially
    // large timeline is published separately before the index can reference it.
    private struct Reference: Codable, Equatable {
        let id: String
        let offset: Int
    }

    private struct Index: Codable {
        var jobs: [String: [Reference]] = [:]
        var selected: [String: String] = [:]
        var pending: [String: Pending] = [:]
        var downloads: Set<String> = []

        var ids: Set<String> { Set(jobs.values.flatMap { $0.map(\.id) }) }
    }

    private enum Storage {
        case defaults(UserDefaults)
        case disk(URL)

        func read(_ name: String) throws -> Data? {
            switch self {
            case .defaults(let defaults): return defaults.data(forKey: name)
            case .disk(let directory):
                do { return try Data(contentsOf: directory.appending(path: name)) }
                catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile { return nil }
            }
        }

        func write(_ data: Data?, to name: String) throws {
            switch self {
            case .defaults(let defaults): defaults.set(data, forKey: name)
            case .disk(var directory):
                let file = directory.appending(path: name)
                guard let data else {
                    do { try FileManager.default.removeItem(at: file) }
                    catch CocoaError.fileNoSuchFile {}
                    return
                }
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                var attributes = URLResourceValues()
                attributes.isExcludedFromBackup = true
                try directory.setResourceValues(attributes)
                try data.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            }
        }
    }

    private static let key = "AudiobookLibrary-v2.json"
    private let storage: Storage
    private let files: AudiobookFiles
    private let readable: Bool
    private var index: Index
    @ObservationIgnored private var cached: [String: AudiobookStatus] = [:]
    @ObservationIgnored private var downloading: [String: Task<Void, Error>] = [:]
    @ObservationIgnored private var submitting = Set<String>()
    @ObservationIgnored private var importing = false
    @ObservationIgnored private var removing = false
    @ObservationIgnored private var waiting: [CheckedContinuation<Void, Never>] = []
    @ObservationIgnored private var revision = UUID()
    @ObservationIgnored private var importRevision = UUID()

    convenience init(defaults: UserDefaults, files: AudiobookFiles = .shared) {
        self.init(storage: .defaults(defaults), files: files)
    }

    convenience init(directory: URL, files: AudiobookFiles) {
        self.init(storage: .disk(directory), files: files)
    }

    private init(storage: Storage, files: AudiobookFiles) {
        self.storage = storage
        self.files = files
        do {
            let data = try storage.read(Self.key)
            index = try data.map { try JSONDecoder().decode(Index.self, from: $0) } ?? Index()
            readable = true
        } catch {
            // Never overwrite unreadable reservation receipts or start another paid request.
            index = Index()
            readable = false
        }
    }

    private func commit(_ next: Index) throws {
        guard readable else { throw CocoaError(.fileReadCorruptFile) }
        try storage.write(JSONEncoder().encode(next), to: Self.key)
        index = next
    }

    private func filename(_ id: String) -> String {
        SHA256.hash(data: Data(id.utf8)).map { String(format: "%02x", $0) }.joined() + ".json"
    }

    private func status(_ id: String) throws -> AudiobookStatus {
        if let value = cached[id] { return value }
        guard let data = try storage.read(filename(id)) else { throw CocoaError(.fileReadNoSuchFile) }
        let value = try JSONDecoder().decode(AudiobookStatus.self, from: data)
        try value.validate()
        let local = id.hasPrefix(AudiobookImport.prefix)
        guard value.id == id, value.parts.allSatisfy({ $0.isImported == local }),
              !local || (value.state == "ready" && !value.shared) else { throw AudiobookServiceError.invalidResponse }
        cached[id] = value
        return value
    }

    func entries(for edition: Edition) -> [Entry] {
        (index.jobs[edition.id] ?? []).compactMap { entry($0, in: edition) }
    }

    func recordings(for edition: Edition) -> [Recording] {
        Recording.group(entries(for: edition))
    }

    private func recording(_ id: String, in edition: Edition) -> Recording? {
        if id.hasPrefix(AudiobookImport.prefix) {
            return recordings(for: edition).first { $0.contains(id) }
        }
        guard let ref = index.jobs[edition.id]?.first(where: { $0.id == id }) else { return nil }
        return entry(ref, in: edition).map(Recording.init)
    }

    private func entry(_ ref: Reference, in edition: Edition) -> Entry? {
        guard ref.offset >= 0, let job = try? status(ref.id),
              job.total <= edition.passages.count - ref.offset else { return nil }
        return Entry(status: job, offset: ref.offset)
    }

    func pending(for edition: Edition) -> Pending? { index.pending[edition.id] }

    func submit(_ selection: AudiobookSelection, quote: AudiobookQuote, edition: Edition, api: AudiobookAPI) async throws {
        guard !removing, pending(for: edition) == nil else { throw AudiobookServiceError.service("busy") }
        let pending = Pending(request: UUID().uuidString, token: quote.token, offset: selection.range.lowerBound,
                              total: quote.total, credits: quote.credits)
        var next = index
        next.pending[edition.id] = pending
        try commit(next)
        submitting.insert(pending.request)
        defer { submitting.remove(pending.request) }
        let result: AudiobookStatus
        do {
            result = try await api.start(selection, quote: quote, request: pending.request)
        } catch AudiobookServiceError.service(let code) where
            ["invalid_input", "stale", "disabled", "too_large", "insufficient_credits", "busy", "rate_limited", "no_speech"].contains(code) {
            if self.pending(for: edition) == pending {
                var rejected = index
                rejected.pending[edition.id] = nil
                try commit(rejected)
            }
            throw AudiobookServiceError.service(code)
        }
        try accept(result, pending: pending, edition: edition)
    }

    // A lost response may conceal a successful reservation. A receipt check never resubmits text.
    func recover(edition: Edition, api: AudiobookAPI) async throws {
        guard let pending = pending(for: edition), !submitting.contains(pending.request) else { return }
        let status = try await api.receipt(request: pending.request, token: pending.token)
        try Task.checkCancellation()
        try accept(status, pending: pending, edition: edition)
    }

    private func accept(_ status: AudiobookStatus?, pending: Pending, edition: Edition) throws {
        guard self.pending(for: edition) == pending, !removing else { throw CancellationError() }
        if let status {
            guard status.total == pending.total, status.credits <= pending.credits else { throw AudiobookServiceError.invalidResponse }
            try record(status, offset: pending.offset, edition: edition)
        }
        var next = index
        next.pending[edition.id] = nil
        try commit(next)
    }

    func importRecording(_ source: URL, edition: Edition, preserving passage: () -> Int? = { nil }) async throws {
        try Task.checkCancellation()
        guard readable else { throw CocoaError(.fileReadCorruptFile) }
        guard !removing, !importing else { throw CocoaError(.fileWriteUnknown) }
        importing = true
        defer { importing = false }
        let started = revision
        let result: (entry: Entry, added: [AudiobookPart])
        do { result = try await files.importRecording(source, edition: edition) }
        catch CocoaError.fileWriteOutOfSpace { throw AudiobookImportError.storage }
        let entry = result.entry
        let existed = index.ids.contains(entry.id)
        do {
            try Task.checkCancellation()
            guard !removing, revision == started else { throw CancellationError() }
            // Pin the file under the playhead in the same commit. A partial
            // overlap can split a group and leave its first file in another row.
            var next = index
            if let position = passage(), let playing = selectedRecording(for: edition)?.segment(at: position),
               playing.isImported {
                next.selected[edition.id] = playing.id
            }
            next.jobs[edition.id]?.removeAll { $0.id == entry.id }
            next.jobs[edition.id, default: []].insert(Reference(id: entry.id, offset: entry.offset), at: 0)
            next.downloads.insert(entry.id)
            try storage.write(JSONEncoder().encode(entry.status), to: filename(entry.id))
            try commit(next)
            cached[entry.id] = entry.status
            // Discard prefetched excerpts without interrupting a running read
            // or an unrelated managed download.
            importRevision = UUID()
        } catch {
            if !existed { try? storage.write(nil, to: filename(entry.id)) }
            try? await files.remove(result.added)
            throw error
        }
    }

    func record(_ status: AudiobookStatus, offset: Int, edition: Edition) throws {
        guard !removing else { throw AudiobookServiceError.service("busy") }
        guard readable else { throw CocoaError(.fileReadCorruptFile) }
        try status.validate()
        guard offset >= 0, status.total <= edition.passages.count - offset,
              !status.id.hasPrefix(AudiobookImport.prefix), !status.parts.contains(where: \.isImported)
        else { throw AudiobookServiceError.invalidResponse }
        var jobs = index.jobs[edition.id] ?? []
        let ref = Reference(id: status.id, offset: offset)
        if index.ids.contains(status.id) {
            let prior = try self.status(status.id)
            // A delayed poll must never discard a verified prefix or change download rights.
            guard prior.shared == status.shared, prior.total == status.total else { throw AudiobookServiceError.invalidResponse }
            guard prior.completed <= status.completed,
                  !["ready", "failed", "cancelled"].contains(prior.state) || prior.state == status.state else { return }
            guard status.parts.starts(with: prior.parts) else { throw AudiobookServiceError.invalidResponse }
            if jobs.contains(ref) && prior == status { return }
        }
        if let position = jobs.firstIndex(where: { $0.id == status.id }) {
            jobs[position] = ref
        } else {
            jobs.insert(ref, at: 0)
        }
        try storage.write(JSONEncoder().encode(status), to: filename(status.id))
        cached[status.id] = status
        var next = index
        next.jobs[edition.id] = jobs
        try commit(next)
    }

    @discardableResult func select(_ entry: Entry, edition: Edition) -> Bool {
        guard !removing, entries(for: edition).contains(where: { $0.id == entry.id }) else { return false }
        var next = index
        next.selected[edition.id] = entry.id
        return (try? commit(next)) != nil
    }

    @discardableResult func deselect(_ edition: Edition) -> Bool {
        guard index.selected[edition.id] != nil else { return true }
        var next = index
        next.selected[edition.id] = nil
        return (try? commit(next)) != nil
    }

    func selectedRecording(for edition: Edition) -> Recording? {
        guard let id = index.selected[edition.id] else { return nil }
        return recording(id, in: edition)
    }

    func selected(for edition: Edition) -> Entry? {
        selectedRecording(for: edition)?.primary
    }

    // Use the same validated timing marks even before a part has played. Jobs
    // in progress can append parts to the cached status while playback runs.
    func timing(for entry: Entry) -> NarrationTimeline.AudiobookTiming {
        { [weak self] passage in
            let status = self?.cached[entry.id] ?? entry.status
            return status.interval(at: passage - entry.offset)
        }
    }

    func loader(_ entry: Entry, edition: Edition, api: AudiobookAPI?) -> PlaybackCoordinator.AudiobookLoader {
        let api = entry.isImported ? nil : api
        let load = loadPart(entry, edition: edition, api: api)
        let buffer = NextPart()
        return { [self] passage in
            try Task.checkCancellation()
            let generation = revision
            let buffered = entry.isImported ? importRevision : generation
            let (chapter, prepared) = try await buffer.read(passage, revision: buffered, load: load)
            if prepared, chapter != nil, entry.status.shared {
                // Prepare the large file while the current take plays. Retain no
                // offline copy and check its grant again at the transition.
                guard let api, let job = try? status(entry.id),
                      let part = job.parts.last(where: { $0.first == passage - entry.offset }) else { return nil }
                if part.licensed != false {
                    try await api.authorize(part.id)
                    guard try status(entry.id).catalogUnavailable != true else { return nil }
                }
            }
            try Task.checkCancellation()
            guard generation == revision else { throw CancellationError() }
            if entry.isImported, buffered != importRevision { return try await load(passage) }
            if let last = chapter?.clips.last?.timings.last?.passage,
               let known = recording(entry.id, in: edition), known.range.contains(last + 1) {
                buffer.prepare(last + 1, revision: buffered, load: load)
            }
            return chapter
        }
    }

    private func loadPart(_ entry: Entry, edition: Edition, api: AudiobookAPI?) -> PlaybackCoordinator.AudiobookLoader {
        { [self] passage in
            try Task.checkCancellation()
            guard !removing, let recording = recording(entry.id, in: edition),
                  let current = recording.segment(at: passage) else { return nil }
            let started = revision
            let target = passage - current.offset
            var job = current.status
            if job.shared || (target >= job.completed && job.isActive) {
                guard let api else { return nil }
                let fresh = try await api.status(current.id)
                try Task.checkCancellation()
                guard revision == started else { throw CancellationError() }
                try record(fresh, offset: current.offset, edition: edition)
                job = try status(current.id)
                guard !job.shared || job == fresh else { return nil }
            }
            guard let part = job.part(containing: target),
                  job.shared || part.licensed != true else { return nil }
            let licensed = job.shared && part.licensed != false
            guard !licensed || job.catalogUnavailable != true else { return nil }
            let chapter = try await files.chapter(edition: edition, parts: [part], offset: current.offset,
                                                  useDownloads: !job.shared) { id in
                guard let api else { throw AudiobookServiceError.unavailable }
                return try await api.audio(id)
            }
            try Task.checkCancellation()
            guard revision == started else { throw CancellationError() }
            if job.shared {
                // The audio endpoint rechecks rights. Also honor revocation learned while fetching.
                let latest = try status(job.id)
                guard latest.parts.contains(part), !licensed || latest.catalogUnavailable != true else { return nil }
            }
            return chapter
        }
    }

    func hasDownload(_ entry: Entry) -> Bool {
        !entry.status.shared && index.downloads.contains(entry.id)
    }

    func downloaded(_ entry: Entry) async -> Bool {
        guard hasDownload(entry), entry.status.state == "ready" else { return false }
        for part in entry.status.parts {
            if !(await files.contains(part)) { return false }
        }
        return hasDownload(entry)
    }

    func download(_ entry: Entry, api: AudiobookAPI, progress: @escaping @MainActor (Int) -> Void) async throws {
        try Task.checkCancellation()
        guard !entry.status.shared, !entry.isImported else { throw AudiobookServiceError.service("access_denied") }
        guard entry.status.state == "ready", index.ids.contains(entry.id), try status(entry.id) == entry.status else {
            throw AudiobookServiceError.service("not_ready")
        }
        guard !removing, downloading[entry.id] == nil else { throw AudiobookServiceError.service("busy") }
        let started = revision
        try await files.checkCapacity(for: entry.status.parts)
        try Task.checkCancellation()
        guard started == revision, !removing, downloading[entry.id] == nil else { throw CancellationError() }
        var next = index
        next.downloads.insert(entry.id)
        try commit(next)
        let task = Task { [files] in
            for (i, part) in entry.status.parts.enumerated() {
                try Task.checkCancellation()
                if !(await files.contains(part)) {
                    try Task.checkCancellation()
                    let data = try await api.audio(part.id)
                    try Task.checkCancellation()
                    try await files.save(part, data: data)
                }
                try Task.checkCancellation()
                progress(i + 1)
            }
        }
        downloading[entry.id] = task
        defer { downloading[entry.id] = nil }
        try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
        guard !task.isCancelled, hasDownload(entry) else { throw CancellationError() }
    }

    @discardableResult func removeDownload(_ entry: Entry) async -> Bool {
        guard !entry.isImported else { return false }
        return await removeUnused { $0.downloads.remove(entry.id) }
    }

    @discardableResult func remove(_ entry: Entry, edition: Edition) async -> Bool {
        await remove(Recording(entry), edition: edition)
    }

    @discardableResult func remove(_ recording: Recording, edition: Edition,
                                   player: PlaybackCoordinator? = nil) async -> Bool {
        let ids = Set(recording.files.map(\.id))
        var previous: Recording?
        let saved = await removeUnused { next in
            // Removing a longer, overlapping take in another row can uncover
            // a chapter here, or move the selected file to a different group.
            previous = selectedRecording(for: edition)
            if let previous, previous.primary.isImported && recording.primary.isImported {
                let playing = player.flatMap { previous.segment(at: $0.position) }
                if let playing {
                    next.selected[edition.id] = ids.contains(playing.id) ? nil : playing.id
                } else if let id = next.selected[edition.id], ids.contains(id) {
                    next.selected[edition.id] = ids.contains(previous.id) ? nil : previous.id
                }
            } else if let id = next.selected[edition.id], ids.contains(id) {
                next.selected[edition.id] = nil
            }
            next.jobs[edition.id]?.removeAll { ids.contains($0.id) }
            next.downloads.subtract(ids.subtracting(next.ids))
        }
        guard saved else { return false }
        if recording.primary.isImported { importRevision = UUID() }
        guard let player, player.isUsingAudiobook, let previous else { return true }
        if previous.primary.isImported, recording.primary.isImported,
           let current = selectedRecording(for: edition), current.primary.isImported {
            player.updateRecording(from: previous, to: current,
                                   loader: loader(current.primary, edition: edition, api: nil))
        } else if previous.contains(recording.id) {
            player.pause()
            player.useDeviceNarration()
        }
        return true
    }

    @discardableResult func removeEdition(_ edition: Edition) async -> Bool {
        await removeUnused { next in
            next.selected[edition.id] = nil
            next.downloads.subtract((next.jobs[edition.id] ?? []).map(\.id))
        }
    }

    @discardableResult func purgeDownloads() async -> Bool {
        await removeUnused(clearFiles: true) { $0.downloads.removeAll() }
    }

    @discardableResult func removeAll() async -> Bool {
        await removeUnused(clearFiles: true) { $0 = Index() }
    }

    private func removeUnused(clearFiles: Bool = false, _ change: (inout Index) -> Void) async -> Bool {
        // Shelf removals can arrive together. Compute each edit only after its predecessor commits.
        while removing { await withCheckedContinuation { waiting.append($0) } }
        removing = true
        defer {
            removing = false
            waiting.popLast()?.resume()
        }
        revision = UUID()
        var next = index
        change(&next)
        let removed = index.downloads.subtracting(next.downloads)
        for id in removed { downloading[id]?.cancel() }
        do {
            if clearFiles {
                try await files.removeAll()
            } else if !removed.isEmpty {
                let keep = Set(try next.downloads.flatMap { try status($0).parts.map(\.storageKey) })
                let parts = try removed.flatMap { try status($0).parts }
                try await files.remove(parts.filter { !keep.contains($0.storageKey) })
            }
            // Preserve any receipt or selection edits that arrived during the filesystem hop.
            next = index
            change(&next)
            // A Mac recording has no server copy to fall back to after a purge or shelf removal.
            let imports = removed.filter { $0.hasPrefix(AudiobookImport.prefix) }
            if !imports.isEmpty {
                next.jobs = next.jobs.mapValues { refs in refs.filter { !imports.contains($0.id) } }
                next.selected = next.selected.filter { !imports.contains($0.value) }
            }
            let forgotten = index.ids.subtracting(next.ids)
            try commit(next)
            for id in forgotten {
                cached[id] = nil
                try storage.write(nil, to: filename(id))
            }
            return true
        } catch {
            return false
        }
    }
}

/// Own just the next verified part while the current one plays.
/// A seek, deletion or changed selection discards any speculative work.
@MainActor
private final class NextPart {
    private var buffered: (passage: Int, revision: UUID, task: Task<PremiumGeneratedChapter?, Error>)?

    func prepare(_ passage: Int, revision: UUID, load: @escaping PlaybackCoordinator.AudiobookLoader) {
        buffered?.task.cancel()
        buffered = (passage, revision, Task { try await load(passage) })
    }

    func read(_ passage: Int, revision: UUID, load: PlaybackCoordinator.AudiobookLoader) async throws -> (PremiumGeneratedChapter?, Bool) {
        let next = buffered
        buffered = nil
        if let next, next.passage == passage, next.revision == revision {
            do {
                let result = try await withTaskCancellationHandler { try await next.task.value } onCancel: { next.task.cancel() }
                return (result, true)
            } catch {
                // Offline while preparing the next part is recoverable. Fetch once when needed.
                try Task.checkCancellation()
            }
        } else {
            next?.task.cancel()
        }
        return (try await load(passage), false)
    }

    isolated deinit { buffered?.task.cancel() }
}

extension AudiobookStatus {
    // Validated parts cover a contiguous prefix in passage order. A seek
    // may need many prior intervals, so avoid a full scan for each one.
    fileprivate func part(containing passage: Int) -> AudiobookPart? {
        guard passage >= 0, passage < completed else { return nil }
        var bounds = parts.indices
        while !bounds.isEmpty {
            let index = bounds.lowerBound + bounds.count / 2
            let part = parts[index]
            if passage < part.first {
                bounds = bounds.lowerBound..<index
            } else if passage - part.first >= part.starts.count {
                bounds = (index + 1)..<bounds.upperBound
            } else {
                return part
            }
        }
        return nil
    }

    func interval(at passage: Int) -> Range<Double>? {
        guard let part = part(containing: passage) else { return nil }
        let index = passage - part.first
        let end = index + 1 < part.starts.count ? part.starts[index + 1] : part.frames
        return (Double(part.starts[index]) / 24_000)..<(Double(end) / 24_000)
    }
}
