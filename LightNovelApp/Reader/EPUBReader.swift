import ReadiumNavigator
import ReadiumShared
import SwiftUI
import WebKit

@MainActor
struct EPUBReader: View {
    let edition: Edition
    let store: LibraryStore

    @State private var book = ReaderBook()
    @State private var attempt = 0
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Group {
                if let navigator = book.navigator {
                    ReaderPage(navigator: navigator)
                        .allowsHitTesting(book.ready)
                        .overlay {
                            if !book.ready {
                                VStack {
                                    ProgressView("Opening book…")
                                    Button("Try Again", action: retry)
                                }
                                .padding()
                                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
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
            .navigationTitle(store.title(for: edition))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                ToolbarItem(placement: .primaryAction) {
                    Menu("Chapters", systemImage: "list.bullet") {
                        ForEach(edition.chapters) { chapter in
                            Button(chapter.title) { Task { await book.go(to: chapter) } }
                        }
                    }
                    .disabled(!book.ready || book.changingChapter)
                    .accessibilityIdentifier("reader.chapters")
                }
            }
            .alert("Reader", isPresented: Binding(
                get: { book.notice != nil }, set: { if !$0 { book.notice = nil } }
            )) { Button("OK") {} } message: { Text(book.notice ?? "") }
        }
        .task(id: attempt) {
            guard book.navigator == nil else { return }
            let opened = await book.open(edition: edition, files: store.files(for: edition),
                                         position: store.position(in: edition))
            if opened { store.markOpened(edition) }
        }
        .onDisappear { book.close() }
    }

    private func retry() {
        book.close()
        attempt += 1
    }
}

private struct ReaderPage: UIViewControllerRepresentable {
    let navigator: EPUBNavigatorViewController
    func makeUIViewController(context: Context) -> EPUBNavigatorViewController { navigator }
    func updateUIViewController(_ controller: EPUBNavigatorViewController, context: Context) {}
}

@MainActor @Observable
final class ReaderBook: EPUBNavigatorDelegate {
    private(set) var navigator: EPUBNavigatorViewController?
    private(set) var openFailed = false
    private(set) var ready = false
    private(set) var changingChapter = false
    var notice: String?
    private var rules: WKContentRuleList?
    private var openingAnchor: BookAnchor?
    private var restoration: Task<Void, Never>?

    func close() {
        restoration?.cancel()
        restoration = nil
        openingAnchor = nil
        navigator?.delegate = nil
        navigator = nil
        ready = false
        openFailed = false
        notice = nil
    }

    func open(edition: Edition, files: EditionFiles, position: Int) async -> Bool {
        openFailed = false
        do {
            let publication = try await EPUBImporter.openRendition(files.rendition, chapters: edition.chapters)
            try Task.checkCancellation()
            let start = Self.startingChapter(in: publication, edition: edition, position: position)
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
            let configuration = EPUBNavigatorViewController.Configuration(
                preferences: EPUBPreferences(columnCount: .one, scroll: true, spread: .never),
                contentInset: [.compact: (8, 8), .regular: (8, 8)],
                decorationTemplates: templates,
                readiumCSSRSProperties: CSSRSProperties(pageGutter: CSSPxLength(20))
            )
            let reader = try EPUBNavigatorViewController(publication: publication, initialLocation: start, config: configuration)
            rules = restrictions
            if start != nil { openingAnchor = edition.passages[position].anchor }
            reader.delegate = self
            navigator = reader
            return true
        } catch {
            if !Task.isCancelled { openFailed = true }
            return false
        }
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
        guard let navigator, ready, !changingChapter else { return }
        changingChapter = true
        defer { changingChapter = false }
        if let href = AnyURL(string: chapter.href),
           let index = navigator.publication.readingOrder.firstIndexWithHREF(href),
           await navigator.go(to: navigator.publication.readingOrder[index]) { return }
        notice = "This chapter could not be opened."
    }

    func navigator(_ navigator: Navigator, locationDidChange locator: Locator) {
        guard !ready, restoration == nil, let reader = self.navigator, reader === navigator else { return }
        guard let anchor = openingAnchor else { ready = true; return }
        restoration = Task { [weak self] in
            let restored = (try? await SavedPassage.restore(anchor, in: reader)) == true
            guard !Task.isCancelled, let self, self.navigator === reader else { return }
            self.ready = true
            self.openingAnchor = nil
            self.restoration = nil
            if !restored { self.notice = "The reader couldn’t show the saved sentence. You can still browse this chapter." }
        }
    }

    func navigator(_ navigator: EPUBNavigatorViewController, setupUserScripts controller: WKUserContentController) {
        if let rules { controller.add(rules) }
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
