import KatariEPUBNavigator
import ReadiumShared
import SwiftUI
import WebKit

enum ReadingMode {
    case illustrated, textOnly, artOnly
}

@MainActor
struct EPUBReader: View {
    let edition: Edition
    let store: LibraryStore
    let openingPosition: Int
    let fromBeginning: Bool
    @Binding var mode: ReadingMode

    private var textOnly: Bool { mode == .textOnly }
    private var showsPrimaryArt: Bool { mode == .artOnly && book.ready }

    @State private var book: ReaderBook
    private var preferences = ReadingPreferences()
    @ScaledMetric(relativeTo: .body) private var systemTextScale = 1.0
    @ScaledMetric(relativeTo: .callout) private var passageHeight = 44.0
    private var pageFontSize: Double { ReaderTextSetting.size.normalized(preferences.fontScale) * systemTextScale }
    @AppStorage("audio.private") private var privateLockScreen = true
    private enum PassageList: String, Identifiable {
        case bookmarks, find
        var id: Self { self }
    }

    @State private var companion = ReaderCompanionSelection()
    private enum AudioScreen { case nightstand, voice }
    @State private var audioScreen: AudioScreen?
    @AccessibilityFocusState private var focusedAudioButton: AudioScreen?
    @State private var returningAudioFocus: AudioScreen?
    @State private var artState = ArtPanelState()
    @State private var placement = ReaderCompanionLayout.Placement.single
    private var presentedCompanion: ReaderCompanionSelection {
        guard mode == .illustrated, companion.requested == nil, case .inspect = artState.route else { return companion }
        let reached = ReachedArtwork(edition: edition, position: store.artworkPosition(in: edition))
        guard artState.route.inspected(in: reached) != nil else { return companion }
        var selection = companion
        selection.requested = .illustrations
        return selection
    }

    private var fitsCompanion: Bool {
        mode != .artOnly && presentedCompanion.inline(in: placement, settled: placement, preference: preferences.layoutPreference, textOnly: textOnly) != nil
    }
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var deferredIllustrationFollow = false
    @State private var selectedFigure: ReachedArtwork.Plate?
    @State private var showingContents = false
    @State private var showingPremium = false
    @State private var contentsSelection: ReadiumShared.Link?
    @State private var passageList: PassageList?
    @State private var selection: (PassageList, Int, ReaderPlaceAction)?
    @State private var attempt = 0
    @State private var retryAfterDelay: Int?
    @State private var readReceipt: UUID?
    @State private var dismissAfterSave = false
    @State private var controlsHidden = false
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private enum TextEditor: Hashable, Identifiable {
        case measure(ReaderTextSetting), typeface
        var id: Self { self }
    }
    @State private var editingText: TextEditor?
    @State private var followBeforeEditing: Int?
    @Environment(\.dismiss) private var dismiss

    init(edition: Edition, store: LibraryStore, openingPosition: Int,
         mode: Binding<ReadingMode>, playback: BookPlaybackSession? = nil, fromBeginning: Bool = false) {
        self.edition = edition
        self.store = store
        self.openingPosition = openingPosition
        self.fromBeginning = fromBeginning
        _mode = mode
        _book = State(initialValue: ReaderBook(playback: playback))
    }

    private struct NarrationState: Equatable {
        let position: Int
        let isPlaying: Bool
        let isLoading: Bool
        let pauseRevision: Int
    }
    private var narrationState: NarrationState? {
        book.player.map {
            NarrationState(position: $0.position, isPlaying: $0.isPlaying, isLoading: $0.isLoadingAudiobook,
                           pauseRevision: $0.pauseRevision)
        }
    }

    private var canBrowse: Bool { book.ready && !book.changingChapter && !book.savingPlace }
    private var loadingBeginning: Bool { fromBeginning && !book.ready }
    private var visibleChapter: String? {
        guard let href = book.currentChapterHref else { return nil }
        return edition.chapters.first { $0.href == href }?.title
    }

    // The native toolbar menu exposes its title but drops a separate accessibility value.
    private var optionsTitle: String {
        visibleChapter.map { "Reader options, current chapter: \($0)" } ?? "Reader options"
    }

    private var pageScheme: ColorScheme {
        switch preferences.theme {
        case .system: colorScheme
        case .paper, .sepia: .light
        case .ink: .dark
        }
    }

    private var palette: (surface: SwiftUI.Color, ink: SwiftUI.Color, context: SwiftUI.Color) {
        let colors = preferences.theme.colors(darkSystem: colorScheme == .dark, increasedContrast: contrast == .increased)
        return (SwiftUI.Color(readerHex: colors.surface), SwiftUI.Color(readerHex: colors.ink),
                SwiftUI.Color(readerHex: colors.context))
    }

    private func narrationPassage(_ player: PlaybackCoordinator, compact: Bool, showFollowLabel: Bool) -> some View {
        let quote = edition.passages[player.position].anchor.quote
        let following = book.follow.active
        let height = max(44, compact && typeSize.isAccessibilitySize ? passageHeight / 2 : passageHeight)
        return HStack(spacing: 6) {
            // Read a long sentence without changing the page viewport or detaching follow.
            ScrollView {
                Text(verbatim: quote)
                    .font(.callout)
                    .foregroundStyle(player.isPlaying ? palette.ink : palette.context)
                    .frame(maxWidth: .infinity, minHeight: height, alignment: .leading)
                    .accessibilityValue("Passage \(player.position + 1) of \(edition.passages.count)")
                    .accessibilityIdentifier("reader.narrationPassage")
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(height: height)
            .id(player.position)
            if mode != .artOnly {
                Button {
                    if preferences.automaticallyFollowsAudio {
                        book.followAudio()
                    } else {
                        preferences.automaticallyFollowsAudio = true
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: following ? "waveform" : "waveform.circle")
                            .font(showFollowLabel ? .subheadline : .title2)
                            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                        if showFollowLabel {
                            Text(following ? "Following audio" : "Follow audio")
                        }
                    }
                    .font(.subheadline.weight(.semibold))
                    .fixedSize()
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
                }
                .accessibilityLabel(following ? "Following audio" : "Follow audio")
                .accessibilityIdentifier("reader.follow")
                .disabled(following || book.changingChapter || book.savingPlace || loadingBeginning)
            }
        }
        .padding(.leading, 8)
    }

    private func transportActions(compact: Bool) -> some View {
        func label(_ title: LocalizedStringKey, icon: String) -> some View {
            ViewThatFits(in: .horizontal) {
                Label(title, systemImage: icon).fixedSize()
                Text(title).fixedSize()
                Label(title, systemImage: icon).labelStyle(.iconOnly)
                    .font(.title3)
                    .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
            }
            .frame(minWidth: 44, maxWidth: compact ? 44 : .infinity, minHeight: 44)
            .contentShape(Rectangle())
        }

        return HStack(spacing: 6) {
            if mode == .artOnly {
                Button {
                    Task {
                        book.player?.pause()
                        returnToPage()
                        await book.showPlaybackPosition(in: edition, store: store)
                    }
                } label: { label("Return to reading", icon: "book") }
                .disabled(!canBrowse)
            } else {
                Button { choose(.read) } label: {
                    if readReceipt == nil {
                        label("Read Here", icon: "book")
                    } else {
                        label("Saved", icon: "checkmark")
                    }
                }
                .accessibilityLabel("Read Here")
                .accessibilityValue(readReceipt == nil ? "" : "Saved")
                .accessibilityHint("Pause and save a sentence near the center of the page.")
                .accessibilityIdentifier("reader.readHere")
                .disabled(!canBrowse || book.follow.jumpingChapter)
            }
            if let player = book.player {
                Button(action: toggleNarration) {
                    Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                        .font(.title3)
                        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                        .contentTransition(.symbolEffect(.replace))
                        .animation(reduceMotion ? nil : .smooth(duration: 0.2), value: player.isPlaying)
                        .foregroundStyle(palette.surface)
                        .frame(width: 48, height: 48)
                        .background(palette.ink, in: Circle())
                }
                .accessibilityLabel(player.isPlaying ? "Pause" : "Resume")
                .accessibilityIdentifier("reader.toggle")
                .accessibilityValue(edition.passages[player.position].anchor.quote)
                .accessibilityHint("Controls narration at the saved passage.")
                .disabled(book.savingPlace || loadingBeginning)
            }
            if mode == .artOnly {
                Button { companion.requested = .audio } label: { label("Audio controls", icon: "headphones") }
            } else {
                Button { choose(.listen) } label: { label("Listen Here", icon: "headphones") }
                    .accessibilityHint("Start narration from a sentence near the center of the page.")
                    .accessibilityIdentifier("reader.listenHere")
                    .disabled(!canBrowse || book.follow.jumpingChapter)
            }
        }
        .font(.callout.weight(.semibold))
    }

    private func transport(in pane: CGSize) -> some View {
        let compact = pane.height < 440 && book.player != nil
        let showFollowLabel = typeSize <= .xLarge && pane.width >= (compact ? 560 : 360)
        let layout = compact ? AnyLayout(HStackLayout(spacing: 4)) : AnyLayout(VStackLayout(spacing: 2))
        return layout {
            if let player = book.player {
                narrationPassage(player, compact: compact, showFollowLabel: showFollowLabel)
            }
            transportActions(compact: compact)
        }
        .buttonStyle(.plain)
        .foregroundStyle(palette.ink)
        .padding(6)
        .frame(maxWidth: 680)
        .background(palette.ink.opacity(0.07), in: RoundedRectangle(cornerRadius: 28))
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
    }

