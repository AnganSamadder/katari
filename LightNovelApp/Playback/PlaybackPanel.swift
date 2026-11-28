import AVFoundation
import SwiftUI

@MainActor
struct PlaybackPanel: View {
    let edition: Edition
    let store: LibraryStore
    let continueReading: (Int) -> Void
    @AppStorage("audio.private") private var privateLockScreen = true
    @State private var player: PlaybackCoordinator?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                if let player, edition.passages.indices.contains(player.position) {
                    VStack(alignment: .leading, spacing: 16) {
                        Text("Passage \(player.position + 1) of \(edition.passages.count)")
                            .font(.subheadline).foregroundStyle(.secondary)
                        Text(edition.passages[player.position].anchor.quote).font(.title2).fontDesign(.serif)
                        if let message = player.message { Text(message) }
                        if player.needsDeviceVoice {
                            Text("To install a voice for \(edition.language), open Settings → Accessibility → Read & Speak → Voices.")
                            Button("Continue reading") {
                                continueReading(player.position)
                            }
                        }
                    }
                    .padding()
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .safeAreaInset(edge: .bottom) {
                if let player {
                    VStack(spacing: 0) {
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 20) { playbackOptions(for: player) }
                            VStack { playbackOptions(for: player) }
                        }
                        if case .minutes = player.sleepTimer {
                            TimelineView(.periodic(from: .now, by: 1)) { _ in
                                let remaining = Duration.seconds(player.sleepSecondsRemaining ?? 0)
                                Text(remaining.formatted(.time(pattern: .minuteSecond)))
                                    .monospacedDigit()
                                    .accessibilityLabel("Sleep timer remaining")
                                    .accessibilityValue(remaining.formatted(.units(width: .wide)))
                            }
                        }
                        transport(for: player)
                    }
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity)
                    .background(.bar)
                }
            }
            .navigationTitle(store.title(for: edition))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if let player {
                    ToolbarItem(placement: .topBarLeading) {
                        Menu("Chapters", systemImage: "list.bullet") {
                            ForEach(edition.chapters) { chapter in
                                if let start = edition.spokenStart(for: chapter) {
                                    Button(chapter.title) { player.seek(to: start) }
                                }
                            }
                        }
                        .accessibilityIdentifier("player.chapters")
                    }
                }
                ToolbarItem(placement: .topBarLeading) {
                    Menu("Playback options", systemImage: "ellipsis.circle") {
                        Toggle("Hide book details on Lock Screen", isOn: $privateLockScreen)
                    }
                }
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .onAppear {
            guard player == nil else { return }
            let session = PlaybackCoordinator(edition: edition, store: store)
            session.connectSystem(title: store.title(for: edition), privateLockScreen: privateLockScreen)
            player = session
            store.markOpened(edition)
            session.play()
        }
        .onChange(of: privateLockScreen) { _, value in player?.system?.privateLockScreen = value }
        .onDisappear {
            player?.close()
            player = nil
        }
        .onPlaybackInterruption { player?.interrupt() }
    }

    @ViewBuilder private func playbackOptions(for player: PlaybackCoordinator) -> some View {
        NarrationSpeedMenu(player: player).frame(minHeight: 44)
        SleepTimerMenu(player: player).frame(minHeight: 44)
    }

    private func transport(for player: PlaybackCoordinator) -> some View {
        HStack {
            Button("Previous passage", systemImage: "backward.end.fill") {
                player.seek(to: player.position - 1)
            }
            .labelStyle(.iconOnly)
            .disabled(player.position == 0)
            Button(player.isPlaying ? "Pause" : "Play",
                   systemImage: player.isPlaying ? "pause.fill" : "play.fill") {
                if player.isPlaying { player.pause() } else { player.play() }
            }
            .accessibilityIdentifier("player.toggle")
            Button("Next passage", systemImage: "forward.end.fill") {
                player.seek(to: player.position + 1)
            }
            .labelStyle(.iconOnly)
            .disabled(player.position == edition.passages.count - 1)
        }
        .buttonStyle(.bordered)
        .controlSize(.large)
    }
}

struct NarrationSpeedMenu: View {
    let player: PlaybackCoordinator

    var body: some View {
        Menu("Speed · \(player.rate.formatted())×") {
            Picker("Narration speed", selection: Binding(get: { player.rate }, set: player.setRate)) {
                ForEach([0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2], id: \.self) { rate in
                    Text("\(rate.formatted())×").tag(rate)
                }
            }
            .pickerStyle(.inline)
        }
        .accessibilityIdentifier("player.speed")
    }
}

struct SleepTimerMenu: View {
    let player: PlaybackCoordinator

    private var title: String {
        switch player.sleepTimer {
        case let .minutes(minutes, _): "Sleep timer · \(minutes) min"
        case .chapterEnd: "Sleep at chapter end"
        case nil: "Sleep timer"
        }
    }

    var body: some View {
        Menu(title) {
            ForEach([5, 15, 30, 60], id: \.self) { minutes in
                Button("\(minutes) minutes") { player.setSleep(minutes: minutes) }
            }
            Button("End of chapter") { player.sleepAtChapterEnd() }
            Button("Turn off timer") { player.clearSleep() }
        }
        .accessibilityIdentifier("player.sleep")
    }
}

extension View {
    func onPlaybackInterruption(_ interrupt: @escaping @MainActor () -> Void) -> some View {
        self
            .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.didBecomeInactiveNotification)
                .receive(on: RunLoop.main)) { event in
                let context = event.userInfo?[AVAudioSession.deactivationContextKey] as? AVAudioSession.DeactivationContext
                if context?.source == .system { interrupt() }
            }
            .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)
                .receive(on: RunLoop.main)) { event in
                if event.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt == AVAudioSession.RouteChangeReason.oldDeviceUnavailable.rawValue {
                    interrupt()
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.mediaServicesWereResetNotification)
                .receive(on: RunLoop.main)) { _ in
                interrupt()
            }
    }
}
