import Foundation
import SwiftData

@Model
final class LibraryBook {
    @Attribute(.unique) var editionID: String
    var editionData: Data
    var directoryID: UUID
    var opened: Date
    // Frozen v1 offsets are read only when creating the v2 anchor record.
    var position: Int = 0
    var bookmarks: [Int] = []
    var voice: String?
    var displayTitle: String = ""
    var displayAuthor: String = ""
    var series: String = ""

    init(edition: Edition, directoryID: UUID) throws {
        editionID = edition.id
        editionData = try JSONEncoder().encode(edition)
        self.directoryID = directoryID
        opened = .now
    }
}

@Model
final class ShelfCollection {
    @Attribute(.unique) var id: UUID
    var name: String
    var editionIDs: [String]

    init(name: String) {
        id = UUID()
        self.name = name
        editionIDs = []
    }
}

enum LibrarySchema: VersionedSchema {
    static let versionIdentifier = Schema.Version(1, 0, 0)
    static var models: [any PersistentModel.Type] { [LibraryBook.self, ShelfCollection.self] }
}

private enum LibraryError: LocalizedError {
    case missingBook, damagedRecord, incompleteImport, emptyCollection, importSave, staleRecovery

    var errorDescription: String? {
        switch self {
        case .staleRecovery: "This saved location has changed. Open the recovery choices again."
        case .damagedRecord: "This book already has unreadable library data. Its files and saved places were kept."
        case .missingBook: "This book is no longer on the Shelf."
        case .incompleteImport: "The EPUB could not be prepared for offline reading."
        case .emptyCollection: "Enter a collection name."
        case .importSave: "The EPUB was prepared, but the library could not save it. Please try again."
        }
    }
}

@MainActor @Observable
final class LibraryStore {
    private(set) var editions: [Edition] = []
    private(set) var collections: [ShelfCollection] = []
    private(set) var message: String?
    var searchText = ""
    var sort: ShelfSort = .recent
    var collectionID: UUID?
    var shelfPosition: String?
    private var selection: ShelfSelection?

    @ObservationIgnored private let context: ModelContext
    @ObservationIgnored private let root: URL
    @ObservationIgnored private let prepare: @Sendable (URL, URL) async throws -> Edition
    @ObservationIgnored private let saveContext: (ModelContext) throws -> Void
    private var locations: [String: BookLocations] = [:]
    private var books: [String: LibraryBook] = [:]
    private var catalog: [String: CatalogRecord] = [:]

