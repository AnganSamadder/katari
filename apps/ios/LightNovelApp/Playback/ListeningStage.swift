import SwiftUI

struct ListeningStage<Controls: View>: View {
    let player: PlaybackCoordinator
    let store: LibraryStore
    var previewPassage: Int? = nil
    let visible: Bool
    @ViewBuilder let controls: () -> Controls

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @State private var sequence: ListeningSequence?
    @State private var picture: Picture?
    @State private var inspection: Picture?
    @Namespace private var artworkTransition
    @AccessibilityFocusState private var artworkFocused: Bool
    // The transcript may move to the other pane when the last plate fades.
    @State private var scrolling = ScrollPosition(idType: Int.self)
    @State private var browsing = false
    private var preferences = ListeningPreferences()

    private struct Picture: Identifiable {
        let cue: ListeningSequence.Cue
        let image: CGImage
        let palette: CGImage?
        var id: String { cue.id }
    }

    private struct StateKey: Equatable {
        let enabled: Bool
        let active: Bool
        let playing: Bool
        let position: Int
        let seek: Int
        let revision: Int
        let timing: ListeningSequence.Timing
        let skipOpening: Bool
    }

    // Reserve the artwork pane while the next reached image is decoding.
    // Otherwise the transcript briefly swaps sides on a divided screen.
    private var hasPicture: Bool { picture != nil || sequence?.current != nil }

    private var state: StateKey {
        StateKey(enabled: preferences.showsIllustrations,
                 active: visible && scenePhase == .active && inspection == nil,
                 playing: (player.isPlaying || player.reachedBookEnd) && !player.hasPreview,
                 position: player.reachedBookEnd ? player.edition.passages.count : player.position,
                 seek: player.seekRevision, revision: player.timingRevision,
                 timing: preferences.timing, skipOpening: preferences.skipOpening)
    }

    var body: some View {
        GeometryReader { geometry in
            let layout = ReaderCompanionLayout(geometry: geometry, typeSize: typeSize)
            let size = geometry.size
            let divided = layout.firstPaneExtent != nil
            if divided && layout.placement == .beside {
                HStack(spacing: layout.divisionExtent) {
                    if hasPicture {
                        artwork.frame(width: layout.firstPaneExtent)
                        textAndControls
                    } else {
                        transcript.frame(width: layout.firstPaneExtent)
                        fittedControls
                    }
                }
            } else if divided && layout.placement == .stacked {
                VStack(spacing: layout.divisionExtent) {
                    if hasPicture {
                        artwork.frame(height: layout.firstPaneExtent)
                        textAndControls
                    } else {
                        transcript.frame(height: layout.firstPaneExtent)
                        fittedControls.frame(maxHeight: .infinity)
                    }
                }
            } else if !divided, layout.placement == .beside || (size.width > size.height && size.height < 490) {
                // A flat, wide display also has room for two panes. Stacking
                // the picture here can leave only one readable transcript line.
                HStack(spacing: 0) {
                    if hasPicture { artwork.frame(width: size.width * 0.40) }
                    textAndControls
                }
            } else {
                let insets = layout.singlePaneInsets
                let height = size.height - insets.top - insets.bottom
                VStack(spacing: 0) {
                    if hasPicture {
                        let reserved: CGFloat = typeSize.isAccessibilitySize || player.needsDeviceVoice ? 420 : 304
                        let minimum = min(106, height * 0.28)
                        let share: CGFloat = typeSize.isAccessibilitySize ? 0.30 : 0.46
                        artwork.frame(height: max(minimum, min(height * share, height - reserved)))
                    }
                    textAndControls
                }
                .padding(insets)
            }
        }
        .foregroundStyle(.white)
        .tint(.white)
        .background { background.ignoresSafeArea() }
        .fullScreenCover(item: $inspection, onDismiss: { artworkFocused = true }) { selected in
            let inspector = IllustrationInspector(image: selected.image, label: selected.cue.label)
            if reduceMotion {
                inspector
            } else {
                inspector.navigationTransition(.zoom(sourceID: selected.id, in: artworkTransition))
            }
        }
        .onChange(of: state, initial: true) { old, new in
            update(new, seek: old.seek != new.seek || new.position < old.position)
        }
        .onDisappear {
            guard inspection == nil else { return }
            player.listeningSequence = sequence
        }
        .task(id: state.active ? sequence?.current : nil) {
            guard state.active, let cue = sequence?.current, picture?.cue != cue else { return }
            await load(cue)
        }
        .task(id: state.active ? sequence?.nextChange : nil) {
            guard state.active, let deadline = sequence?.nextChange else { return }
            do { try await ContinuousClock().sleep(until: deadline) } catch { return }
            guard !Task.isCancelled, deadline == sequence?.nextChange else { return }
            update(state)
        }
    }

