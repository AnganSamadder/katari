import SwiftUI

@MainActor
enum PremiumEnvironment {
    static let connection: PremiumConnection? = {
        #if READER_QA
        guard CommandLine.arguments.contains("--premium-qa") else { return nil }
        return PremiumConnection(vault: FixturePremiumVault(), downloads: downloads) { key in
            guard key == "fixture" else { throw PremiumConnectionError.denied }
        }
        #else
        let process = ProcessInfo.processInfo
        let testFlags = ["--premium-qa", "--qa-library", "--qa-reset-library"]
        let testEnvironment = ["XCTestConfigurationFilePath", "XCTestBundlePath", "XCTestSessionIdentifier"]
        guard !testFlags.contains(where: process.arguments.contains),
              NSClassFromString("XCTestCase") == nil,
              !testEnvironment.contains(where: { process.environment[$0] != nil }) else { return nil }
        let marker = budgetURL.deletingLastPathComponent().appending(path: "rejected-credential")
        return PremiumConnection(vault: KeychainPremiumVault(), revocationFile: marker, downloads: downloads, validate: ElevenLabsConnection.validate)
        #endif
    }()

    private static let storageDirectory: URL = {
        let root = URL.applicationSupportDirectory.resolvingSymlinksInPath().appending(path: "Premium-v1", directoryHint: .isDirectory)
        #if READER_QA
        if let value = ProcessInfo.processInfo.environment["KATARI_QA_NARRATION_RUN"], let run = UUID(uuidString: value) {
            return FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: "KatariPremiumQA/\(run.uuidString)")
        }
        return root.appending(path: "QA")
        #else
        return root.appending(path: "Live")
        #endif
    }()

    static let budgetURL: URL = {
        #if READER_QA
        if CommandLine.arguments.contains("--premium-qa"),
           let fixture = ProcessInfo.processInfo.environment["KATARI_QA_BUDGET_JSON"],
           let url = URL(string: "data:application/json;base64," + Data(fixture.utf8).base64EncodedString()) {
            return url
        }
        #endif
        return storageDirectory.appending(path: "authorization.json")
    }()

    static let downloads = PremiumDownloads(directory: storageDirectory.appending(path: "Downloads"))

    static let preferenceStore: UserDefaults? = {
        #if READER_QA
        let suite = "dev.local.lightnovel.reader.qa-premium-preferences"
        let store = UserDefaults(suiteName: suite)
        if CommandLine.arguments.contains("--qa-reset-library") { store?.removePersistentDomain(forName: suite) }
        return store
        #else
        return .standard
        #endif
    }()

}

struct PremiumConnectionSettings: View {
    @State private var key = ""
    @State private var message: String?
    @State private var validation: Task<Void, Never>?
    @State private var confirmingDisconnect = false
    @State private var permissionChangeFailed = false

    var body: some View {
        Form {
            Section("ElevenLabs") {
                if let connection = PremiumEnvironment.connection {
                    switch connection.status {
                    case .connected:
                        Text("Key connected")
                        Button("Disconnect", role: .destructive) { confirmingDisconnect = true }
                    case .storageUnavailable:
                        Text("The saved key could not be accessed.")
                        Button("Retry") { connection.refresh() }
                    case .disconnected:
                        SecureField("ElevenLabs API key", text: $key)
                            .textContentType(.password)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .privacySensitive()
                            .disabled(connection.validating)
                        Button("Validate and connect") {
                            let submitted = key
                            key = ""
                            message = nil
                            validation = Task {
                                do { try await connection.connect(submitted) }
                                catch {
                                    if !Task.isCancelled { message = error.localizedDescription }
                                }
                            }
                        }
                        .disabled(key.isEmpty || connection.validating)
                        if connection.validating { ProgressView("Validating key") }
                    }
                    if let message { Text(message) }
                    #if READER_QA
                    Text("Local test connection")
                    #else
                    Text("Connecting sends the key to ElevenLabs for validation. A validated key is saved in this device’s Keychain.")
                    #endif
                } else {
                    Text("Premium voice connection is unavailable in this build.")
                }
            }
            if let connection = PremiumEnvironment.connection {
                if let store = PremiumEnvironment.preferenceStore {
                    Section("Narration") {
                        ProviderVoiceSettings().defaultAppStorage(store)
                    }
                }
                Section {
                    Toggle("Allow cloud text submission", isOn: Binding(
                        get: { connection.allowsCloudText },
                        set: { allowed in
                            do { try connection.setCloudTextAllowed(allowed); message = nil }
                            catch { permissionChangeFailed = true }
                        }
                    ))
                    .disabled(connection.status != .connected)
                    .accessibilityIdentifier("premium.consent")
                } footer: {
                    Text("Allow passages to be sent to ElevenLabs for narration. Only enable this for books you have permission to share. Each chapter requires separate approval.")
                }
            }
            Section {
                NavigationLink("Premium downloads") { PremiumDownloadsScreen(store: PremiumEnvironment.downloads) }
            }
        }
        .navigationTitle("Premium voice")
        .alert("Disconnect ElevenLabs?", isPresented: $confirmingDisconnect) {
            Button("Cancel", role: .cancel) {}
            Button("Disconnect", role: .destructive) {
                do { try PremiumEnvironment.connection?.disconnect(); message = nil }
                catch { message = error.localizedDescription }
            }
        } message: { Text("This removes the saved key and its cloud text permission from this device.") }
        .alert("Cloud text permission could not be changed", isPresented: $permissionChangeFailed) {
            Button("OK") {}
        } message: { Text("Check the saved key and try again.") }
        .onDisappear {
            key = ""
            validation?.cancel()
        }
    }
}

private struct ProviderVoiceSettings: View {
    @AppStorage("premium.voiceID") private var voiceID = ""
    @AppStorage("premium.model") private var model = PremiumModel.flash

    var body: some View {
        TextField("Provider voice ID", text: $voiceID)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
        Picker("Model", selection: $model) {
            Text("Flash v2.5").tag(PremiumModel.flash)
            Text("Multilingual v2").tag(PremiumModel.multilingual)
        }
        .pickerStyle(.menu)
        .accessibilityIdentifier("premium.model")
    }
}
