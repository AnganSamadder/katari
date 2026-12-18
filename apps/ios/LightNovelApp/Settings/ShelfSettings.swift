import SwiftUI

struct ShelfSettings: View {
    let store: LibraryStore
    @AppStorage("audio.rate") private var storedRate = 1.0
    @AppStorage("audio.private") private var privateLockScreen = true
    @State private var confirmingReset = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let rate = PlaybackCoordinator.boundedRate(storedRate) ?? 1
        let presets = PlaybackCoordinator.speedPresets
        // Preserve a previously stored speed between presets until the reader chooses another.
        let choices = presets.contains(rate) ? presets : (presets + [rate]).sorted()
        NavigationStack {
            Form {
                NavigationLink("Appearance and reading") {
                    ReadingSettings { dismiss() }
                }
                Section("Narration") {
                    Picker("Default speech rate", selection: Binding(get: { rate }, set: { storedRate = $0 })) {
                        ForEach(choices, id: \.self) { value in
                            Text("\(value.formatted())×").tag(value)
                        }
                    }
                    .pickerStyle(.menu)
                    .accessibilityIdentifier("settings.speech-rate")
                    NavigationLink("Listening display") { ListeningSettings() }
                    NavigationLink("Premium voice") { PremiumConnectionSettings() }
                }
                Section("Library") {
                    NavigationLink("On-device storage") {
                        LibraryStorage(files: store.editions.map { store.files(for: $0) })
                    }
                }
                Section("Privacy") {
                    Toggle("Hide book details on Lock Screen", isOn: $privateLockScreen)
                        .accessibilityIdentifier("settings.private-lock-screen")
                    NavigationLink("Data and privacy") {
                        List {
                            Section("Your library") {
                                Text("Your imported books, bookmarks, collections and reading positions are stored on this device.")
                                Text("Katari reads book details and covers from your EPUBs offline. If you choose Find missing details, only the search fields you submit go to Open Library. Previewing a cover requests that image from Open Library.")
                            }
                            Section("Device voices") {
                                Text("Device narration reads passages aloud using a voice installed on this device.")
                            }
                            Section("Premium narration") {
                                if AudiobookEnvironment.api != nil {
                                    Text("Checking for an audiobook sends book and passage fingerprints, language and lengths to Katari. They can identify a book. A match in your own recordings plays without sending the original text.")
                                    Text("If you approve new audio, Katari sends your title and selected text to OpenAI to direct the cast. ElevenLabs receives the lines to speak and nearby context. You and Katari’s operator can access your title, cast, passage fingerprints, timing and recordings in private Convex storage. Other readers can’t. Delete a recording in Premium voice. Only the narrator choice is shared when you vote.")
                                }
                                Text("Turn on Allow cloud text submission in Premium voice, then review the passage range and estimated cost for each chapter. When you approve the chapter, Katari sends the passage text to ElevenLabs to generate audio.")
                                if PremiumEnvironment.archive != nil {
                                    Text("With a personal key, your iPhone sends new audio, title, voice ID, timing and passage fingerprints to Katari’s private Convex storage. You and Katari’s operator can access these backups. The backup excludes your key and the original text.")
                                    Text("Pending clips stay on this device until uploaded. Removing a book, deleting downloads or disconnecting your key leaves backups in place. To retry or delete backups, open Premium voice → Private backups.")
                                }
                                Text("To disconnect your key, choose Disconnect in Premium voice. To manage saved audio, choose Manage downloaded narration in On-device storage.")
                            }
                            Section("Remove a book") {
                                Text("Tap a book’s title on the Shelf, choose Remove Book, then confirm. This removes the imported copy and its saved reading data. Your source EPUB in Files is kept.")
                            }
                        }
                        .navigationTitle("Data and privacy")
                    }
                }
                Section {
                    NavigationLink("Help") { ReaderHelp() }
                    NavigationLink("About \(BrandConfig.displayName)") { AboutApp() }
                    Button("Reset preferences", role: .destructive) { confirmingReset = true }
                }
            }
            .accessibilityIdentifier("settings.form")
            .alert("Reset reading and audio defaults?", isPresented: $confirmingReset) {
                Button("Cancel", role: .cancel) {}
                Button("Reset preferences", role: .destructive) { ReadingPreferences.resetReadingAndAudio() }
            } message: {
                Text("Your books, bookmarks, reading positions and voices chosen for individual books are kept.")
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
}

private struct ReaderHelp: View {
    var body: some View {
        List {
            Section("Import a book") {
                Text("On the Shelf, tap Import EPUB and choose one or more files. Choose reflowable, DRM-free EPUBs. Fixed-layout books are unsupported.")
                Text("Tap a title to edit its details or find a match in Open Library. Use Other editions to group translations or keep books separate. Each edition keeps its own reading position and bookmarks.")
            }
            Section("Read and listen") {
                Text("On the Shelf, tap Listen to hear the book from your saved place. To start from the page instead, tap Read on the Shelf, then tap Listen Here to hear a sentence near the center of the page. Open Reader options for Find in book and Bookmarks.")
            }
            Section("Keep your place") {
                Text("Scroll during narration to browse. Tap Follow audio to return to the spoken passage. To pause and save a sentence near the center of the page, tap Read Here.")
            }
            Section("Illustrations") {
                Text("In Reader options, open Illustrations to see artwork you’ve reached. To view the artwork on its own, open Layout and choose Art only. Choose Illustrated in Layout to return to the page.")
            }
        }
        .navigationTitle("Help")
    }
}
