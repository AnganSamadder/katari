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
                }
                Section("Library") {
                    NavigationLink("On-device storage") {
                        LibraryStorage(files: store.editions.map { store.files(for: $0) })
                    }
                }
                Section("Privacy") {
                    Toggle("Hide book details on Lock Screen", isOn: $privateLockScreen)
                        .accessibilityIdentifier("settings.private-lock-screen")
                }
                Section {
                    Button("Reset preferences", role: .destructive) { confirmingReset = true }
                }
            }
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
