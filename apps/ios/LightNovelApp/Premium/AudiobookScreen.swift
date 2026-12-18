import SwiftUI
import UniformTypeIdentifiers

/// Shared by Listen and the EPUB reader. The approved range stays fixed as the player advances.
struct AudiobookScreen: View {
    let edition: Edition
    let position: Int
    let player: PlaybackCoordinator?
    let didStartPlayback: () -> Void
    let api: AudiobookAPI?
    @Binding var job: Task<Void, Never>?
    @Environment(\.dismiss) private var dismiss
    @State private var anchor: Int?
    @State private var scope = AudiobookScope.chapter
    @State private var model = "gpt-6.3-astra"
    @State private var narrator: String?
    @State private var voices: [AudiobookVoice] = []
    @State private var estimate: Estimate?
    @State private var approving = false
    @State private var showingCredits = false
    @State private var balance: Int?
    @State private var message: String?
    @State private var polling = 0
    @State private var workLabel: String?
    @State private var picking = false
    @State private var importProgress: String?
    private let library = AudiobookLibrary.shared

    private struct Estimate {
        let selection: AudiobookSelection
        let quote: AudiobookQuote
    }

    private var recordings: [AudiobookLibrary.Recording] { library.recordings(for: edition) }
    private var active: AudiobookLibrary.Entry? { recordings.first { $0.primary.status.isActive }?.primary }

