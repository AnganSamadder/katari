import SwiftUI

struct AudiobookRecording: View {
    let entry: AudiobookLibrary.Entry
    let edition: Edition
    let api: AudiobookAPI?
    let player: PlaybackCoordinator?
    let play: () -> Void
    let refresh: () -> Void
    @State private var downloaded = false
    @State private var progress: Int?
    @State private var operation: Task<Void, Never>?
    @State private var errorMessage: String?
    @State private var deleting = false
    @State private var offering = false
    private let library = AudiobookLibrary.shared
    private var status: AudiobookStatus { entry.status }
    private var hasPersonalAudio: Bool { status.parts.contains { $0.licensed == false } }

    var body: some View {
        Section {
            LabeledContent("Passages \(entry.offset + 1)–\(entry.offset + status.total)", value: label)
                .accessibilityIdentifier("audiobook.recording")
            if status.isActive {
                ProgressView(value: Double(status.completed), total: Double(status.total)) {
                    Text("\(status.completed) of \(status.total) passages")
                }
                if let api {
                    Button("Refresh status", action: refresh)
                    Button("Stop generating", role: .destructive) {
                        run {
                            let updated = try await api.cancel(entry.id)
                            try library.record(updated, offset: entry.offset, edition: edition)
                        }
                    }
                }
            }
            if status.catalogUnavailable == true {
                Text(hasPersonalAudio
                     ? "Catalog access has ended. You can still play your own passages or check for audio to fill the gaps."
                     : "Catalog access has ended. Check for audio to find another recording.")
                    .foregroundStyle(.secondary)
            } else if status.error == "rate_limited" {
                Text("The daily narration limit has been reached. Check for audio again tomorrow to continue.")
                    .foregroundStyle(.secondary)
            } else if status.state == "uncertain" {
                Text("The provider did not confirm the last request. Katari stopped without repeating it. Only completed passages were charged.")
                    .foregroundStyle(.secondary)
            } else if status.state == "failed" {
                Text("Generation stopped. Check for audio again to continue from available passages.")
                    .foregroundStyle(.secondary)
            }
            if !status.isActive, let api, status.shared || status.contribution != nil {
                Button("Refresh catalog status") {
                    run {
                        let updated = try await api.status(entry.id)
                        guard library.entries(for: edition).contains(where: { $0.id == entry.id }) else { return }
                        try library.record(updated, offset: entry.offset, edition: edition)
                    }
                }
            }
            if status.completed > 0, player != nil, status.catalogUnavailable != true || hasPersonalAudio {
                Button(status.completed == status.total && status.catalogUnavailable != true ? "Play audiobook" : "Play available passages", systemImage: "play.fill", action: play)
                    .accessibilityIdentifier("audiobook.play")
            }
            if status.state == "ready" {
                if !status.shared && !entry.isImported { downloadControls }
                if let cast = status.cast, !cast.isEmpty, status.catalogUnavailable != true {
                    DisclosureGroup("Narrator and cast") {
                        ForEach(cast) { role in
                            LabeledContent(role.name, value: role.voice)
                        }
                    }
                }
                if let api, status.catalogUnavailable != true || status.recommended {
                    Button(status.recommended ? "Withdraw narrator vote" : "Recommend this narrator", systemImage: status.recommended ? "hand.thumbsup.fill" : "hand.thumbsup") {
                        run {
                            try await api.vote(entry.id, recommend: !status.recommended)
                            let updated = try await api.status(entry.id)
                            try library.record(updated, offset: entry.offset, edition: edition)
                            for other in library.entries(for: edition) where other.id != entry.id && !other.isImported {
                                var row = other.status
                                row.recommended = updated.recommended && row.narrator == updated.narrator
                                try library.record(row, offset: other.offset, edition: edition)
                            }
                        }
                    }
                    .accessibilityIdentifier("audiobook.recommend")
                    if let contribution = status.contribution, !status.shared {
                        contributionControls(contribution, api: api)
                    }
                }
            }
            if let errorMessage { Text(errorMessage).font(.footnote) }
            if !status.isActive || errorMessage != nil {
                Button(api == nil ? "Remove from device" : "Delete recording", role: .destructive) { deleting = true }
                    .accessibilityIdentifier("audiobook.delete")
                    .alert("Delete this recording?", isPresented: $deleting) {
                        Button("Cancel", role: .cancel) {}
                        Button("Delete", role: .destructive) {
                            run {
                                if let api { try await api.delete(entry.id) }
                                if library.selected(for: edition)?.id == entry.id {
                                    player?.pause()
                                    player?.useDeviceNarration()
                                }
                                guard await library.remove(entry, edition: edition) else { throw CocoaError(.fileWriteUnknown) }
                            }
                        }
                    } message: {
                        if entry.isImported {
                            Text("This removes the imported recording from this device. Your EPUB and the original file in Files stay where they are.")
                        } else {
                            Text(api == nil ? "This removes the local copy. Any server copy stays in your account." : "This stops any remaining work and deletes this recording from your account and its downloads from this device. Your EPUB stays on the Shelf.")
                        }
                    }
            }
        } header: {
            Text(entry.isImported ? "Recording from Mac" : status.shared ? "Catalog recording" : status.contribution == "published" ? "Published recording" : "Your recording")
        } footer: {
            if entry.isImported {
                Text("If audio is missing, import the original .katariaudio file again.")
            } else if status.state == "ready" {
                Text("Used \(status.used) credits. A vote shares the narrator choice for this book, without sharing the audio or text.")
            } else {
                Text("Used \(status.used) of \(status.credits) credits. You can close this screen and return later.")
            }
        }
        .disabled(operation != nil)
        .task(id: entry.id) {
            if !entry.isImported { downloaded = await library.downloaded(entry) }
        }
        .onDisappear { if progress != nil { operation?.cancel() } }
        if progress != nil {
            Button("Pause download") { operation?.cancel() }
        }
    }

