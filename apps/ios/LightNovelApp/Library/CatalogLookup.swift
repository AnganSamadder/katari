import SwiftUI

/// Nothing leaves the device until Search is tapped. Choosing a result opens
/// a review so the reader can inspect additions before changing their library.
struct CatalogLookup: View {
    let book: ShelfBook
    let needsCover: Bool
    let apply: (ShelfBook, Data?) -> Bool
    @Environment(\.dismiss) private var dismiss
    @State private var term: String
    @State private var author: String
    @State private var query: Query?
    @State private var matches: [OpenLibrary.Match]?
    @State private var error: String?
    @FocusState private var editing: Bool

    private struct Query: Equatable {
        let term: String
        let author: String
    }

    init(book: ShelfBook, needsCover: Bool, apply: @escaping (ShelfBook, Data?) -> Bool) {
        self.book = book
        self.needsCover = needsCover
        self.apply = apply
        let title = book.title == "Untitled" ? "" : book.title
        _term = State(initialValue: book.information.isbn.isEmpty ? title : book.information.isbn)
        _author = State(initialValue: book.author)
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    TextField("Title or ISBN", text: $term)
                        .textInputAutocapitalization(.words)
                        .accessibilityIdentifier("catalog.lookup.term")
                    if BookInformation.isbn(term) == nil {
                        TextField("Author (optional)", text: $author)
                            .accessibilityIdentifier("catalog.lookup.author")
                    }
                    if book.language.count == 2 {
                        LabeledContent("Edition language", value: book.languageName)
                    }
                    Button {
                        editing = false
                        error = nil
                        matches = nil
                        query = Query(term: term, author: author)
                    } label: {
                        HStack {
                            Label("Search Open Library", systemImage: "magnifyingglass")
                            if query != nil { Spacer(); ProgressView() }
                        }
                    }
                    .disabled(query != nil || term.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("catalog.lookup.search")
                } footer: {
                    Text("Search sends the fields shown here to Open Library. Your EPUB, reading history and notes stay on this device.")
                }
                .focused($editing)
                .autocorrectionDisabled()
                if let error {
                    Text(error).foregroundStyle(.secondary)
                } else if let matches {
                    if matches.isEmpty {
                        ContentUnavailableView("No matches", systemImage: "book.closed",
                                               description: Text("Try the title without the subtitle or author."))
                    } else {
                        Section("Best match") {
                            row(matches[0]).accessibilityIdentifier("catalog.lookup.best")
                        }
                        if matches.count > 1 {
                            Section("Other matches") { ForEach(matches.dropFirst()) { row($0) } }
                        }
                    }
                }
            }
            .navigationTitle("Find book details")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
            .onChange(of: term) { resetResults() }
            .onChange(of: author) { resetResults() }
            .task(id: query) {
                guard let current = query else { return }
                do {
                    let response = try await OpenLibrary.search(titleOrISBN: current.term, author: current.author, for: book)
                    guard !Task.isCancelled, current == query else { return }
                    matches = response
                } catch {
                    guard !Task.isCancelled, current == query else { return }
                    self.error = "Open Library couldn’t be reached. Check your connection or try again later."
                }
                query = nil
            }
        }
    }

    private func resetResults() {
        matches = nil
        error = nil
        query = nil
    }

    private func row(_ match: OpenLibrary.Match) -> some View {
        NavigationLink {
            MatchReview(book: book, match: match, needsCover: needsCover) { edited, cover in
                guard apply(edited, cover) else { return }
                dismiss()
            }
        } label: {
            VStack(alignment: .leading, spacing: 5) {
                Text(match.title).font(.headline)
                if !match.author.isEmpty { Text(match.author) }
                let info = match.information
                let series = [info.series, info.volume.isEmpty ? "" : "Vol. \(info.volume)"]
                    .filter { !$0.isEmpty }.joined(separator: " · ")
                if !series.isEmpty { Text(series).font(.subheadline.weight(.medium)) }
                let imprint = [match.information.publisher, match.information.published]
                    .filter { !$0.isEmpty }.joined(separator: " · ")
                if !imprint.isEmpty { Text(imprint).font(.subheadline).foregroundStyle(.secondary) }
            }
            .padding(.vertical, 4)
        }
    }
}

private struct MatchReview: View {
    let book: ShelfBook
    let match: OpenLibrary.Match
    let needsCover: Bool
    let use: (ShelfBook, Data?) -> Void
    @State private var loading = false
    @State private var jacket: Data?
    @State private var unavailable = false

    var body: some View {
        let updated = match.fillingGaps(in: book)
        let before = book.information
        let after = updated.information
        let mismatch = !before.volume.isEmpty && !match.information.volume.isEmpty && before.volume != match.information.volume
        Form {
            Section {
                Text(match.title).font(.title3.bold())
                if !match.author.isEmpty { Text(match.author) }
                if !match.information.isbn.isEmpty {
                    LabeledContent("Edition ISBN", value: match.information.isbn)
                } else if match.missingPrinting {
                    Text("No matching printing was found. Only details shared by the work are available.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if mismatch {
                    Label("This result is for volume \(match.information.volume). Your book is volume \(before.volume).",
                          systemImage: "exclamationmark.triangle")
                }
            }
            if !mismatch {
                Section {
                    added("Title", book.title, updated.title)
                    if !updated.learnedAuthor {
                        added("Author", book.learnedAuthor ? "" : book.author, updated.author)
                    }
                    added("Subtitle", before.subtitle, after.subtitle)
                    added("Series", before.series, after.series)
                    added("Volume", before.volume, after.volume)
                    added("Publisher", before.publisher, after.publisher)
                    added("Published", before.published, after.published)
                    added("ISBN", before.isbn, after.isbn)
                    added("Subjects", before.subjects.joined(separator: ", "), after.subjects.joined(separator: ", "))
                    LabeledContent("Open Library", value: match.id)
                } header: {
                    Text("Add to this edition")
                } footer: {
                    Text("Existing details and your edits are kept. Matching translations can share a row on your Shelf.")
                }
                if needsCover, let id = match.coverID {
                    Section {
                        if let jacket, let image = UIImage(data: jacket) {
                            Image(uiImage: image).resizable().scaledToFit().frame(maxHeight: 220)
                                .frame(maxWidth: .infinity).accessibilityLabel("Cover preview")
                            Button("Leave out cover") { self.jacket = nil }
                        } else if unavailable {
                            Text("The cover is unavailable. You can still use the details.").foregroundStyle(.secondary)
                        } else if loading {
                            ProgressView("Loading cover…")
                        } else {
                            Button("Preview and include cover", systemImage: "photo") { loading = true }
                        }
                    } footer: {
                        Text("Preview requests this cover from Open Library by its cover number.")
                    }
                    .task(id: loading) {
                        guard loading else { return }
                        do {
                            let data = try await OpenLibrary.cover(id)
                            guard !Task.isCancelled else { return }
                            jacket = data
                        } catch {
                            if !Task.isCancelled { unavailable = true }
                        }
                        loading = false
                    }
                }
                Button("Save match") { use(updated, jacket) }.disabled(loading)
            }
        }
        .navigationTitle("Review match")
        .navigationBarTitleDisplayMode(.inline)
    }

    @ViewBuilder private func added(_ label: String, _ before: String, _ after: String) -> some View {
        if before != after {
            LabeledContent(label, value: after)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text(verbatim: label))
                .accessibilityValue(Text(verbatim: after))
                .accessibilityIdentifier("catalog.match.\(label.lowercased())")
        }
    }
}