    private func reader(in pane: CGSize, inline: ReaderCompanion?, closePanel: @escaping () -> Void) -> some View {
        NavigationStack {
            Group {
                if showsPrimaryArt {
                    IllustrationsView(edition: edition, store: store, state: artState,
                                      canGoToFigure: canBrowse) { plate in
                        Task { await showFigure(plate) }
                    }
                } else if let navigator = book.navigator {
                    ReaderPage(navigator: navigator, book: book, concealChapter: mode == .artOnly) {
                        Task { await book.listenFromSelection(in: navigator, edition: edition, store: store,
                                                              privateLockScreen: privateLockScreen) }
                    } listenFromTap: { page, tap in
                        Task { await book.listenFromTap(tap, on: page, in: navigator, edition: edition, store: store,
                                                       privateLockScreen: privateLockScreen) }
                    }
                        .allowsHitTesting(book.ready)
                        .overlay {
                            if !book.ready {
                                VStack {
                                    ProgressView("Opening book…")
                                    if retryAfterDelay == attempt {
                                        Button("Try Again", action: retry)
                                    }
                                }
                                .padding()
                                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                                .task(id: attempt) { [attempt] in
                                    // Allow the normal saved-sentence restoration to finish first.
                                    do { try await Task.sleep(for: .seconds(6)) } catch { return }
                                    guard !Task.isCancelled, book.navigator === navigator, !book.ready else { return }
                                    retryAfterDelay = attempt
                                }
                            }
                        }
                } else if book.openFailed {
                    ContentUnavailableView {
                        Label("Couldn’t open the reading copy", systemImage: "book.closed")
                    } actions: {
                        Button("Try Again", action: retry)
                    }
                } else {
                    ProgressView("Opening book…")
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                VStack(spacing: 0) {
                    let messages = [book.player?.message, book.follow.message].compactMap { $0 }
                    if !messages.isEmpty {
                        Text(messages.joined(separator: "\n")).font(.callout).foregroundStyle(palette.ink).padding(6)
                    }
                    if !controlsHidden { transport(in: pane) }
                }
                .frame(maxWidth: .infinity)
                .background(palette.surface)
            }
            .background(palette.surface.ignoresSafeArea())
            .navigationTitle(store.title(for: edition))
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackgroundVisibility(.hidden, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button {
                        if book.savingPlace { dismissAfterSave = true } else { dismiss() }
                    } label: {
                        if typeSize.isAccessibilitySize {
                            Label("Done", systemImage: "xmark").labelStyle(.iconOnly)
                        } else {
                            Text("Done")
                        }
                    }
                }
                if book.canJumpBack {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Jump back", systemImage: "arrow.uturn.backward") {
                            returnToPage()
                            Task { await book.jumpBack(in: edition, store: store) }
                        }
                        .accessibilityIdentifier("reader.jumpBack")
                        .disabled(!canBrowse)
                    }
                }
                ToolbarItem(placement: .primaryAction) {
                    Menu(optionsTitle, systemImage: "list.bullet") {
                        if !book.publisherContents.isEmpty {
                            Button("Contents", systemImage: "list.bullet.indent") { showingContents = true }
                        }
                        Button("Premium voice", systemImage: "waveform") {
                            book.preparePlayer(in: edition, store: store, privateLockScreen: privateLockScreen)
                            showingPremium = true
                        }
                        if inline == .illustrations {
                            Button("Close illustrations", systemImage: "xmark", action: closePanel)
                        } else if mode != .artOnly {
                            Button("Illustrations", systemImage: "photo.on.rectangle") { companion.requested = .illustrations }
                        }
                        if inline == .audio {
                            Button("Close audio controls", systemImage: "xmark", action: closePanel)
                        } else {
                            Button("Audio controls", systemImage: "headphones") { companion.requested = .audio }
                        }
                        Menu {
                            if mode != .artOnly {
                                Picker("Layout", selection: preferences.$layoutPreference) {
                                    ForEach(ReaderLayoutPreference.allCases) { Text($0.label).tag($0) }
                                }
                                .pickerStyle(.inline)
                                Divider()
                            }
                            Button(textOnly ? "Show page illustrations" : "Text only",
                                   systemImage: textOnly ? "photo" : "text.alignleft") {
                                Task { await changeMode(to: textOnly ? .illustrated : .textOnly) }
                            }
                            .accessibilityIdentifier("reader.textOnly")
                            Button(mode == .artOnly ? "Illustrated" : "Art only", systemImage: "photo.stack") {
                                Task { await changeMode(to: mode == .artOnly ? .illustrated : .artOnly) }
                            }
                        } label: {
                            Label(mode == .artOnly ? "Layout · Art only" : "Layout · \(preferences.layoutPreference.label)", systemImage: "rectangle.split.2x1")
                        }
                        .accessibilityIdentifier("reader.layout")
                        Menu {
                            Picker("Theme", selection: preferences.$theme) {
                                ForEach(ReaderTheme.allCases) { Text($0.label).tag($0) }
                            }
                            .pickerStyle(.inline)
                        } label: {
                            Label("Theme · \(preferences.theme.label)", systemImage: "circle.lefthalf.filled")
                        }
                        ForEach(ReaderTextSetting.allCases) { setting in
                            Button(setting.title, systemImage: setting.symbol) {
                                followBeforeEditing = book.follow.active ? book.follow.browseRevision : nil
                                editingText = .measure(setting)
                            }
                        }
                        Button("Typeface", systemImage: "textformat") {
                            followBeforeEditing = book.follow.active ? book.follow.browseRevision : nil
                            editingText = .typeface
                        }
                        Toggle("Automatically follow audio", isOn: preferences.$automaticallyFollowsAudio)
                        Button("Hide controls", systemImage: "eye.slash") { controlsHidden = true }
                        Button("Find in book", systemImage: "magnifyingglass") { passageList = .find }
                        Button("Bookmarks", systemImage: "bookmark") { passageList = .bookmarks }
                        if let player = book.player {
                            NarrationSpeedMenu(player: player)
                            SleepTimerMenu(player: player)
                        }
                        chapterOptions
                    }
                    .disabled(!canBrowse)
                    .accessibilityIdentifier("reader.chapters")
                }
            }
            .toolbarVisibility(controlsHidden ? .hidden : .automatic, for: .navigationBar)
            .safeAreaInset(edge: .bottom, alignment: .trailing, spacing: 0) {
                if controlsHidden {
                    Button {
                        controlsHidden = false
                    } label: {
                        Label("Show controls", systemImage: "ellipsis.circle")
                            .padding(.horizontal, 12)
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(palette.ink)
                    .background(palette.ink.opacity(0.07), in: Capsule())
                    .accessibilityIdentifier("reader.show-controls")
                    .padding(.trailing)
                }
            }
        }
        .environment(\.colorScheme, pageScheme)
        .tint(palette.ink)
    }

    var body: some View {
        GeometryReader { geometry in
            let layout = ReaderCompanionLayout(geometry: geometry, typeSize: typeSize, preference: mode == .artOnly ? .single : preferences.layoutPreference)
            let inline = presentedCompanion.inline(in: layout.placement, settled: placement, preference: preferences.layoutPreference, textOnly: textOnly)
            let closePanel = { closeCompanion(in: layout.placement) }
            Group {
                if let audioScreen, let player = book.player {
                    let safePane = ReaderCompanionLayout(geometry: geometry, typeSize: typeSize, preference: .single)
                    switch audioScreen {
                    case .nightstand:
                        NightstandView(title: store.title(for: edition), player: player, onPlay: { book.followAudio() }) {
                            closeAudioScreen()
                        }
                        .padding(safePane.singlePaneInsets)
                        .background(Color.black.ignoresSafeArea())
                    case .voice:
                        NavigationStack {
                            VoiceSelection(player: player, store: store, close: closeAudioScreen,
                                           continueReading: continueReadingAtPlayback)
                        }
                        .padding(safePane.singlePaneInsets)
                    }
                } else {
                    ReaderCompanionPanes(layout: layout, selection: inline) {
                        GeometryReader { pane in
                            reader(in: pane.size, inline: inline, closePanel: closePanel)
                        }
                    } companion: {
                        if inline == .audio {
                            VStack(spacing: 0) {
                                HStack {
                                    Text("Audio controls").font(.headline).accessibilityAddTraits(.isHeader)
                                    Spacer()
                                    Button("Close audio controls", systemImage: "xmark", action: closePanel)
                                        .labelStyle(.iconOnly)
                                        .frame(minWidth: 44, minHeight: 44)
                                }
                                .padding(.horizontal)
                                audioControls
                            }
                        } else {
                            IllustrationsView(edition: edition, store: store, state: artState,
                                              canGoToFigure: canBrowse, closeCompanion: closePanel) { plate in
                                Task { await showFigure(plate) }
                            }
                            .safeAreaInset(edge: .bottom) {
                                illustrationPlayback(inSheet: false)
                                    .frame(minWidth: 44, minHeight: 44)
                            }
                        }
                    }
                }
            }
            .onChange(of: book.sizeTransition == nil ? layout.placement : nil, initial: true) { _, next in
                guard let next else { return }
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) { placement = next }
            }
        }
        // A menu's keyboard must not turn an inline companion into a presented sheet.
        .ignoresSafeArea(.keyboard, edges: .bottom)
        .sheet(item: $editingText, onDismiss: {
            if let revision = followBeforeEditing {
                Task { await book.finishTextEditing(followingAt: revision) }
            }
            followBeforeEditing = nil
        }) { editor in
            switch editor {
            case let .measure(setting):
                let preference = preferences.measure(setting)
                ReaderTextSheet(setting: setting, step: setting.step(for: preference.wrappedValue)) { value in
                    guard value != preference.wrappedValue else { return }
                    preference.wrappedValue = value
                    await book.applyTextSetting(setting, value: setting == .size ? pageFontSize : value, in: edition)
                }
            case .typeface:
                ReaderTypefaceSheet(publisherFont: preferences.publisherFont) { choice in
                    guard choice != preferences.publisherFont else { return }
                    preferences.publisherFont = choice
                    await book.applyPublisherFont(choice, in: edition)
                }
            }
        }
        .sheet(item: compactCompanionSheet, onDismiss: {
            let restoreFollow = deferredIllustrationFollow
            deferredIllustrationFollow = false
            if let plate = selectedFigure {
                selectedFigure = nil
                Task { await showFigure(plate, endingFollowSuspension: restoreFollow) }
            } else if restoreFollow {
                book.restorePageFollow(resume: true)
            }
        }) { presented in
            if presented == .audio {
                NavigationStack {
                    audioControls
                        .navigationTitle("Audio controls")
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { closeCompanion(in: placement) } } }
                }
            } else {
                NavigationStack {
                    IllustrationsView(edition: edition, store: store, state: artState, canGoToFigure: canBrowse) { plate in
                        selectedFigure = plate
                        closeCompanion(in: placement)
                    }
                    .safeAreaInset(edge: .bottom) {
                        if let message = book.player?.message {
                            Text(message).font(.callout).padding(6)
                        }
                    }
                    .navigationTitle("Illustrations")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) { Button("Done") { closeCompanion(in: placement) } }
                        ToolbarItem(placement: .bottomBar) {
                            illustrationPlayback(inSheet: true)
                        }
                    }
                }
                .onAppear {
                    // A transferred inspection can navigate back inside its sheet.
                    companion.requested = .illustrations
                }
            }
        }
        .sheet(isPresented: $showingContents, onDismiss: {
            guard let link = contentsSelection else { return }
            contentsSelection = nil
            returnToPage()
            Task { await book.openContentsLink(link) }
        }) {
            PublisherContents(links: book.publisherContents, visibleChapter: visibleChapter) { link in
                contentsSelection = link
                showingContents = false
            }
        }
        .sheet(isPresented: $showingPremium) {
            PremiumQuoteScreen(edition: edition, position: book.player?.position ?? store.position(in: edition), player: book.player, didStartPlayback: { book.followAudio() })
        }
        .sheet(item: $passageList, onDismiss: openSelection) { list in
            switch list {
            case .bookmarks:
                PassageBookmarks(edition: edition, store: store, book: book) { select($0, $1, from: list) }
            case .find:
                FindInBook(edition: edition) { select($0, $1, from: list) }
            }
        }
        .alert("Reader", isPresented: Binding(
            get: { book.notice != nil }, set: { if !$0 { book.notice = nil } }
        )) { Button("OK") {} } message: { Text(book.notice ?? "") }
        .task(id: attempt) {
            guard book.navigator == nil else { return }
            if mode == .artOnly { book.suspendPageFollow() }
            let opened = await book.open(edition: edition, files: store.files(for: edition),
                                         position: openingPosition, fontSize: pageFontSize, lineSpacing: preferences.lineSpacing,
                                         pageMargins: preferences.pageMargins, publisherFont: preferences.publisherFont,
                                         textOnly: textOnly, restartIn: fromBeginning ? store : nil)
            if opened { store.markOpened(edition) }
        }
        .onChange(of: canBrowse ? pageFontSize : nil) { _, size in
            if let size { Task { await book.applyTextSetting(.size, value: size, in: edition) } }
        }
        .onChange(of: preferences.layoutPreference) { companion.restoreDefaults() }
        .onChange(of: preferences.automaticallyFollowsAudio, initial: true) { _, enabled in
            book.setAutomaticFollow(enabled)
        }
        .onChange(of: preferences.theme, initial: true) { _, value in
            book.applyTheme(value, darkSystem: colorScheme == .dark, increasedContrast: contrast == .increased)
        }
        .onChange(of: colorScheme) { _, scheme in
            book.applyTheme(preferences.theme, darkSystem: scheme == .dark, increasedContrast: contrast == .increased)
        }
        .onChange(of: contrast) { _, value in
            book.applyTheme(preferences.theme, darkSystem: colorScheme == .dark, increasedContrast: value == .increased)
        }
        .onChange(of: book.ready) { _, ready in
            if ready { book.followAudio(markWhenPaused: false) }
        }
        .onChange(of: narrationState) { previous, next in
            guard let reader = book.navigator, let player = book.player, let next else {
                book.follow.clearNarrationMark()
                return
            }
            // Chapter-end sleep stops and saves the next position in one transport update.
            // Playback can start and stop between two reader updates.
            let stopped = !next.isPlaying && previous.map { $0.pauseRevision != next.pauseRevision } == true
            if stopped { book.follow.clearNarrationMark() }
            let markPosition = !stopped || player.hasExplicitPausedSeek
            if markPosition || previous?.position != next.position {
                book.follow.update(in: reader, player: player, markWhenPaused: markPosition)
            }
        }
        .interactiveDismissDisabled(book.savingPlace || audioScreen != nil)
        .task(id: readReceipt) {
            guard let receipt = readReceipt else { return }
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            if readReceipt == receipt { readReceipt = nil }
        }
        .onChange(of: book.changingChapter) { _, changing in
            if changing { readReceipt = nil }
        }
        .onChange(of: book.savingPlace) { _, saving in
            if saving { readReceipt = nil }
            if !saving && dismissAfterSave {
                dismissAfterSave = false
                if book.notice == nil { dismiss() }
            }
        }
        .onDisappear { book.close() }
    }

    private var chapterOptions: some View {
        Section("Browse chapters") {
            ForEach(edition.chapters) { chapter in
                let current = chapter.href == book.currentChapterHref
                Button {
                    returnToPage()
                    Task { await book.go(to: chapter) }
                } label: {
                    if current {
                        Label(chapter.title, systemImage: "checkmark")
                    } else {
                        Text(verbatim: chapter.title)
                    }
                }
                .accessibilityAddTraits(current ? .isSelected : [])
                .accessibilityHint("Browse without moving your saved place.")
            }
        }
    }

    private func illustrationPlayback(inSheet: Bool) -> some View {
        let playing = book.player?.isPlaying == true
        return Button(playing ? "Pause" : "Play", systemImage: playing ? "pause.fill" : "play.fill") {
            // The covered page reflows when its first narration controls appear.
            if inSheet && book.player?.hasStartedNarration != true {
                book.suspendPageFollow()
                deferredIllustrationFollow = true
            }
            toggleNarration()
        }
        .accessibilityIdentifier("illustrations.playback")
        .disabled(book.savingPlace || edition.passages.isEmpty || loadingBeginning)
    }

    private func toggleNarration() {
        guard let player = book.player, player.hasStartedNarration else {
            book.playSavedPassage(in: edition, store: store, privateLockScreen: privateLockScreen)
            return
        }
        if player.isPlaying { player.pause() } else { player.play() }
    }

    private var audioControls: some View {
        let position = book.player?.position ?? store.position(in: edition)
        return ScrollView {
            if edition.passages.indices.contains(position) {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Passage \(position + 1) of \(edition.passages.count)")
                        .font(.subheadline).foregroundStyle(.secondary)
                        .accessibilityIdentifier("reader.audio.position")
                    if let player = book.player {
                        if let message = player.message { Text(message) }
                        PlaybackTransport(player: player, onNavigate: { book.followAudio() })
                        NarrationSpeedMenu(player: player)
                        SleepTimerMenu(player: player)
                    } else {
                        Button("Play from saved passage", systemImage: "play.fill") {
                            book.playSavedPassage(in: edition, store: store, privateLockScreen: privateLockScreen)
                        }
                        .buttonStyle(.bordered)
                    }
                    audioScreenButton("Nightstand", icon: "moon.fill", screen: .nightstand)
                    audioScreenButton("Device voice", icon: "person.wave.2", screen: .voice)
                    if book.player?.needsDeviceVoice == true {
                        Button("Continue reading", action: continueReadingAtPlayback)
                    }
                    Text(edition.passages[position].anchor.quote).font(.body).fontDesign(.serif)
                }
                .disabled(!canBrowse || book.follow.jumpingChapter)
                .padding()
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func audioScreenButton(_ title: LocalizedStringKey, icon: String, screen: AudioScreen) -> some View {
        Button {
            book.preparePlayer(in: edition, store: store, privateLockScreen: privateLockScreen)
            if mode != .artOnly { book.suspendPageFollow() }
            companion.requested = .audio
            audioScreen = screen
        } label: {
            Label(title, systemImage: icon)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .accessibilityFocused($focusedAudioButton, equals: screen)
        .onAppear {
            if returningAudioFocus == screen {
                returningAudioFocus = nil
                focusedAudioButton = screen
            }
        }
    }

    private func closeAudioScreen() {
        returningAudioFocus = audioScreen
        audioScreen = nil
        if mode != .artOnly { book.restorePageFollow(resume: true) }
    }

    private func continueReadingAtPlayback() {
        book.player?.pause()
        if audioScreen != nil && mode != .artOnly { book.restorePageFollow(resume: false) }
        audioScreen = nil
        closeCompanion(in: placement)
        returnToPage()
        Task { await book.showPlaybackPosition(in: edition, store: store) }
    }

    private var otherReaderModal: Bool {
        audioScreen != nil || editingText != nil || showingContents || showingPremium || passageList != nil || book.notice != nil
    }

    private var compactCompanionSheet: Binding<ReaderCompanion?> {
        Binding(get: { fitsCompanion || otherReaderModal ? nil : presentedCompanion.requested }, set: { shown in
            if shown == nil && !fitsCompanion && !otherReaderModal { closeCompanion(in: placement) }
        })
    }

    private func returnToPage() {
        if mode == .artOnly {
            mode = .illustrated
            book.restorePageFollow(resume: false)
            artState = ArtPanelState()
        }
    }

    private func changeMode(to next: ReadingMode) async {
        guard next != mode, canBrowse else { return }
        let leavingArt = mode == .artOnly
        if next == .artOnly { book.suspendPageFollow() }
        // Text reflow samples the live page before hiding publisher images.
        if leavingArt && next == .textOnly { mode = .illustrated }
        func update() {
            if next == .artOnly || companion.requested == .illustrations { companion.requested = nil }
            if next != .artOnly { artState = ArtPanelState() }
            mode = next
        }
        if textOnly != (next == .textOnly) {
            await book.applyTextOnly(next == .textOnly, in: edition, updateControls: update)
        } else {
            update()
        }
        if leavingArt { book.restorePageFollow(resume: true) }
    }

    private func showFigure(_ plate: ReachedArtwork.Plate, endingFollowSuspension: Bool = false) async {
        if mode == .artOnly {
            returnToPage()
        }
        let showImages: (() async -> Void)? = textOnly ? { await changeMode(to: .illustrated) } : nil
        await book.openFigure(plate, in: edition, store: store, endingFollowSuspension: endingFollowSuspension,
                              showImages: showImages)
    }

    private func closeCompanion(in displayedPlacement: ReaderCompanionLayout.Placement) {
        var selection = presentedCompanion
        selection.close(in: displayedPlacement, preference: preferences.layoutPreference, textOnly: textOnly)
        companion = selection
        if mode != .artOnly { artState = ArtPanelState() }
    }

    private func select(_ index: Int, _ action: ReaderPlaceAction, from list: PassageList) {
        selection = (list, index, action)
        passageList = nil
    }

    private func openSelection() {
        guard let (list, index, action) = selection else { return }
        selection = nil
        returnToPage()
        Task {
            switch list {
            case .bookmarks:
                await book.openBookmark(index, action: action, in: edition, store: store, privateLockScreen: privateLockScreen)
            case .find:
                await book.openSearchResult(index, action: action, in: edition, store: store, privateLockScreen: privateLockScreen)
            }
        }
    }

    private func choose(_ action: ReaderPlaceAction) {
        Task {
            await book.useVisiblePassage(action, in: edition, store: store, privateLockScreen: privateLockScreen) {
                readReceipt = UUID()
            }
        }
    }

    private func retry() {
        book.close()
        attempt += 1
    }
}

private struct PublisherContents: View {
    let links: [ReadiumShared.Link]
    let visibleChapter: String?
    let select: (ReadiumShared.Link) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var expanded = Set<String>()

    private struct Row: Identifiable {
        let id: String
        let link: ReadiumShared.Link
        let depth: Int
    }

    private func rows(_ links: [ReadiumShared.Link], parent: String = "", depth: Int = 0) -> [Row] {
        links.enumerated().flatMap { index, link -> [Row] in
            let id = "\(parent)/\(index)"
            let row = Row(id: id, link: link, depth: depth)
            return expanded.contains(id) ? [row] + rows(link.children, parent: id, depth: depth + 1) : [row]
        }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(rows(links), content: contentsRow)
                } header: {
                    VStack(alignment: .leading, spacing: 5) {
                        if let visibleChapter {
                            Text("Current chapter: \(visibleChapter)")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                                .accessibilityIdentifier("reader.contents.chapter")
                        }
                        Text("Browsing keeps your place. To save a new one, tap Read Here on a page with text.")
                    }
                    .textCase(nil)
                }
            }
            .navigationTitle("Contents")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }

    private func contentsRow(_ row: Row) -> some View {
        let title = row.link.title ?? row.link.href
        let isGroup = row.link.href == "#"
        return HStack {
            if !isGroup {
                Button { select(row.link) } label: {
                    Text(title).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            if !row.link.children.isEmpty {
                let open = expanded.contains(row.id)
                Button {
                    if open { expanded.remove(row.id) } else { expanded.insert(row.id) }
                } label: {
                    HStack {
                        if isGroup { Text(title).frame(maxWidth: .infinity, alignment: .leading) }
                        Image(systemName: open ? "chevron.down" : "chevron.right")
                            .frame(minWidth: 44, minHeight: 44)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityLabel((open ? "Collapse " : "Expand ") + title)
            }
        }
        .padding(.leading, CGFloat(min(row.depth, 5)) * 12)
    }
}

enum ReaderTextSetting: CaseIterable, Identifiable {
    case size, lineSpacing, pageMargins
    var id: Self { self }

    var title: String {
        switch self {
        case .size: "Text size"
        case .lineSpacing: "Line spacing"
        case .pageMargins: "Page margins"
        }
    }

    var symbol: String {
        switch self {
        case .size: "textformat.size"
        case .lineSpacing: "line.3.horizontal.decrease"
        case .pageMargins: "arrow.left.and.right"
        }
    }

    var valueIdentifier: String {
        switch self {
        case .size: "reader.text-size"
        case .lineSpacing: "reader.line-spacing"
        case .pageMargins: "reader.page-margins"
        }
    }

    var range: ClosedRange<Int> {
        switch self {
        case .size: 8...26
        case .lineSpacing: 12...22
        case .pageMargins: 2...12
        }
    }

    var defaultStep: Int {
        switch self {
        case .size: 10
        case .lineSpacing: 15
        case .pageMargins: 5
        }
    }

    func step(for value: Double) -> Int {
        guard value.isFinite else { return defaultStep }
        let step = self == .pageMargins ? value / 4 : value * 10
        return Int(min(Double(range.upperBound), max(Double(range.lowerBound), step)).rounded())
    }

    func value(at step: Int) -> Double {
        self == .pageMargins ? Double(step * 4) : Double(step) / 10
    }

    func normalized(_ value: Double) -> Double { self.value(at: step(for: value)) }

    func formattedValue(at step: Int) -> String {
        let value = value(at: step)
        switch self {
        case .size: return value.formatted(.percent)
        case .lineSpacing: return value.formatted(.number.precision(.fractionLength(1))) + "×"
        case .pageMargins: return "\(Int(value)) pt"
        }
    }
}

private struct ReaderTextSheet: View {
    let setting: ReaderTextSetting
    @State var step: Int
    let apply: (Double) async -> Void

    var body: some View {
        ReaderSettingForm(title: setting.title, apply: { await apply(setting.value(at: step)) }) {
            HStack {
                Text(setting.formattedValue(at: step))
                    .monospacedDigit()
                    .accessibilityIdentifier(setting.valueIdentifier)
                Spacer()
                Button("Decrease \(setting.title.lowercased())", systemImage: setting == .size ? "textformat.size.smaller" : "minus") { step -= 1 }
                    .disabled(step <= setting.range.lowerBound)
                Button("Increase \(setting.title.lowercased())", systemImage: setting == .size ? "textformat.size.larger" : "plus") { step += 1 }
                    .disabled(step >= setting.range.upperBound)
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.bordered)
            .controlSize(.large)
            Button("Reset \(setting.title.lowercased())") { step = setting.defaultStep }
        }
    }
}

private struct ReaderTypefaceSheet: View {
    @State var publisherFont: Bool
    let apply: (Bool) async -> Void

    var body: some View {
        ReaderSettingForm(title: "Typeface", apply: { await apply(publisherFont) }) {
            Picker("Typeface", selection: $publisherFont) {
                Text("Publisher’s font").tag(true)
                Text("Reader serif").tag(false)
            }
            .pickerStyle(.inline)
        }
    }
}

private struct ReaderSettingForm<Content: View>: View {
    let title: String
    let apply: () async -> Void
    @ViewBuilder let content: () -> Content
    @State private var applying = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form { content() }
            .navigationTitle(title)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Apply") {
                        applying = true
                        Task {
                            await apply()
                            dismiss()
                        }
                    }
                }
            }
        }
        .disabled(applying)
        .interactiveDismissDisabled(applying)
        .presentationDetents([.medium, .large])
    }
}

