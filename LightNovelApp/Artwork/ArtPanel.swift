import SwiftUI

@MainActor @Observable final class ArtPanelState {
    var route = ArtRoute.latest
    var returnTo = ArtRoute.latest
    var inspectedListRow: String?
    var center = UnitPoint.center
    var zoom: CGFloat = 1 {
        didSet {
            if zoom == 1 { center = .center }
        }
    }

    func inspect(_ plate: ReachedArtwork.Plate) {
        if route == .list { inspectedListRow = plate.id }
        returnTo = route
        zoom = 1
        route = .inspect(editionID: plate.editionID, id: plate.id)
    }

    func back() {
        if case .inspect = route {
            route = returnTo
        } else {
            route = .latest
            inspectedListRow = nil
        }
        zoom = 1
    }
}

enum ReaderCompanion: Identifiable {
    case illustrations, audio
    var id: Self { self }
}

enum ReaderLayoutPreference: String, CaseIterable, Identifiable {
    case automatic, single, companion, stacked
    var id: Self { self }

    var label: String {
        switch self {
        case .automatic: "Automatic"
        case .single: "Single pane"
        case .companion: "Side by side"
        case .stacked: "Stacked"
        }
    }
}

struct ReaderCompanionLayout {
    enum Placement {
        case single, beside, stacked

        func showsInline(_ companion: ReaderCompanion?, textOnly: Bool = false) -> Bool {
            guard let companion else { return false }
            switch self {
            case .single: return false
            case .beside: return !textOnly || companion == .audio
            case .stacked: return companion == .audio
            }
        }
    }

    let placement: Placement
    private(set) var singlePaneInsets = EdgeInsets()
    private(set) var firstPaneExtent: CGFloat?
    private(set) var divisionExtent: CGFloat = 0

    init(size: CGSize, typeSize: DynamicTypeSize, divisions: [CGRect], preference: ReaderLayoutPreference = .automatic) {
        let minWidth: CGFloat = typeSize >= .xxLarge ? 360 : 300
        let minHeight: CGFloat = typeSize >= .xxLarge ? 270 : 210
        let allowsSplit = preference != .single && !typeSize.isAccessibilitySize
        let bounds = CGRect(origin: .zero, size: size)
        for frame in divisions {
            let division = frame.intersection(bounds)
            guard !division.isNull else { continue }
            if division.height >= size.height * 0.8 && division.width < size.width / 2 {
                let leading = division.minX
                let trailing = size.width - division.maxX
                if leading >= trailing { singlePaneInsets.trailing = size.width - leading }
                else { singlePaneInsets.leading = division.maxX }

                placement = allowsSplit && min(leading, trailing) >= minWidth &&
                    size.height >= minHeight ? .beside : .single
                firstPaneExtent = leading
                divisionExtent = division.width
                return
            }
            if division.width >= size.width * 0.8 && division.height < size.height / 2 {
                let top = division.minY
                let bottom = size.height - division.maxY
                if top >= bottom { singlePaneInsets.bottom = size.height - top }
                else { singlePaneInsets.top = division.maxY }
                placement = allowsSplit && min(top, bottom) >= minHeight &&
                    size.width >= minWidth ? .stacked : .single
                firstPaneExtent = top
                divisionExtent = division.height
                return
            }
        }
        let sideFits = allowsSplit && size.width >= 2 * minWidth + 1 && size.height >= 320
        let stackFits = allowsSplit && size.height >= 2 * minHeight + 1 && size.width >= minWidth
        switch preference {
        case .automatic: placement = sideFits && size.width > size.height ? .beside : .single
        case .single: placement = .single
        case .companion: placement = sideFits ? .beside : .single
        case .stacked: placement = stackFits ? .stacked : .single
        }
    }

    init(geometry: GeometryProxy, typeSize: DynamicTypeSize, preference: ReaderLayoutPreference = .automatic) {
        // SwiftUI returns active frames in leading-relative coordinates, including their margins.
        let divisions = geometry.reservedRegions(kind: .division).map(\.frame)
        self.init(size: geometry.size, typeSize: typeSize, divisions: divisions, preference: preference)
    }
}

