import SwiftUI
import UniformTypeIdentifiers

@MainActor
struct ShelfView: View {
    @Bindable var store: LibraryStore
    let playback: BookPlaybackSession

    @State private var showingSettings = false
    @State private var picking = false
    @State private var preparation: Task<Void, Never>?
    @State private var visibleLegacy: Set<String> = []
    @State private var attemptedRefresh: Set<String> = []
    @State private var shelfWidth: CGFloat = 0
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
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 16) {
                header
                if !store.editions.isEmpty || !store.collections.isEmpty {
                    organization
                }
                let visible = store.shelfSections
                if showsFirstBook {
                    emptyShelf
                } else if visible.isEmpty {
                    ContentUnavailableView(
                        store.shelfQuery.isEmpty ? "Empty collection" : "No matching books",
                        systemImage: store.shelfQuery.isEmpty ? "books.vertical" : "magnifyingglass"
                    )
                } else {
                    ForEach(visible) { group in
                        volumes(group)
                    }
                }
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { shelfWidth = $0 }
            .padding(.horizontal, 20)
            .padding(.bottom, 24)
            .frame(maxWidth: 1060)
            .frame(maxWidth: .infinity)
        }
        .scrollDismissesKeyboard(.interactively)
        .task(id: nextRefresh) {
            guard let id = nextRefresh, let book = store.editions.first(where: { $0.id == id }) else { return }
            _ = await store.editionForOpening(book)
            if !Task.isCancelled { attemptedRefresh.insert(id) }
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
                       mode: $readingMode, playback: playback, fromBeginning: destination.fromBeginning)
        }
        .sheet(item: $recovery, onDismiss: {
            guard let request = confirmedRecovery else { return }
            confirmedRecovery = nil
            present(request.edition, destination: request.destination, recovered: true)
        }) { request in
            NavigationStack {
                RecoverySheet(store: store, edition: request.edition, recovery: request.location) { _ in
                    confirmedRecovery = request
                    recovery = nil
                }
            }
        }
        .fullScreenCover(item: $listening, onDismiss: {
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
            BookDetails(store: store, edition: edition, position: store.shelfResumePosition(in: edition), open: { destination in
                openAfterDetails = (edition, destination)
                details = nil
            }, applyVoice: { id in
                playback.setBookVoice(id, for: edition, store: store)
            }, remove: {
                try playback.removeBook(edition, from: store)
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
        store.editions.isEmpty && (store.collections.isEmpty || (store.collectionID == nil && store.shelfQuery.isEmpty))
    }

    private var palette: (surface: String, ink: String, context: String) {
        ReaderTheme.system.colors(darkSystem: colorScheme == .dark, increasedContrast: contrast == .increased)
    }

    private var importButton: some View {
        Button("Import EPUB", systemImage: "square.and.arrow.down") { picking = true }
            .disabled(importing != nil)
            .accessibilityIdentifier("shelf.import")
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 14) {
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
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                TextField("Search your Shelf", text: $store.searchText,
                          prompt: Text("Search your Shelf").foregroundStyle(Color(readerHex: palette.context)))
                    .focused($searching)
                    .textFieldStyle(.plain)
                    .autocorrectionDisabled()
                    .submitLabel(.search)
                if !store.searchText.isEmpty {
                    Button("Clear search", systemImage: "xmark.circle.fill") { store.searchText = "" }
                        .labelStyle(.iconOnly)
                        .frame(minWidth: 44, minHeight: 44)
                }
            }
            .padding(.horizontal, 12)
            .frame(minHeight: 44)
            .background(Color.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 11))
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 16) {
                    collectionMenu
                    sortMenu
                    Spacer(minLength: 0)
                    importButton
                }
                HStack {
                    collectionMenu
                    Spacer()
                    sortMenu
                    importButton.labelStyle(.iconOnly).frame(minWidth: 44, minHeight: 44)
                }
                VStack(alignment: .leading) { collectionMenu; sortMenu; importButton }
            }
            .font(.subheadline.weight(.medium))
            .frame(minHeight: 44)
        }
    }

    @ViewBuilder
    private func volumes(_ group: ShelfVolume.Group) -> some View {
        let columns = shelfWidth >= 760 && group.volumes.count > 1 && !dynamicTypeSize.isAccessibilitySize ? 2 : 1
        let spec = GridItem(.flexible(), spacing: 36, alignment: .topLeading)
        if let name = group.name {
            HStack(alignment: .firstTextBaseline) {
                Text(name).font(.title2.bold())
                if group.volumes.count > 1 {
                    Text(group.volumes.count.formatted()).font(.subheadline.weight(.medium))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.top, 6)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
        }
        LazyVGrid(columns: Array(repeating: spec, count: columns), alignment: .leading, spacing: 20) {
            ForEach(group.volumes) { volume in
                VStack(alignment: .leading, spacing: 18) {
                    Divider()
                    ShelfVolumeRow(volume: volume, store: store, wide: shelfWidth >= 540 && columns == 1,
                                   heading: group.name,
                                   details: { details = $0 }, read: { open($0, destination: .reader) },
                                   listen: { open($0, destination: .player) })
                }
                .onAppear {
                    for book in volume.books where book.edition.needsRenditionUpdate { visibleLegacy.insert(book.id) }
                }
                .onDisappear { for book in volume.books { visibleLegacy.remove(book.id) } }
                .id(volume.id)
            }
        }
        .scrollTargetLayout()
    }

    // Upgrade old indexes one visible volume at a time using the same verified,
    // transactional path as Open. A user action always takes priority.
    private var nextRefresh: String? {
        guard !visibleLegacy.isEmpty, preparation == nil, importing == nil, reading == nil, details == nil,
              listening == nil, !showingSettings, !showingResults, !picking, recovery == nil else { return nil }
        return store.editions.first {
            $0.needsRenditionUpdate && visibleLegacy.contains($0.id) && !attemptedRefresh.contains($0.id)
                && playback.existingPlayer(for: $0) == nil
        }?.id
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
                    HStack(spacing: 8) {
                        ShelfCover(book: store.shelfBook(edition), store: store, width: 28).id(edition.id)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(title)
                                .lineLimit(dynamicTypeSize.isAccessibilitySize ? 3 : 1)
                            Text("Open Reader")
                                .font(.caption)
                                .foregroundStyle(ShelfContextInk())
                        }
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .accessibilityLabel(Text(title))
                .accessibilityHint("Opens the reader at your saved place")
                .accessibilityInputLabels([Text(title), Text("Open Reader")])
                .accessibilityIdentifier("shelf.current-book")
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
        .padding(.vertical, 8)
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

    private func present(_ edition: Edition, destination: ShelfDestination, recovered: Bool = false) {
        guard let location = store.positionRecovery(in: edition) else { return }
        if location.resolution == .unresolved {
            playback.close()
            // The chapter chosen during recovery replaces the original opening request.
            let resume: ShelfDestination = switch destination {
            case .readFromBeginning: .reader
            case .listenFromBeginning: .player
            default: destination
            }
            recovery = ResumeRecovery(edition: edition, location: location, destination: resume)
            return
        }
        if modeEditionID != edition.id {
            modeEditionID = edition.id
            readingMode = .illustrated
        }
        switch destination {
        case .reader, .readFromBeginning:
            if destination == .readFromBeginning, readingMode == .artOnly { readingMode = .illustrated }
            reading = ReaderDestination(edition: edition, position: store.position(in: edition),
                                        fromBeginning: destination == .readFromBeginning)
        case .player, .listenFromBeginning, .shelfPlayback:
            if destination != .shelfPlayback { store.markOpened(edition) }
            let player = playback.prepare(edition, store: store, privateLockScreen: privateLockScreen)
            if destination == .listenFromBeginning { player.playFromBeginning() }
            else if recovered { player.play(skipOpening: false) }
            else { player.play() }
            if destination != .shelfPlayback { listening = edition }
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
    var fromBeginning = false
    var id: String { edition.id }
}

enum ShelfDestination { case reader, player, shelfPlayback, readFromBeginning, listenFromBeginning }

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
