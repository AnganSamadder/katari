import SwiftUI

/// Stop at the next dispatch or playback boundary. A provider may already be
/// charging for the current clip. Revoking consent still cancels its transport.
@MainActor @Observable
final class PremiumGeneration {
    private(set) var stopping = false

    func stop() { stopping = true }

    func check() throws {
        try Task.checkCancellation()
        if stopping { throw CancellationError() }
    }
}

struct PremiumQuoteScreen: View {
    let edition: Edition
    let position: Int
    let player: PlaybackCoordinator?
    var didStartPlayback: () -> Void = {}
    @State private var job: Task<Void, Never>?
    @State private var generation: PremiumGeneration?
    @State private var showingAudiobooks: Bool?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let hasRecording = !AudiobookLibrary.shared.entries(for: edition).isEmpty
        let hasAudiobooks = AudiobookEnvironment.api != nil || hasRecording
        // Configuring private backups alone must not switch new books to managed billing.
        let audiobooks = showingAudiobooks ?? (hasRecording || PremiumEnvironment.connection == nil)
        NavigationStack {
            Group {
                if audiobooks {
                    AudiobookScreen(edition: edition, position: position, player: player, didStartPlayback: didStartPlayback,
                                    api: AudiobookEnvironment.api, job: $job)
                } else if let connection = PremiumEnvironment.connection, let store = PremiumEnvironment.preferenceStore {
                    ChapterEstimate(edition: edition, position: position, player: player, connection: connection,
                                    didStartPlayback: didStartPlayback, job: $job, generation: $generation)
                        .defaultAppStorage(store)
                } else {
                    Text("Premium voice connection is unavailable in this build.").padding()
                }
            }
            .navigationTitle(audiobooks && hasAudiobooks ? "Audiobook" : "Premium voice")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if PremiumEnvironment.connection != nil {
                    ToolbarItem(placement: .topBarLeading) {
                        Button(audiobooks ? "Personal key" : hasAudiobooks ? "Audiobook" : "From Mac") { showingAudiobooks = !audiobooks }
                            .disabled(job != nil)
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        if let generation { generation.stop() } else { job?.cancel() }
                        player?.stopCachedPreview()
                        dismiss()
                    }
                    .disabled(audiobooks && job != nil)
                }
            }
            .interactiveDismissDisabled(job != nil)
        }
    }
}

private struct PremiumSetupPrompt: View {
    let connection: PremiumConnection

    var body: some View {
        if connection.rejectedCredential { Text("The provider rejected the key.") }
        Text("To review a chapter estimate, connect a key and allow cloud text submission in Shelf Settings → Premium voice.")
            .padding()
    }
}

struct PremiumEstimateSelection: Equatable {
    let editionID: String
    let position: Int
    let voice: String
    let model: PremiumModel

    /// Keep the loaded view and its expanded disclosure while playback advances inside this range.
    func taskSelection(using previous: Self?, quote: PremiumChapterQuote?) -> Self {
        guard let previous, let quote, previous.editionID == editionID,
              quote.passages.contains(position), quote.voice == voice, quote.model == model else { return self }
        return previous
    }
}

private struct ChapterEstimate: View {
    let edition: Edition
    let position: Int
    let player: PlaybackCoordinator?
    let connection: PremiumConnection
    let didStartPlayback: () -> Void
    @Binding var job: Task<Void, Never>?
    @Binding var generation: PremiumGeneration?
    @Environment(\.dismiss) private var dismiss
    @State private var loadingSample = false
    @State private var restoring = false
    @State private var backingUp = false
    @State private var confirmingBackup = false
    @State private var recoveryMessage: String?
    private var generating: Bool { generation != nil }
    @State private var requests = 0
    @State private var status: String?
    @State private var revision = 0
    @State private var refreshedRevision = -1

    private struct LoadKey: Equatable {
        let scope: PremiumEstimateSelection
        let revision: Int
        let audioRevision: Int
        let authorized: Bool
        let generating: Bool
    }

    @AppStorage("premium.voiceID") private var voice = ""
    @AppStorage("premium.model") private var model = PremiumModel.flash
    @State private var budget: PremiumLocalBudget?
    @State private var loaded: PremiumEstimateSelection?
    @State private var storageApproval: PremiumDownloads.ChapterSave?
    @State private var confirmingSave = false
    @State private var generationSave: PremiumDownloads.GenerationSave?
    @State private var confirmingGenerationSave = false
    @State private var result: Result<PremiumChapterQuote, PremiumQuoteError>?

