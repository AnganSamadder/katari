import Foundation
import SwiftData

/// Adding one entity keeps the v1 tables (including their original indexes)
/// available for a transactional, retryable backfill after lightweight migration.
enum LibrarySchemaV2: VersionedSchema {
    static let versionIdentifier = Schema.Version(2, 0, 0)
    static var models: [any PersistentModel.Type] { LibrarySchema.models + [ReaderLocations.self] }
}

enum LibrarySchemaV3: VersionedSchema {
    static let versionIdentifier = Schema.Version(3, 0, 0)
    static var models: [any PersistentModel.Type] { LibrarySchemaV2.models + [ShelfSelection.self] }
}

@Model
final class ShelfSelection {
    @Attribute(.unique) private(set) var key: String
    var editionID: String?

    init() { key = "current" }
}

enum LibraryMigration: SchemaMigrationPlan {
    static var schemas: [any VersionedSchema.Type] { [LibrarySchema.self, LibrarySchemaV2.self, LibrarySchemaV3.self, LibrarySchemaV4.self] }
    static var stages: [MigrationStage] {
        [.lightweight(fromVersion: LibrarySchema.self, toVersion: LibrarySchemaV2.self),
         .lightweight(fromVersion: LibrarySchemaV2.self, toVersion: LibrarySchemaV3.self),
         .lightweight(fromVersion: LibrarySchemaV3.self, toVersion: LibrarySchemaV4.self)]
    }
}

@Model
final class ReaderLocations {
    @Attribute(.unique) var editionID: String
    var positionData: Data
    var bookmarkData: Data

    init(book: LibraryBook, edition: Edition) throws {
        editionID = book.editionID
        positionData = try JSONEncoder().encode(SavedBookLocation(index: book.position, in: edition))
        bookmarkData = try JSONEncoder().encode(book.bookmarks.map { SavedBookLocation(index: $0, in: edition) })
    }
}

/// Keep the immutable edition and decoded locations together. Publish updates to
/// the observable state only after the SwiftData save succeeds.
@Observable
final class BookLocations {
    let record: ReaderLocations
    let edition: Edition
    var position: SavedBookLocation
    var bookmarks: [SavedBookLocation]
    @ObservationIgnored private lazy var index = AnchorIndex(edition)

    init(record: ReaderLocations, edition: Edition) throws {
        self.record = record
        self.edition = edition
        position = try JSONDecoder().decode(SavedBookLocation.self, from: record.positionData)
        bookmarks = try JSONDecoder().decode([SavedBookLocation].self, from: record.bookmarkData)
    }

    func resolve(_ location: SavedBookLocation) -> AnchorResolution {
        index.resolve(location)
    }

    func recovery(for location: SavedBookLocation, target: AnchorRecovery.Target) -> AnchorRecovery {
        AnchorRecovery(editionID: edition.id, target: target, location: location, resolution: resolve(location))
    }

    func verifiedStart(for chapter: BookChapter) -> Int? {
        guard let first = edition.spokenStart(for: chapter), !chapter.href.isEmpty,
              !chapter.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return resolve(.anchor(edition.passages[first].anchor)) == .exact(first) ? first : nil
    }
}