    convenience init() throws {
        let support = try FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask,
            appropriateFor: nil, create: true
        )
        try self.init(root: support.appendingPathComponent("Library", isDirectory: true), importer: EPUBImporter())
    }

    convenience init(root: URL, importer: EPUBImporter) throws {
        try self.init(root: root) { source, staging in
            try await importer.prepare(source: source, in: staging)
        }
    }

    init(root: URL, saveContext: @escaping (ModelContext) throws -> Void = { try $0.save() },
         prepare: @escaping @Sendable (URL, URL) async throws -> Edition) throws {
        self.saveContext = saveContext
        self.root = root
        self.prepare = prepare
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let schema = Schema(versionedSchema: LibrarySchemaV4.self)
        let catalog = root.appendingPathComponent("Shelf.store")
        // SwiftData creates a new catalog when a restore contains only the book folders.
        // Record them before opening it so later launches cannot mistake them for canceled imports.
        let unlisted = root.appendingPathComponent("UnlistedBooks.json")
        if !FileManager.default.fileExists(atPath: catalog.path) {
            let ids = try FileManager.default.contentsOfDirectory(atPath: root.path).compactMap { name in
                name.hasPrefix("book-") ? UUID(uuidString: String(name.dropFirst(5))) : nil
            }
            if !ids.isEmpty {
                try JSONEncoder().encode(ids).write(to: unlisted, options: .atomic)
                message = "Some books were found without their library catalog. Their files were kept. Reimport the original EPUBs to add them to the Shelf."
            }
        }
        let configuration = ModelConfiguration(schema: schema, url: catalog,
                                               cloudKitDatabase: .none)
        let container = try ModelContainer(for: schema, migrationPlan: LibraryMigration.self, configurations: configuration)
        context = ModelContext(container)
        context.autosaveEnabled = false
        selection = try context.fetch(FetchDescriptor<ShelfSelection>()).first
        let records = try context.fetch(FetchDescriptor<LibraryBook>())
        books = Dictionary(uniqueKeysWithValues: records.map { ($0.editionID, $0) })
        let entries = try context.fetch(FetchDescriptor<CatalogRecord>())
        self.catalog = Dictionary(uniqueKeysWithValues: entries.map { ($0.editionID, $0) })
        let saved = try context.fetch(FetchDescriptor<ReaderLocations>())
        let byEdition = Dictionary(uniqueKeysWithValues: saved.map { ($0.editionID, $0) })
        for book in records.sorted(by: Self.moreRecent) {
            let existing = byEdition[book.editionID]
            do {
                let edition = try JSONDecoder().decode(Edition.self, from: book.editionData)
                guard edition.id == book.editionID else { throw CocoaError(.fileReadCorruptFile) }
                let record: ReaderLocations
                if let existing {
                    record = existing
                } else {
                    record = try ReaderLocations(book: book, edition: edition)
                    context.insert(record)
                }
                locations[edition.id] = try BookLocations(record: record, edition: edition)
                editions.append(edition)
            } catch {
                // Keep legacy backfill all-or-nothing. A damaged current row must retain
                // its ownership and must never be replaced by an insert with the same ID.
                guard existing != nil else { throw error }
                message = "Some books couldn’t be opened. Their files and saved places were kept."
            }
        }
        collections = try context.fetch(FetchDescriptor<ShelfCollection>())
        if context.hasChanges { try save() }
        sortCollections()
        recoverFiles(unlisted: unlisted)
    }

    private static func moreRecent(_ lhs: LibraryBook, _ rhs: LibraryBook) -> Bool {
        lhs.opened == rhs.opened ? lhs.editionID < rhs.editionID : lhs.opened > rhs.opened
    }

    private func directory(_ id: UUID, staging: Bool = false) -> URL {
        root.appendingPathComponent((staging ? "stage-" : "book-") + id.uuidString, isDirectory: true)
    }

    private func recoverFiles(unlisted: URL) {
        do {
            var owned = Set(books.values.map(\.directoryID))
            do {
                owned.formUnion(try JSONDecoder().decode([UUID].self, from: Data(contentsOf: unlisted)))
            } catch CocoaError.fileReadNoSuchFile {}
            for url in try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
                let name = url.lastPathComponent
                if ["stage-", "input-"].contains(String(name.prefix(6))),
                   UUID(uuidString: String(name.dropFirst(6))) != nil {
                    try FileManager.default.removeItem(at: url)
                }
                // A partially decoded catalog cannot establish that a book is abandoned.
                if editions.count == books.count, name.hasPrefix("book-"), let id = UUID(uuidString: String(name.dropFirst(5))),
                   !owned.contains(id) {
                    try FileManager.default.removeItem(at: url)
                }
            }
        } catch {
            message = "Some temporary library files could not be cleared. Cleanup will be retried next time the library opens."
        }
    }

    func dismissMessage() { message = nil }

    private func save() throws {
        do {
            try saveContext(context)
        } catch {
            context.rollback()
            throw error
        }
    }

    @discardableResult
    private func change(_ updates: () -> Void) -> Bool {
        updates()
        do {
            try save()
            return true
        } catch {
            message = "Your change could not be saved. Please try again."
            return false
        }
    }

    func files(for edition: Edition) -> EditionFiles {
        EditionFiles(directory: books[edition.id].map { directory($0.directoryID) }
            ?? root.appendingPathComponent("unavailable", isDirectory: true))
    }

    func positionRecovery(in edition: Edition) -> AnchorRecovery? {
        guard let state = locations[edition.id] else { return nil }
        return state.recovery(for: state.position, target: .position)
    }

    var currentShelfBook: Edition? {
        guard let id = selection?.editionID, let edition = locations[id]?.edition,
              resolvedPosition(in: edition) != nil else { return nil }
        return edition
    }

    func shelfResumePosition(in edition: Edition) -> Int? {
        let isCurrent = selection?.editionID == edition.id
        // Imports start at the first anchor. Avoid indexing an untouched book to draw its Shelf row.
        if !isCurrent, let first = edition.passages.first, locations[edition.id]?.position == .anchor(first.anchor) {
            return nil
        }
        guard let index = resolvedPosition(in: edition), isCurrent || index > 0 else { return nil }
        return index
    }

    func artworkPosition(in edition: Edition) -> Int? {
        resolvedPosition(in: edition)
    }

    private func resolvedPosition(in edition: Edition) -> Int? {
        guard let state = locations[edition.id], state.edition.renditionVersion == edition.renditionVersion,
              let index = state.resolve(state.position).index,
              edition.passages.indices.contains(index),
              edition.passages[index].anchor == state.edition.passages[index].anchor else { return nil }
        return index
    }

    func bookmarkRecoveries(in edition: Edition) -> [AnchorRecovery] {
        guard let state = locations[edition.id] else { return [] }
        return state.bookmarks.map { state.recovery(for: $0, target: .bookmark) }
    }

    func recoveryChapters(in edition: Edition) -> [BookChapter] {
        guard let state = locations[edition.id] else { return [] }
        return state.edition.chapters.filter { state.verifiedStart(for: $0) != nil }
    }

    /// Legacy callers need an Int for display. An unresolved preview at zero
    /// cannot overwrite the saved location through setPosition.
    func position(in edition: Edition) -> Int { positionRecovery(in: edition)?.resolution.index ?? 0 }

    /// Playback and reader actions present a failed save in the active view.
    @discardableResult
    func setPosition(_ index: Int, in edition: Edition) -> Bool {
        guard let state = locations[edition.id], edition.renditionVersion == state.edition.renditionVersion,
              edition.passages.indices.contains(index), state.edition.passages.indices.contains(index),
              edition.passages[index].anchor == state.edition.passages[index].anchor,
              state.resolve(state.position) != .unresolved else { return false }
        let next = SavedBookLocation.anchor(state.edition.passages[index].anchor)
        if next == state.position { return true }
        guard state.resolve(next) == .exact(index) else { return false }
        do {
            try savePosition(next, in: state)
            return true
        } catch {
            return false
        }
    }

    private func savePosition(_ next: SavedBookLocation, in state: BookLocations) throws {
        state.record.positionData = try JSONEncoder().encode(next)
        try save()
        state.position = next
    }

    func bookmarks(in edition: Edition) -> [Int] {
        Set(bookmarkRecoveries(in: edition).compactMap { $0.resolution.index }).sorted()
    }

    func toggleBookmark(_ index: Int, in edition: Edition) {
        guard let state = locations[edition.id], edition.renditionVersion == state.edition.renditionVersion,
              edition.passages.indices.contains(index), state.edition.passages.indices.contains(index),
              edition.passages[index].anchor == state.edition.passages[index].anchor else { return }
        let location = SavedBookLocation.anchor(state.edition.passages[index].anchor)
        guard state.resolve(location) == .exact(index) else { return }
        var next = state.bookmarks.filter { state.resolve($0).index != index }
        if next.count == state.bookmarks.count { next.append(location) }
        do { try saveBookmarks(next, in: state) }
        catch { message = "Your bookmarks could not be saved. Please try again." }
    }

    private func saveBookmarks(_ next: [SavedBookLocation], in state: BookLocations) throws {
        state.record.bookmarkData = try JSONEncoder().encode(next)
        try save()
        state.bookmarks = next
    }

    #if READER_QA && targetEnvironment(simulator)
    func seedUnresolvedBookmarkForTesting() throws {
        guard editions.count == 1, let edition = editions.first, let state = locations[edition.id] else {
            throw LibraryError.missingBook
        }
        let missing = SavedBookLocation(index: edition.passages.count, in: edition)
        if !state.bookmarks.contains(missing) {
            try saveBookmarks(state.bookmarks + [missing], in: state)
        }
    }
    #endif

    /// Revalidates the selected chapter and the unresolved item at commit time.
    /// Confirming a bookmark repairs that bookmark independently of progress.
    @discardableResult
    func confirmChapter(_ chapter: BookChapter, for recovery: AnchorRecovery, in edition: Edition) throws -> Int {
        guard let state = locations[edition.id], recovery.editionID == edition.id,
              recovery.resolution == .unresolved, state.resolve(recovery.location) == .unresolved,
              state.edition.chapters.contains(chapter), let index = state.verifiedStart(for: chapter) else {
            throw LibraryError.staleRecovery
        }
        let anchor = SavedBookLocation.anchor(state.edition.passages[index].anchor)
        switch recovery.target {
        case .position:
            guard state.position == recovery.location else { throw LibraryError.staleRecovery }
            try savePosition(anchor, in: state)
        case .bookmark:
            guard state.bookmarks.contains(recovery.location) else { throw LibraryError.staleRecovery }
            let others = state.bookmarks.filter { $0 != recovery.location && state.resolve($0).index != index }
            try saveBookmarks(others + [anchor], in: state)
        }
        return index
    }

    func voice(in edition: Edition) -> String? { books[edition.id]?.voice }

    @discardableResult
    func setVoice(_ value: String?, in edition: Edition) -> Bool {
        guard let book = books[edition.id] else { return false }
        guard book.voice == value || change({ book.voice = value }) else { return false }
        AudiobookLibrary.shared.deselect(edition)
        return true
    }

    func markOpened(_ edition: Edition) {
        guard let book = books[edition.id] else { return }
        let current = selection ?? ShelfSelection()
        guard change({
            if selection == nil { context.insert(current) }
            current.editionID = edition.id
            book.opened = .now
        }) else { return }
        selection = current
        editions.sort { Self.moreRecent(books[$0.id]!, books[$1.id]!) }
    }

    func title(for edition: Edition) -> String {
        let value = books[edition.id]?.displayTitle ?? ""
        return value.isEmpty ? edition.title : value
    }

    func author(for edition: Edition) -> String {
        let value = books[edition.id]?.displayAuthor ?? ""
        return value.isEmpty ? edition.author : value
    }

    func series(for edition: Edition) -> String {
        let value = books[edition.id]?.series ?? ""
        if value.isEmpty, catalog[edition.id]?.hideSeries == true { return "" }
        return value.isEmpty ? edition.information?.series ?? "" : value
    }

    func shelfBook(_ edition: Edition) -> ShelfBook {
        var book = ShelfBook(edition)
        book.title = title(for: edition)
        book.author = author(for: edition)
        let currentSeries = series(for: edition)
        // These names translate the original series, never a replacement.
        if currentSeries != book.information.series {
            book.information.alternateSeries = []
            book.information.series = currentSeries
        }
        if edition.information == nil, catalog[edition.id]?.hideSeries != true { book.information.inferSeries(from: book.title) }
        catalog[edition.id]?.apply(to: &book)
        return book
    }

    func detailsBook(_ edition: Edition) -> ShelfBook {
        let book = shelfBook(edition)
        guard book.author.isEmpty, !book.information.series.isEmpty else { return book }
        return ShelfBook.completed(editions.map(shelfBook)).first { $0.id == book.id } ?? book
    }

    func matchedCover(for edition: Edition) -> Data? { catalog[edition.id]?.cover }
    func coverRevision(for edition: Edition) -> UUID? { catalog[edition.id]?.coverRevision }

    func removeMatchedCover(for edition: Edition) {
        guard let entry = catalog[edition.id] else { return }
        change {
            entry.cover = nil
            entry.coverRevision = nil
        }
    }

    enum Pairing {
        case automatic, separate, with(Edition)
    }

    private func releaseLastPartner(of id: String) {
        guard let group = catalog[id]?.pairing, group != id else { return }
        let others = catalog.values.filter { $0.editionID != id && $0.pairing == group }
        if others.count == 1 { others[0].pairing = nil }
    }

    @discardableResult
    func setPairing(_ choice: Pairing, for edition: Edition) -> Bool {
        guard let source = locations[edition.id]?.edition else { return false }
        var ids = [source.id]
        let group: String?
        switch choice {
        case .automatic: group = nil
        case .separate: group = source.id
        case .with(let target):
            guard target.id != source.id, locations[target.id] != nil else { return false }
            // Include the entire destination volume, not merely its currently visible language.
            let groups = ShelfVolume.grouped(editions.map(shelfBook))
            let members = groups.first { $0.books.contains { $0.id == target.id } }?.books ?? []
            ids += members.map(\.id).filter { $0 != source.id }
            group = UUID().uuidString
        }
        let records = ids.map { catalog[$0] ?? CatalogRecord(editionID: $0) }
        guard change({
            releaseLastPartner(of: source.id)
            for record in records {
                if catalog[record.editionID] == nil { context.insert(record) }
                record.pairing = group
            }
        }) else { return false }
        for entry in records { catalog[entry.editionID] = entry }
        return true
    }

    @discardableResult
    func saveCatalog(_ draft: ShelfBook, from original: ShelfBook, jacket: Data? = nil) -> Bool {
        guard draft.id == original.id, let book = books[draft.id] else { return false }
        let extra = catalog[draft.id] ?? CatalogRecord(editionID: draft.id)
        guard change({
            if catalog[draft.id] == nil { context.insert(extra) }
            if draft.title != original.title { book.displayTitle = draft.title.trimmingCharacters(in: .whitespacesAndNewlines) }
            if draft.author != original.author || (original.learnedAuthor && !draft.learnedAuthor) {
                book.displayAuthor = draft.author.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if draft.information.series != original.information.series {
                book.series = draft.information.series.trimmingCharacters(in: .whitespacesAndNewlines)
                extra.hideSeries = book.series.isEmpty
            }
            extra.saveChanges(draft.information, from: original.information)
            if draft.workID != original.workID {
                extra.workID = draft.workID
                extra.cover = nil
                extra.coverRevision = nil
            }
            if let jacket, draft.edition.coverResource == nil {
                extra.cover = jacket
                extra.coverRevision = UUID()
            }
        }) else { return false }
        catalog[draft.id] = extra
        return true
    }

    func updateMetadata(for edition: Edition, title: String, author: String, series: String) {
        guard let book = books[edition.id] else { return }
        change {
            book.displayTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
            book.displayAuthor = author.trimmingCharacters(in: .whitespacesAndNewlines)
            book.series = series.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    private func sortCollections() {
        collections.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func saveCollection(_ collection: ShelfCollection?, name: String) throws {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw LibraryError.emptyCollection }
        let record = collection ?? ShelfCollection(name: name)
        if collection == nil { context.insert(record) }
        record.name = name
        try save()
        if collection == nil { collections.append(record) }
        sortCollections()
    }

    func deleteCollection(_ collection: ShelfCollection) throws {
        let id = collection.id
        context.delete(collection)
        try save()
        collections.removeAll { $0 === collection }
        if collectionID == id { collectionID = nil }
    }

    func toggleMembership(_ edition: Edition, in collection: ShelfCollection) {
        guard books[edition.id] != nil else { return }
        change {
            if collection.editionIDs.contains(edition.id) {
                collection.editionIDs.removeAll { $0 == edition.id }
            } else {
                collection.editionIDs.append(edition.id)
            }
        }
    }

    func remove(_ edition: Edition) throws {
        guard let book = books[edition.id] else { throw LibraryError.missingBook }
        for collection in collections where collection.editionIDs.contains(edition.id) {
            collection.editionIDs.removeAll { $0 == edition.id }
        }
        let bookDirectoryID = book.directoryID
        if selection?.editionID == edition.id { selection?.editionID = nil }
        if let state = locations[edition.id] { context.delete(state.record) }
        releaseLastPartner(of: edition.id)
        if let entry = catalog[edition.id] { context.delete(entry) }
        context.delete(book)
        try save()
        locations.removeValue(forKey: edition.id)
        books.removeValue(forKey: edition.id)
        catalog.removeValue(forKey: edition.id)
        editions.removeAll { $0.id == edition.id }
        clearTemporaryFile(directory(bookDirectoryID))
        Task { [weak self] in
            if !(await AudiobookLibrary.shared.removeEdition(edition)) {
                self?.message = "Some downloaded audio could not be removed. Check On-device storage."
            }
        }
    }

    private func clearTemporaryFile(_ url: URL) {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        do { try FileManager.default.removeItem(at: url) }
        catch { message = "A library file could not be cleared. Cleanup will be retried next time the library opens." }
    }

    /// Keep the readable copy until the replacement and its saved anchors have committed together.
    func editionForOpening(_ selection: Edition) async -> Edition? {
        guard !Task.isCancelled, let book = books[selection.id], let current = locations[selection.id]?.edition else { return nil }
        guard current.needsRenditionUpdate else { return current }
        let previous = book.directoryID
        do {
            return try await importBook(EditionFiles(directory: directory(previous)).original, replacing: previous).edition
        } catch {
            guard !Task.isCancelled, books[selection.id] === book else { return nil }
            // Another request may already have committed a newer copy while this import was suspended.
            return locations[selection.id]?.edition
        }
    }

    func importBook(_ url: URL) async throws -> (edition: Edition, duplicate: Bool) {
        try await importBook(url, replacing: nil)
    }

    private func importBook(_ url: URL, replacing previous: UUID?) async throws -> (edition: Edition, duplicate: Bool) {
        try Task.checkCancellation()
        let id = UUID()
        let stage = directory(id, staging: true)
        let files = EditionFiles(directory: stage)
        let destination = directory(id)
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false,
                                                attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        var committed = false
        defer {
            clearTemporaryFile(stage)
            if !committed { clearTemporaryFile(destination) }
        }
        var edition = try await prepare(url, stage)
        try Task.checkCancellation()
        let existing = editions.firstIndex { $0.id == edition.id }
        if existing == nil, books[edition.id] != nil { throw LibraryError.damagedRecord }
        var keepPrevious = false
        var replacement = previous
        if replacement == nil, let existing {
            let current = editions[existing]
            let installed = self.files(for: current)
            if FileManager.default.isReadableFile(atPath: installed.original.path),
               FileManager.default.isReadableFile(atPath: installed.rendition.path) {
                return (current, true)
            }
            // The import already verified the source identity. Commit the repair using
            // the same transaction as a rendition upgrade, retaining all saved locations.
            guard let book = books[current.id] else { throw LibraryError.missingBook }
            let oldID = book.directoryID
            // A partial restore may have placed another book in this directory.
            // Compare off the main actor and recheck ownership after suspension.
            if FileManager.default.fileExists(atPath: installed.original.path) {
                keepPrevious = await Task.detached(priority: .utility) {
                    !FileManager.default.contentsEqual(atPath: installed.original.path, andPath: files.original.path)
                }.value
                try Task.checkCancellation()
                guard books[current.id]?.directoryID == oldID else { throw LibraryError.incompleteImport }
            }
            replacement = oldID
        }
        guard FileManager.default.isReadableFile(atPath: files.original.path),
              FileManager.default.isReadableFile(atPath: files.rendition.path) else {
            throw LibraryError.incompleteImport
        }
        try FileManager.default.moveItem(at: stage, to: destination)
        if let previous = replacement {
            guard let existing = editions.firstIndex(where: { $0.id == edition.id }),
                  let book = books[edition.id], book.directoryID == previous,
                  !edition.needsRenditionUpdate, let record = locations[edition.id]?.record else {
                throw LibraryError.incompleteImport
            }
            // Repairs and rendition upgrades keep the keys actually used on this shelf.
            edition.narrationIdentity = editions[existing].narrationSource
            let state = try BookLocations(record: record, edition: edition)
            if keepPrevious {
                // Protect the conflicting original before transferring catalog ownership.
                let url = root.appendingPathComponent("UnlistedBooks.json")
                var protected = Set<UUID>()
                do {
                    protected = try JSONDecoder().decode(Set<UUID>.self, from: Data(contentsOf: url))
                } catch CocoaError.fileReadNoSuchFile {}
                protected.insert(previous)
                try JSONEncoder().encode(protected).write(to: url, options: .atomic)
            }
            book.editionData = try JSONEncoder().encode(edition)
            book.directoryID = id
            try save()
            committed = true
            locations[edition.id] = state
            editions[existing] = edition
            if keepPrevious {
                message = "The reading copy was repaired. A different original was found and kept separately."
            } else {
                clearTemporaryFile(directory(previous))
            }
            return (edition, true)
        }
        let book = try LibraryBook(edition: edition, directoryID: id)
        let record = try ReaderLocations(book: book, edition: edition)
        let state = try BookLocations(record: record, edition: edition)
        context.insert(book)
        context.insert(record)
        do { try save() }
        catch { throw LibraryError.importSave }
        committed = true
        locations[edition.id] = state
        books[edition.id] = book
        editions.insert(edition, at: 0)
        return (edition, false)
    }

    var shelfQuery: String { searchText.trimmingCharacters(in: .whitespacesAndNewlines) }

    var shelfSections: [ShelfVolume.Group] {
        let members = collections.first { $0.id == collectionID }.map { Set($0.editionIDs) }
        return ShelfVolume.sections(editions.map(shelfBook), sort: sort, members: members, search: shelfQuery)
    }

    var visibleVolumes: [ShelfVolume] { shelfSections.flatMap(\.volumes) }
    var visibleEditions: [Edition] {
        let query = ShelfQuery(shelfQuery)
        return visibleVolumes.flatMap(\.books).filter { $0.matches(query) }.map(\.edition)
    }
}

enum ShelfSort: String, CaseIterable, Identifiable {
    case recent = "Recent", series = "Series", title = "Title", author = "Author"
    var id: Self { self }
}
