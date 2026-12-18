import Foundation
import SwiftData

/// Keep corrections out of the EPUB and the anchor index. The previous three
/// schemas share LibraryBook, so add a table without altering that model.
enum LibrarySchemaV4: VersionedSchema {
    static let versionIdentifier = Schema.Version(4, 0, 0)
    static var models: [any PersistentModel.Type] { LibrarySchemaV3.models + [CatalogRecord.self] }
}

@Model
final class CatalogRecord {
    @Attribute(.unique) var editionID: String
    var hideSeries: Bool?
    var volume: String?
    var subtitle: String?
    var publisher: String?
    var published: String?
    var isbn: String?
    var illustrators: String?
    var translators: String?
    var subjects: [String]?
    var synopsis: String?
    var pairing: String?
    var workID: String?
    @Attribute(.externalStorage) var cover: Data?
    var coverRevision: UUID?

    init(editionID: String) { self.editionID = editionID }

    func apply(to book: inout ShelfBook) {
        if let volume { book.information.volume = volume }
        if let subtitle { book.information.subtitle = subtitle }
        if let publisher { book.information.publisher = publisher }
        if let published { book.information.published = published }
        if let isbn { book.information.isbn = isbn }
        if let illustrators { book.information.illustrators = illustrators }
        if let translators { book.information.translators = translators }
        if let subjects { book.information.subjects = subjects }
        if let synopsis { book.information.summary = synopsis }
        book.pairing = pairing
        book.workID = workID
    }

    func saveChanges(_ draft: BookInformation, from original: BookInformation) {
        if draft.volume != original.volume {
            // nil inherits the EPUB. An explicit blank suppresses an incorrect inference.
            volume = BookInformation.normalizedVolume(draft.volume) ?? draft.volume.catalogValue ?? ""
        }
        if draft.subtitle != original.subtitle { subtitle = draft.subtitle.catalogValue }
        if draft.publisher != original.publisher { publisher = draft.publisher.catalogValue }
        if draft.published != original.published { published = draft.published.catalogValue }
        if draft.isbn != original.isbn { isbn = BookInformation.isbn(draft.isbn) ?? draft.isbn.catalogValue }
        if draft.illustrators != original.illustrators { illustrators = draft.illustrators.catalogValue }
        if draft.translators != original.translators { translators = draft.translators.catalogValue }
        if draft.subjects != original.subjects { subjects = draft.subjects.isEmpty ? nil : draft.subjects }
        if draft.summary != original.summary { synopsis = draft.summary.catalogValue }
    }
}

private extension String {
    var catalogValue: String? {
        let value = trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }
}
