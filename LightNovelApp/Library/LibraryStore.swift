import Foundation
import SwiftData

@Model
final class LibraryBook {
    @Attribute(.unique) var editionID: String
    var editionData: Data
    var directoryID: UUID
    var opened: Date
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
    case missingBook, incompleteImport, emptyCollection, importSave

    var errorDescription: String? {
        switch self {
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

    @ObservationIgnored private let context: ModelContext
    @ObservationIgnored private let root: URL
    @ObservationIgnored private let prepare: @Sendable (URL, URL) async throws -> Edition
    private var books: [String: LibraryBook] = [:]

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

    init(root: URL, prepare: @escaping @Sendable (URL, URL) async throws -> Edition) throws {
        self.root = root
        self.prepare = prepare
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let schema = Schema(versionedSchema: LibrarySchema.self)
        let configuration = ModelConfiguration(schema: schema, url: root.appendingPathComponent("Shelf.store"),
                                               cloudKitDatabase: .none)
        let container = try ModelContainer(for: schema, configurations: configuration)
        context = ModelContext(container)
        context.autosaveEnabled = false
        let records = try context.fetch(FetchDescriptor<LibraryBook>())
        books = Dictionary(uniqueKeysWithValues: records.map { ($0.editionID, $0) })
        editions = try records.sorted(by: Self.moreRecent).map {
            try JSONDecoder().decode(Edition.self, from: $0.editionData)
        }
        collections = try context.fetch(FetchDescriptor<ShelfCollection>())
        sortCollections()
        recoverFiles()
    }

    private static func moreRecent(_ lhs: LibraryBook, _ rhs: LibraryBook) -> Bool {
        lhs.opened == rhs.opened ? lhs.editionID < rhs.editionID : lhs.opened > rhs.opened
    }

    private func directory(_ id: UUID, staging: Bool = false) -> URL {
        root.appendingPathComponent((staging ? "stage-" : "book-") + id.uuidString, isDirectory: true)
    }

    private func recoverFiles() {
        do {
            let owned = Set(books.values.map(\.directoryID))
            for url in try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) {
                let name = url.lastPathComponent
                if ["stage-", "input-"].contains(String(name.prefix(6))),
                   UUID(uuidString: String(name.dropFirst(6))) != nil {
                    try FileManager.default.removeItem(at: url)
                }
                if name.hasPrefix("book-"), let id = UUID(uuidString: String(name.dropFirst(5))),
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
            try context.save()
        } catch {
            context.rollback()
            throw error
        }
    }

    private func change(_ updates: () -> Void) {
        updates()
        do { try save() }
        catch { message = "Your change could not be saved. Please try again." }
    }

    func files(for edition: Edition) -> EditionFiles {
        EditionFiles(directory: books[edition.id].map { directory($0.directoryID) }
            ?? root.appendingPathComponent("unavailable", isDirectory: true))
    }

    func position(in edition: Edition) -> Int { books[edition.id]?.position ?? 0 }

    func setPosition(_ index: Int, in edition: Edition) {
        guard let book = books[edition.id], edition.passages.indices.contains(index),
              index != book.position else { return }
        change { book.position = index }
    }

    func bookmarks(in edition: Edition) -> [Int] { books[edition.id]?.bookmarks ?? [] }

    func toggleBookmark(_ index: Int, in edition: Edition) {
        guard let book = books[edition.id], edition.passages.indices.contains(index) else { return }
        change {
            if book.bookmarks.contains(index) { book.bookmarks.removeAll { $0 == index } }
            else { book.bookmarks = (book.bookmarks + [index]).sorted() }
        }
    }

    func voice(in edition: Edition) -> String? { books[edition.id]?.voice }

    func setVoice(_ value: String?, in edition: Edition) {
        guard let book = books[edition.id], book.voice != value else { return }
        change { book.voice = value }
    }

    func markOpened(_ edition: Edition) {
        guard let book = books[edition.id] else { return }
        change { book.opened = .now }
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

    func series(for edition: Edition) -> String { books[edition.id]?.series ?? "" }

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
        context.delete(book)
        try save()
        books.removeValue(forKey: edition.id)
        editions.removeAll { $0.id == edition.id }
        clearTemporaryFile(directory(bookDirectoryID))
    }

    private func clearTemporaryFile(_ url: URL) {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        do { try FileManager.default.removeItem(at: url) }
        catch { message = "A library file could not be cleared. Cleanup will be retried next time the library opens." }
    }

    func importBook(_ url: URL) async throws -> (edition: Edition, duplicate: Bool) {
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
        let edition = try await prepare(url, stage)
        try Task.checkCancellation()
        if let existing = editions.first(where: { $0.id == edition.id }) { return (existing, true) }
        guard FileManager.default.isReadableFile(atPath: files.original.path),
              FileManager.default.isReadableFile(atPath: files.rendition.path) else {
            throw LibraryError.incompleteImport
        }
        let book = try LibraryBook(edition: edition, directoryID: id)
        try FileManager.default.moveItem(at: stage, to: destination)
        context.insert(book)
        do { try save() }
        catch { throw LibraryError.importSave }
        committed = true
        books[edition.id] = book
        editions.insert(edition, at: 0)
        return (edition, false)
    }

    var visibleEditions: [Edition] {
        let collection = collections.first { $0.id == collectionID }
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let matching = editions.filter { edition in
            (collection?.editionIDs.contains(edition.id) ?? true) &&
            (query.isEmpty || [title(for: edition), author(for: edition), series(for: edition)]
                .contains { $0.localizedStandardContains(query) })
        }
        switch sort {
        case .recent: return matching
        case .title: return matching.sorted { title(for: $0).localizedStandardCompare(title(for: $1)) == .orderedAscending }
        case .author: return matching.sorted { author(for: $0).localizedStandardCompare(author(for: $1)) == .orderedAscending }
        }
    }
}

enum ShelfSort: String, CaseIterable, Identifiable {
    case recent = "Recent", title = "Title", author = "Author"
    var id: Self { self }
}
