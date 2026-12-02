import SwiftUI

struct PassageBookmarks: View {
    let edition: Edition
    let store: LibraryStore
    let book: ReaderBook
    let select: (Int, ReaderPlaceAction) -> Void
    @State private var recovery: AnchorRecovery?
    @State private var recoveredIndex: Int?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let current = book.player?.position ?? store.position(in: edition)
        let bookmarks = store.bookmarks(in: edition).filter { edition.passages.indices.contains($0) }
        let unresolved = store.bookmarkRecoveries(in: edition).filter { $0.resolution == .unresolved }
        NavigationStack {
            List {
                if edition.passages.indices.contains(current) {
                    Section("Current passage") {
                        let quote = edition.passages[current].anchor.quote
                        NavigationLink(value: quote) {
                            Text(quote).lineLimit(3, reservesSpace: true)
                        }
                        .accessibilityIdentifier("bookmarks.current-passage")
                        Button("Bookmark this passage", systemImage: "bookmark") {
                            if !store.bookmarks(in: edition).contains(current) { store.toggleBookmark(current, in: edition) }
                        }
                        .accessibilityIdentifier("bookmarks.add")
                        .disabled(bookmarks.contains(current))
                    }
                }
                Section("Saved passages") {
                    ForEach(Array(unresolved.enumerated()), id: \.offset) { _, item in
                        Button {
                            recovery = item
                        } label: {
                            VStack(alignment: .leading) {
                                Text("Recover saved bookmark")
                                switch item.location {
                                case let .anchor(anchor): Text(anchor.quote).font(.caption).lineLimit(2)
                                case let .missingLegacyIndex(index): Text("Saved index \(index)").font(.caption)
                                }
                            }
                        }
                    }
                    if bookmarks.isEmpty && unresolved.isEmpty { Text("No bookmarks").foregroundStyle(.secondary) }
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
            .navigationDestination(for: String.self) { quote in
                ScrollView {
                    Text(quote)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding()
                }
                .navigationTitle("Passage")
                .navigationBarTitleDisplayMode(.inline)
            }
            .navigationTitle("Bookmarks")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .sheet(item: $recovery, onDismiss: {
                guard let index = recoveredIndex else { return }
                recoveredIndex = nil
                select(index, .read)
            }) { item in
                NavigationStack {
                    RecoverySheet(store: store, edition: edition, recovery: item) { index in
                        recoveredIndex = index
                        recovery = nil
                    }
                }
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