struct ReaderCompanionSelection {
    var requested: ReaderCompanion?
    private var hiddenDefaults = Set<ReaderCompanionLayout.Placement>()

    mutating func restoreDefaults() {
        hiddenDefaults.removeAll()
    }

    func selected(in placement: ReaderCompanionLayout.Placement,
                  preference: ReaderLayoutPreference = .automatic, textOnly: Bool = false) -> ReaderCompanion? {
        if let requested { return requested }
        guard !hiddenDefaults.contains(placement) else { return nil }
        switch placement {
        case .stacked: return .audio
        case .beside:
            if textOnly { return .audio }
            return preference == .companion || preference == .stacked ? .illustrations : nil
        case .single: return nil
        }
    }

    func inline(in live: ReaderCompanionLayout.Placement, settled: ReaderCompanionLayout.Placement,
                preference: ReaderLayoutPreference = .automatic, textOnly: Bool = false) -> ReaderCompanion? {
        let previous = selected(in: settled, preference: preference, textOnly: textOnly)
        guard settled.showsInline(previous, textOnly: textOnly) else { return nil }
        let selection = selected(in: live, preference: preference, textOnly: textOnly)
        return live.showsInline(selection, textOnly: textOnly) ? selection : nil
    }

    mutating func close(in placement: ReaderCompanionLayout.Placement,
                        preference: ReaderLayoutPreference = .automatic, textOnly: Bool = false) {
        if inline(in: placement, settled: placement, preference: preference, textOnly: textOnly) != nil {
            hiddenDefaults.insert(placement)
        }
        requested = nil
    }
}

struct ReaderCompanionPanes<Reader: View, Companion: View>: View {
    let layout: ReaderCompanionLayout
    let selection: ReaderCompanion?
    @ViewBuilder let reader: Reader
    @ViewBuilder let companion: Companion

    var body: some View {
        let inline = layout.placement.showsInline(selection)
        let stacked = layout.placement == .stacked
        let panes = stacked ? AnyLayout(VStackLayout(spacing: 0)) : AnyLayout(HStackLayout(spacing: 0))
        let extent = inline ? layout.firstPaneExtent : nil
        panes {
            reader.frame(maxWidth: .infinity, maxHeight: .infinity)
                .frame(width: stacked ? nil : extent, height: stacked ? extent : nil)
            if inline {
                if layout.firstPaneExtent != nil {
                    Color.clear.frame(width: stacked ? nil : layout.divisionExtent,
                                      height: stacked ? layout.divisionExtent : nil)
                } else { Divider() }
                companion.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(inline ? EdgeInsets() : layout.singlePaneInsets)
    }
}

struct IllustrationsView: View {
    let edition: Edition
    let store: LibraryStore
    let state: ArtPanelState
    let canGoToFigure: Bool
    enum Presentation {
        case primary, sheet, companion(close: () -> Void)
    }
    var presentation: Presentation = .sheet
    let goToFigure: (ReachedArtwork.Plate) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        switch presentation {
        case .primary:
            content
        case let .companion(closeCompanion):
            VStack(spacing: 0) {
                HStack {
                    Text("Illustrations").font(.headline).accessibilityAddTraits(.isHeader)
                    Spacer()
                    Button("Close illustrations", systemImage: "xmark", action: closeCompanion)
                        .labelStyle(.iconOnly)
                        .frame(minWidth: 44, minHeight: 44)
                }
                .padding(.horizontal)
                content.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        case .sheet:
            NavigationStack {
                content
                    .navigationTitle("Illustrations")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                    }
            }
        }
    }

    @ViewBuilder private var content: some View {
        if ReachedArtwork.hasVerifiedIndex(edition) {
            let files = store.files(for: edition)
            ArtPanel(edition: edition, files: files, position: store.artworkPosition(in: edition),
                     state: state, canGoToFigure: canGoToFigure, goToFigure: goToFigure)
                .id(files.directory)
        } else {
            ContentUnavailableView("Illustrations unavailable", systemImage: "photo",
                                   description: Text("Reopen this book to update its illustration index."))
        }
    }
}

struct ArtPanel: View {
    let edition: Edition
    let files: EditionFiles
    let position: Int?
    let state: ArtPanelState
    let canGoToFigure: Bool
    let goToFigure: (ReachedArtwork.Plate) -> Void