    @ViewBuilder private func contributionControls(_ state: String, api: AudiobookAPI) -> some View {
        if state == "eligible" {
            Button("Offer recording to the catalog", systemImage: "person.2") { offering = true }
                .accessibilityIdentifier("audiobook.offer")
                .alert("Offer this recording for review?", isPresented: $offering) {
                    Button("Cancel", role: .cancel) {}
                    Button("Offer recording") { contribute(true, api: api) }
                } message: {
                    Text("I authorize Katari to review this recording and, if the rights are verified, stream it and reuse matching passages for eligible readers. My EPUB stays private. I can withdraw the recording at any time.")
                }
        } else if state == "pending" || state == "published" {
            Text(state == "pending" ? "Offered for rights review" : "Available to eligible readers")
                .foregroundStyle(.secondary)
            Button("Withdraw recording from catalog", role: .destructive) { contribute(false, api: api) }
                .accessibilityIdentifier("audiobook.withdraw")
        }
    }

    private func contribute(_ enabled: Bool, api: AudiobookAPI) {
        run {
            let updated = try await api.contribute(entry.id, enabled: enabled)
            try library.record(updated, offset: entry.offset, edition: edition)
        }
    }

    @ViewBuilder private var downloadControls: some View {
        if let progress {
            ProgressView(value: Double(progress), total: Double(status.parts.count)) {
                Text("Downloaded \(progress) of \(status.parts.count) parts")
            }
        } else if !downloaded, let api {
            let bytes = status.parts.reduce(Int64(0)) { $0 + Int64($1.frames) * 2 + 44 }
            Button("Download · \(bytes.formatted(.byteCount(style: .file)))", systemImage: "arrow.down.circle") {
                run {
                    progress = 0
                    defer { progress = nil }
                    try await library.download(entry, api: api) { progress = $0 }
                    downloaded = true
                }
            }
            .accessibilityIdentifier("audiobook.download")
        }
        if library.hasDownload(entry), progress == nil {
            Button(downloaded ? "Remove download" : "Remove partial download", role: .destructive) {
                run {
                    guard await library.removeDownload(entry) else { throw CocoaError(.fileWriteUnknown) }
                    downloaded = false
                }
            }
            .accessibilityIdentifier("audiobook.removeDownload")
        }
    }

    private var label: String {
        if entry.isImported { return "Imported" }
        if status.catalogUnavailable == true { return hasPersonalAudio ? "Partly available" : "Unavailable" }
        switch status.state {
        case "ready": return downloaded ? "Saved offline" : "Ready"
        case "failed", "uncertain": return "Stopped"
        case "cancelled": return "Cancelled"
        default: return "Preparing"
        }
    }

    private func run(_ block: @escaping @MainActor () async throws -> Void) {
        guard operation == nil else { return }
        errorMessage = nil
        operation = Task { @MainActor in
            defer { operation = nil }
            do { try await block() }
            catch is CancellationError {}
            catch { errorMessage = error.localizedDescription }
        }
    }
}
