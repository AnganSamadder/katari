import SwiftUI
import UniformTypeIdentifiers

@MainActor
struct ShelfView: View {
    @Bindable var store: LibraryStore
    let playback: BookPlaybackSession

    @State private var showingSettings = false
    @State private var picking = false
    @State private var preparation: Task<Void, Never>?
    @State private var updateNotice: String?
    @State private var modeEditionID: String?
    @State private var readingMode = ReadingMode.illustrated
    @State private var reading: ReaderDestination?
    @State private var readingAfterPlayback: ReaderDestination?
    @State private var recovery: ResumeRecovery?
    @State private var confirmedRecovery: ResumeRecovery?
    @State private var listening: Edition?
    @AppStorage("audio.private") private var privateLockScreen = true
    @State private var details: Edition?
    @State private var openAfterDetails: (edition: Edition, destination: ShelfDestination)?
    @FocusState private var searching: Bool
    @State private var collectionEditor: CollectionEditor?
    @State private var batch: [ImportResult] = []
    @State private var showingResults = false
    @State private var resultsWaiting = false
    @State private var pendingDetails: Edition?
    @State private var importing: String?
    @State private var error: String?
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 24) {
                header
                if !store.editions.isEmpty || !store.collections.isEmpty {
                    organization
                }
                if showsFirstBook {
                    emptyShelf
                } else if store.visibleEditions.isEmpty {
                    ContentUnavailableView(
                        store.searchText.isEmpty ? "Empty collection" : "No matching books",
                        systemImage: store.searchText.isEmpty ? "books.vertical" : "magnifyingglass"
                    )
                } else {
                    ForEach(store.visibleEditions) { edition in
                        bookRow(edition)
                    }
                }
            }
            .padding(24)
            .frame(maxWidth: 760)
            .frame(maxWidth: .infinity)
            .scrollTargetLayout()
        }
        .safeAreaInset(edge: .bottom) {
            if let book = store.currentShelfBook { currentBookBar(book) }
        }
        .disabled(preparation != nil)
        .overlay {
            if preparation != nil {
                VStack {
                    ProgressView("Updating reading copy…")
                    Button("Cancel", action: cancelPreparation)
                }
                .padding()
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            }
        }
        .onDisappear(perform: cancelPreparation)
        .onChange(of: canPresentResults) { _, ready in
            if ready {
                resultsWaiting = false
                showingResults = true
            }
        }
        .navigationTitle("Shelf")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("Settings", systemImage: "gearshape") { showingSettings = true }
                    .accessibilityIdentifier("shelf.settings")
                    .disabled(preparation != nil)
            }
        }
        .sheet(isPresented: $showingSettings) { ShelfSettings(store: store) }
        .scrollPosition(id: $store.shelfPosition)
        .background(Color(readerHex: palette.surface))
        .fileImporter(isPresented: $picking, allowedContentTypes: [.epub], allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls): startImport(urls)
            case .failure(let failure):
                if !Self.isCancellation(failure) { error = "Files could not provide the selected EPUBs. Choose them again." }
            }
        }
        .fullScreenCover(item: $reading, onDismiss: returnToShelf) { destination in
            EPUBReader(edition: destination.edition, store: store, openingPosition: destination.position,
                       mode: $readingMode, playback: playback)
        }
        .sheet(item: $recovery, onDismiss: {
            guard let request = confirmedRecovery else { return }
            confirmedRecovery = nil
            present(request.edition, destination: request.destination)
        }) { request in
            NavigationStack {
                RecoverySheet(store: store, edition: request.edition, recovery: request.location) { _ in
                    confirmedRecovery = request
                    recovery = nil
                }
            }
        }
        .sheet(item: $listening, onDismiss: {
            if let destination = readingAfterPlayback {
                readingAfterPlayback = nil
                reading = destination
            } else { returnToShelf() }
        }) { edition in
            if let player = playback.existingPlayer(for: edition) {
                PlaybackPanel(edition: edition, store: store, player: player) { position in
                    if readingMode == .artOnly { readingMode = .illustrated }
                    readingAfterPlayback = ReaderDestination(edition: edition, position: position)
                    listening = nil
                }
            }
        }
        .sheet(item: $details, onDismiss: {
            guard let request = openAfterDetails else { return }
            openAfterDetails = nil
            open(request.edition, destination: request.destination)
        }) { edition in
            let resuming = store.shelfResumePosition(in: edition) != nil
            let actions = bookActions(edition, resuming: resuming, prefix: "details") { destination in
                openAfterDetails = (edition, destination)
                details = nil
            }
            BookDetails(store: store, edition: edition, actions: actions, applyVoice: { id in
                playback.setBookVoice(id, for: edition, store: store)
            }, remove: {
                try store.remove(edition)
                if playback.player?.edition.id == edition.id { playback.close() }
                details = nil
            })
        }
        .sheet(item: $collectionEditor) { editor in
            CollectionDetails(store: store, collection: editor.collection)
        }
        .sheet(isPresented: $showingResults, onDismiss: {
            details = pendingDetails
            pendingDetails = nil
        }) { resultsSheet }
        .alert("Library", isPresented: Binding(
            get: { error != nil || store.message != nil },
            set: { if !$0 { error = nil; store.dismissMessage() } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(error ?? store.message ?? "")
        }
    }

    private var showsFirstBook: Bool {
        store.editions.isEmpty && (store.collections.isEmpty || (store.collectionID == nil && store.searchText.isEmpty))
    }

    private var palette: (surface: String, ink: String, context: String) {
        ReaderTheme.system.colors(darkSystem: colorScheme == .dark)
    }

    private var importButton: some View {
        Button("Import EPUB", systemImage: "square.and.arrow.down") { picking = true }
            .disabled(importing != nil)
            .accessibilityIdentifier("shelf.import")
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 14) {
            if !showsFirstBook { importButton.buttonStyle(.bordered) }
            if let updateNotice { Text(updateNotice).font(.callout) }
            if let importing {
                ProgressView { Text("Importing \(importing)") }
            }
        }
    }

    private var emptyShelf: some View {
        VStack(spacing: 16) {
            Image(systemName: "books.vertical")
                .font(.system(size: 54, weight: .ultraLight))
                .foregroundStyle(Color(readerHex: palette.context))
                .accessibilityHidden(true)
            Text("Your first book").font(.system(.title, design: .serif))
            Text("Import an EPUB to read and listen on this device.")
                .foregroundStyle(Color(readerHex: palette.context))
                .multilineTextAlignment(.center)
            importButton
                .buttonStyle(.borderedProminent)
                .tint(Color(readerHex: palette.ink))
                .foregroundStyle(Color(readerHex: palette.surface))
                .controlSize(.large)
            demoButtons
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 44)
    }

    private var demoButtons: some View {
        VStack(spacing: 4) {
            ForEach(["LanternFerry", "LanternFerryJA"], id: \.self) { name in
                if let url = Bundle.main.url(forResource: name, withExtension: "epub") {
                    Button(name == "LanternFerry" ? "Try the demo" : "Try the Japanese demo") {
                        startImport([url])
                    }
                    .accessibilityIdentifier(name == "LanternFerry" ? "shelf.demo" : "shelf.demo.japanese")
                    .disabled(importing != nil)
                }
            }
        }
        .buttonStyle(.borderless)
        .tint(Color(readerHex: palette.ink))
        .controlSize(.large)
    }

    private var organization: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                TextField("Search your Shelf", text: $store.searchText)
                    .focused($searching)
                    .textFieldStyle(.roundedBorder)
                if !store.searchText.isEmpty {
                    Button("Clear search", systemImage: "xmark.circle.fill") { store.searchText = "" }
                        .labelStyle(.iconOnly)
                        .frame(minWidth: 44, minHeight: 44)
                }
            }
            ViewThatFits(in: .horizontal) {
                HStack { collectionMenu; sortMenu }
                VStack(alignment: .leading) { collectionMenu; sortMenu }
            }
        }
    }

    private var sortMenu: some View {
        Picker("Sort", selection: $store.sort) {
            ForEach(ShelfSort.allCases) { Text($0.rawValue).tag($0) }
        }
        .pickerStyle(.menu)
    }

    private var collectionMenu: some View {
        Menu {
            Button("All Books") { store.collectionID = nil }
            ForEach(store.collections) { collection in
                Button(collection.name) { store.collectionID = collection.id }
            }
            if let current = store.collections.first(where: { $0.id == store.collectionID }) {
                Button("Edit Collection") { editCollection(current) }
            }
            Button("New Collection") { editCollection(nil) }
        } label: {
            Label(store.collections.first(where: { $0.id == store.collectionID })?.name ?? "All Books",
                  systemImage: "books.vertical")
        }
    }

    private func editCollection(_ collection: ShelfCollection?) {
        searching = false
        collectionEditor = CollectionEditor(collection: collection)
    }

    private func bookRow(_ edition: Edition) -> some View {
        let title = store.title(for: edition)
        let author = store.author(for: edition)
        let position = store.shelfResumePosition(in: edition)
        return VStack(alignment: .leading, spacing: 10) {
            Divider()
            Button {
                details = edition
            } label: {
                HStack(spacing: 16) {
                    BookJacket(title: title, author: author, editionID: edition.id)
                        .frame(width: 84)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(title).font(.title2).fontDesign(.serif)
                        Text(author).font(.subheadline).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Image(systemName: "chevron.right").font(.footnote)
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("shelf.book-details")
            .accessibilityHint("Book details")
            if let position {
                if let chapter = edition.spokenChapterIndex(at: position) {
                    Text(edition.chapters[chapter].title)
                        .font(.subheadline.weight(.semibold))
                        .accessibilityIdentifier("shelf.savedChapter")
                }
                Text(edition.passages[position].anchor.quote)
                    .font(.system(.body, design: .serif))
                    .lineLimit(2)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("shelf.savedPassage")
            }
            bookActions(edition, resuming: position != nil, prefix: "shelf") { destination in
                open(edition, destination: destination)
            }
        }
        .id(edition.id)
    }

    private func bookActions(_ edition: Edition, resuming: Bool, prefix: String,
                             perform: @escaping (ShelfDestination) -> Void) -> ShelfBookActions {
        ShelfBookActions(resuming: resuming, canListen: !edition.passages.isEmpty, prefix: prefix,
                         read: { perform(.reader) }, listen: { perform(.player) })
    }

    private func currentBookBar(_ edition: Edition) -> some View {
        let title = store.title(for: edition)
        let shelfPlayer = playback.existingPlayer(for: edition)
        let playing = shelfPlayer?.isPlaying == true
        return VStack(alignment: .leading, spacing: 2) {
            if let message = shelfPlayer?.message {
                Text(message).font(.footnote)
            }
            HStack {
                Button { open(edition, destination: .reader) } label: {
                    Text(title).lineLimit(1).frame(minHeight: 44)
                }
                .accessibilityHint("Open the current book")
                .accessibilityIdentifier("shelf.current-book")
                Spacer()
                Button {
                    if playing { shelfPlayer?.pause() }
                    else { open(edition, destination: .shelfPlayback) }
                } label: {
                    Label(playing ? "Pause" : "Play", systemImage: playing ? "pause.fill" : "play.fill")
                        .labelStyle(.iconOnly)
                        .frame(minWidth: 44, minHeight: 44)
                }
                .accessibilityIdentifier("shelf.current-playback")
            }
        }
        .padding(.horizontal, 24)
        .frame(maxWidth: .infinity)
        .background(.bar)
        .onChange(of: title) { _, updated in
            shelfPlayer?.connectSystem(title: updated, privateLockScreen: privateLockScreen)
        }
    }

    private func returnToShelf() {
        guard let player = playback.player else { return }
        // A failed library save can leave the presented book outside the Shelf transport.
        guard store.currentShelfBook?.id == player.edition.id else {
            playback.close()
            return
        }
        player.stopVoicePreview()
        player.stopCachedPreview()
    }

    private func open(_ edition: Edition, destination: ShelfDestination) {
        cancelPreparation()
        // A rebuilt copy can invalidate the saved anchor. Release the old remote controls before rebuilding.
        if edition.needsRenditionUpdate || playback.existingPlayer(for: edition) == nil { playback.close() }
        updateNotice = nil
        guard edition.needsRenditionUpdate else {
            present(edition, destination: destination)
            return
        }
        preparation = Task {
            let current = await store.editionForOpening(edition)
            guard !Task.isCancelled else { return }
            preparation = nil
            guard let current else { return }
            if current.needsRenditionUpdate {
                updateNotice = "The reading copy of “\(store.title(for: current))” could not be updated. Katari will try again next time you open it."
            }
            present(current, destination: destination)
        }
    }

    private func cancelPreparation() {
        preparation?.cancel()
        preparation = nil
    }

    private func present(_ edition: Edition, destination: ShelfDestination) {
        guard let location = store.positionRecovery(in: edition) else { return }
        if location.resolution == .unresolved {
            playback.close()
            recovery = ResumeRecovery(edition: edition, location: location, destination: destination)
            return
        }
        if modeEditionID != edition.id {
            modeEditionID = edition.id
            readingMode = .illustrated
        }
        switch destination {
        case .reader:
            reading = ReaderDestination(edition: edition, position: store.position(in: edition))
        case .player:
            store.markOpened(edition)
            playback.prepare(edition, store: store, privateLockScreen: privateLockScreen).play()
            listening = edition
        case .shelfPlayback:
            playback.prepare(edition, store: store, privateLockScreen: privateLockScreen).play()
        }
    }

    private var canPresentResults: Bool {
        resultsWaiting && preparation == nil && reading == nil && listening == nil && recovery == nil &&
            confirmedRecovery == nil && readingAfterPlayback == nil && details == nil && openAfterDetails == nil && collectionEditor == nil && !picking && !showingSettings
    }

    private var resultsSheet: some View {
        NavigationStack {
            List(batch) { result in
                VStack(alignment: .leading, spacing: 6) {
                    Text(result.url.lastPathComponent).font(.headline)
                    Text(result.message)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("import.outcome." + result.id.uuidString)
                    if let edition = result.edition, result.duplicate {
                        Button("View Existing Book") {
                            pendingDetails = edition
                            showingResults = false
                        }
                    }
                }
            }
            .disabled(importing != nil)
            .interactiveDismissDisabled(importing != nil)
            .navigationTitle("Import Results")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { showingResults = false }.disabled(importing != nil)
                }
                if batch.contains(where: { $0.edition == nil }) {
                    ToolbarItem(placement: .bottomBar) {
                        Button("Retry Failed Files") {
                            let failed = batch.filter { $0.edition == nil }.map(\.url)
                            startImport(failed, keeping: batch.filter { $0.edition != nil })
                        }
                        .disabled(importing != nil)
                    }
                }
            }
        }
    }

    private static func isCancellation(_ error: Error) -> Bool {
        error is CancellationError || (error as NSError).domain == NSCocoaErrorDomain &&
            (error as NSError).code == NSUserCancelledError
    }

    private func startImport(_ urls: [URL], keeping: [ImportResult] = []) {
        guard let first = urls.first, importing == nil else { return }
        importing = first.lastPathComponent
        Task {
            defer { importing = nil }
            var results = keeping
            for url in urls {
                importing = url.lastPathComponent
                do {
                    let (edition, duplicate) = try await store.importBook(url)
                    results.append(ImportResult(url: url, edition: edition, duplicate: duplicate,
                                                message: duplicate ? "Already on your Shelf." : "Added to your Shelf."))
                } catch where Self.isCancellation(error) {
                    continue
                } catch {
                    let message = (error as? LocalizedError)?.errorDescription
                        ?? "Could not import this EPUB. Check that the file is available and try again."
                    results.append(ImportResult(url: url, message: message))
                }
            }
            batch = results
            if results.isEmpty { showingResults = false }
            resultsWaiting = !results.isEmpty && !showingResults
        }
    }
}

private struct ReaderDestination: Identifiable {
    let edition: Edition
    let position: Int
    var id: String { edition.id }
}

private enum ShelfDestination { case reader, player, shelfPlayback }

private struct ResumeRecovery: Identifiable {
    let edition: Edition
    let location: AnchorRecovery
    let destination: ShelfDestination
    var id: String { edition.id }
}

private struct CollectionEditor: Identifiable {
    let id = UUID()
    let collection: ShelfCollection?
}

private struct ImportResult: Identifiable {
    let id = UUID()
    let url: URL
    var edition: Edition?
    var duplicate = false
    let message: String
}
