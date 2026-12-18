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
    static let archive: PremiumArchive? = {
        #if READER_QA
        guard CommandLine.arguments.contains("--qa-private-backups") else { return nil }
        let service = PrivateBackupFixture()
        #else
        guard let service = AudiobookHTTP.configured else { return nil }
        #endif
        return PremiumArchive(service: service, root: storageDirectory.appending(path: "PendingArchive-v1"))
    }()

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
                        if connection.rejectedCredential {
                            Button("Remove any saved key", role: .destructive) { confirmingDisconnect = true }
                                .disabled(connection.validating)
                        }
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
                if let archive = PremiumEnvironment.archive {
                    NavigationLink("Private backups") { PremiumArchiveScreen(archive: archive) }
                }
            }
        }
        .navigationTitle("Premium voice")
        .alert("Disconnect ElevenLabs?", isPresented: $confirmingDisconnect) {
            Button("Cancel", role: .cancel) {}
            Button("Disconnect", role: .destructive) {
                do {
                    guard let connection = PremiumEnvironment.connection else { return }
                    try connection.disconnect()
                    message = "The saved key and its cloud text permission have been removed."
                } catch { message = error.localizedDescription }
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

private struct PremiumArchiveScreen: View {
    private struct Selection {
        let owner, creation, title: String
    }

    let archive: PremiumArchive
    @Environment(\.scenePhase) private var scenePhase
    @State private var queue: PremiumArchive.Queue?
    @State private var page: PremiumArchive.Page?
    @State private var selected: Selection?
    @State private var confirming = false
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        List {
            Section {
                if let queue {
                    Text(queue.pendingCount == 0 ? "No clips waiting on this device." : "Pending clips on this device · \(queue.pendingCount)")
                    if queue.deletions > 0 {
                        Text("Waiting for Katari to confirm deletion.")
                    }
                }
                if busy { ProgressView("Checking backups") }
                if let error { Text(error) }
                Button("Retry backups and refresh") { Task { await load(retry: true) } }
                    .disabled(busy)
            } footer: {
                Text("Retries use the saved audio and cost no credits. You and Katari’s operator can access your backups in Convex.")
            }
            if let queue {
                let unsent = queue.items.filter { item in
                    page?.owner != queue.owner || page?.items.contains { $0.creation == item.id } != true
                }
                if !unsent.isEmpty {
                    Section("Waiting to upload") {
                        ForEach(unsent) { item in
                            Button(role: .destructive) {
                                selected = Selection(owner: queue.owner, creation: item.id, title: item.title)
                                confirming = true
                            } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    Label("Cancel backup of \(item.title)", systemImage: "xmark.circle")
                                    if let first = item.first, (0..<Int.max).contains(first) {
                                        Text("From passage \(first + 1)").font(.footnote).foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                    }
                    .disabled(busy)
                    .privacySensitive()
                }
            }
            if let page {
                Section("Your backups") {
                    if page.items.isEmpty { Text("No backups on this account.") }
                    ForEach(page.items) { item in
                        HStack {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(verbatim: item.title).font(.headline)
                                Text("\(item.source == "mac" ? "Mac" : "iPhone") · \(item.saved) of \(item.count) clips")
                                if let first = item.first, first >= 0, first < Int.max, let id = item.voice,
                                   let raw = item.model, let model = PremiumModel(rawValue: raw) {
                                    let label = model == .flash ? "Flash v2.5" : "Multilingual v2"
                                    Text("From passage \(first + 1) · \(label) · \(id)")
                                        .font(.footnote).foregroundStyle(.secondary)
                                }
                                Text(Date(timeIntervalSince1970: item.updated / 1_000).formatted())
                                    .font(.footnote).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button(role: .destructive) {
                                selected = Selection(owner: page.owner, creation: item.creation, title: item.title)
                                confirming = true
                            } label: {
                                Image(systemName: "trash").frame(minWidth: 44, minHeight: 44)
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("Delete backup of \(item.title)")
                        }
                    }
                    if page.next != nil {
                        Button("Older backups") { Task { await load(after: page) } }
                    }
                }
                .disabled(busy)
                .privacySensitive()
            }
        }
        .navigationTitle("Private backups")
        .alert("Delete this backup?", isPresented: $confirming, presenting: selected) { item in
            Button("Cancel", role: .cancel) {}
            Button("Delete backup", role: .destructive) { Task { await remove(item) } }
        } message: { item in
            Text("Delete the backup of \(item.title) and cancel its pending uploads? Downloads on this device are kept.")
        }
        .task(id: scenePhase) {
            page = nil
            queue = nil
            selected = nil
            confirming = false
            if scenePhase == .active { await load() }
        }
    }

    private func remove(_ item: Selection) async {
        busy = true
        defer { busy = false }
        do {
            try await archive.delete(item.creation, owner: item.owner)
            await load()
        } catch PremiumArchiveError.deletionPending {
            queue = try? await archive.queue()
            self.error = "Uploads cancelled. Katari will retry deletion when you’re connected."
        } catch {
            self.error = "Couldn’t confirm deletion. Refresh backups to check."
        }
    }

    private func load(after previous: PremiumArchive.Page? = nil, retry: Bool = false) async {
        busy = true
        defer { busy = false }
        error = nil
        queue = try? await archive.queue()
        if retry { await archive.retry() }
        do {
            let result = try await archive.list(after: previous)
            try Task.checkCancellation()
            page = result
        } catch {
            page = nil
            self.error = "Couldn’t load your backups. Check your connection and try again."
        }
        queue = try? await archive.queue()
    }
}