private struct ReaderPage: UIViewControllerRepresentable {
    let navigator: EPUBNavigatorViewController
    let book: ReaderBook
    let concealChapter: Bool
    let listenFromSelection: () -> Void
    let listenFromTap: (WKWebView, VisiblePassage) -> Void
    func makeUIViewController(context: Context) -> ReaderPageController {
        ReaderPageController(navigator: navigator, book: book, concealChapter: concealChapter)
    }
    func updateUIViewController(_ controller: ReaderPageController, context: Context) {
        controller.onListenFromSelection = listenFromSelection
        controller.onListenFromTap = listenFromTap
    }
    static func dismantleUIViewController(_ controller: ReaderPageController, coordinator: ()) {
        controller.unmountNavigator()
    }
}

final class ReaderPageController: UIViewController {
    private let navigator: EPUBNavigatorViewController
    private let book: ReaderBook
    private let concealChapter: Bool
    var onListenFromSelection: (() -> Void)?
    var onListenFromTap: ((WKWebView, VisiblePassage) -> Void)?

    @objc func listenFromSelection() { onListenFromSelection?() }

    init(navigator: EPUBNavigatorViewController, book: ReaderBook, concealChapter: Bool = false) {
        self.navigator = navigator
        self.book = book
        self.concealChapter = concealChapter
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func viewWillTransition(to size: CGSize, with coordinator: any UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        // SwiftUI can report the new geometry before the rotation finishes. Starting a sheet
        // transition in that interval can leave UIKit waiting for the animation to complete.
        book.sizeTransition = coordinator
        @MainActor func finish() {
            if book.sizeTransition === coordinator { book.sizeTransition = nil }
        }
        if !coordinator.animate(alongsideTransition: nil, completion: { _ in finish() }) { finish() }
    }

    override func loadView() {
        let page = PageView()
        page.turn = { [weak self] in self?.accessibilityScroll($0) ?? false }
        view = page
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        addChild(navigator)
        // Art-only reopen still restores its reading position before the gallery is ready.
        navigator.view.isHidden = concealChapter
        navigator.view.accessibilityElementsHidden = concealChapter
        navigator.view.frame = view.bounds
        navigator.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(navigator.view)
        navigator.didMove(toParent: self)
        // Keep WebKit's accessible content, but send page turns through Katari's navigation queue.
        navigator.view.accessibilityTraits.remove(.causesPageTurn)
        view.accessibilityTraits.insert(.causesPageTurn)
    }

    func unmountNavigator() {
        guard navigator.parent === self else { return }
        navigator.willMove(toParent: nil)
        navigator.view.removeFromSuperview()
        navigator.removeFromParent()
    }

    override func accessibilityScroll(_ direction: UIAccessibilityScrollDirection) -> Bool {
        book.turnPage(direction, in: navigator)
    }

    private final class PageView: UIView {
        var turn: ((UIAccessibilityScrollDirection) -> Bool)?
        override func accessibilityScroll(_ direction: UIAccessibilityScrollDirection) -> Bool {
            turn?(direction) ?? false
        }
    }
}

@MainActor
private final class ReaderSentenceTap: NSObject, WKScriptMessageHandler {
    private weak var reader: EPUBNavigatorViewController?

