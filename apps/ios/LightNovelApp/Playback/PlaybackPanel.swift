import AVFoundation
import SwiftUI

@MainActor
struct PlaybackPanel: View {
    let edition: Edition
    let store: LibraryStore
    @AppStorage("audio.private") private var privateLockScreen = true
    let player: PlaybackCoordinator
    let continueReading: (Int) -> Void
    @State private var choosingVoice = false
    @State private var showingPremium = false
    @State private var showingNightstand = false
    @AccessibilityFocusState private var nightstandButtonFocused: Bool
    @Environment(\.dismiss) private var dismiss

    @State private var showingDisplay = false
    @State private var showingChapters = false
    @State private var previewPassage: Int?
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        NavigationStack {
            ListeningStage(player: player, store: store, previewPassage: previewPassage,
                           visible: !showingNightstand && !choosingVoice && !showingPremium && !showingDisplay && !showingChapters) {
                controls
            }
            .navigationTitle(store.title(for: edition))
            .navigationBarTitleDisplayMode(.inline)
            // Browsing the transcript must leave the full-screen player's exit in reach.
            .toolbarMinimizationBehavior(.never, for: .navigationBar)
            .toolbarBackground(.hidden, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    Text(verbatim: store.title(for: edition))
                        .font(.subheadline.weight(.semibold))
                        .dynamicTypeSize(...DynamicTypeSize.xLarge)
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                        .minimumScaleFactor(0.85)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityIdentifier("player.title")
                        .accessibilityShowsLargeContentViewer()
                }
                ToolbarItem(placement: .topBarLeading) {
                    Menu("Playback options", systemImage: "ellipsis") {
                        Button("Listening display", systemImage: "textformat.size") { showingDisplay = true }
                        Button("Premium voice", systemImage: "waveform") { showingPremium = true }
                        Toggle("Hide book details on Lock Screen", isOn: $privateLockScreen)
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Nightstand", systemImage: "bed.double.fill") { showingNightstand = true }
                        .accessibilityFocused($nightstandButtonFocused)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if typeSize.isAccessibilitySize {
                        Button("Done", systemImage: "xmark") { dismiss() }.labelStyle(.iconOnly)
                    } else {
                        Button("Done") { dismiss() }
                    }
                }
            }
            .sheet(isPresented: $showingPremium) {
                PremiumQuoteScreen(edition: edition, position: player.position, player: player)
            }
            .sheet(isPresented: $showingChapters) {
                ListeningChapterList(player: player)
                    .presentationDetents(typeSize.isAccessibilitySize ? [.large] : [.medium, .large])
            }
            .sheet(isPresented: $showingDisplay) {
                NavigationStack {
                    ListeningSettings()
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) { Button("Done") { showingDisplay = false } }
                        }
                }
            }
            .navigationDestination(isPresented: $choosingVoice) {
                VoiceSelection(player: player, store: store, close: { choosingVoice = false }) {
                    continueReading(player.position)
                }
            }
        }
        .preferredColorScheme(.dark)
        .fullScreenCover(isPresented: $showingNightstand, onDismiss: { nightstandButtonFocused = true }) {
            NightstandView(title: store.title(for: edition), player: player) { showingNightstand = false }
        }
    }

    private var controls: some View {
        VStack(spacing: 4) {
            if let message = player.message {
                Text(message)
                    .multilineTextAlignment(.center)
                    .font(.subheadline)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if player.needsDeviceVoice {
                Button { continueReading(player.position) } label: {
                    Text("Continue reading")
                        .font(.body.bold())
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
            }
            HStack(spacing: 8) {
                if !player.listeningChapters.isEmpty {
                    Button { showingChapters = true } label: {
                        HStack(spacing: 7) {
                            Image(systemName: "list.bullet")
                                .font(.body.weight(.medium))
                                .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                            if let chapter = player.currentChapter, !typeSize.isAccessibilitySize, player.premiumChapter == nil, player.audiobookFrame == nil {
                                Text(verbatim: chapter.title).fontWeight(.semibold).lineLimit(1)
                            }
                        }
                        .frame(minWidth: 44, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .accessibilityIdentifier("player.chapters")
                    .accessibilityLabel("Chapters")
                    .accessibilityValue(Text(verbatim: player.currentChapter?.title ?? ""))
                }
                if player.premiumChapter != nil || player.audiobookFrame != nil {
                    Text("Premium narration").accessibilityIdentifier("player.premium")
                }
                Spacer(minLength: 0)
                Text("Passage \((previewPassage ?? player.position) + 1) of \(edition.passages.count)")
                    .monospacedDigit().foregroundStyle(.white.opacity(0.8))
                    .layoutPriority(1)
            }
            .font(.footnote)
            if let timeline = player.audiobookTimeline, player.audiobookFrame != nil {
                AudiobookScrubber(player: player, timeline: timeline, previewPassage: $previewPassage)
                    .id(timeline.id)
                    .tint(.white)
            } else if let clip = player.currentClip {
                ClipScrubber(player: player, clip: clip).id(clip.url)
            } else {
                ProgressView(value: Double(player.position + 1), total: Double(max(1, edition.passages.count)))
                    .tint(.white.opacity(0.87))
                    .accessibilityHidden(true)
                    .padding(.vertical, 6)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 0) {
                    NarrationSpeedMenu(player: player, compact: true)
                    Spacer(minLength: 0)
                    PlaybackTransport(player: player, immersive: true)
                    Spacer(minLength: 0)
                    SleepTimerMenu(player: player, compact: true)
                }
                VStack(spacing: 0) {
                    PlaybackTransport(player: player, immersive: true)
                    HStack {
                        NarrationSpeedMenu(player: player, compact: true)
                        Spacer()
                        SleepTimerMenu(player: player, compact: true)
                    }
                }
            }
            HStack(spacing: 14) {
                Button {
                    choosingVoice = true
                } label: {
                    Label("Device voice", systemImage: "person.wave.2")
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Device voice")
                if case .minutes = player.sleepTimer {
                    TimelineView(.periodic(from: .now, by: 1)) { _ in
                        let remaining = Duration.seconds(player.sleepSecondsRemaining ?? 0)
                        Text(remaining.formatted(.time(pattern: .minuteSecond)))
                            .monospacedDigit()
                            .accessibilityLabel("Sleep timer remaining")
                            .accessibilityValue(remaining.formatted(.units(width: .wide)))
                    }
                }
            }
            .font(.subheadline.weight(.medium))
            .foregroundStyle(.white.opacity(0.82))
        }
        .padding(.horizontal, 22)
        .padding(.top, 6)
        .frame(maxWidth: 600)
        .buttonStyle(.plain)
    }

}

private struct ListeningChapterList: View {
    let player: PlaybackCoordinator
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let current = player.currentChapter?.id
        NavigationStack {
            ScrollViewReader { proxy in
                List(player.listeningChapters) { chapter in
                    let selected = chapter.id == current
                    Button {
                        player.seek(to: chapter.start, restartCurrent: true)
                        dismiss()
                    } label: {
                        HStack(spacing: 12) {
                            Text(verbatim: chapter.title)
                                .fontWeight(selected ? .semibold : .regular)
                                .multilineTextAlignment(.leading)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            if selected {
                                Image(systemName: player.isPlaying ? "waveform" : "checkmark")
                                    .accessibilityHidden(true)
                            }
                        }
                        .foregroundStyle(selected ? Color("ControlAccent") : Color.primary)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
                .listStyle(.plain)
                .onAppear {
                    if let current { proxy.scrollTo(current, anchor: .center) }
                }
            }
            .navigationTitle("Chapters")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }
}

private struct ClipScrubber: View {
    let player: PlaybackCoordinator
    let clip: PremiumNarrationClip
    @State private var draft: Double?

    private var elapsed: Double { draft ?? player.clipOffset }

    var body: some View {
        VStack {
            let range = (clip.timings.first?.start ?? 0)...clip.duration
            Slider(value: Binding(get: { min(range.upperBound, max(range.lowerBound, elapsed)) }, set: { draft = $0 }),
                   in: range) {
                Text("Audio position")
            } onEditingChanged: { editing in
                if !editing, let draft {
                    player.seekClip(to: draft, in: clip.url)
                    self.draft = nil
                }
            }
            .accessibilityValue("\(Int(elapsed)) of \(Int(clip.duration)) seconds")
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: player.seekClip(to: player.clipOffset + 5, in: clip.url)
                case .decrement: player.seekClip(to: player.clipOffset - 5, in: clip.url)
                @unknown default: break
                }
            }
            .accessibilityIdentifier("player.clipPosition")
            HStack {
                Text(Duration.seconds(Int(elapsed)).formatted(.time(pattern: .minuteSecond)))
                    .accessibilityIdentifier("player.clipElapsed")
                Spacer()
                Text(Duration.seconds(Int(clip.duration)).formatted(.time(pattern: .minuteSecond)))
            }
            .font(.caption.monospacedDigit())
        }
    }
}

struct NightstandView: View {
    let title: String
    let player: PlaybackCoordinator
    var onPlay: () -> Void = {}
    let exit: () -> Void

    var body: some View {
        ScrollView {
            VStack(spacing: 24) {
                Text(title)
                    .font(.title2)
                    .multilineTextAlignment(.center)
                PlaybackToggle(player: player, onNavigate: onPlay)
                    .font(.largeTitle)
                    .controlSize(.extraLarge)
                    .buttonStyle(.borderedProminent)
                    .tint(.white)
                    .foregroundStyle(.black)
                if let message = player.message {
                    Text(message)
                        .multilineTextAlignment(.center)
                }
                SleepTimerMenu(player: player, inline: true)
                Button(action: exit) {
                    Text("Exit nightstand")
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
            }
            .padding(32)
            .frame(maxWidth: .infinity)
        }
        .accessibilityIdentifier("nightstand.scroll")
        .background(Color.black.ignoresSafeArea())
        .tint(.white)
        .preferredColorScheme(.dark)
        .interactiveDismissDisabled()
    }
}

private struct PlaybackToggle: View {
    let player: PlaybackCoordinator
    var onNavigate: () -> Void = {}

    var body: some View {
        Button(player.isPlaying ? "Pause" : "Play",
               systemImage: player.isPlaying ? "pause.fill" : "play.fill") {
            if player.isPlaying {
                player.pause()
            } else {
                player.play()
                if player.isPlaying { onNavigate() }
            }
        }
        .accessibilityIdentifier("player.toggle")
    }
}

struct PlaybackTransport: View {
    let player: PlaybackCoordinator
    var immersive = false
    var onNavigate: () -> Void = {}

    @ViewBuilder
    var body: some View {
        if immersive {
            controls.buttonStyle(.plain)
        } else {
            controls.buttonStyle(.bordered).controlSize(.large)
        }
    }

    private var controls: some View {
        HStack(spacing: immersive ? 10 : 8) {
            Button("Previous passage", systemImage: "backward.end.fill") {
                if player.seek(to: player.position - 1) { onNavigate() }
            }
            .labelStyle(TransportLabel(large: immersive, main: false))
            .disabled(player.position == 0)
            PlaybackToggle(player: player, onNavigate: onNavigate)
                .labelStyle(TransportLabel(large: immersive, main: true))
            Button("Next passage", systemImage: "forward.end.fill") {
                if player.seek(to: player.position + 1) { onNavigate() }
            }
            .labelStyle(TransportLabel(large: immersive, main: false))
            .disabled(player.position == player.edition.passages.count - 1)
        }
    }

    private struct TransportLabel: LabelStyle {
        let large: Bool
        let main: Bool

        @ViewBuilder func makeBody(configuration: Configuration) -> some View {
            if large {
                Label(configuration)
                    .labelStyle(.iconOnly)
                    .font(.system(size: main ? 34 : 21, weight: .semibold))
                    .frame(width: main ? 56 : 44, height: 56)
                    .contentShape(Rectangle())
            } else if main {
                Label(configuration).labelStyle(.automatic)
            } else {
                Label(configuration).labelStyle(.iconOnly)
            }
        }
    }
}

struct VoiceSelection: View {
    let player: PlaybackCoordinator
    private var language: String { player.edition.language }
    @State private var selection: String?
    let store: LibraryStore
    let close: () -> Void
    let continueReading: () -> Void
    @State private var voices: [AVSpeechSynthesisVoice] = []
    @State private var saveFailed = false
    init(player: PlaybackCoordinator, store: LibraryStore, close: @escaping () -> Void,
         continueReading: @escaping () -> Void) {
        self.player = player
        self.store = store
        self.close = close
        self.continueReading = continueReading
        _selection = State(initialValue: store.voice(in: player.edition))
    }

    var body: some View {
        List {
            if voices.isEmpty {
                Text("No compatible voices are installed for \(language).")
                Text("To install a voice, open Settings → Accessibility → Read & Speak → Voices.")
                Button("Continue reading", action: continueReading)
            } else {
                choice("Device default", id: nil)
                ForEach(voices, id: \.identifier) { voice in
                    let previewing = player.previewVoiceID == voice.identifier
                    HStack {
                        VStack(alignment: .leading) {
                            choice("\(voice.name) · \(voice.language)", id: voice.identifier)
                            if player.preparingVoiceID == voice.identifier {
                                ProgressView("Preparing preview")
                                    .controlSize(.small)
                            }
                        }
                        Spacer()
                        Button {
                            if previewing { player.stopVoicePreview() }
                            else { player.previewVoice(voice.identifier) }
                        } label: {
                            Label(previewing ? "Stop preview" : "Preview \(voice.name)",
                                  systemImage: previewing ? "stop.circle" : "play.circle")
                                .labelStyle(.iconOnly)
                                .frame(minWidth: 44, minHeight: 44)
                        }
                        .accessibilityIdentifier("voice.preview." + voice.identifier)
                    }
                    .buttonStyle(.borderless)
                }
            }
            if saveFailed { Text("Your voice choice could not be saved. Please try again.") }
            if let message = player.message, !player.needsDeviceVoice { Text(message) }
        }
        .navigationTitle("Device voice")
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") {
                    player.stopVoicePreview()
                    close()
                }
            }
            if !voices.isEmpty {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Apply") {
                        refreshVoices()
                        guard !voices.isEmpty, selectionAvailable else { return }
                        let previous = store.voice(in: player.edition)
                        guard store.setVoice(selection, in: player.edition) else {
                            saveFailed = true
                            return
                        }
                        player.didApplyVoice(preferenceChanged: previous != selection)
                        close()
                    }
                    .disabled(!selectionAvailable)
                }
            }
        }
        .navigationBarBackButtonHidden(true)
        .onAppear(perform: refreshVoices)
        .onReceive(NotificationCenter.default.publisher(for: AVSpeechSynthesizer.availableVoicesDidChangeNotification)
            .receive(on: RunLoop.main)) { _ in
            refreshVoices()
        }
    }

    private var selectionAvailable: Bool {
        selection == nil || voices.contains { $0.identifier == selection }
    }

    private func refreshVoices() {
        voices = PlaybackCoordinator.voiceChoices(language: language)
        if let id = player.previewVoiceID, !voices.contains(where: { $0.identifier == id }) {
            player.stopVoicePreview()
        }
    }

    private func choice(_ title: String, id: String?) -> some View {
        Button {
            selection = id
            saveFailed = false
        } label: {
            Label(title, systemImage: selection == id ? "checkmark.circle.fill" : "circle")
        }
        .accessibilityAddTraits(selection == id ? .isSelected : [])
        .accessibilityIdentifier(id.map { "voice.choice." + $0 } ?? "voice.default")
    }
}

