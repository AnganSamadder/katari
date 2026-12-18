import AVFoundation
import SwiftUI

@MainActor
struct BookDetails: View {
    let store: LibraryStore
    let edition: Edition
    let position: Int?
    let open: (ShelfDestination) -> Void
    let applyVoice: (String?) -> Void
    let remove: () throws -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var voices: [AVSpeechSynthesisVoice] = []
    @State private var confirmRemoval = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                let book = store.detailsBook(edition)
                Section {
                    HStack(spacing: 16) {
                        ShelfCover(book: book, store: store, width: 58)
                        VStack(alignment: .leading, spacing: 5) {
                            if let position {
                                SavedPassagePreview(edition: edition, position: position, placement: .details)
                            } else {
                                let caption = book.shelfTitle(under: nil).caption
                                Text(verbatim: caption.isEmpty ? book.title : caption).font(.headline)
                            }
                            Text(verbatim: [book.author, book.languageName].filter { !$0.isEmpty }.joined(separator: " · "))
                                .font(.subheadline).foregroundStyle(ShelfContextInk())
                        }
                    }
                    .padding(.vertical, 4)
                    ShelfBookActions(resuming: position != nil, canListen: !edition.passages.isEmpty, placement: .details,
                                     read: { open(.reader) }, listen: { open(.player) })
                        .labelStyle(DetailActionLabel())
                    if let position {
                        Menu {
                            Button { open(.readFromBeginning) } label: {
                                Text("Read from Beginning")
                                if position > 0 { Text("Jump Back undoes this restart") }
                                Image(systemName: "book")
                            }
                            .accessibilityIdentifier("details.readFromBeginning")
                            Button { open(.listenFromBeginning) } label: {
                                Text("Listen from Beginning")
                                if position > 0 { Text("Your place updates as you listen") }
                                Image(systemName: "headphones")
                            }
                            .accessibilityIdentifier("details.listenFromBeginning")
                        } label: {
                            HStack {
                                Label("Start from Beginning", systemImage: "arrow.counterclockwise")
                                    .labelStyle(DetailActionLabel())
                                Spacer(minLength: 0)
                                Image(systemName: "chevron.down")
                                    .font(.footnote.weight(.semibold))
                                    .accessibilityHidden(true)
                            }
                            .font(.callout)
                            .foregroundStyle(Color("ControlAccent"))
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .accessibilityHint("Choose whether to read or listen from the beginning")
                        .accessibilityIdentifier("details.start")
                    }
                }
                CatalogEditor(store: store, book: book)
                if !edition.passages.isEmpty {
                    Section("Voice") {
                        Picker("Reading voice", selection: Binding(get: { store.voice(in: edition) }, set: { selectVoice($0) })) {
                            Text("Device default").tag(nil as String?)
                            ForEach(voices, id: \.identifier) { voice in
                                Text("\(voice.name) · \(voice.language)")
                                    .accessibilityIdentifier("details.voice.choice." + voice.identifier)
                                    .tag(Optional(voice.identifier))
                            }
                            if let saved = store.voice(in: edition), !voices.contains(where: { $0.identifier == saved }) {
                                Text("Saved voice unavailable").tag(Optional(saved))
                            }
                        }
                        .pickerStyle(.menu)
                        .accessibilityIdentifier("details.voice")
                    }
                    .onAppear(perform: refreshVoices)
                    .onReceive(NotificationCenter.default.publisher(for: AVSpeechSynthesizer.availableVoicesDidChangeNotification)
                        .receive(on: RunLoop.main)) { _ in refreshVoices() }
                }
                if !store.collections.isEmpty {
                    Section("Collections") {
                        ForEach(store.collections) { collection in
                            Toggle(collection.name, isOn: Binding(
                                get: { collection.editionIDs.contains(edition.id) },
                                set: { _ in store.toggleMembership(edition, in: collection) }
                            ))
                        }
                    }
                }
                Section {
                    Button("Remove Book", role: .destructive) { confirmRemoval = true }
                }
            }
            .navigationTitle(store.title(for: edition))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .alert("Remove \(store.title(for: edition))?", isPresented: $confirmRemoval) {
                Button("Remove Book", role: .destructive) {
                    do { try remove() }
                    catch { self.error = "The book could not be removed. Please try again." }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This deletes the imported EPUB, its reading position, bookmarks, local edits, voice override, and collection memberships. The source file in Files is kept.")
                if !AudiobookLibrary.shared.entries(for: edition).isEmpty || AudiobookLibrary.shared.pending(for: edition) != nil {
                    Text("Offline audio is removed. Approved requests keep running. Import the same EPUB again to manage your recordings. For recordings from your Mac, import the .katariaudio file again too.")
                }
            }
            .alert("Library", isPresented: Binding(
                get: { error != nil || store.message != nil },
                set: { if !$0 { error = nil; store.dismissMessage() } }
            )) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(error ?? store.message ?? "")
            }
        }
    }

    private func selectVoice(_ id: String?) {
        guard id != store.voice(in: edition) || AudiobookLibrary.shared.selected(for: edition) != nil else { return }
        if let id {
            refreshVoices()
            guard voices.contains(where: { $0.identifier == id }) else {
                error = "This voice is no longer available. Choose another reading voice."
                return
            }
        }
        applyVoice(id)
    }

    private func refreshVoices() {
        voices = PlaybackCoordinator.voiceChoices(language: edition.language)
    }

    // Each action needs its own icon and title, independent of Form's icon column.
    private struct DetailActionLabel: LabelStyle {
        func makeBody(configuration: Configuration) -> some View {
            HStack(spacing: 8) {
                configuration.icon.frame(minWidth: 22).accessibilityHidden(true)
                configuration.title.fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

struct ShelfBookActions: View {
    enum Placement: String { case shelf, details }

    let resuming: Bool
    let canListen: Bool
    let placement: Placement
    let read: () -> Void
    let listen: () -> Void

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: placement == .details ? 10 : 24) { buttons(sideBySide: true) }
                .fixedSize(horizontal: placement == .shelf, vertical: false)
            VStack(alignment: .leading, spacing: 2) { buttons(sideBySide: false) }
        }
        .font(.callout.weight(.semibold))
        .buttonStyle(.plain)
        .foregroundStyle(Color("ControlAccent"))
        .multilineTextAlignment(.leading)
    }

    @ViewBuilder private func buttons(sideBySide: Bool) -> some View {
        action(resuming ? "Continue Reading" : "Read", symbol: "book", sideBySide: sideBySide, perform: read)
            .accessibilityIdentifier(placement.rawValue + ".read")
        if canListen {
            if placement == .details, sideBySide { Divider().frame(height: 22) }
            action(resuming ? "Continue Listening" : "Listen", symbol: "headphones", sideBySide: sideBySide, perform: listen)
                .accessibilityIdentifier(placement.rawValue + ".listen")
        }
    }

    private func action(_ title: LocalizedStringKey, symbol: String, sideBySide: Bool, perform: @escaping () -> Void) -> some View {
        let expanded = placement == .details
        return Button(action: perform) {
            Label(title, systemImage: symbol)
                .fixedSize(horizontal: expanded && sideBySide, vertical: true)
                .frame(minWidth: 44, maxWidth: expanded ? .infinity : nil, minHeight: expanded ? 50 : 44,
                       alignment: expanded && sideBySide ? .center : .leading)
                .contentShape(Rectangle())
        }
    }
}

@MainActor
struct CollectionDetails: View {
    let store: LibraryStore
    let collection: ShelfCollection?
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var confirming = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                TextField("Name", text: $name)
                if collection != nil {
                    Button("Delete Collection", role: .destructive) { confirming = true }
                }
            }
            .navigationTitle(collection == nil ? "New Collection" : "Edit Collection")
            .onAppear { name = collection?.name ?? "" }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        do {
                            try store.saveCollection(collection, name: name)
                            dismiss()
                        } catch {
                            self.error = (error as? LocalizedError)?.errorDescription
                                ?? "The collection could not be saved. Please try again."
                        }
                    }
                }
            }
            .alert("Delete Collection?", isPresented: $confirming) {
                Button("Delete Collection", role: .destructive) {
                    if let collection {
                        do {
                            try store.deleteCollection(collection)
                            dismiss()
                        } catch {
                            self.error = "The collection could not be deleted. Please try again."
                        }
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("The books in this collection will stay on your Shelf.")
            }
            .alert("Collection", isPresented: Binding(
                get: { error != nil },
                set: { if !$0 { error = nil } }
            )) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(error ?? "")
            }
        }
    }
}