    init(reader: EPUBNavigatorViewController, controller: WKUserContentController) {
        self.reader = reader
        super.init()
        let world = WKContentWorld.world(name: "KatariSentenceTap")
        controller.add(self, contentWorld: world, name: "readerSentenceTapped")
        controller.addUserScript(WKUserScript(source: VisiblePassage.tapListener, injectionTime: .atDocumentStart,
                                              forMainFrameOnly: true, in: world))
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame, message.frameInfo.request.url?.scheme == "readium",
              let reader, let page = message.webView, VisiblePassage.settledPage(in: reader.view) === page,
              let owner = reader.parent as? ReaderPageController else { return }
        Task {
            guard let tap = try? await VisiblePassage.tapped(message, in: page),
                  reader.parent === owner, VisiblePassage.settledPage(in: reader.view) === page else { return }
            owner.onListenFromTap?(page, tap)
        }
    }
}

/// Keeps existing, preloaded and newly opened chapter documents in the same presentation.
@MainActor
private final class ReaderPageMedia: NSObject, WKScriptMessageHandler {
    private var textOnly = false
    private let pages = NSHashTable<WKWebView>.weakObjects()
    private let world = WKContentWorld.world(name: "KatariReaderPresentation")
    private var updateScript: String {
        "document.documentElement.classList.toggle('katari-text-only', \(textOnly))"
    }