    private var textAndControls: some View {
        GeometryReader { pane in
            VStack(spacing: 0) {
                transcript
                    .frame(minHeight: min(pane.size.height * 0.48, typeSize.isAccessibilitySize ? 220 : 140))
                    .padding(.bottom, typeSize.isAccessibilitySize ? 8 : 0)
                fittedControls.layoutPriority(1)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var fittedControls: some View {
        ViewThatFits(in: .vertical) {
            controls().fixedSize(horizontal: false, vertical: true)
            ScrollView {
                controls().frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
    }

    private var transcript: some View {
        ListeningTranscript(player: player, previewPassage: previewPassage, serif: preferences.serif, skipOpening: preferences.skipOpening,
                            scrolling: $scrolling, browsing: $browsing)
    }

    @ViewBuilder private var artwork: some View {
        ZStack {
            if let picture {
                Button {
                    inspection = picture
                } label: {
                    Image(picture.image, scale: 1, label: Text(verbatim: picture.cue.label))
                        .resizable()
                        .scaledToFit()
                        .clipShape(.rect(cornerRadius: 5))
                        .shadow(color: .black.opacity(0.28), radius: 10, y: 4)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("player.illustration")
                .accessibilityHint("Opens the illustration full screen")
                .accessibilityFocused($artworkFocused)
                .matchedTransitionSource(id: picture.id, in: artworkTransition)
                .id(picture.id)
                .transition(.opacity)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
    }

    private var background: some View {
        ZStack {
            Color(red: 0.11, green: 0.13, blue: 0.16)
            if let picture, let palette = picture.palette, !reduceTransparency {
                Image(decorative: palette, scale: 1)
                    .resizable()
                    .interpolation(.high)
                    .id(picture.cue.id)
                    .transition(.opacity)
            }
            LinearGradient(colors: [.black.opacity(0.38), .black.opacity(0.72), .black.opacity(0.8)],
                           startPoint: .top, endPoint: .bottom)
        }
        .accessibilityHidden(true)
    }

    private func update(_ input: StateKey, seek: Bool = false) {
        guard input.enabled else {
            sequence = nil
            player.listeningSequence = nil
            replace(nil)
            return
        }
        guard input.active else { return }
        var show = sequence ?? player.listeningSequence ?? ListeningSequence(
            edition: player.edition,
            hasMatchedCover: store.matchedCover(for: player.edition) != nil)
        player.listeningSequence = nil
        player.synchronize(&show, timing: input.timing, skipOpening: input.skipOpening)
        sequence = show
        if seek, picture?.cue != show.current { picture = nil }
        if show.current == nil { replace(nil) }
    }

    private func load(_ cue: ListeningSequence.Cue) async {
        do {
            let image: CGImage
            if let name = cue.resource {
                image = try await ArtImageLoader.shared.image(resource: name, files: store.files(for: player.edition),
                                                               maxPixelSize: 1800)
            } else if let data = store.matchedCover(for: player.edition) {
                image = try await ArtImageLoader.shared.cover(data: data, pixels: 1800)
            } else {
                throw ArtImageLoader.Failure.unavailable
            }
            let palette = await ArtImageLoader.shared.palette(for: image)
            guard !Task.isCancelled, inspection == nil, sequence?.current == cue else { return }
            replace(Picture(cue: cue, image: image, palette: palette))
        } catch {
            guard !Task.isCancelled, inspection == nil, sequence?.current == cue else { return }
            sequence?.skipUnavailable()
            update(state)
        }
    }

    private func replace(_ value: Picture?) {
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.45)) { picture = value }
    }
}

private struct IllustrationInspector: View {
    let image: CGImage
    let label: String
    @Environment(\.dismiss) private var dismiss
    @State private var zoom: CGFloat = 1
    @State private var center = UnitPoint.center

    var body: some View {
        GeometryReader { geometry in
            ZoomablePlate(image: image, size: geometry.size, zoom: $zoom, center: $center) {
                dismiss()
            }
            .scrollIndicators(.hidden)
            .scrollBounceBehavior(.basedOnSize, axes: [.horizontal, .vertical])
            .accessibilityRepresentation {
                Button { dismiss() } label: { Text(verbatim: label) }
                    .accessibilityHint("Returns to narration")
                    .accessibilityValue(Text(zoom, format: .percent.precision(.fractionLength(0))))
                    .accessibilityZoomAction { action in
                        zoom = min(4, max(1, zoom * (action.direction == .zoomIn ? 1.5 : 1 / 1.5)))
                        if zoom == 1 { center = .center }
                    }
                    .accessibilityIdentifier("player.illustration.expanded")
            }
        }
        .background(Color.black.ignoresSafeArea())
        .overlay(alignment: .topTrailing) {
            Button { dismiss() } label: {
                Image(systemName: "xmark")
                    .font(.headline)
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 44)
                    .background(.black.opacity(0.72), in: .circle)
                    .contentShape(.circle)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close illustration")
            .accessibilityIdentifier("player.illustration.close")
            .padding(12)
        }
        .interactiveDismissDisabled()
        .accessibilityAction(.escape) { dismiss() }
    }
}