    var body: some View {
        List {
            if let importProgress {
                ProgressView(importProgress)
                Button("Cancel import", role: .cancel) { job?.cancel() }
            } else {
                contents.disabled(job != nil)
            }
        }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.data], allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls):
                run("Importing recording") {
                    defer { importProgress = nil }
                    estimate = nil
                    var started = 0
                    do {
                        try await Self.importFiles(urls, edition: edition, library: library,
                                                   player: player, position: position) { number in
                            started = number
                            importProgress = urls.count > 1 ? "Checking file \(number) of \(urls.count)" : "Checking and saving recording"
                        }
                    } catch is CancellationError {
                        if started > 1 { message = "Stopped. The first \(started - 1) of \(urls.count) files are saved." }
                    } catch {
                        message = urls.count > 1
                            ? "Imported \(max(0, started - 1)) of \(urls.count). Stopped at file \(started). \(error.localizedDescription)"
                            : error.localizedDescription
                    }
                }
            case .failure(let error):
                message = error.localizedDescription
            }
        }
        .onDisappear { if importProgress != nil { job?.cancel() } }
        .onAppear { if anchor == nil { anchor = position } }
        .onChange(of: scope) { invalidate() }
        .onChange(of: model) { invalidate() }
        .onChange(of: narrator) { invalidate() }
        .sheet(isPresented: $showingCredits) {
            if let api {
                AudiobookCreditSheet(service: api.service) { balance = $0 }
            }
        }
        .task(id: (active?.id ?? "") + String(polling)) {
            guard let active, let api else { return }
            await poll(active, api: api)
        }
    }

    // Verify each file separately so a failed or cancelled selection keeps the
    // completed chapters, including any that extended the current recording.
    static func importFiles(_ urls: [URL], edition: Edition, library: AudiobookLibrary,
                            player: PlaybackCoordinator?, position: Int? = nil, starting: (Int) -> Void) async throws {
        for (index, url) in urls.enumerated() {
            starting(index + 1)
            let previous = library.selectedRecording(for: edition)
            try await library.importRecording(url, edition: edition, preserving: { player?.position ?? position })
            if let player, player.isUsingAudiobook, let previous, previous.primary.isImported,
               let current = library.selectedRecording(for: edition), current.primary.isImported {
                player.updateRecording(from: previous, to: current,
                                       loader: library.loader(current.primary, edition: edition, api: nil))
            }
        }
    }

    private var contents: some View {
        Group {
            if let workLabel { ProgressView(workLabel) }
            if let message { Text(message).accessibilityIdentifier("audiobook.notice") }
            if let api, let pending = library.pending(for: edition), job == nil {
                Section {
                    Button("Check request status") {
                        run("Checking request") { try await library.recover(edition: edition, api: api) }
                    }
                } footer: {
                    Text("A request for up to \(pending.credits) credits may have started. Checking won’t submit it again.")
                }
            }
            let items = recordings
            let preparing = items.first { $0.primary.status.isActive }
            if let preparing { recording(preparing) }
            ForEach(items.filter { $0.id != preparing?.id }) { item in
                recording(item)
            }
            Section {
                Button("Import recording", systemImage: "folder") { picking = true }
                    .accessibilityIdentifier("audiobook.import")
            } footer: {
                if items.contains(where: { $0.primary.isImported }) {
                    Text("Select one or more .katariaudio files for this EPUB. Matching chapters play together. A longer recording takes the place of excerpts it covers.")
                } else {
                    Text("Use the same EPUB with Katari on your Mac. Sign in with ChatGPT or use an OpenAI API key to direct the cast. ElevenLabs bills separately for the voices. Save the .katariaudio file to Files and import it here to listen offline.")
                }
            }
            if let api, preparing == nil, library.pending(for: edition) == nil {
                selection(api)
                if let estimate { approval(estimate, api: api) }
            }
            if let api {
                Section {
                    Button {
                        showingCredits = true
                    } label: {
                        LabeledContent("Audiobook credits", value: balance?.formatted() ?? "View balance")
                    }
                    if let service = api.service as? AudiobookHTTP {
                        DisclosureGroup("Audiobook account") {
                            if let id = try? service.accountID() {
                                Text(verbatim: id).font(.caption.monospaced()).textSelection(.enabled)
                            }
                            Text("This account uses iCloud Keychain when available. Keep it enabled to use the same balance on another device.")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            if let player, player.isUsingAudiobook {
                Button("Use device voice", systemImage: "speaker.wave.2") {
                    player.useDeviceNarration()
                    dismiss()
                }
            }
        }
    }

    @ViewBuilder private func selection(_ api: AudiobookAPI) -> some View {
        let range = scope.range(edition, at: anchor ?? position)
        Section {
            Text(edition.title).font(.headline)
            Picker("Range", selection: $scope) {
                ForEach(AudiobookScope.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("audiobook.scope")
            if let range {
                Text("Passages \(range.lowerBound + 1)–\(range.upperBound) of \(edition.passages.count)")
                    .foregroundStyle(.secondary).font(.subheadline)
            }
            if !voices.isEmpty {
                Picker("Narrator", selection: $narrator) {
                    Text("Director’s choice").tag(nil as String?)
                    ForEach(voices, id: \.voiceId) { voice in
                        Text(voice.style).tag(Optional(voice.voiceId))
                    }
                }
            }
            Picker("Director", selection: $model) {
                Text("GPT-6.3 Astra").tag("gpt-6.3-astra")
                Text("GPT-6.2 Sol").tag("gpt-6.2-sol")
            }
            if let range, estimate == nil {
                Button("Check for audio", systemImage: "headphones") {
                    check(range, api: api)
                }
                .accessibilityIdentifier("audiobook.check")
            }
        } header: {
            Text(recordings.isEmpty ? "Listen with a cast" : "Prepare another selection")
        } footer: {
            if estimate == nil {
                Text("Check your recordings for a match. Katari sends fingerprints of the book and passages, their lengths and language. These can identify a book. No book text goes to an AI service during this check.")
            }
        }
    }

    @ViewBuilder private func approval(_ estimate: Estimate, api: AudiobookAPI) -> some View {
        let quote = estimate.quote
        let overlap = recordings.contains { $0.primary.isImported && $0.range.overlaps(estimate.selection.range) }
        Section {
            LabeledContent("Passages already recorded", value: "\(quote.reused) of \(quote.total)")
                .accessibilityIdentifier("audiobook.coverage")
            if let voice = style(quote.narrator) {
                LabeledContent("Narrator", value: voice)
            }
            if let popular = quote.popular, let name = style(popular), popular != narrator, popular != quote.narrator {
                Button("Try readers’ choice · \(name)") { narrator = popular }
            }
            if quote.shared {
                Label("Catalog audio requires an internet connection.", systemImage: "antenna.radiowaves.left.and.right")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if !quote.available {
                Text("New narration isn’t available for this cast right now. You can choose another narrator or use a device voice.")
            } else if quote.credits == 0 {
                Button("Use recording for free") { submit(estimate, api: api) }
                    .accessibilityIdentifier("audiobook.free")
            } else {
                LabeledContent("Maximum cost", value: "\(quote.credits.formatted()) credits")
                    .accessibilityIdentifier("audiobook.price")
                if overlap {
                    Label("You already have imported audio for this selection. Online generation can charge for those passages again. Choose a missing chapter to avoid recording it twice.",
                          systemImage: "exclamationmark.triangle")
                        .font(.footnote)
                        .accessibilityIdentifier("audiobook.overlap")
                }
                if quote.audioReview != nil {
                    Text("Three AI listeners check each new scene for missing words, pronunciation, voice consistency, expression and timing. Katari can retry a scene once at no extra cost.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if (balance ?? quote.balance) < quote.credits {
                    Button("Get credits") { showingCredits = true }
                } else {
                    Button("Review and create") { approving = true }
                        .accessibilityIdentifier("audiobook.review")
                        .alert("Create this audiobook?", isPresented: $approving) {
                            Button("Cancel", role: .cancel) {}
                            Button("Approve \(quote.credits.formatted()) credits") { submit(estimate, api: api) }
                        } message: {
                            let review = quote.audioReview == nil ? "" : " OpenAI also receives new audio to check it against the book. One retake per scene is included."
                            let notice = overlap ? "This can charge for passages already imported on this device. " : ""
                            Text("\(notice)I have permission to narrate and save this selection. Katari sends the title and text to OpenAI for casting, and speech with nearby context to ElevenLabs.\(review) You and Katari’s operator can access the title, cast, timing and audio in private storage. Other readers can’t. Only completed new passages cost credits.")
                        }
                }
            }
        } header: {
            Text(quote.credits == 0 ? "Recording found" : "Your estimate")
        } footer: {
            if quote.credits > 0 {
                Text("The director assigns a narrator and character voices. ElevenLabs records the missing passages. Each new character of text costs one credit, including any lines needed for a clean audio edit.")
            } else {
                Text("No generation or text upload is needed.")
            }
        }
    }

    private func style(_ id: String?) -> String? { voices.first { $0.voiceId == id }?.style }

    private func recording(_ recording: AudiobookLibrary.Recording) -> some View {
        AudiobookRecording(recording: recording, edition: edition, api: recording.primary.isImported ? nil : api,
                           player: player, play: { play(recording) }, refresh: { message = nil; polling += 1 })
            .id(recording.id)
    }

    private func play(_ recording: AudiobookLibrary.Recording) {
        let entry = recording.primary
        guard let player, entry.status.completed > 0 else { return }
        player.pause()
        let parts = entry.status.parts.filter { entry.status.catalogUnavailable != true || $0.licensed == false }
        guard let first = parts.first else { message = "Catalog access has ended."; return }
        let inRecording = entry.isImported ? recording.range.contains(player.position) : parts.contains { part in
            let start = entry.offset + part.first
            return (start..<(start + part.starts.count)).contains(player.position)
        }
        guard inRecording || player.seek(to: entry.offset + first.first) else {
            message = player.message
            return
        }
        guard library.select(entry, edition: edition) else {
            message = "Couldn’t save the audiobook selection. Check device storage and try again."
            return
        }
        player.useAudiobook(timing: library.timing(for: entry), timeline: AudiobookTimeline(recording, edition: edition),
                            loader: library.loader(entry, edition: edition, api: api))
        guard player.isPlaying else {
            message = player.message ?? "Unable to start playback."
            return
        }
        didStartPlayback()
        dismiss()
    }

    private func invalidate() {
        estimate = nil
        message = nil
    }

    private func check(_ range: Range<Int>, api: AudiobookAPI) {
        run("Checking for recordings") {
            let selection = try await Self.fingerprint(edition, range: range, model: model, narrator: narrator)
            let quote = try await api.quote(selection)
            try Task.checkCancellation()
            voices = quote.voices
            balance = quote.balance
            estimate = Estimate(selection: selection, quote: quote)
        }
    }

    @concurrent private static func fingerprint(_ edition: Edition, range: Range<Int>, model: String,
                                               narrator: String?) async throws -> AudiobookSelection {
        try AudiobookSelection(edition: edition, range: range, model: model, narrator: narrator)
    }

    private func submit(_ estimate: Estimate, api: AudiobookAPI) {
        run("Preparing narration") {
            defer { self.estimate = nil; balance = nil }
            try await library.submit(estimate.selection, quote: estimate.quote, edition: edition, api: api)
        }
    }

    private func run(_ label: String, action: @escaping @MainActor () async throws -> Void) {
        guard job == nil else { return }
        message = nil
        workLabel = label
        job = Task { @MainActor in
            defer { job = nil; workLabel = nil }
            do { try await action() }
            catch is CancellationError {}
            catch { message = error.localizedDescription }
        }
    }

    private func poll(_ entry: AudiobookLibrary.Entry, api: AudiobookAPI) async {
        do {
            while !Task.isCancelled {
                let status = try await api.status(entry.id)
                try Task.checkCancellation()
                guard recordings.contains(where: { $0.id == entry.id }) else { return }
                try library.record(status, offset: entry.offset, edition: edition)
                if !status.isActive { return }
                try await Task.sleep(for: .seconds(3))
            }
        } catch {
            if !Task.isCancelled { message = error.localizedDescription }
        }
    }
}