    var body: some View {
        let reached = ReachedArtwork(edition: edition, position: position)
        // Resolve the ID again on *this* render. A seek must withdraw pixels,
        // alternate text and actions before any onChange or decode can run.
        let inspected = state.route.inspected(in: reached)
        Group {
            if let inspected {
                inspection(inspected)
            } else if reached.plates.isEmpty {
                ContentUnavailableView("No reached illustrations", systemImage: "photo",
                                       description: Text("Illustrations appear here as you reach them in the story."))
            } else if state.route == .list {
                list(reached.plates)
            } else if let latest = reached.plates.last {
                latestPlate(latest)
            }
        }
        .transaction { $0.animation = nil }
        .onChange(of: inspected?.id, initial: true) {
            if case .inspect = state.route, inspected == nil { state.back() }
        }
    }

    private func latestPlate(_ plate: ReachedArtwork.Plate) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text("Current illustration").font(.headline).accessibilityAddTraits(.isHeader)
                PlateImage(plate: plate, files: files, detail: false, zoom: .constant(1), center: .constant(.center))
                    .frame(minHeight: 150, idealHeight: 240, maxHeight: 300)
                    .id(plate)
                caption(plate)
                Button("Inspect", systemImage: "arrow.up.left.and.arrow.down.right") { state.inspect(plate) }
                    .buttonStyle(.borderedProminent)
                Button("Reached illustrations", systemImage: "rectangle.stack") { state.route = .list }
                    .frame(minHeight: 44)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding()
        }
    }

    private func list(_ plates: [ReachedArtwork.Plate]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Button("Back", systemImage: "chevron.backward") { state.back() }
                .frame(minHeight: 44)
                .padding(.horizontal)
            Text("Reached illustrations").font(.headline).accessibilityAddTraits(.isHeader)
                .padding(.horizontal)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(plates.enumerated(), id: \.element.id) { index, plate in
                            Button {
                                state.inspect(plate)
                            } label: {
                                HStack {
                                    Text("Illustration \(index + 1)")
                                        .font(.subheadline.weight(.medium))
                                    if !plate.alt.isEmpty {
                                        Text(verbatim: plate.alt).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Image(systemName: "chevron.forward").accessibilityHidden(true)
                                }
                                .frame(minHeight: 44)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .overlay(alignment: .bottom) { Divider() }
                            .id(plate.id)
                        }
                    }
                    .padding(.horizontal)
                }
                .accessibilityIdentifier("illustrations.list")
                .onAppear {
                    if let row = state.inspectedListRow { proxy.scrollTo(row, anchor: .center) }
                }
            }
        }
    }

    private func inspection(_ plate: ReachedArtwork.Plate) -> some View {
        @Bindable var state = state
        return VStack(spacing: 0) {
            HStack {
                Button("Back", systemImage: "chevron.backward") { state.back() }
                Spacer()
                if plate.figureHref != nil {
                    Button("Go to figure") { goToFigure(plate) }
                        .disabled(!canGoToFigure)
                }
            }
            .frame(minHeight: 44)
            .padding(.horizontal)

            PlateImage(plate: plate, files: files, detail: true, zoom: $state.zoom, center: $state.center)
                .id(plate)
        }
    }

    @ViewBuilder
    private func caption(_ plate: ReachedArtwork.Plate) -> some View {
        if !plate.alt.isEmpty {
            Text(verbatim: plate.alt).font(.callout).foregroundStyle(.secondary)
        }
    }
}
