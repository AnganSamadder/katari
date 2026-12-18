import SwiftUI

struct ReadingPreferences: DynamicProperty {
    @AppStorage("reading.theme") var theme = ReaderTheme.system
    @AppStorage("reading.scale") var fontScale = 1.0
    @AppStorage("reading.leading") var lineSpacing = 1.5
    @AppStorage("reading.margin") var pageMargins = 20.0
    @AppStorage("reading.publisherFont") var publisherFont = true
    @AppStorage("reading.follow") var automaticallyFollowsAudio = true
    @AppStorage("reading.layout") var layoutPreference = ReaderLayoutPreference.automatic

    static func resetReadingAndAudio(in defaults: UserDefaults = .standard) {
        for key in ["reading.theme", "reading.scale", "reading.leading", "reading.margin",
                    "reading.publisherFont", "reading.follow", "reading.layout", "audio.rate", "audio.private",
                    "audio.illustrations", "audio.minimum", "audio.maximum", "audio.serif", "audio.skipOpening"] {
            defaults.removeObject(forKey: key)
        }
    }

    func measure(_ setting: ReaderTextSetting) -> Binding<Double> {
        switch setting {
        case .size: $fontScale
        case .lineSpacing: $lineSpacing
        case .pageMargins: $pageMargins
        }
    }
}

struct ReadingSettings: View {
    let close: () -> Void
    private var preferences = ReadingPreferences()
    @ScaledMetric(relativeTo: .body) private var previewSize = 18.0
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let palette = preferences.theme.colors(darkSystem: colorScheme == .dark)
        Form {
            Section("Page preview") {
                Text("From the far bank came the sound of a bell.\nThe ferry drew closer.")
                    .font(.system(size: previewSize * ReaderTextSetting.size.normalized(preferences.fontScale),
                                  design: preferences.publisherFont ? .default : .serif))
                    .lineSpacing(4 * ReaderTextSetting.lineSpacing.normalized(preferences.lineSpacing))
                    .foregroundStyle(Color(readerHex: palette.ink))
                    .padding(.horizontal, ReaderTextSetting.pageMargins.normalized(preferences.pageMargins))
                    .padding(.vertical, 12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .listRowBackground(Color(readerHex: palette.surface))
            }
            Section("Page") {
                Picker("Theme", selection: preferences.$theme) {
                    ForEach(ReaderTheme.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.menu)
                .accessibilityIdentifier("appearance.theme")
                ForEach(ReaderTextSetting.allCases) { setting in
                    let value = preferences.measure(setting)
                    let step = Binding(get: { setting.step(for: value.wrappedValue) },
                                       set: { value.wrappedValue = setting.value(at: $0) })
                    Stepper("\(setting.title) · \(setting.formattedValue(at: step.wrappedValue))",
                            value: step, in: setting.range)
                    .accessibilityValue(setting.formattedValue(at: step.wrappedValue))
                    .accessibilityIdentifier(setting.valueIdentifier)
                    if setting == .size {
                        Button("Reset text size") { value.wrappedValue = setting.value(at: setting.defaultStep) }
                    }
                }
                Toggle("Use publisher’s font", isOn: preferences.$publisherFont)
            }
            Section("Reading") {
                Toggle("Automatically follow audio", isOn: preferences.$automaticallyFollowsAudio)
                Picker("Layout", selection: preferences.$layoutPreference) {
                    ForEach(ReaderLayoutPreference.allCases) { Text($0.label).tag($0) }
                }
                .pickerStyle(.menu)
                .accessibilityIdentifier("appearance.layout")
            }
        }
        .navigationTitle("Appearance and reading")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done", action: close) } }
    }
}