    var body: some View {
        let current = PremiumEstimateSelection(editionID: edition.id, position: position, voice: voice, model: model)
        let scope = current.taskSelection(using: loaded, quote: try? result?.get())
        let authorized = connection.status == .connected && connection.allowsCloudText
        List {
            if loaded == scope, let result {
                if case let .success(quote) = result, let archive = PremiumEnvironment.archive {
                    privateBackups(quote, archive: archive)
                }
                if case let .success(quote) = result, quote.missingIndices.isEmpty, let player {
                    Section("Narration chapter \(quote.chapter)") {
                        if let title = quote.title { Text(verbatim: title) }
                        cachedSize(quote)
                        Text("Replaying sends no text and uses no additional budget.")
                        previewButton(quote, player: player)
                        Button("Play cached chapter") { playCached(quote, player: player, sample: false) }
                            .accessibilityIdentifier("premium.replay")
                            .disabled(job != nil)
                        if let approval = storageApproval, approval.quote == quote {
                            Button("Save chapter for offline playback") { confirmingSave = true }
                                .disabled(job != nil)
                                .accessibilityIdentifier("premium.save")
                                .alert("Save this chapter on this device?", isPresented: $confirmingSave, presenting: approval) { selected in
                                    Button("Cancel", role: .cancel) {}
                                    Button("Save chapter") { save(selected) }
                                } message: { selected in
                                    Text("Confirm your provider plan and rights to \(selected.quote.bookTitle), chapter \(selected.quote.chapter), allow offline storage. Saving sends no text. Older saved clips may be removed to make room.")
                                }
                        }
                        if let text = status ?? player.message { Text(text) }
                    }
                } else if authorized {
                    switch result {
                    case let .success(quote): details(quote)
                    case let .failure(error): Text(error.localizedDescription)
                    }
                } else {
                    setupPrompt
                }
                if case let .success(quote) = result, !quote.cachedRequestIDs.isEmpty,
                   !quote.missingIndices.isEmpty, let player {
                    if !authorized { cachedSize(quote) }
                    previewButton(quote, player: player)
                }
            } else if !authorized {
                setupPrompt
            } else {
                ProgressView("Calculating chapter estimate")
            }
        }
        .accessibilityIdentifier("premium.chapterEstimate")
        .onChange(of: scope) { _, _ in
            if let generation { generation.stop() } else { job?.cancel() }
            player?.stopCachedPreview()
            status = nil
            recoveryMessage = nil
            confirmingBackup = false
        }
        .onPlaybackInterruption { job?.cancel() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
            job?.cancel()
        }
        .onChange(of: connection.sessionAudio.revision) { stopSample() }
        .onChange(of: connection.authorizationRevision) { stopSample() }
        .onDisappear {
            if let generation { generation.stop() } else { job?.cancel() }
            player?.stopCachedPreview()
        }
        .task(id: LoadKey(scope: scope, revision: revision, audioRevision: connection.sessionAudio.revision, authorized: authorized, generating: generating)) {
            guard !generating else { return }
            do {
                let balance = await PremiumLocalBudget.read(from: PremiumEnvironment.budgetURL)
                let history: PremiumAttemptHistory
                switch balance {
                case let .available(_, recorded): history = recorded
                case .unavailable: history = .init()
                }
                let quote = try await connection.sessionAudio.estimate(edition: edition, position: position, voice: voice,
                                                                   model: model, history: history)
                let storage = try await connection.sessionAudio.storageApproval(for: quote)
                let generationStorage = await connection.sessionAudio.generationSave(for: quote)
                try Task.checkCancellation()
                generationSave = generationStorage
                storageApproval = storage
                budget = balance
                result = .success(quote)
            } catch let error as PremiumQuoteError {
                guard !Task.isCancelled else { return }
                result = .failure(error)
            } catch {
                guard !Task.isCancelled else { return }
                result = .failure(.unavailable)
            }
            refreshedRevision = revision
            loaded = scope
        }
    }

    @ViewBuilder private var setupPrompt: some View {
        PremiumSetupPrompt(connection: connection)
        if let status { Text(status) }
    }

    private func cachedSize(_ quote: PremiumChapterQuote) -> some View {
        Text("Audio available this session: \(quote.cachedByteCount) bytes")
            .accessibilityIdentifier("premium.cachedSize")
    }

