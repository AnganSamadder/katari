import Foundation

/// Illustration occurrences available at the saved passage.
struct ReachedArtwork {
    struct Plate: Identifiable, Hashable {
        let id: String
        let editionID: String
        let position: Int
        let resourcePath: String
        let alt: String
        let figureHref: String?
    }

    static func hasVerifiedIndex(_ edition: Edition) -> Bool {
        // Version 7 first distinguished cover roles and cover fragments from story art.
        (edition.renditionVersion ?? 0) >= 7
    }

    let plates: [Plate]

    init(edition: Edition, position: Int?) {
        guard Self.hasVerifiedIndex(edition), let position, edition.passages.indices.contains(position),
              edition.passages[position].anchor.editionID == edition.id else {
            plates = []
            return
        }
        plates = edition.artwork.compactMap { occurrence in
            guard occurrence.editionID == edition.id, occurrence.narrative,
                  let index = occurrence.reachedAt, (0...position).contains(index),
                  edition.passages[index].anchor.editionID == edition.id else { return nil }
            return Plate(id: occurrence.id, editionID: edition.id, position: index,
                         resourcePath: occurrence.resourcePath, alt: occurrence.alt, figureHref: occurrence.figureHref)
        }.sorted { $0.position < $1.position }
    }
}

enum ArtRoute: Equatable {
    case latest
    case list
    case inspect(editionID: String, id: String)

    func inspected(in reached: ReachedArtwork) -> ReachedArtwork.Plate? {
        guard case let .inspect(editionID, id) = self else { return nil }
        return reached.plates.first { $0.id == id && $0.editionID == editionID }
    }
}