    func install(in controller: WKUserContentController) {
        controller.add(self, contentWorld: world, name: "chapterOpened")
        let source = """
            const mediaStyle = new CSSStyleSheet();
            mediaStyle.replaceSync("html.katari-text-only body :is(\(VisiblePassage.pageMediaSelector)) { display: none !important; }");
            document.adoptedStyleSheets = [...document.adoptedStyleSheets, mediaStyle];
            \(updateScript);
            webkit.messageHandlers.chapterOpened.postMessage(null);
            """
        controller.addUserScript(WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: world))
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let page = message.webView else { return }
        pages.add(page)
        apply(to: page)
    }

    func setTextOnly(_ enabled: Bool) {
        textOnly = enabled
        for page in pages.allObjects { apply(to: page) }
    }

    private func apply(to page: WKWebView) {
        page.evaluateJavaScript(updateScript, in: nil, in: world, completionHandler: nil)
    }
}

enum ReaderPlaceAction { case read, listen }

@MainActor @Observable
final class ReaderBook: EPUBNavigatorDelegate {
    private let playback: BookPlaybackSession
    private let ownsPlayback: Bool
    private(set) var navigator: EPUBNavigatorViewController?
    private(set) var openFailed = false
    private(set) var ready = false
    var sizeTransition: (any UIViewControllerTransitionCoordinator)?
    private(set) var changingChapter = false
    private(set) var savingPlace = false
    private(set) var player: PlaybackCoordinator?
    private(set) var returnPosition: Int?
    private var figureReturn: BrowsePosition?
    var canJumpBack: Bool { figureReturn != nil || returnPosition != nil }
    private(set) var publisherContents: [ReadiumShared.Link] = []
    private(set) var currentDocument: String?
    private var sharedDocuments: Set<String> = []
    var currentChapterHref: String? {
        guard let currentDocument, !sharedDocuments.contains(currentDocument) else { return nil }
        return currentDocument
    }
    let follow = ReaderAudioFollow()
    private var automaticFollowEnabled = true
    // While art is primary, record follow intent without moving a hidden page.
    private var suspendedPageFollow: Bool?
    private var restoringFollowAttachment: Int?
    var notice: String?
    private let pageMedia = ReaderPageMedia()
    private var rules: WKContentRuleList?
    @ObservationIgnored private var textUpdate: Task<Void, Never>?
    @ObservationIgnored private var textUpdateRevision = 0
    private var openingAnchor: BookAnchor?
    private var pendingRestart: (edition: Edition, store: LibraryStore)?
    private var restoration: Task<Void, Never>?

    init(playback: BookPlaybackSession? = nil) {
        self.playback = playback ?? BookPlaybackSession()
        ownsPlayback = playback == nil
    }

    func close() {
        textUpdate?.cancel()
        textUpdate = nil
        changingChapter = false
        sizeTransition = nil
        suspendedPageFollow = nil
        restoringFollowAttachment = nil
        follow.detach()
        publisherContents = []
        sharedDocuments = []
        currentDocument = nil
        if ownsPlayback { playback.close() }
        player = nil
        returnPosition = nil
        figureReturn = nil
        savingPlace = false
        restoration?.cancel()
        restoration = nil
        openingAnchor = nil
        pendingRestart = nil
        navigator?.delegate = nil
        navigator = nil
        ready = false
        openFailed = false
        notice = nil
    }

    private static let pageGutter = 20.0
    private var preferences = EPUBPreferences(columnCount: .one, fontSize: 1, scroll: true, spread: .never)

    func applyTheme(_ theme: ReaderTheme, darkSystem: Bool, increasedContrast: Bool = false) {
        follow.focusInk = SavedPassage.FocusInk(theme, darkSystem: darkSystem, increasedContrast: increasedContrast)
        let colors = theme.colors(darkSystem: darkSystem)
        let background = KatariEPUBNavigator.Color(hex: colors.surface)
        let text = KatariEPUBNavigator.Color(hex: colors.ink)
        guard preferences.backgroundColor != background || preferences.textColor != text else { return }
        preferences.backgroundColor = background
        preferences.textColor = text
        navigator?.submitPreferences(preferences)
    }

    func finishTextEditing(followingAt browseRevision: Int) async {
        guard let reader = navigator else { return }
        while let pending = textUpdate {
            await pending.value
            guard navigator === reader else { return }
        }
        if !follow.active && follow.browseRevision == browseRevision { followAudio(markWhenPaused: false) }
    }

    func applyTextSetting(_ setting: ReaderTextSetting, value: Double, in edition: Edition) async {
        await reflow(in: edition, needsUpdate: { [self] in setting != .size || preferences.fontSize != value }) { [self] in
            let cssProperty: String
            let expected: Double
            switch setting {
            case .size:
                preferences.fontSize = value
                cssProperty = "--USER__fontSize"
                expected = value * 100
            case .lineSpacing:
                preferences.lineHeight = value
                cssProperty = "--USER__lineHeight"
                expected = value
            case .pageMargins:
                expected = value / Self.pageGutter
                preferences.pageMargins = expected
                cssProperty = "--USER__pageMargins"
            }
            navigator?.submitPreferences(preferences)
            return "Math.abs(parseFloat(getComputedStyle(document.documentElement).getPropertyValue('\(cssProperty)')) - \(expected)) < 0.001"
        }
    }

    func applyPublisherFont(_ enabled: Bool, in edition: Edition) async {
        await reflow(in: edition, waitForPublisherFonts: enabled) { [self] in
            preferences.fontFamily = enabled ? nil : .serif
            navigator?.submitPreferences(preferences)
            let flag = enabled ? "" : "readium-font-on"
            return "getComputedStyle(document.documentElement).getPropertyValue('--USER__fontOverride').trim() === '\(flag)'"
        }
    }

    func applyTextOnly(_ enabled: Bool, in edition: Edition, updateControls: @escaping () -> Void) async {
        guard ready, !changingChapter, !savingPlace else { return }
        await reflow(in: edition, hidingMedia: enabled) { [self] in
            pageMedia.setTextOnly(enabled)
            updateControls()
            return "document.documentElement.classList.contains('katari-text-only') === \(enabled)"
        }
    }

    private func reflow(in edition: Edition, waitForPublisherFonts: Bool = false, hidingMedia: Bool = false,
                        needsUpdate: @escaping () -> Bool = { true }, update: @escaping () -> String) async {
        guard ready, !savingPlace, let reader = navigator, !changingChapter || textUpdate != nil else { return }
        let previous = textUpdate
        guard previous != nil || needsUpdate() else { return }
        changingChapter = true
        textUpdateRevision += 1
        let revision = textUpdateRevision
        // A system resize and an open settings sheet can both request new line breaks.
        // Each caller waits for its own update and the preceding viewport restoration.
        let task = Task { @MainActor in
            await previous?.value
            guard navigator === reader, !Task.isCancelled else { return }
            if needsUpdate() {
                await reflowPage(in: reader, edition: edition, waitForPublisherFonts: waitForPublisherFonts,
                                 hidingMedia: hidingMedia, update: update)
            }
            if navigator === reader, textUpdateRevision == revision {
                textUpdate = nil
                changingChapter = false
            }
        }
        textUpdate = task
        await task.value
    }

    private func reflowPage(in reader: EPUBNavigatorViewController, edition: Edition, waitForPublisherFonts: Bool,
                            hidingMedia: Bool, update: () -> String) async {
        let wasFollowing = follow.active
        let priorMove = wasFollowing ? follow.detach() : nil
        let attachment = follow.attachment
        await priorMove?.value
        guard navigator === reader else { return }
        // A just-finished scroll can leave the presentation layer moving for a few frames.
        var page = VisiblePassage.settledPage(in: reader.view)
        for _ in 0..<20 where page == nil {
            try? await Task.sleep(for: .milliseconds(50))
            guard navigator === reader, !Task.isCancelled else { return }
            page = VisiblePassage.settledPage(in: reader.view)
        }
        var anchor: BookAnchor?
        if !wasFollowing, let page, let place = try? await VisiblePassage.sample(in: page) {
            anchor = place.characterAnchor(in: edition)
            if anchor == nil, hidingMedia {
                anchor = try? await place.besideMedia(in: page, edition: edition).characterAnchor(in: edition)
            }
        }
        guard navigator === reader else { return }
        let applied = update()
        // Text reflow invalidates old pixel offsets. Keep the locator for Jump back.
        figureReturn?.restoreViewport = nil
        // Readium updates the loaded document asynchronously. Position it after the new line breaks exist.
        if let page {
            for _ in 0..<40 {
                guard navigator === reader, !Task.isCancelled else { return }
                if (try? await page.evaluateJavaScript(applied)) as? Bool == true { break }
                try? await Task.sleep(for: .milliseconds(25))
            }
            if waitForPublisherFonts {
                // Restoring a book's CSS can request an embedded font for the first time.
                // Flush layout before consulting the font set so the request is visible to WebKit.
                _ = try? await page.callAsyncJavaScript("""
                    void document.body.offsetHeight;
                    if (document.fonts.status === "loading") {
                        await Promise.race([document.fonts.ready,
                                            new Promise(resolve => setTimeout(resolve, 3000))]);
                    }
                    return true;
                    """, arguments: [:], in: nil, contentWorld: .page)
                guard navigator === reader, !Task.isCancelled else { return }
            }
            if let anchor, let script = try? SavedPassage.script(for: anchor, highlight: false, keepingInBand: true) {
                let viewport = "[scrollX, scrollY, innerWidth, innerHeight, document.documentElement.scrollWidth, document.documentElement.scrollHeight]"
                // WebKit can report the target offset before UIKit commits the new content size.
                // Confirm both remain settled across consecutive observations of the placed character.
                var confirmed: (viewport: [Double], contentSize: CGSize)?
                for _ in 0..<12 {
                    guard navigator === reader, follow.attachment == attachment, !Task.isCancelled else { return }
                    let placed = try? await page.evaluateJavaScript("(\(script)) ? \(viewport) : null") as? [Double]
                    let contentSize = page.scrollView.contentSize
                    try? await Task.sleep(for: .milliseconds(60))
                    guard let placed, (try? await page.evaluateJavaScript(viewport)) as? [Double] == placed,
                          VisiblePassage.settledPage(in: reader.view) === page,
                          page.scrollView.contentSize == contentSize else {
                        confirmed = nil
                        continue
                    }
                    if confirmed?.viewport == placed, confirmed?.contentSize == contentSize { break }
                    confirmed = (placed, contentSize)
                }
            }
        }
        if navigator === reader, follow.attachment == attachment, wasFollowing { followAudio(markWhenPaused: false) }
    }