    @ViewBuilder private func details(_ quote: PremiumChapterQuote) -> some View {
        Section("Narration chapter \(quote.chapter)") {
            if let title = quote.title, !title.isEmpty { Text(verbatim: title) }
            Text("Passages \(quote.passages.lowerBound + 1)–\(quote.passages.upperBound)")
            Text("\(quote.model.rawValue) · voice \(quote.voice)")
            if !quote.cachedRequestIDs.isEmpty {
                Text("Audio already available for \(quote.cachedRequestIDs.count) of \(quote.chunks.count) requests.")
            }
            cachedSize(quote)
            Text("Characters to send: \(quote.characters)")
            if quote.hasRecordedAttempt {
                Text("This device recorded a previous narration request for some or all of this chapter.")
                    .accessibilityIdentifier("premium.recordedAttempt")
            }
            DisclosureGroup("Request details (\(quote.missingIndices.count))") {
                ForEach(quote.missingIndices, id: \.self) { index in
                    let chunk = quote.chunks[index]
                    Text("Request \(index + 1) · passages \(chunk.passages.lowerBound + 1)–\(chunk.passages.upperBound + 1) · \(chunk.characters) characters · USD \(usd(chunk.characters * quote.model.microdollarsPerCharacter))")
                }
            }
        }
        Section("Estimated cost") {
            Text("USD \(usd(quote.microdollars)) at USD \(usd(quote.model.microdollarsPerCharacter * 1_000)) per 1,000 characters.")
            if let budget {
                switch budget {
                case let .available(remaining, _):
                    Text("Remaining local budget: USD \(usd(remaining))")
                    if quote.microdollars > remaining {
                        Text("The estimated cost exceeds the remaining local budget.")
                    }
                case .unavailable:
                    Text("The local budget could not be read.")
                }
            }
            Text("This estimate is calculated on this device. Account rates and credits may differ.")
        }
        if let player {
            Section("Chapter narration") {
                if let generation, generation.stopping {
                    ProgressView(requests == 0 ? "Stopping generation" : "Finishing the current request")
                } else if let generation {
                    ProgressView(requests == 0 ? "Preparing chapter" : "Preparing request \(requests) of \(quote.missingIndices.count)")
                    Button("Stop generation") { generation.stop() }
                } else if !quote.hasRecordedAttempt, case let .available(remaining, _) = budget, quote.microdollars <= remaining {
                    #if READER_QA
                    Text("Approval generates test audio on this device.")
                    #else
                    if PremiumEnvironment.archive == nil {
                        Text("This build can’t back up new narration. Cached audio and device voices are still available.")
                    } else {
                        Text("Approval sends the listed passages to ElevenLabs. Katari backs up each new clip, the book title, voice ID and passage fingerprints in Convex. You and Katari’s operator can access the backups. Only approve if you have permission to share and store this material.")
                        Text("This device keeps pending clips until backed up. Manage backups in Settings → Premium voice.")
                    }
                    #endif
                    Button(quote.cachedRequestIDs.isEmpty ? "Approve and play chapter" : "Approve remaining requests and play") { submit(quote, player: player) }
                        .disabled(!canApprove)
                        .accessibilityIdentifier("premium.approve")
                    if let saving = generationSave, saving.quote == quote {
                        Button("Approve and save for offline playback") { confirmingGenerationSave = true }
                            .disabled(!canApprove)
                            .accessibilityIdentifier("premium.generateAndSave")
                            .alert("Generate and save this chapter?", isPresented: $confirmingGenerationSave, presenting: saving) { selection in
                                Button("Cancel", role: .cancel) {}
                                Button("Approve and save") { submit(selection.quote, player: player, saving: selection) }
                            } message: { selection in
                                let plan = selection.quote
                                Text("Confirm your provider plan and rights to \(plan.bookTitle), chapter \(plan.chapter), allow offline storage. Approve \(plan.missingIndices.count) requests for an estimated USD \(usd(plan.microdollars)). Completed clips are saved even if a later request fails. Older downloads may be removed to make room.")
                            }
                    }
                } else if quote.hasRecordedAttempt {
                    if PremiumEnvironment.archive != nil {
                        Text("A previous attempt is recorded. Try restoring a backup or use device voice.")
                    } else {
                        Text("A previous attempt is recorded. Use device voice to continue.")
                    }
                }
                if let status { Text(status).accessibilityIdentifier("premium.status") }
            }
        }
    }

    private var canApprove: Bool {
        #if !READER_QA
        guard PremiumEnvironment.archive != nil else { return false }
        #endif
        return job == nil && refreshedRevision == revision && PremiumEnvironment.budgetURL.isFileURL
    }