struct NarrationSpeedMenu: View {
    let player: PlaybackCoordinator
    var compact = false

    var body: some View {
        Menu {
            Picker("Narration speed", selection: Binding(get: { player.rate }, set: player.setRate)) {
                ForEach(PlaybackCoordinator.speedPresets, id: \.self) { rate in
                    Text("\(rate.formatted())×").tag(rate)
                }
            }
            .pickerStyle(.inline)
        } label: {
            if compact {
                Text("\(player.rate.formatted())×").font(.system(size: 17, weight: .semibold))
                    .frame(minWidth: 44, minHeight: 44)
            } else {
                Text("Speed · \(player.rate.formatted())×")
            }
        }
        .accessibilityLabel("Speed · \(player.rate.formatted())×")
        .accessibilityIdentifier("player.speed")
    }
}

struct SleepTimerMenu: View {
    let player: PlaybackCoordinator

    var inline = false
    var compact = false
    @State private var expanded = false

    private var title: String {
        switch player.sleepTimer {
        case let .minutes(minutes, _): "Sleep timer · \(minutes) min"
        case .chapterEnd: "Sleep at chapter end"
        case nil: "Sleep timer"
        }
    }

    var body: some View {
        if inline {
            if case .minutes = player.sleepTimer {
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    let duration = Duration.seconds(player.sleepSecondsRemaining ?? 0)
                    inlineTrigger("Sleep in \(duration.formatted(.time(pattern: .minuteSecond)))")
                        .accessibilityLabel("Sleep timer")
                        .accessibilityValue(duration.formatted(.units(width: .wide)))
                }
            } else {
                inlineTrigger(title)
            }
            if expanded { choices }
        } else if compact {
            Menu {
                choices
            } label: {
                Image(systemName: player.sleepTimer == nil ? "timer" : "moon.zzz.fill")
                    .font(.system(size: 20, weight: .medium)).frame(width: 44, height: 44)
            }
            .accessibilityLabel(title)
            .accessibilityIdentifier("player.sleep")
        } else {
            Menu(title) { choices }
                .accessibilityIdentifier("player.sleep")
        }
    }

    private func inlineTrigger(_ title: String) -> some View {
        Button {
            expanded.toggle()
        } label: {
            Label(title, systemImage: expanded ? "chevron.up" : "chevron.down")
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .accessibilityIdentifier("player.sleep")
        .accessibilityHint(expanded ? "Hides timer options" : "Shows timer options")
    }

    @ViewBuilder private var choices: some View {
        ForEach([5, 15, 30, 60], id: \.self) { minutes in
            choice("\(minutes) minutes") { player.setSleep(minutes: minutes) }
        }
        choice("End of chapter") { player.sleepAtChapterEnd() }
        choice("Turn off timer") { player.clearSleep() }
    }

    private func choice(_ title: String, action: @escaping () -> Void) -> some View {
        Button {
            action()
            expanded = false
        } label: {
            Text(title)
                .frame(minWidth: inline ? 44 : nil, minHeight: inline ? 44 : nil)
                .contentShape(Rectangle())
        }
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
