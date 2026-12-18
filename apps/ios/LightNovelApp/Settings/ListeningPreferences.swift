import SwiftUI

struct ListeningPreferences: DynamicProperty {
    @AppStorage("audio.illustrations") var showsIllustrations = true
    @AppStorage("audio.minimum") var minimum = 12
    @AppStorage("audio.maximum") var maximum = 0
    @AppStorage("audio.serif") var serif = false
    @AppStorage("audio.skipOpening") var skipOpening = true

    var timing: ListeningSequence.Timing { .init(minimum: minimum, maximum: maximum) }
}

struct ListeningSettings: View {
    private var preferences = ListeningPreferences()

    var body: some View {
        Form {
            Section {
                Toggle("Show illustrations", isOn: preferences.$showsIllustrations)
                    .accessibilityIdentifier("listening.illustrations")
                if preferences.showsIllustrations {
                    Picker("Minimum time", selection: preferences.$minimum) {
                        ForEach([10, 12, 15, 20, 30], id: \.self) { seconds in
                            Text("\(seconds) seconds").tag(seconds)
                        }
                    }
                    .accessibilityIdentifier("listening.minimum")
                    .onChange(of: preferences.minimum) { _, seconds in
                        if preferences.maximum > 0, preferences.maximum < seconds {
                            preferences.maximum = seconds
                        }
                    }
                    Picker("Maximum time", selection: preferences.$maximum) {
                        Text("No limit").tag(0)
                        ForEach([10, 12, 15, 20, 30, 45, 60, 90, 120].filter { $0 >= preferences.minimum }, id: \.self) { seconds in
                            Text("\(seconds) seconds").tag(seconds)
                        }
                    }
                    .accessibilityIdentifier("listening.maximum")
                }
            } header: {
                Text("Artwork")
            } footer: {
                if preferences.showsIllustrations {
                    Text("Pictures change no faster than every \(preferences.minimum) seconds during playback. Set a maximum to fade to text between pictures. Tap a line to jump there right away.")
                }
            }
            Section {
                Picker("Typeface", selection: preferences.$serif) {
                    Text("System").tag(false)
                    Text("Serif").tag(true)
                }
                .pickerStyle(.segmented)
                Text("From the far bank came the sound of a bell.")
                    .font(.system(.title2, design: preferences.serif ? .serif : .default, weight: .semibold))
                    .lineSpacing(3)
                    .padding(.vertical, 8)
            } header: {
                Text("Transcript")
            } footer: {
                Text("Tap a line to jump to it. Scroll to browse, then tap Follow narration to return.")
            }
            Section {
                Toggle("Skip opening credits", isOn: preferences.$skipOpening)
                    .accessibilityIdentifier("listening.skipOpening")
            } footer: {
                Text("Turn this off to show title, copyright and contents pages in the transcript. To start at a specific line, use Listen Here in the reader.")
            }
        }
        .navigationTitle("Listening display")
        .navigationBarTitleDisplayMode(.inline)
    }
}