    private func previewButton(_ quote: PremiumChapterQuote, player: PlaybackCoordinator) -> some View {
        Button(player.isPreviewingSample || loadingSample ? "Stop preview" : "Preview cached sample") {
            if player.isPreviewingSample || loadingSample { stopSample() }
            else { playCached(quote, player: player, sample: true) }
        }
        .accessibilityIdentifier("premium.preview")
        .disabled(job != nil && !loadingSample)
    }

    private func stopSample() {
        if loadingSample { job?.cancel() }
        player?.stopCachedPreview()
    }

    private func startChapter(_ chapter: PremiumGeneratedChapter, player: PlaybackCoordinator, intent: Int) -> Bool {
        let changed = player.playbackIntent != intent
        guard player.playPremiumChapter(chapter, ifCurrent: intent) else {
            status = changed ? "Playback changed. Choose Play to start the chapter."
                             : (player.message ?? "Chapter audio could not start. Use device voice to continue.")
            return false
        }
        didStartPlayback()
        dismiss()
        return true
    }

    private func privateBackups(_ quote: PremiumChapterQuote, archive: PremiumArchive) -> some View {
        Section {
            if restoring {
                ProgressView("Restoring backups")
            } else if backingUp {
                ProgressView("Checking saved clips")
            } else {
                if !quote.missingIndices.isEmpty {
                    Button("Restore my backed-up clips") { restore(quote, from: archive) }
                        .disabled(job != nil)
                        .accessibilityIdentifier("premium.restore")
                }
                if !quote.cachedRequestIDs.isEmpty {
                    Button("Back up saved clips") { confirmingBackup = true }
                        .disabled(job != nil)
                        .accessibilityIdentifier("premium.backUpSaved")
                        .alert("Back up this chapter’s saved clips?", isPresented: $confirmingBackup) {
                            Button("Cancel", role: .cancel) {}
                            Button("Back up clips") { backUp(quote, to: archive) }
                        } message: {
                            Text("Allow Katari to store the audio, title, voice, timing and fingerprints for \(quote.bookTitle), chapter \(quote.chapter), in Convex. You and Katari’s operator can access them. Only continue if you have permission to store this material.")
                        }
                }
            }
            if let recoveryMessage { Text(recoveryMessage) }
        } footer: {
            Text("Katari checks your private backups using chapter and voice fingerprints. No text is sent and no credits are used.")
        }
    }

    private func backUp(_ quote: PremiumChapterQuote, to archive: PremiumArchive) {
        guard job == nil else { return }
        player?.stopCachedPreview()
        recoveryMessage = nil
        backingUp = true
        job = Task { @MainActor in
            defer { job = nil; backingUp = false }
            do {
                let files = try await connection.sessionAudio.verifiedClips(for: quote)
                try Task.checkCancellation()
                let added = try await archive.backUpSaved(quote, edition: edition, files: files)
                try Task.checkCancellation()
                recoveryMessage = added == 0 ? "These clips are already backed up or waiting to upload." : "Backup queued. Check Private backups in Settings for progress."
            } catch {
                if !Task.isCancelled { recoveryMessage = "Couldn’t queue all clips. Check Private backups in Settings and try again." }
            }
        }
    }

    private func restore(_ quote: PremiumChapterQuote, from archive: PremiumArchive) {
        guard job == nil else { return }
        player?.stopCachedPreview()
        recoveryMessage = nil
        restoring = true
        job = Task { @MainActor in
            defer { job = nil; restoring = false }
            do {
                let (clips, requested) = try await archive.restoreChapter(quote, edition: edition)
                try Task.checkCancellation()
                guard quote.editionID == edition.id, quote.passages.contains(position),
                      voice == quote.voice, model == quote.model else { return }
                if clips.isEmpty {
                    recoveryMessage = "No matching clips in your private backups."
                    return
                }
                for clip in clips { connection.sessionAudio.remember(clip) }
                if clips.count == requested {
                    status = "Chapter restored from your private backups."
                } else {
                    recoveryMessage = "Restored \(clips.count) of \(requested) missing clips."
                }
            } catch {
                if !Task.isCancelled { recoveryMessage = "Couldn’t verify your backups. Check your connection and try again." }
            }
        }
    }

