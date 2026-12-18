import SwiftUI

/// Use the Shelf's context ink for small type on both paper and the details form.
struct ShelfContextInk: ShapeStyle {
    func resolve(in environment: EnvironmentValues) -> Color {
        let palette = ReaderTheme.system.colors(darkSystem: environment.colorScheme == .dark,
                                                increasedContrast: environment.colorSchemeContrast == .increased)
        return Color(readerHex: palette.context)
    }
}

struct ShelfVolumeRow: View {
    let volume: ShelfVolume
    let store: LibraryStore
    let wide: Bool
    let heading: String?
    let details: (Edition) -> Void
    let read: (Edition) -> Void
    let listen: (Edition) -> Void
    @State private var selectedID: String?
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if let book = volume.books.first(where: { $0.id == selectedID }) ?? volume.books.first {
            let position = store.shelfResumePosition(in: book.edition)
            VStack(alignment: .leading, spacing: 12) {
                let expanded = wide && !typeSize.isAccessibilitySize
                let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 14))
                    : AnyLayout(HStackLayout(alignment: .center, spacing: expanded ? 28 : 18))
                layout {
                    Button { details(book.edition) } label: {
                        ShelfCover(book: book, store: store, width: expanded ? 154 : 98).id(book.id)
                    }
                    .accessibilityHidden(true)
                    .buttonStyle(.plain)
                    VStack(alignment: .leading, spacing: 4) {
                        title(book)
                        languages(book)
                        if expanded { readingActions(book, position: position) }
                    }
                }
                if !expanded { readingActions(book, position: position) }
            }
            .onChange(of: store.shelfQuery) { selectedID = nil }
            .onChange(of: store.collectionID) { selectedID = nil }
        }
    }

    private func title(_ book: ShelfBook) -> some View {
        let presentation = book.shelfTitle(under: heading)
        return Button { details(book.edition) } label: {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 5) {
                    if !presentation.caption.isEmpty {
                        Text(presentation.caption.uppercased())
                            .font(.caption.weight(.semibold)).tracking(0.9)
                            .foregroundStyle(Color("ControlAccent"))
                    }
                    Text(presentation.title)
                        .font(wide ? .title.bold() : .title3.bold())
                        .tracking(-0.35).multilineTextAlignment(.leading)
                    if !book.author.isEmpty && book.author != heading {
                        Text(book.author).font(.subheadline).foregroundStyle(ShelfContextInk())
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .multilineTextAlignment(.leading)
        .buttonStyle(.plain)
        .accessibilityIdentifier("shelf.book-details")
        .accessibilityLabel(presentation.accessibility)
        .accessibilityHint("Book details")
    }

    @ViewBuilder
    private func languages(_ current: ShelfBook) -> some View {
        let others = volume.books.filter { !["en", "ja"].contains($0.language) }
        if others.isEmpty && volume.books.count <= 2 && Set(volume.books.map(\.language)).count == volume.books.count {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 20) { translationButtons(current) }
                VStack(alignment: .leading, spacing: 0) { translationButtons(current) }
            }
        } else if volume.books.count > 1 {
            Menu {
                ForEach(volume.books) { choice in
                    Button {
                        selectedID = choice.id
                    } label: {
                        if current.id == choice.id { Label(choice.languageName, systemImage: "checkmark") }
                        else { Text(choice.languageName) }
                        Text(choice.title)
                    }
                }
            } label: {
                Label(current.languageName, systemImage: "globe").font(.subheadline.weight(.medium))
                    .frame(minHeight: 44)
            }
            .accessibilityIdentifier("shelf.languages")
        } else {
            Text(current.languageName).font(.subheadline).foregroundStyle(ShelfContextInk())
        }
    }

    @ViewBuilder
    private func translationButtons(_ current: ShelfBook) -> some View {
        languageButton("en", title: "English", current: current)
        languageButton("ja", title: "日本語", current: current)
    }

    private func languageButton(_ code: String, title: String, current: ShelfBook) -> some View {
        let choice = volume.books.first { $0.language == code }
        let selected = current.language == code
        return Button {
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) { selectedID = choice?.id }
        } label: {
            Text(title)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(selected ? Color("ControlAccent") : Color.primary)
                .fixedSize(horizontal: true, vertical: false)
                .padding(.vertical, 5)
                .overlay(alignment: .bottom) {
                    if selected {
                        Rectangle().fill(Color("ControlAccent")).frame(height: 2)
                    }
                }
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(choice == nil)
        .accessibilityIdentifier("shelf.language." + code)
        .accessibilityLabel(code == "ja" ? "Japanese" : "English")
        .accessibilityValue(choice == nil ? "Not imported" : "")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    @ViewBuilder
    private func readingActions(_ book: ShelfBook, position: Int?) -> some View {
        let edition = book.edition
        if let position {
            SavedPassagePreview(edition: edition, position: position, placement: .shelf)
                .padding(.vertical, 3)
        }
        ShelfBookActions(resuming: position != nil, canListen: !edition.passages.isEmpty, placement: .shelf,
                         read: { read(edition) }, listen: { listen(edition) })
    }
}

struct SavedPassagePreview: View {
    let edition: Edition
    let position: Int
    let placement: ShelfBookActions.Placement

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let chapter = edition.chapterTitle(at: position) {
                Text(verbatim: chapter).font(.subheadline.weight(.semibold))
                    .accessibilityIdentifier(placement.rawValue + ".savedChapter")
            }
            Text(verbatim: edition.passages[position].anchor.quote)
                .font(.system(.body, design: .serif)).lineLimit(2)
                .foregroundStyle(ShelfContextInk())
                .accessibilityIdentifier(placement.rawValue + ".savedPassage")
        }
    }
}
