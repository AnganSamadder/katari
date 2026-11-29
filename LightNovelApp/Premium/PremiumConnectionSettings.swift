import SwiftUI

struct PremiumConnectionSettings: View {
    private static let connection: PremiumConnection? = {
        #if READER_QA
        guard CommandLine.arguments.contains("--premium-qa") else { return nil }
        return PremiumConnection(vault: FixturePremiumVault()) { key in
            guard key == "fixture" else { throw PremiumConnectionError.denied }
        }
        #else
        let process = ProcessInfo.processInfo
        let testFlags = ["--premium-qa", "--qa-library", "--qa-reset-library"]
        let testEnvironment = ["XCTestConfigurationFilePath", "XCTestBundlePath", "XCTestSessionIdentifier"]
        guard !testFlags.contains(where: process.arguments.contains),
              NSClassFromString("XCTestCase") == nil,
              !testEnvironment.contains(where: { process.environment[$0] != nil }) else { return nil }
        return PremiumConnection(vault: KeychainPremiumVault(), validate: ElevenLabsConnection.validate)
        #endif
    }()

    @State private var key = ""
    @State private var message: String?
    @State private var validation: Task<Void, Never>?
    @State private var confirmingDisconnect = false

    var body: some View {
        Form {
            Section("ElevenLabs") {
                if let connection = Self.connection {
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
        }
        .navigationTitle("Premium voice")
        .alert("Disconnect ElevenLabs?", isPresented: $confirmingDisconnect) {
            Button("Cancel", role: .cancel) {}
            Button("Disconnect", role: .destructive) {
                do { try Self.connection?.disconnect(); message = nil }
                catch { message = error.localizedDescription }
            }
        } message: { Text("This removes the saved key from this device.") }
        .onDisappear {
            key = ""
            validation?.cancel()
        }
    }
}
