import SwiftUI

struct AudiobookRecording: View {
    let recording: AudiobookLibrary.Recording
    private var entry: AudiobookLibrary.Entry { recording.primary }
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
    @State private var removingFile: AudiobookLibrary.Entry?
    private let library = AudiobookLibrary.shared
    private var status: AudiobookStatus { entry.status }
    private var previousOffer: Bool { status.contribution == "pending" || status.contribution == "published" }
    private var hasPersonalAudio: Bool { status.parts.contains { $0.licensed == false } }

    var body: some View {
        Section {
            let end = entry.isImported ? recording.range.upperBound : entry.offset + status.total
            LabeledContent("Passages \(entry.offset + 1)–\(end)", value: label)
                .accessibilityIdentifier("audiobook.recording")
            if status.isActive {
                ProgressView(value: Double(status.completed), total: Double(status.total)) {
                    Text("\(status.completed) of \(status.total) passages")
                }
                if let api {
                    Button("Refresh status", action: refresh)
                    if status.stopping == true {
                        Text("Finishing the current request. You’ll pay only for completed passages.")
                    } else {
                        Button("Stop generating", role: .destructive) {
                            run {
                                let updated = try await api.cancel(entry.id)
                                try library.record(updated, offset: entry.offset, edition: edition)
                            }
                        }
                    }
                }
            }
            if status.catalogUnavailable == true {
                Text(hasPersonalAudio
                     ? "Catalog access has ended. You can still play your own passages or check for audio to fill the gaps."
                     : "Catalog access has ended. Check for audio to find another recording.")
                    .foregroundStyle(.secondary)
            } else if status.error == "quality_hold" {
                Text("The next scene didn’t pass its listening check. You can play completed passages. You weren’t charged for the held scene.")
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
            if !status.isActive, let api, status.shared || previousOffer {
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
                if !recording.cast.isEmpty, status.catalogUnavailable != true {
                    DisclosureGroup("Narrator and cast") {
                        ForEach(recording.cast) { role in
                            LabeledContent(role.name, value: role.voice)
                        }
                    }
                }
                if recording.files.count > 1 {
                    DisclosureGroup("Imported files (\(recording.files.count))") {
                        ForEach(recording.files) { file in
                            let range = "Passages \(file.offset + 1)–\(file.offset + file.status.total)"
                            HStack {
                                LabeledContent(range, value: recording.included.contains(where: { $0.id == file.id }) ? "Covered" : "In use")
                                Button {
                                    removingFile = file
                                } label: {
                                    Image(systemName: "trash").frame(width: 44, height: 44)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.borderless)
                                .foregroundStyle(.secondary)
                                .accessibilityLabel("Remove file for \(range)")
                            }
                        }
                    }
                    .accessibilityIdentifier("audiobook.files")
                    .alert("Remove this file?", isPresented: Binding(get: { removingFile != nil },
                                                                    set: { if !$0 { removingFile = nil } }),
                           presenting: removingFile) { file in
                        Button("Cancel", role: .cancel) {}
                        Button("Remove", role: .destructive) { remove(.init(file)) }
                    } message: { file in
                        if recording.included.contains(where: { $0.id == file.id }) {
                            Text("This removes the extra copy of passages \(file.offset + 1)–\(file.offset + file.status.total). The longer recording and the original in Files stay available.")
                        } else {
                            Text("Remove the file for passages \(file.offset + 1)–\(file.offset + file.status.total) from this device? Other imports and the original in Files stay available.")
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
                    if previousOffer, !status.shared {
                        Text("Sharing is off. You can withdraw your earlier offer.")
                            .foregroundStyle(.secondary)
                        Button("Withdraw recording from catalog", role: .destructive) {
                            run {
                                let updated = try await api.contribute(entry.id, enabled: false)
                                try library.record(updated, offset: entry.offset, edition: edition)
                            }
                        }
                        .accessibilityIdentifier("audiobook.withdraw")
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
                            remove(recording)
                        }
                    } message: {
                        if recording.files.count > 1 {
                            Text("This removes all \(recording.files.count) imported files for this recording from the device. Your EPUB and the originals in Files stay where they are.")
                        } else if entry.isImported {
                            Text("This removes the imported recording from this device. Your EPUB and the original file in Files stay where they are.")
                        } else {
                            Text(api == nil ? "This removes the local copy. Any server copy stays in your account." : "This stops any remaining work and deletes this recording from your account and its downloads from this device. Your EPUB stays on the Shelf.")
                        }
                    }
            }
        } header: {
            Text(entry.isImported ? "Imported audiobook" : status.shared ? "Catalog recording" : "Your recording")
        } footer: {
            if entry.isImported {
                if !recording.included.isEmpty {
                    Text("Covered files are kept on this device. Playback uses the longer recording.")
                }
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

    private func remove(_ target: AudiobookLibrary.Recording) {
        run {
            if let api { try await api.delete(entry.id) }
            let selected = library.selectedRecording(for: edition)
            guard await library.remove(target, edition: edition, position: player?.position) else {
                throw CocoaError(.fileWriteUnknown)
            }
            guard let player, let selected, selected.contains(target.id) else { return }
            if let remaining = library.selectedRecording(for: edition), remaining.primary.isImported {
                player.updateRecording(from: selected, to: remaining,
                                       loader: library.loader(remaining.primary, edition: edition, api: nil))
            } else {
                player.pause()
                player.useDeviceNarration()
            }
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
        if entry.isImported {
            let frames = recording.segments.reduce(0) { total, segment in
                total + segment.status.parts.reduce(0) { $0 + $1.frames }
            }
            let seconds = frames / AudiobookTimeline.rate
            return Duration.seconds(seconds).formatted(.time(pattern: seconds >= 3_600 ? .hourMinuteSecond : .minuteSecond))
        }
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
