import AVFoundation
import SwiftUI

@MainActor
struct BookDetails: View {
    let store: LibraryStore
    let edition: Edition
    let actions: ShelfBookActions
    let applyVoice: (String?) -> Void
    let remove: () throws -> Void

    @Environment(\.dismiss) private var dismiss
    private enum MetadataField: Hashable { case title, author, series }
    @FocusState private var editingMetadata: MetadataField?
    @State private var title = ""
    @State private var author = ""
    @State private var series = ""
    @State private var voices: [AVSpeechSynthesisVoice] = []
    @State private var confirmRemoval = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    actions
                    LabeledContent("Language", value: edition.language)
                    LabeledContent("Edition", value: edition.id)
                        .font(.footnote)
                }
                Section("Display Metadata") {
                    TextField("Title", text: $title).focused($editingMetadata, equals: .title)
                    TextField("Author", text: $author).focused($editingMetadata, equals: .author)
                    TextField("Series", text: $series).focused($editingMetadata, equals: .series)
                    Button("Save Metadata") {
                        editingMetadata = nil
                        store.updateMetadata(for: edition, title: title, author: author, series: series)
                    }
                }
                if !edition.passages.isEmpty {
                    Section("Voice") {
                        Picker("Reading voice", selection: Binding(get: { store.voice(in: edition) }, set: selectVoice)) {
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
            .onAppear {
                title = store.title(for: edition)
                author = store.author(for: edition)
                series = store.series(for: edition)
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
}

struct ShelfBookActions: View {
    let resuming: Bool
    let canListen: Bool
    let prefix: String
    let read: () -> Void
    let listen: () -> Void

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack { buttons }
            VStack(alignment: .leading) { buttons }
        }
        .buttonStyle(.bordered)
        .controlSize(.large)
    }

    @ViewBuilder private var buttons: some View {
        Button(resuming ? "Continue Reading" : "Read", systemImage: "book", action: read)
            .frame(minHeight: 44)
            .accessibilityIdentifier(prefix + ".read")
        if canListen {
            Button(resuming ? "Continue Listening" : "Listen", systemImage: "headphones", action: listen)
                .frame(minHeight: 44)
                .accessibilityIdentifier(prefix + ".listen")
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
