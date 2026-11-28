import SwiftUI

struct PassageBookmarks: View {
    let edition: Edition
    let store: LibraryStore
    let book: ReaderBook
    let select: (Int, ReaderPlaceAction) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let current = book.player?.position ?? store.position(in: edition)
        let bookmarks = store.bookmarks(in: edition).filter { edition.passages.indices.contains($0) }
        NavigationStack {
            List {
                if edition.passages.indices.contains(current) {
                    Section("Current passage") {
                        Text(edition.passages[current].anchor.quote)
                        Button("Bookmark this passage", systemImage: "bookmark") {
                            if !store.bookmarks(in: edition).contains(current) { store.toggleBookmark(current, in: edition) }
                        }
                        .accessibilityIdentifier("bookmarks.add")
                        .disabled(bookmarks.contains(current))
                    }
                }
                Section("Saved passages") {
                    if bookmarks.isEmpty { Text("No bookmarks").foregroundStyle(.secondary) }
                    ForEach(bookmarks, id: \.self) { index in
                        let anchor = edition.passages[index].anchor
                        Button { select(index, .read) } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                if let chapter = edition.chapters.first(where: { $0.href == anchor.href }) {
                                    Text(chapter.title).font(.caption).foregroundStyle(.secondary)
                                }
                                Text(anchor.quote).lineLimit(3)
                            }
                        }
                        .accessibilityIdentifier("bookmarks.passage.\(index)")
                        .contextMenu {
                            Button("Listen from here", systemImage: "play.fill") { select(index, .listen) }
                            removeButton(index)
                        }
                        .swipeActions { removeButton(index) }
                    }
                }
            }
            .navigationTitle("Bookmarks")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .alert("Bookmarks", isPresented: Binding(
                get: { store.message != nil }, set: { if !$0 { store.dismissMessage() } }
            )) { Button("OK") {} } message: { Text(store.message ?? "") }
        }
    }

    private func removeButton(_ index: Int) -> some View {
        Button("Remove bookmark", systemImage: "bookmark.slash", role: .destructive) {
            if store.bookmarks(in: edition).contains(index) { store.toggleBookmark(index, in: edition) }
        }
    }
}
