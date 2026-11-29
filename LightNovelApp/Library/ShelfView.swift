import SwiftUI
import UniformTypeIdentifiers

@MainActor
struct ShelfView: View {
    @Bindable var store: LibraryStore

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
    @State private var listenPlayer: PlaybackCoordinator?
    @State private var details: Edition?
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
                if store.editions.isEmpty && store.collections.isEmpty {
                    emptyShelf
                } else {
                    organization
                    if store.visibleEditions.isEmpty {
                        if store.collectionID == nil && store.searchText.isEmpty {
                            emptyShelf
                        } else {
                            ContentUnavailableView(
                                store.searchText.isEmpty ? "Empty collection" : "No matching books",
                                systemImage: store.searchText.isEmpty ? "books.vertical" : "magnifyingglass"
                            )
                        }
                    }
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
                Button("Reading settings", systemImage: "gearshape") { showingSettings = true }
                    .accessibilityIdentifier("shelf.settings")
                    .disabled(preparation != nil)
            }
        }
        .sheet(isPresented: $showingSettings) { NavigationStack { ReadingSettings() } }
        .scrollPosition(id: $store.shelfPosition)
        .background(colorScheme == .dark
            ? Color(red: 0.09, green: 0.11, blue: 0.15)
            : Color(red: 0.96, green: 0.95, blue: 0.91))
        .fileImporter(isPresented: $picking, allowedContentTypes: [.epub], allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls): startImport(urls)
            case .failure(let failure):
                if !Self.isCancellation(failure) { error = "Files could not provide the selected EPUBs. Choose them again." }
            }
        }
        .fullScreenCover(item: $reading) { destination in
            EPUBReader(edition: destination.edition, store: store, openingPosition: destination.position,
                       mode: $readingMode)
        }
        .sheet(item: $recovery, onDismiss: {
            guard let request = confirmedRecovery else { return }
            confirmedRecovery = nil
            present(request.edition, listen: request.listen)
        }) { request in
            NavigationStack {
                RecoverySheet(store: store, edition: request.edition, recovery: request.location) { _ in
                    confirmedRecovery = request
                    recovery = nil
                }
            }
        }
        .sheet(item: $listening, onDismiss: {
            listenPlayer?.close()
            listenPlayer = nil
            if let destination = readingAfterPlayback {
                readingAfterPlayback = nil
                reading = destination
            }
        }) { edition in
            PlaybackPanel(edition: edition, store: store, player: $listenPlayer) { position in
                if readingMode == .artOnly { readingMode = .illustrated }
                readingAfterPlayback = ReaderDestination(edition: edition, position: position)
                listening = nil
            }
        }
        .sheet(item: $details) { edition in
            BookDetails(store: store, edition: edition, remove: {
                try store.remove(edition)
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

    private var header: some View {
        VStack(alignment: .leading, spacing: 14) {
            Button("Import EPUB", systemImage: "plus") { picking = true }
                .buttonStyle(.bordered)
                .disabled(importing != nil)
                .accessibilityIdentifier("shelf.import")
            if let updateNotice { Text(updateNotice).font(.callout) }
            if let importing {
                ProgressView { Text("Importing \(importing)") }
            }
        }
    }

    private var emptyShelf: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("No books on your Shelf").font(.title2).fontDesign(.serif)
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
    }

    private var organization: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                TextField("Search your Shelf", text: $store.searchText)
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
                Button("Edit Collection") { collectionEditor = CollectionEditor(collection: current) }
            }
            Button("New Collection") { collectionEditor = CollectionEditor(collection: nil) }
        } label: {
            Label(store.collections.first(where: { $0.id == store.collectionID })?.name ?? "All Books",
                  systemImage: "books.vertical")
        }
    }

    private func bookRow(_ edition: Edition) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Divider()
            Button {
                details = edition
            } label: {
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(store.title(for: edition)).font(.title2).fontDesign(.serif)
                        Text(store.author(for: edition)).font(.subheadline).foregroundStyle(.secondary)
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
            Button("Read", systemImage: "book") {
                open(edition, listen: false)
            }
                .accessibilityIdentifier("shelf.read")
                .buttonStyle(.bordered)
            if !edition.passages.isEmpty {
                Button("Listen", systemImage: "headphones") { open(edition, listen: true) }
                    .accessibilityIdentifier("shelf.listen")
                    .buttonStyle(.bordered)
            }
        }
        .id(edition.id)
    }

    private func open(_ edition: Edition, listen: Bool) {
        cancelPreparation()
        updateNotice = nil
        guard edition.needsRenditionUpdate else {
            present(edition, listen: listen)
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
            present(current, listen: listen)
        }
    }

    private func cancelPreparation() {
        preparation?.cancel()
        preparation = nil
    }

    private func present(_ edition: Edition, listen: Bool) {
        guard let location = store.positionRecovery(in: edition) else { return }
        if location.resolution == .unresolved {
            recovery = ResumeRecovery(edition: edition, location: location, listen: listen)
            return
        }
        if modeEditionID != edition.id {
            modeEditionID = edition.id
            readingMode = .illustrated
        }
        if listen { listening = edition }
        else { reading = ReaderDestination(edition: edition, position: store.position(in: edition)) }
    }

    private var canPresentResults: Bool {
        resultsWaiting && preparation == nil && reading == nil && listening == nil && recovery == nil &&
            confirmedRecovery == nil && readingAfterPlayback == nil && details == nil && collectionEditor == nil && !picking && !showingSettings
    }

    private var resultsSheet: some View {
        NavigationStack {
            List(batch) { result in
                VStack(alignment: .leading, spacing: 6) {
                    Text(result.url.lastPathComponent).font(.headline)
                    Text(result.message).foregroundStyle(.secondary)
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
