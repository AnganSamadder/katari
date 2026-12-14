import SwiftUI

@main
struct LightNovelApp: App {
    var body: some Scene { WindowGroup { LibraryRoot() } }
}

private struct LibraryRoot: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var store: LibraryStore?
    @State private var playback = BookPlaybackSession()
    @AppStorage("audio.private") private var privateLockScreen = true
    @AppStorage("audio.rate") private var storedRate = 1.0
    @State private var openFailed = false
    @State private var pendingDocuments: [URL] = []
    @State private var incomingMessages: [String] = []

    var body: some View {
        NavigationStack {
            if let store {
                ShelfView(store: store, playback: playback)
            } else if openFailed {
                ContentUnavailableView {
                    Label("Library unavailable", systemImage: "books.vertical")
                } description: {
                    Text("Your library could not be opened. Check available device storage, then try again.")
                } actions: {
                    Button("Try again") { load() }
                }
            } else {
                ProgressView("Opening library")
            }
        }
        .tint(Color("ControlAccent"))
        .task { if store == nil && !openFailed { load() } }
        .task { await AudiobookPurchases.observe() }
        .task(id: scenePhase) {
            if scenePhase == .active { await PremiumEnvironment.archive?.retry() }
        }
        .onPlaybackInterruption { playback.player?.interrupt() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
            if playback.player?.hasPreview == true { playback.player?.pause() }
        }
        .onChange(of: privateLockScreen) { _, value in playback.player?.system?.privateLockScreen = value }
        .onChange(of: storedRate) { _, value in playback.player?.setRate(value) }
        .task {
            try? await PremiumAudioWorkspace.shared.prepareSession()
            try? await PremiumEnvironment.downloads.recoverInterruptedChanges()
        }
        .onOpenURL(perform: openDocument)
        .alert("Import EPUB", isPresented: Binding(
            get: { !incomingMessages.isEmpty },
            set: { if !$0 { incomingMessages.removeAll() } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(incomingMessages.joined(separator: "\n"))
        }
    }

    private func openDocument(_ url: URL) {
        guard url.isFileURL, url.pathExtension.lowercased() == "epub" else {
            incomingMessages.append("Choose a reflowable EPUB file in Files.")
            return
        }
        if let store {
            importDocument(url, into: store)
        } else {
            pendingDocuments.append(url)
            load()
        }
    }

    private func importDocument(_ url: URL, into store: LibraryStore) {
        Task {
            do {
                let result = try await store.importBook(url)
                let outcome = result.duplicate ? "Already on your Shelf." : "Added to your Shelf."
                incomingMessages.append("\(url.lastPathComponent) — \(outcome)")
            } catch {
                let description = (error as? LocalizedError)?.errorDescription ?? "The selected EPUB could not be imported."
                incomingMessages.append("\(url.lastPathComponent) — \(description)")
            }
        }
    }

    private func load() {
        do {
            #if READER_QA
            if CommandLine.arguments.contains("--qa-library") || CommandLine.arguments.contains("--qa-reset-library") {
                let root = URL.applicationSupportDirectory.appendingPathComponent("UITestLibrary", isDirectory: true)
                if CommandLine.arguments.contains("--qa-reset-library"), FileManager.default.fileExists(atPath: root.path) {
                    try FileManager.default.removeItem(at: root)
                }
                let library = try LibraryStore(root: root, importer: EPUBImporter())
                #if targetEnvironment(simulator)
                if CommandLine.arguments.contains("--qa-unresolved-bookmark") {
                    try library.seedUnresolvedBookmarkForTesting()
                }
                #endif
                store = library
            } else {
                store = try LibraryStore()
            }
            #else
            store = try LibraryStore()
            #endif
            openFailed = false
            if let store {
                for url in pendingDocuments { importDocument(url, into: store) }
                pendingDocuments.removeAll()
            }
        } catch {
            openFailed = true
        }
    }
}
