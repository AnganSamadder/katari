import Foundation

/// An invalid v1 offset retains its identity until the reader chooses a chapter.
enum SavedBookLocation: Codable, Hashable {
    case anchor(BookAnchor)
    case missingLegacyIndex(Int)

    init(index: Int, in edition: Edition) {
        if edition.passages.indices.contains(index) {
            self = .anchor(edition.passages[index].anchor)
        } else {
            self = .missingLegacyIndex(index)
        }
    }
}

enum AnchorResolution: Equatable {
    case exact(Int)
    case contextual(Int)
    case unresolved

    var index: Int? {
        switch self {
        case .exact(let index), .contextual(let index): index
        case .unresolved: nil
        }
    }
}

struct AnchorRecovery: Equatable, Identifiable {
    var id: SavedBookLocation { location }

    enum Target: Equatable {
        case position
        case bookmark
    }

    let editionID: String
    let target: Target
    let location: SavedBookLocation
    let resolution: AnchorResolution
}

/// Hrefs scope text recovery to the same publisher document. Repeated quotes
/// within it can only be restored by their exact locator or reader confirmation.
final class AnchorIndex {
    private struct Context: Hashable {
        let href: String
        let quote: String

        init(_ anchor: BookAnchor) {
            href = anchor.href
            quote = anchor.quote.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }
    }

    private let editionID: String
    // A negative index records multiple matches for the same key.
    private var exact: [BookAnchor: Int] = [:]
    // A previous index may have split a publisher ruby into two shorter passages.
    private lazy var anchorsBySelector = Dictionary(grouping: exact.keys, by: \.selector)
    // Most editions only need exact matches. Normalize quotes on the first miss.
    private lazy var contextual: [Context: Int] = {
        var matches: [Context: Int] = [:]
        for (anchor, index) in exact {
            let context = Context(anchor)
            if !context.href.isEmpty && !context.quote.isEmpty {
                matches[context] = matches[context] == nil ? index : -1
            }
        }
        return matches
    }()

    init(_ edition: Edition) {
        editionID = edition.id
        for (index, passage) in edition.passages.enumerated() {
            let anchor = passage.anchor
            guard anchor.editionID == edition.id, anchor.version == 1 else { continue }
            exact[anchor] = exact[anchor] == nil ? index : -1
        }
    }

    func resolve(_ location: SavedBookLocation) -> AnchorResolution {
        guard case .anchor(let anchor) = location, anchor.editionID == editionID,
              anchor.version == 1 else { return .unresolved }
        if let match = exact[anchor] {
            return match >= 0 ? .exact(match) : .unresolved
        }
        // A merged passage still has the original block, UTF-16 offset and text.
        // Check those before a document-wide quote that might occur elsewhere.
        if anchor.offset >= 0, anchor.length > 0, anchor.length == anchor.quote.utf16.count {
            var containing: Int?
            for candidate in anchorsBySelector[anchor.selector] ?? [] where candidate.href == anchor.href
                && candidate.spineIndex == anchor.spineIndex && candidate.length > anchor.length
                && candidate.offset >= 0 && candidate.offset <= anchor.offset {
                let offset = anchor.offset - candidate.offset
                guard offset <= candidate.length - anchor.length else { continue }
                let text = candidate.quote as NSString
                guard text.length == candidate.length,
                      text.substring(with: NSRange(location: offset, length: anchor.length)) == anchor.quote else { continue }
                guard containing == nil, let index = exact[candidate], index >= 0 else { return .unresolved }
                containing = index
            }
            if let containing { return .contextual(containing) }
        }
        if let match = contextual[Context(anchor)], match >= 0 {
            return .contextual(match)
        }
        return .unresolved
    }
}