    private func playCached(_ quote: PremiumChapterQuote, player: PlaybackCoordinator, sample: Bool) {
        guard job == nil else { return }
        status = nil
        loadingSample = sample
        let intent = sample ? player.playbackIntent : player.beginChapterRequest()
        let generation = player.generation
        job = Task { @MainActor in
            defer { loadingSample = false; job = nil }
            do {
                let excerpt = sample ? try await connection.sessionAudio.sample(quote) : nil
                let chapter = sample ? nil : try await connection.sessionAudio.replay(quote)
                try Task.checkCancellation()
                guard player.edition.id == quote.editionID, quote.passages.contains(player.position),
                      voice == quote.voice, model == quote.model else { return }
                if let excerpt {
                    guard player.generation == generation else {
                        status = "Playback changed. Try the preview again."
                        return
                    }
                    player.previewCachedSample(excerpt)
                } else if let chapter {
                    _ = startChapter(chapter, player: player, intent: intent)
                } else {
                    status = "Cached audio is unavailable. Use device voice to continue."
                    revision += 1
                }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                status = "Couldn’t open the cached audio. Check local storage or use device voice."
                revision += 1
            }
        }
    }

    private func save(_ approval: PremiumDownloads.ChapterSave) {
        let quote = approval.quote
        guard job == nil, storageApproval == approval, edition.id == quote.editionID,
              quote.passages.contains(position), voice == quote.voice, model == quote.model else { return }
        job = Task { @MainActor in
            defer { job = nil; revision += 1 }
            do {
                try await connection.sessionAudio.save(approval)
                status = "Chapter saved for offline playback."
            } catch is CancellationError {
                return
            } catch {
                status = "The chapter could not be fully saved. Review Premium downloads in Settings and try again."
            }
        }
    }

    private func submit(_ quote: PremiumChapterQuote, player: PlaybackCoordinator, saving: PremiumDownloads.GenerationSave? = nil) {
        guard job == nil, refreshedRevision == revision else { return }
        let intent = player.beginChapterRequest()
        let current = PremiumGeneration()
        generation = current
        requests = 0
        status = nil
        let authorization = connection.authorizationRevision
        let check: @MainActor @Sendable () throws -> Void = {
            try current.check()
            guard connection.authorizationRevision == authorization, connection.status == .connected, connection.allowsCloudText,
                  quote.passages.contains(player.position), player.edition.id == quote.editionID,
                  voice == quote.voice, model == quote.model else { throw PremiumReservationError.stale }
        }
        job = Task { @MainActor in
            defer { generation = nil; job = nil }
            do {
                #if READER_QA
                let chapter = try await PremiumTestNarration.generate(approved: quote, edition: edition, connection: connection,
                                                                     saving: saving, didStart: { requests += 1 }, checkSelection: check)
                #else
                let chapter = try await ElevenLabsNarration.generate(approved: quote, edition: edition,
                                                                     saving: saving, didStart: { requests += 1 }, checkSelection: check)
                #endif
                try check()
                if startChapter(chapter, player: player, intent: intent) { return }
            } catch is CancellationError {
                if current.stopping, requests > 0, !Task.isCancelled {
                    status = "Generation stopped. Completed clips are ready to replay."
                } else {
                    status = requests == 0 ? "Generation stopped." : "Generation stopped. A submitted request may still count toward your budget."
                }
            } catch {
                status = Self.message(for: error)
            }
            revision += 1
        }
    }

    private static func message(for error: Error) -> String {
        switch error {
        case PremiumArchiveError.unavailable: "Katari couldn’t verify private backups. No narration request was sent."
        case PremiumArchiveError.storage: "This device couldn’t queue a backup. Generation stopped. The completed clip is available this session."
        case PremiumDispatchError.accessDenied: "The provider rejected the key. Reconnect in Premium voice settings."
        case PremiumDispatchError.quotaLimited: "The provider reported a quota limit. Review the estimate before retrying."
        case PremiumTransportError.offline: "Offline. Try again when connected."
        case PremiumTransportError.uncertain: "The request outcome is unknown. Check your provider usage."
        case PremiumAudioError.malformedResponse, PremiumTransportError.responseTooLarge: "The provider returned unusable audio. Check your provider usage."
        case PremiumReservationError.previousAttempt: "This chapter already has a recorded attempt."
        case PremiumReservationError.budgetExceeded: "This chapter exceeds the remaining local budget."
        case PremiumReservationError.stale: "The selection changed. Review the new estimate."
        case PremiumReservationError.storage: "Local narration storage is unavailable. Review Premium downloads and the estimate before retrying."
        case PremiumReservationError.busy: "Another chapter is being generated."
        default: "Chapter narration is unavailable. Review your connection and estimate."
        }
    }

    private func usd(_ microdollars: Int) -> String {
        (Double(microdollars) / 1_000_000).formatted(.number.precision(.fractionLength(2...6)))
    }
}
