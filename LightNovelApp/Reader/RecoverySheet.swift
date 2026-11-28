import SwiftUI

struct RecoverySheet: View {
    let store: LibraryStore
    let edition: Edition
    let recovery: AnchorRecovery
    let confirmed: (Int) -> Void
    @State private var error: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        List {
            Section {
                Text("The saved passage could not be identified in this edition. Choose a chapter to save its first passage as the new location.")
            }
            Section("Chapters") {
                let chapters = store.recoveryChapters(in: edition)
                if chapters.isEmpty { Text("No chapters with a verified starting passage are available.") }
                ForEach(chapters) { chapter in
                    Button(chapter.title) {
                        do {
                            let index = try store.confirmChapter(chapter, for: recovery, in: edition)
                            confirmed(index)
                        } catch { self.error = error.localizedDescription }
                    }
                }
            }
            if let error { Text(error) }
        }
        .navigationTitle("Recover passage")
        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
    }
}

struct ResumeRecovery: Identifiable {
    let edition: Edition
    let location: AnchorRecovery
    let listen: Bool
    var id: String { edition.id }
}
