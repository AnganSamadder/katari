import Foundation

/// Read the publisher's roles instead of treating every name as an author.
struct EPUBMetadata {
    let title: String
    let author: String
    let language: String
    let information: BookInformation

    init(_ metadata: EPUBElement) {
        let nodes = metadata.elements.flatMap { ["dc-metadata", "x-metadata"].contains($0.name) ? $0.elements : [$0] }
        var info = BookInformation()
        func values(_ name: String) -> [String] {
            nodes.filter { $0.name == name }.map(\.metadataText).uniqueNames
        }
        func legacy(_ name: String) -> String {
            nodes.first { $0.name == "meta" && $0.attributes["name"]?.lowercased() == name }?
                .attributes["content"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        }
        let byTarget = Dictionary(grouping: nodes.filter { $0.name == "meta" && $0.attributes["refines"] != nil }) {
            String(($0.attributes["refines"] ?? "").dropFirst())
        }
        func refinements(_ node: EPUBElement, _ property: String) -> [String] {
            guard let id = node.attributes["id"], let properties = byTarget[id] else { return [] }
            return properties.filter { $0.attributes["property"] == property }.map(\.metadataText)
        }
        func fileAs(_ node: EPUBElement) -> String? {
            let value = refinements(node, "file-as").first ?? node.attributes["opf:file-as"] ?? node.attributes["file-as"]
            guard let name = value?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return nil }
            return name
        }
        let titles = nodes.filter { $0.name == "title" && !$0.trimmedText.isEmpty }
        let main = titles.first { refinements($0, "title-type").contains("main") }
            ?? titles.first { refinements($0, "title-type").isEmpty } ?? titles.first
        title = main?.metadataText ?? "Untitled"
        info.publisherTitle = title
        info.titleFileAs = main.flatMap(fileAs)
        let tag = (values("language").first { $0.lowercased() != "und" } ?? "und")
            .replacingOccurrences(of: "_", with: "-")
        language = Locale.canonicalLanguageIdentifier(from: tag)
        info.subtitle = titles.first { $0 !== main && refinements($0, "title-type").contains("subtitle") }?.metadataText ?? ""
        // Only the work title and its own alternate scripts establish identity.
        // Collection, subtitle and edition names are searchable without pairing books.
        let aliases = titles.filter { $0 === main || refinements($0, "title-type").contains("main") }
        info.alternateTitles = (aliases.filter { $0 !== main }.map(\.metadataText)
            + aliases.flatMap { refinements($0, "alternate-script") }).uniqueNames
        let related = titles.filter { node in !aliases.contains { node === $0 } }
        info.relatedTitles = (related.map(\.metadataText) + related.flatMap { refinements($0, "alternate-script") })
            .filter { $0 != info.subtitle }.uniqueNames

        var authors: [String] = []
        var uncredited: [String] = []
        var illustrators: [String] = []
        var translators: [String] = []
        for person in nodes where person.name == "creator" || person.name == "contributor" {
            let name = person.metadataText
            guard !name.isEmpty else { continue }
            let explicit = [person.attributes["opf:role"], person.attributes["role"]].compactMap { $0 }
            let roles = (refinements(person, "role") + explicit).uniqueNames
            if roles.isEmpty, person.name == "creator" {
                uncredited.append(name)
                info.alternateAuthors += refinements(person, "alternate-script")
            } else if roles.isEmpty {
                info.contributors.append(name)
            }
            for role in roles {
                switch role.lowercased() {
                case "aut", "author":
                    authors.append(name)
                    info.alternateAuthors += refinements(person, "alternate-script")
                case "ill", "illustrator", "art", "artist": illustrators.append(name)
                case "trl", "translator": translators.append(name)
                default: info.contributors.append("\(name) (\(role))")
                }
            }
        }
        let names = (authors.isEmpty ? uncredited : authors).uniqueNames
        // A composite credit may also list one of its creators separately.
        let combined = Set(names.flatMap { name -> [String] in
            let parts = name.components(separatedBy: " and ")
            return parts.count > 1 ? parts.map { $0.lowercased() } : []
        })
        author = names.filter { !combined.contains($0.lowercased()) }.joined(separator: ", ")
        if let first = names.first {
            info.authorFileAs = nodes.first {
                ($0.name == "creator" || $0.name == "contributor") && $0.metadataText == first
            }.flatMap(fileAs)
        }
        info.illustrators = illustrators.uniqueNames.joined(separator: ", ")
        info.translators = translators.uniqueNames.joined(separator: ", ")
        if !authors.isEmpty { info.contributors += uncredited.filter { !names.contains($0) } }
        info.contributors = info.contributors.uniqueNames

        let collections = nodes.filter { $0.attributes["property"] == "belongs-to-collection" && !$0.trimmedText.isEmpty }
        let series = collections.first { refinements($0, "collection-type").contains("series") }
            ?? collections.first { refinements($0, "collection-type").isEmpty }
        if let series {
            info.series = series.metadataText
            info.alternateSeries = refinements(series, "alternate-script").uniqueNames
            info.volume = refinements(series, "group-position").compactMap(BookInformation.normalizedVolume).first ?? ""
        }
        if info.series.isEmpty { info.series = legacy("calibre:series") }
        if info.series.isEmpty {
            info.series = titles.first { refinements($0, "title-type").contains("collection") }?.metadataText ?? ""
        }
        if info.volume.isEmpty, info.series == legacy("calibre:series") {
            info.volume = BookInformation.normalizedVolume(legacy("calibre:series_index")) ?? ""
        }
        info.publisher = values("publisher").joined(separator: ", ")
        info.publicationType = values("type").first
        info.source = values("source").first
        let dates = nodes.filter { $0.name == "date" && !$0.trimmedText.isEmpty }
        func event(_ date: EPUBElement) -> String? { date.attributes["opf:event"] ?? date.attributes["event"] }
        info.published = (dates.first { event($0)?.lowercased() == "publication" }
            ?? dates.first { event($0) == nil })?.metadataText ?? ""
        info.rights = values("rights").joined(separator: "\n")
        info.subjects = values("subject")
        info.identifiers = values("identifier")
        let isbns = info.identifiers.compactMap(BookInformation.isbn)
        info.isbn = isbns.first { $0.count == 13 } ?? isbns.first ?? ""
        // Descriptions are often escaped HTML. Keep them plain and never load their linked resources.
        info.summary = (values("description").first ?? "")
            .replacingOccurrences(of: #"(?i)<(?:br|/p|/div)\b[^>]*>"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: "&amp;", with: "&").replacingOccurrences(of: "&nbsp;", with: " ")
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        information = info
    }
}

private extension EPUBElement {
    var metadataText: String { text.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
}

private extension Sequence where Element == String {
    var uniqueNames: [String] {
        var seen: Set<String> = []
        return filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
    }
}
