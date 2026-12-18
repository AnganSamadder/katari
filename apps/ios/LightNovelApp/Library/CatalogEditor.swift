import SwiftUI

struct CatalogEditor: View {
    let store: LibraryStore
    @State private var original: ShelfBook
    @State private var draft: ShelfBook
    @State private var lookup = false
    @State private var expanded = false
    @State private var saveFailed = false
    @FocusState private var editing: String?

    init(store: LibraryStore, book: ShelfBook) {
        self.store = store
        _original = State(initialValue: book)
        _draft = State(initialValue: book)
    }

    var body: some View {
        Section {
            field("Title", $draft.title)
            field("Author", $draft.author)
            if draft.learnedAuthor {
                Text("Author suggested from your other volumes.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            field("Series", $draft.information.series)
            field("Volume", $draft.information.volume)
            DisclosureGroup("Publication details", isExpanded: $expanded) {
                field("Subtitle", $draft.information.subtitle)
                field("Illustrator", $draft.information.illustrators)
                field("Translator", $draft.information.translators)
                field("Publisher", $draft.information.publisher)
                field("Published", $draft.information.published)
                field("ISBN", $draft.information.isbn)
                field("Subjects", Binding(
                    get: { draft.information.subjects.joined(separator: ", ") },
                    set: { draft.information.subjects = $0.components(separatedBy: ", ") }
                ))
                field("Description", $draft.information.summary)
                facts
            }
            Button("Save Metadata") {
                editing = nil
                _ = save(draft, jacket: nil)
            }
            .accessibilityIdentifier("details.save")
        } header: {
            Text("Edit details")
        }
        Section {
            Button("Find missing details", systemImage: "text.book.closed") {
                editing = nil
                lookup = true
            }
            .accessibilityIdentifier("details.lookup")
            .sheet(isPresented: $lookup) {
                CatalogLookup(book: draft, needsCover: draft.edition.coverResource == nil,
                              apply: save)
            }
            if store.coverRevision(for: draft.edition) != nil {
                Button("Remove matched cover") { store.removeMatchedCover(for: draft.edition) }
            }
            if store.editions.count > 1 {
                NavigationLink("Other editions") {
                    PairEditions(store: store, edition: draft.edition)
                }
            }
        } footer: {
            if let id = draft.workID {
                Text("Matched with Open Library · \(id)")
            }
        }
        .alert("Changes couldn’t be saved", isPresented: $saveFailed) {
            Button("OK") { store.dismissMessage() }
        } message: {
            Text("Your draft is still here. Please try again.")
        }
    }

    private func field(_ name: String, _ text: Binding<String>) -> some View {
        LabeledContent {
            TextField(name, text: text, prompt: Text("Add"), axis: .vertical)
                .multilineTextAlignment(.trailing)
                .lineLimit(1...5)
                .autocorrectionDisabled()
                .focused($editing, equals: name)
                .accessibilityLabel(name)
        } label: { Text(name) }
    }

    @ViewBuilder private var facts: some View {
        let info = draft.information
        if let type = info.publicationType { LabeledContent("Type", value: type) }
        if let source = info.source { LabeledContent("Source", value: source) }
        if let title = info.titleFileAs, title != draft.title { LabeledContent("Sort title", value: title) }
        if let author = info.authorFileAs, author != draft.author { LabeledContent("Sort author", value: author) }
        if !info.contributors.isEmpty { LabeledContent("Contributors", value: info.contributors.joined(separator: ", ")) }
        if !info.alternateTitles.isEmpty { LabeledContent("Other titles", value: info.alternateTitles.joined(separator: ", ")) }
        if !info.relatedTitles.isEmpty { LabeledContent("Related titles", value: info.relatedTitles.joined(separator: ", ")) }
        if !info.alternateAuthors.isEmpty { LabeledContent("Other credits", value: info.alternateAuthors.joined(separator: ", ")) }
        if !info.rights.isEmpty { LabeledContent("Rights", value: info.rights) }
        if !info.identifiers.isEmpty { LabeledContent("Identifiers", value: info.identifiers.joined(separator: "\n")) }
        LabeledContent("Edition ID", value: draft.id).font(.caption.monospaced()).textSelection(.enabled)
    }

    private func save(_ book: ShelfBook, jacket: Data?) -> Bool {
        guard store.saveCatalog(book, from: original, jacket: jacket) else {
            saveFailed = true
            return false
        }
        let updated = store.detailsBook(book.edition)
        original = updated
        draft = updated
        return true
    }
}

private struct PairEditions: View {
    let store: LibraryStore
    let edition: Edition
    @Environment(\.dismiss) private var dismiss
    @State private var search = ""

    var body: some View {
        let current = store.shelfBook(edition)
        let query = ShelfQuery(search)
        List {
            Section {
                option("Match automatically", selected: current.pairing == nil, action: .automatic)
                option("Keep separate", selected: current.pairing == current.id, action: .separate)
            } footer: {
                Text("Group translations of the same volume on one Shelf row. Each keeps its own place, bookmarks and voice.")
            }
            Section("Group with") {
                ForEach(store.editions.filter { $0.id != edition.id }) { other in
                    let book = store.shelfBook(other)
                    if book.matches(query) {
                        Button {
                            select(.with(other))
                        } label: {
                            HStack(spacing: 12) {
                                ShelfCover(book: book, store: store, width: 38)
                                VStack(alignment: .leading) {
                                    Text(book.title).foregroundStyle(.primary)
                                    Text([book.languageName, book.author].filter { !$0.isEmpty }.joined(separator: " · "))
                                        .font(.subheadline).foregroundStyle(.secondary)
                                }
                                Spacer()
                                if current.pairing != nil, current.pairing == book.pairing {
                                    Image(systemName: "checkmark").accessibilityLabel("Grouped")
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .searchable(text: $search, prompt: "Title, series or author")
        .navigationTitle("Other editions")
    }

    private func option(_ title: String, selected: Bool, action: LibraryStore.Pairing) -> some View {
        Button {
            select(action)
        } label: {
            HStack {
                Text(title)
                Spacer()
                if selected { Image(systemName: "checkmark") }
            }
        }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func select(_ action: LibraryStore.Pairing) {
        if store.setPairing(action, for: edition) { dismiss() }
    }
}
