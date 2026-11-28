import SwiftUI

@main
struct LightNovelApp: App {
    var body: some Scene { WindowGroup { LibraryRoot() } }
}

private struct LibraryRoot: View {
    @State private var store: LibraryStore?
    @State private var openFailed = false

    var body: some View {
        NavigationStack {
            if let store {
                ShelfView(store: store)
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
        .task { if store == nil && !openFailed { load() } }
    }

    private func load() {
        do {
            #if READER_QA
            if CommandLine.arguments.contains("--qa-library") || CommandLine.arguments.contains("--qa-reset-library") {
                let root = URL.applicationSupportDirectory.appendingPathComponent("UITestLibrary", isDirectory: true)
                if CommandLine.arguments.contains("--qa-reset-library"), FileManager.default.fileExists(atPath: root.path) {
                    try FileManager.default.removeItem(at: root)
                }
                store = try LibraryStore(root: root, importer: EPUBImporter())
            } else {
                store = try LibraryStore()
            }
            #else
            store = try LibraryStore()
            #endif
            openFailed = false
        } catch {
            openFailed = true
        }
    }
}