    func open(edition: Edition, files: EditionFiles, position: Int, fontSize: Double = 1.0,
              lineSpacing: Double = 1.5, pageMargins: Double = 20, publisherFont: Bool = true,
              textOnly: Bool = false, restartIn restartStore: LibraryStore? = nil) async -> Bool {
        openFailed = false
        player = playback.existingPlayer(for: edition)
        if restartStore != nil, player?.isPlaying == true { player?.pause() }
        do {
            let publication = try await EPUBImporter.openRendition(files.rendition, chapters: edition.chapters)
            try Task.checkCancellation()
            let position = restartStore == nil ? (player?.position ?? position) : 0
            let start = Self.startingChapter(in: publication, edition: edition, position: position)
            if restartStore != nil, start == nil { throw EPUBImportError.malformed }
            // Readium can open a package whose first displayed chapter is missing.
            guard let href = start?.href ?? publication.readingOrder.first?.url(),
                  let resource = publication.get(href),
                  try await !resource.read(range: 0..<1).get().isEmpty else { throw EPUBImportError.malformed }
            try Task.checkCancellation()
            let source = #"""
            [{"trigger":{"url-filter":".*"},"action":{"type":"block"}},
             {"trigger":{"url-filter":"^readium:"},"action":{"type":"ignore-previous-rules"}},
             {"trigger":{"url-filter":"^data:","resource-type":["image","font"]},"action":{"type":"ignore-previous-rules"}},
             {"trigger":{"url-filter":".*","resource-type":["script"]},"action":{"type":"block"}}]
            """#
            let restrictions = try await WKContentRuleListStore.default().compileContentRuleList(
                forIdentifier: "LocalEPUBResources-v1", encodedContentRuleList: source
            )
            try Task.checkCancellation()
            var templates = HTMLDecorationTemplate.defaultTemplates()
            templates["katari-current"] = HTMLDecorationTemplate(layout: .boxes, element: "<span/>",
                                                                   stylesheet: SavedPassage.stylesheet)
            preferences.fontFamily = publisherFont ? nil : .serif
            preferences.fontSize = fontSize
            preferences.lineHeight = ReaderTextSetting.lineSpacing.normalized(lineSpacing)
            preferences.pageMargins = ReaderTextSetting.pageMargins.normalized(pageMargins) / Self.pageGutter
            let configuration = EPUBNavigatorViewController.Configuration(
                preferences: preferences,
                editingActions: EditingAction.defaultActions + [
                    EditingAction(title: "Listen from here", action: #selector(ReaderPageController.listenFromSelection))
                ],
                contentInset: [.compact: (8, 8), .regular: (8, 8)],
                decorationTemplates: templates,
                readiumCSSRSProperties: CSSRSProperties(pageGutter: CSSPxLength(Self.pageGutter))
            )
            let reader = try EPUBNavigatorViewController(publication: publication, initialLocation: start, config: configuration)
            pageMedia.setTextOnly(textOnly)
            rules = restrictions
            if start != nil { openingAnchor = edition.passages[position].anchor }
            if let restartStore { pendingRestart = (edition, restartStore) }
            reader.delegate = self
            follow.observeBrowsing(in: reader)
            let contents = publication.manifest.tableOfContents
            if !contents.elementsEqual(edition.chapters, by: { link, chapter in
                link.children.isEmpty && link.href == chapter.href && link.title == chapter.title
            }) {
                publisherContents = contents
                sharedDocuments = Self.documentsWithMultipleEntries(in: contents)
            }
            navigator = reader
            return true
        } catch {
            if !Task.isCancelled { openFailed = true }
            return false
        }
    }

    // Reading positions identify the document, but several entries can point to fragments within it.
    private static func documentsWithMultipleEntries(in contents: [ReadiumShared.Link]) -> Set<String> {
        var seen = Set<String>()
        var shared = Set<String>()
        var pending = contents
        while let link = pending.popLast() {
            pending.append(contentsOf: link.children)
            guard let path = URLComponents(string: link.href)?.percentEncodedPath, !path.isEmpty else { continue }
            if !seen.insert(path).inserted { shared.insert(path) }
        }
        return shared
    }

    static func startingChapter(in publication: Publication, edition: Edition, position: Int) -> Locator? {
        guard edition.passages.indices.contains(position) else { return nil }
        let anchor = edition.passages[position].anchor
        guard anchor.version == 1, anchor.editionID == edition.id, let href = AnyURL(string: anchor.href),
              publication.readingOrder.indices.contains(anchor.spineIndex) else { return nil }
        let link = publication.readingOrder[anchor.spineIndex]
        guard link.url().isEquivalentTo(href) else { return nil }
        return Locator(href: link.url(), mediaType: link.mediaType ?? .xhtml)
    }

    func go(to chapter: BookChapter) async {
        guard let navigator, ready, !changingChapter, !savingPlace else { return }
        guard let href = AnyURL(string: chapter.href),
              let index = navigator.publication.readingOrder.firstIndexWithHREF(href) else {
            notice = "This chapter could not be opened."
            return
        }
        let link = navigator.publication.readingOrder[index]
        await browse(in: navigator, failure: "This chapter could not be opened.") {
            await navigator.go(to: link)
        }?.value
    }

    func openContentsLink(_ link: ReadiumShared.Link) async {
        guard let reader = navigator, let url = URLComponents(string: link.href),
              let href = AnyURL(string: url.percentEncodedPath),
              let index = reader.publication.readingOrder.firstIndexWithHREF(href) else { return }
        let chapter = reader.publication.readingOrder[index]
        await browse(in: reader, failure: "This contents entry could not be opened.") {
            guard let id = url.fragment, !id.isEmpty else { return await reader.go(to: chapter) }
            return await self.revealElement(id, figure: false, chapter: chapter, in: reader)
        }?.value
    }

    func openFigure(_ plate: ReachedArtwork.Plate, in edition: Edition, store: LibraryStore,
                    endingFollowSuspension: Bool = false, showImages: (() async -> Void)? = nil) async {
        let reader = navigator
        let revision = follow.browseRevision
        var textOrigin: BrowsePosition?
        if let showImages, let reader {
            // Revealing publisher images can displace the paragraph that was visible in Text Only.
            textOrigin = await captureBrowsePosition(in: reader, figureOriginIn: edition)
            textOrigin?.restoreViewport = nil
            if navigator === reader, follow.browseRevision == revision { await showImages() }
        }
        guard let reader, navigator === reader else { return }
        let stillRequested = follow.browseRevision == revision
        if endingFollowSuspension { restorePageFollow(resume: stillRequested) }
        guard stillRequested else { return }
        guard ReachedArtwork(edition: edition, position: store.artworkPosition(in: edition)).plates.contains(plate),
              let figureHref = plate.figureHref, let href = AnyURL(string: figureHref),
              let index = reader.publication.readingOrder.firstIndexWithHREF(href) else {
            notice = "This illustration is unavailable at your current reading position."
            return
        }
        let chapter = reader.publication.readingOrder[index]
        let wasFollowing = follow.active || restoringFollowAttachment == follow.attachment
        await browse(in: reader, failure: "This illustration could not be opened.") {
            let attachment = self.follow.attachment
            @MainActor func eligible() -> Bool {
                self.navigator === reader && self.follow.attachment == attachment &&
                    (store.artworkPosition(in: edition) ?? -1) >= plate.position
            }
            let origin = if let textOrigin { textOrigin } else { await self.captureBrowsePosition(in: reader, figureOriginIn: edition) }
            guard let previous = origin, eligible() else {
                if self.navigator === reader && self.follow.attachment == attachment && wasFollowing { self.followAudio(markWhenPaused: false) }
                return false
            }
            if await self.revealElement(plate.id, figure: true, chapter: chapter, in: reader, allowed: eligible), eligible() {
                // Keep the page where this illustration visit began, even across further figure jumps.
                if self.figureReturn == nil { self.figureReturn = previous }
                return true
            }
            if self.navigator === reader && self.follow.attachment == attachment {
                let returned = await self.restoreBrowsePosition(previous, in: reader, attachment: attachment)
                guard self.navigator === reader, self.follow.attachment == attachment else { return false }
                if !returned && self.figureReturn == nil { self.figureReturn = previous }
                if wasFollowing { self.followAudio(markWhenPaused: false) }
            }
            return false
        }?.value
    }

    private func revealElement(_ target: String, figure: Bool, chapter: ReadiumShared.Link,
                               in reader: EPUBNavigatorViewController, allowed: @MainActor () -> Bool = { true }) async -> Bool {
        @MainActor func place() async -> Bool {
            guard allowed(), let page = VisiblePassage.settledPage(in: reader.view) else { return false }
            func locate(scroll: Bool) async -> Bool {
                let visible = try? await page.callAsyncJavaScript("""
                    if (window.readium?.link?.href !== href) return false;
                    const element = figure ? document.querySelector('img[data-katari-artwork=' + CSS.escape(target) + ']')
                                           : document.getElementById(target);
                    if (!element || !element.getClientRects().length) return false;
                    if (figure && (!element.complete || element.naturalWidth === 0)) return false;
                    if (scroll) element.scrollIntoView({block: 'start', inline: 'nearest', behavior: 'instant'});
                    if (!figure) return true;
                    const box = element.getBoundingClientRect();
                    return box.width > 0 && box.height > 0 && box.right > 0 && box.left < innerWidth &&
                           box.bottom > 0 && box.top < innerHeight;
                    """, arguments: ["href": chapter.href, "target": target, "figure": figure, "scroll": scroll],
                    in: nil, contentWorld: .page)
                return visible as? Bool == true && VisiblePassage.settledPage(in: reader.view) === page
            }
            guard await locate(scroll: true) else { return false }
            guard figure else { return true }
            // WebKit can report the target onscreen before UIKit settles the new scroll offset.
            try? await Task.sleep(for: .milliseconds(60))
            guard navigator === reader, !Task.isCancelled, allowed(),
                  VisiblePassage.settledPage(in: reader.view) === page else { return false }
            return await locate(scroll: false)
        }
        if await place() { return true }
        guard navigator === reader, allowed(), await reader.go(to: chapter) else { return false }
        for _ in 0..<80 {
            guard navigator === reader, allowed(), !Task.isCancelled else { return false }
            if await place() { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return false
    }

    private func browse(in reader: EPUBNavigatorViewController, failure: String? = nil,
                        move: @escaping @MainActor () async -> Bool) -> Task<Void, Never>? {
        guard navigator === reader, ready, !changingChapter, !savingPlace else { return nil }
        changingChapter = true
        let previous = follow.beginBrowsing()
        return Task {
            defer { if navigator === reader { changingChapter = false } }
            await previous?.value
            guard navigator === reader else { return }
            if !(await move()), let failure, navigator === reader { notice = failure }
        }
    }

    func turnPage(_ direction: UIAccessibilityScrollDirection, in reader: EPUBNavigatorViewController) -> Bool {
        browse(in: reader) {
            let moved: Bool
            switch direction {
            case .left: moved = await reader.goRight(options: .none)
            case .right: moved = await reader.goLeft(options: .none)
            case .next, .down: moved = await reader.goForward(options: .none)
            case .previous, .up: moved = await reader.goBackward(options: .none)
            @unknown default: return false
            }
            guard moved, self.navigator === reader else { return false }
            let place = await reader.firstVisibleElementLocator()
            if self.navigator === reader {
                UIAccessibility.post(notification: .pageScrolled, argument: place?.title)
            }
            return true
        } != nil
    }

    func useVisiblePassage(_ action: ReaderPlaceAction, in edition: Edition, store: LibraryStore,
                           privateLockScreen: Bool = true, onReadSaved: () -> Void = {}) async {
        guard let reader = navigator, ready, !changingChapter, !savingPlace, !follow.jumpingChapter else { return }
        follow.detach()
        savingPlace = true
        defer { if navigator === reader { savingPlace = false } }
        do {
            guard let page = VisiblePassage.settledPage(in: reader.view) else { throw PlaceError.unavailable }
            let place = try await VisiblePassage.sample(in: page)
            guard let index = place.index(in: edition) else { throw PlaceError.unavailable }

            // Deceleration or a layout change can move the page after the button is tapped.
            try await Task.sleep(for: .milliseconds(200))
            guard navigator === reader else { return }
            let anchor = edition.passages[index].anchor
            guard VisiblePassage.settledPage(in: reader.view) === page else { throw PlaceError.unavailable }
            let validation = try SavedPassage.script(for: anchor, visibleIn: place.viewport, highlight: false)
            let visible = try await page.evaluateJavaScript(validation)
            guard navigator === reader else { return }
            guard visible as? Bool == true, VisiblePassage.settledPage(in: reader.view) === page else {
                throw PlaceError.unavailable
            }
            let previous = player?.position ?? store.position(in: edition)
            guard store.setPosition(index, in: edition) else {
                notice = "Your reading position could not be saved."
                return
            }
            figureReturn = nil
            if previous != index { returnPosition = previous }
            // Invalidate the old utterance before handing the verified position to narration.
            player?.pause()
            player?.seek(to: index, restartCurrent: action == .listen)
            if action == .listen {
                startNarration(in: edition, store: store, privateLockScreen: privateLockScreen)
            }
            let mark = try SavedPassage.script(for: anchor, visibleIn: place.viewport)
            _ = try? await page.evaluateJavaScript(mark)
            guard navigator === reader else { return }
            if action == .listen, player?.isPlaying == true { followAudio() }
            if action == .read {
                onReadSaved()
                UIAccessibility.post(notification: .announcement, argument: "Reading position saved.")
            }
        } catch {
            if navigator === reader {
                notice = "Wait until a sentence is visible and the page has stopped moving, then try again."
            }
        }
    }

    func playSavedPassage(in edition: Edition, store: LibraryStore, privateLockScreen: Bool) {
        preparePlayer(in: edition, store: store, privateLockScreen: privateLockScreen)
        player?.play()
        if player?.isPlaying == true { followAudio() }
    }

    func preparePlayer(in edition: Edition, store: LibraryStore, privateLockScreen: Bool) {
        player = playback.prepare(edition, store: store, privateLockScreen: privateLockScreen)
    }

    private func startNarration(in edition: Edition, store: LibraryStore, privateLockScreen: Bool) {
        preparePlayer(in: edition, store: store, privateLockScreen: privateLockScreen)
        // Listen Here and a search result are explicit choices, including preliminary pages.
        player?.play(skipOpening: false)
    }

    private enum Destination { case previous, selection(ReaderPlaceAction, failureMessage: String) }

    func showPlaybackPosition(in edition: Edition, store: LibraryStore) async {
        let target = player?.position ?? store.position(in: edition)
        guard let reader = navigator else { return }
        await browse(in: reader, failure: "The reader couldn’t show the saved sentence.") {
            var changedChapter = false
            return await self.showPassage(target, in: edition, reader: reader, changedChapter: &changedChapter, sourcePage: nil)
        }?.value
    }

    func jumpBack(in edition: Edition, store: LibraryStore) async {
        if let previous = figureReturn, let reader = navigator {
            await browse(in: reader, failure: "The reader couldn’t return to the previous page.") {
                guard await self.restoreBrowsePosition(previous, in: reader, attachment: self.follow.attachment),
                      self.navigator === reader else { return false }
                self.figureReturn = nil
                return true
            }?.value
            return
        }
        guard let target = returnPosition else { return }
        await navigate(to: target, destination: .previous, in: edition, store: store)
    }

    func openBookmark(_ index: Int, action: ReaderPlaceAction, in edition: Edition, store: LibraryStore,
                      privateLockScreen: Bool) async {
        guard store.bookmarks(in: edition).contains(index) else { return }
        await navigate(to: index, destination: .selection(action, failureMessage: "The reader couldn’t show the bookmarked sentence."),
                       in: edition, store: store, privateLockScreen: privateLockScreen)
    }

    func openSearchResult(_ index: Int, action: ReaderPlaceAction, in edition: Edition, store: LibraryStore,
                          privateLockScreen: Bool) async {
        guard edition.passages.indices.contains(index) else { return }
        await navigate(to: index, destination: .selection(action, failureMessage: "The reader couldn’t show the selected sentence."),
                       in: edition, store: store, privateLockScreen: privateLockScreen)
    }

    func listenFromTap(_ tap: VisiblePassage, on page: WKWebView, in reader: EPUBNavigatorViewController,
                       edition: Edition, store: LibraryStore, privateLockScreen: Bool) async {
        guard reader === navigator, !follow.jumpingChapter, VisiblePassage.settledPage(in: reader.view) === page,
              let index = tap.index(in: edition) else { return }
        await navigate(to: index, destination: .selection(.listen, failureMessage: "The tapped sentence could not be located."),
                       in: edition, store: store, privateLockScreen: privateLockScreen, sourcePage: (page, tap.viewport))
    }

    func listenFromSelection(in reader: EPUBNavigatorViewController, edition: Edition, store: LibraryStore,
                             privateLockScreen: Bool = true) async {
        guard reader === navigator, ready, !changingChapter, !savingPlace, !follow.jumpingChapter,
              let page = VisiblePassage.settledPage(in: reader.view) else { return }
        let selected = try? await VisiblePassage.sample(in: page, selectedText: true)
        guard reader === navigator, !changingChapter, !savingPlace, !follow.jumpingChapter,
              VisiblePassage.settledPage(in: reader.view) === page else { return }
        guard let index = selected?.index(in: edition) else {
            notice = "Select text from a narrated sentence and try again."
            return
        }
        let destination = Destination.selection(.listen, failureMessage: "The selected sentence could not be located.")
        let committed = await navigate(to: index, destination: destination, in: edition, store: store,
                                       privateLockScreen: privateLockScreen, sourcePage: (page, nil))
        if committed, reader === navigator { reader.clearSelection() }
    }

    private typealias SourcePage = (webView: WKWebView, viewport: VisiblePassage.Viewport?)

    @discardableResult
    private func navigate(to target: Int, destination: Destination, in edition: Edition, store: LibraryStore,
                          privateLockScreen: Bool = true, sourcePage: SourcePage? = nil) async -> Bool {
        guard let reader = navigator, ready, !changingChapter, !savingPlace else { return false }
        var restoreFollowOnFailure = false
        switch destination {
        case .previous: player?.pause()
        case .selection: restoreFollowOnFailure = follow.active
        }
        savingPlace = true
        let pendingMove = follow.detach()
        let attachment = follow.attachment
        defer {
            if navigator === reader {
                savingPlace = false
                if restoreFollowOnFailure && follow.attachment == attachment { followAudio(markWhenPaused: false) }
            }
        }
        await pendingMove?.value
        guard navigator === reader else { return false }

        // A failed lookup in another chapter should preserve a detached reader’s place.
        var browsedLocation: BrowsePosition?
        if case .selection = destination, !restoreFollowOnFailure {
            browsedLocation = await captureBrowsePosition(in: reader)
        }
        var changedChapter = false
        let restored = await showPassage(target, in: edition, reader: reader, changedChapter: &changedChapter, sourcePage: sourcePage)
        guard navigator === reader else { return false }
        let previous = player?.position ?? store.position(in: edition)
        guard restored, store.setPosition(target, in: edition) else {
            if restored || changedChapter, let browsedLocation, follow.attachment == attachment {
                await restoreBrowsePosition(browsedLocation, in: reader, attachment: attachment)
                guard navigator === reader else { return false }
            }
            if restored {
                notice = "Your reading position could not be saved."
            } else {
                switch destination {
                case .previous: notice = "The reader couldn’t return to the previous sentence. Try Jump back again."
                case .selection(_, let message): notice = message
                }
            }
            return false
        }
        restoreFollowOnFailure = false
        figureReturn = nil
        player?.pause()
        switch destination {
        case .previous:
            player?.seek(to: target)
            returnPosition = nil
            UIAccessibility.post(notification: .announcement, argument: "Returned to your previous sentence.")
        case .selection(let action, _):
            player?.seek(to: target, restartCurrent: action == .listen)
            if target != previous { returnPosition = previous }
            if action == .listen {
                startNarration(in: edition, store: store, privateLockScreen: privateLockScreen)
                if player?.isPlaying == true { followAudio() }
            }
        }
        return true
    }

    private struct BrowsePosition {
        let locator: Locator
        var restoreViewport: String?
        var restoreCharacter: String?
    }

    private func captureBrowsePosition(in reader: EPUBNavigatorViewController, figureOriginIn edition: Edition? = nil) async -> BrowsePosition? {
        // Read directly from WebKit: an unreadable chapter may never send Readium its load notification.
        // Capture only; a snapshot covering the aligned document still forbids passage selection.
        for _ in 0..<20 {
            guard navigator === reader, !Task.isCancelled else { return nil }
            if let page = VisiblePassage.settledPage(in: reader.view, allowCoveredPage: true),
               let saved = await browsePosition(in: page, figureOriginIn: edition) { return saved }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return reader.currentLocation.map { BrowsePosition(locator: $0, restoreViewport: nil) }
    }

    private func browsePosition(in page: WKWebView, figureOriginIn edition: Edition?) async -> BrowsePosition? {
        guard let snapshot = try? await page.evaluateJavaScript("""
                  (() => {
                      const href = window.readium?.link?.href;
                      if (!href || !window.readium.findFirstVisibleLocator) return null;
                      const vertical = /^(vertical|sideways)/.test(getComputedStyle(document.documentElement).writingMode);
                      return { locator: {...window.readium.findFirstVisibleLocator(), href}, vertical,
                               passage: \(edition == nil ? "null" : VisiblePassage.readingStart),
                               viewport: [scrollX, scrollY, vertical ? innerHeight : innerWidth] };
                  })()
                  """) as? [String: Any],
              let rawLocator = snapshot["locator"], let locator = try? Locator(json: JSONValue(rawLocator)),
              let encodedHref = try? JSONEncoder().encode(locator.href.string),
              let vertical = snapshot["vertical"] as? Bool,
              let frame = snapshot["viewport"] as? [Double], frame.count == 3
        else { return nil }

        // Preserve the visible line even when revealing images or rewrapping a long paragraph.
        var character: String?
        if let edition, let place = try? VisiblePassage.decode(snapshot["passage"]),
           let anchor = place.characterAnchor(in: edition) {
            character = try? SavedPassage.script(for: anchor, highlight: false, keepingInBand: true)
        }
        // A toolbar can change the viewport height without rewrapping horizontal text.
        let script = """
            (() => {
                if (window.readium?.link?.href !== \(String(decoding: encodedHref, as: UTF8.self)) ||
                    getComputedStyle(document.documentElement).getPropertyValue('--katari-passage-ready').trim() !== '1') return false;
                const vertical = /^(vertical|sideways)/.test(getComputedStyle(document.documentElement).writingMode);
                if (vertical === \(vertical ? "true" : "false") && (vertical ? innerHeight : innerWidth) === \(frame[2])) {
                    window.scrollTo({left: \(frame[0]), top: \(frame[1]), behavior: 'instant'});
                    return true;
                }
                return \(character ?? "true");
            })()
            """
        return BrowsePosition(locator: locator, restoreViewport: script, restoreCharacter: character)
    }

    @discardableResult
    private func restoreBrowsePosition(_ position: BrowsePosition, in reader: EPUBNavigatorViewController,
                                       attachment: Int) async -> Bool {
        guard await reader.go(to: position.locator) else { return false }
        guard let script = position.restoreViewport ?? position.restoreCharacter else { return true }
        for _ in 0..<100 {
            guard navigator === reader, follow.attachment == attachment, !Task.isCancelled else { return false }
            if let page = VisiblePassage.settledPage(in: reader.view),
               (try? await page.evaluateJavaScript(script)) as? Bool == true { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return false
    }

    private func showPassage(_ target: Int, in edition: Edition, reader: EPUBNavigatorViewController,
                             changedChapter: inout Bool, sourcePage: SourcePage?) async -> Bool {
        guard let chapter = Self.startingChapter(in: reader.publication, edition: edition, position: target)
        else { return false }
        let anchor = edition.passages[target].anchor
        guard let script = try? SavedPassage.script(for: anchor, visibleIn: sourcePage?.viewport) else { return false }
        // A tap or edit-menu action belongs to the document where it originated.
        if let selectedPage = sourcePage?.webView {
            guard VisiblePassage.settledPage(in: reader.view) === selectedPage else { return false }
            let shown = try? await selectedPage.evaluateJavaScript(script)
            return shown as? Bool == true && VisiblePassage.settledPage(in: reader.view) === selectedPage
        }
        // Readium's location callback and the web view can settle at different times.
        for _ in 0..<100 {
            guard navigator === reader, !Task.isCancelled else { return false }
            if let page = VisiblePassage.settledPage(in: reader.view) {
                let href = try? await page.evaluateJavaScript("window.readium?.link?.href") as? String
                guard navigator === reader else { return false }
                if href == anchor.href {
                    let shown = try? await page.evaluateJavaScript(script)
                    if shown as? Bool == true, VisiblePassage.settledPage(in: reader.view) === page { return true }
                } else if href != nil, !changedChapter {
                    changedChapter = await reader.go(to: chapter)
                }
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return false
    }

    private enum PlaceError: Error { case unavailable }

    func suspendPageFollow() {
        guard suspendedPageFollow == nil else { return }
        suspendedPageFollow = follow.active || restoringFollowAttachment == follow.attachment
        restoringFollowAttachment = nil
        follow.detach()
    }

    func restorePageFollow(resume: Bool) {
        let requested = suspendedPageFollow == true
        suspendedPageFollow = nil
        guard requested && resume, let navigator else { return }
        let attachment = follow.attachment
        restoringFollowAttachment = attachment
        Task {
            defer {
                if restoringFollowAttachment == attachment { restoringFollowAttachment = nil }
            }
            // Readium reflows the chapter when its controller returns to the page. Attaching
            // during that transition makes its final scroll look like manual browsing.
            weak var previousPage: WKWebView?
            var previous: [Double]?
            var settledSince = ContinuousClock.now
            let deadline = settledSince + .seconds(2)
            repeat {
                guard self.navigator === navigator, follow.attachment == attachment else { return }
                if let page = VisiblePassage.settledPage(in: navigator.view),
                   let viewport = try? await page.evaluateJavaScript("[scrollX, scrollY, innerWidth, innerHeight]") as? [Double] {
                    if previousPage !== page || previous != viewport {
                        previousPage = page
                        previous = viewport
                        settledSince = .now
                    } else if settledSince.duration(to: .now) >= .milliseconds(450) { break }
                } else {
                    previous = nil
                }
                try? await Task.sleep(for: .milliseconds(60))
            } while ContinuousClock.now < deadline
            guard self.navigator === navigator, follow.attachment == attachment else { return }
            followAudio(markWhenPaused: player?.hasExplicitPausedSeek == true)
        }
    }

    func setAutomaticFollow(_ enabled: Bool) {
        guard enabled != automaticFollowEnabled else { return }
        automaticFollowEnabled = enabled
        if enabled { followAudio() } else {
            if suspendedPageFollow != nil { suspendedPageFollow = false }
            follow.detach()
        }
    }

    func followAudio(markWhenPaused: Bool = true) {
        guard automaticFollowEnabled, let navigator, let player else { return }
        if suspendedPageFollow != nil {
            suspendedPageFollow = true
            return
        }
        follow.update(in: navigator, player: player, reattach: true, markWhenPaused: markWhenPaused)
    }

    func navigator(_ navigator: VisualNavigator, shouldNavigateToLink link: ReadiumShared.Link) -> Bool {
        guard let reader = self.navigator, reader === navigator else { return false }
        _ = browse(in: reader, failure: "This link could not be opened.") { await reader.go(to: link) }
        return false
    }

    func navigator(_ navigator: Navigator, locationDidChange locator: Locator) {
        guard let reader = self.navigator, reader === navigator else { return }
        if currentDocument != locator.href.string { currentDocument = locator.href.string }
        if ready { follow.locationChanged(in: reader); return }
        guard restoration == nil else { return }
        guard let anchor = openingAnchor else { ready = true; return }
        restoration = Task { [weak self] in
            let restored = (try? await SavedPassage.restore(anchor, in: reader)) == true
            guard !Task.isCancelled, let self, self.navigator === reader else { return }
            if let request = self.pendingRestart {
                self.pendingRestart = nil
                if restored { self.commitRestart(in: request.edition, store: request.store) }
                else { self.notice = "The reader couldn’t show the first sentence. Your saved place was kept." }
            } else if !restored {
                self.notice = "The reader couldn’t show the saved sentence. You can still browse this chapter."
            }
            self.ready = true
            self.openingAnchor = nil
            self.restoration = nil
        }
    }

    // Keep the old passage until WebKit has actually located the first sentence.
    private func commitRestart(in edition: Edition, store: LibraryStore) {
        let previous = store.position(in: edition)
        if player?.isPlaying == true { player?.pause() }
        guard player?.seek(to: 0, restartCurrent: true) ?? store.setPosition(0, in: edition) else {
            notice = "Your reading position could not be saved."
            return
        }
        if previous != 0 { returnPosition = previous }
    }

    func navigator(_ navigator: EPUBNavigatorViewController, setupUserScripts controller: WKUserContentController) {
        if let rules { controller.add(rules) }
        pageMedia.install(in: controller)
        _ = ReaderSentenceTap(reader: navigator, controller: controller)
    }

    func navigator(_ navigator: Navigator, presentExternalURL url: URL) {
        notice = "This link leads outside the reading copy."
    }

    func navigator(_ navigator: Navigator, presentError error: NavigatorError) {
        notice = "The reader could not complete this action."
    }

    func navigator(_ navigator: Navigator, didFailToLoadResourceAt href: RelativeURL, withError error: ReadError) {
        notice = "A resource in this reading copy could not be loaded."
    }
}
