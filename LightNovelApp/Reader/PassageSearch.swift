import SwiftUI

struct PassageSearch {
    static func find(_ term: String, in edition: Edition) async -> [Int] {
        let query = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return [] }
        var matches = [Int]()
        for (index, passage) in edition.passages.enumerated() {
            if index.isMultiple(of: 128) {
                guard !Task.isCancelled else { return [] }
                await Task.yield()
            }
            if passage.anchor.quote.localizedStandardContains(query) { matches.append(index) }
        }
        return matches
    }
}

struct FindInBook: View {
    let edition: Edition
    let select: (Int, ReaderPlaceAction) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var completedQuery = ""
    @State private var matches: [Int] = []

    var body: some View {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        NavigationStack {
            List {
                TextField("Find in this book", text: $query)
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .submitLabel(.search)
                    .accessibilityIdentifier("find.query")
                if !term.isEmpty {
                    if completedQuery != term {
                        ProgressView("Searching")
                    } else if matches.isEmpty {
                        ContentUnavailableView.search(text: term)
                    } else {
                        ForEach(matches, id: \.self) { index in
                            let anchor = edition.passages[index].anchor
                            Button { select(index, .read) } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    if let chapter = edition.chapters.first(where: { $0.href == anchor.href }) {
                                        Text("\(chapter.title) · Passage \(index + 1)").font(.caption)
                                            .foregroundStyle(.secondary)
                                    } else {
                                        Text("Passage \(index + 1)").font(.caption).foregroundStyle(.secondary)
                                    }
                                    Text(anchor.quote).lineLimit(3)
                                }
                            }
                            .accessibilityIdentifier("find.passage.\(index)")
                            .contextMenu {
                                Button("Listen from here", systemImage: "play.fill") { select(index, .listen) }
                            }
                        }
                    }
                }
            }
            .navigationTitle("Find in book")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .task(id: term) {
                guard !term.isEmpty else {
                    matches = []
                    completedQuery = ""
                    return
                }
                do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
                let found = await PassageSearch.find(term, in: edition)
                guard !Task.isCancelled else { return }
                matches = found
                completedQuery = term
            }
        }
    }
}
