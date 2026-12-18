import CoreGraphics
import Foundation
import ImageIO
import SwiftUI
import Testing
import UniformTypeIdentifiers
@testable import LightNovelApp

struct ArtworkTests {
    private func occurrence(_ id: String, _ position: Int?, edition: String = "book",
                            narrative: Bool = true, path: String = "art/shared.png") -> ArtOccurrence {
        ArtOccurrence(id: id, editionID: edition, reachedAt: position, resourcePath: path,
                      alt: "Caption \(id)", narrative: narrative)
    }

    private func edition(_ occurrences: [ArtOccurrence]) -> Edition {
        let passages = (0..<4).map { index in
            Passage(anchor: BookAnchor(editionID: "book", href: "ch.xhtml", spineIndex: 0,
                                       selector: "#p\(index)", offset: 0, length: 4, quote: "Text"),
                    spokenText: "Text")
        }
        return Edition(id: "book", title: "Demo", author: "", language: "en", chapters: [],
                       passages: passages, artwork: occurrences, renditionVersion: EPUBImporter.renditionVersion)
    }

    @MainActor @Test func allRoutesUseOnlyReachedNarrativeOccurrences() throws {
        let book = edition([occurrence("second use", 2), occurrence("first use", 1),
                            occurrence("unknown", nil), occurrence("cover", 0, narrative: false),
                            occurrence("other edition", 0, edition: "ja"), occurrence("negative", -1),
                            occurrence("invalid index", 99)])
        for position: Int? in [nil, -1, 0, 4, 99] {
            #expect(ReachedArtwork(edition: book, position: position).plates.isEmpty)
        }
        var damaged = book
        damaged.passages[2].anchor.editionID = "another book"
        #expect(ReachedArtwork(edition: damaged, position: 2).plates.isEmpty)
        #expect(ReachedArtwork(edition: damaged, position: 3).plates.map(\.id) == ["first use"])
        let reached = ReachedArtwork(edition: book, position: 2)
        #expect(reached.plates.map(\.id) == ["first use", "second use"])
        let second = try #require(reached.plates.last)
        let state = ArtPanelState()
        state.route = .list
        state.inspect(second)
        #expect(state.route.inspected(in: reached)?.position == 2)
        let rewound = ReachedArtwork(edition: book, position: 1)
        #expect(rewound.plates.map(\.alt) == ["Caption first use"])
        #expect(state.route.inspected(in: rewound) == nil)
        #expect(ArtRoute.inspect(editionID: "ja", id: second.id).inspected(in: reached) == nil)
        state.zoom = 3
        state.center = .bottomTrailing
        state.back()
        #expect(state.route == .list)
        #expect(state.zoom == 1)
        #expect(state.center == .center)
        state.back()
        #expect(state.route == .latest)
    }

    @Test func companionNeedsRoomForBothPanesAtTheCurrentTextSize() {
        func fits(_ width: CGFloat, _ height: CGFloat, _ typeSize: DynamicTypeSize = .large) -> Bool {
            ReaderCompanionLayout(size: CGSize(width: width, height: height), typeSize: typeSize, divisions: []).placement.showsInline(.illustrations)
        }
        #expect(fits(601, 320))
        #expect(!fits(600, 320))
        #expect(!fits(720, 319))
        #expect(!fits(650, 800))
        #expect(!fits(720, 350, .xxLarge))
        #expect(fits(721, 350, .xxLarge))
        #expect(!fits(960, 480, .accessibility1))
    }

    @Test func dividedWindowsUseTheAvailableRegions() {
        let size = CGSize(width: 800, height: 540)
        func layout(_ frame: CGRect, type: DynamicTypeSize = .large) -> ReaderCompanionLayout {
            ReaderCompanionLayout(size: size, typeSize: type, divisions: [frame])
        }
        let book = CGRect(x: 330, y: -10, width: 14, height: 560)
        let twoPanes = layout(book)
        #expect(twoPanes.placement.showsInline(.illustrations))
        #expect(twoPanes.firstPaneExtent == 330)
        #expect(twoPanes.divisionExtent == 14)
        #expect(twoPanes.singlePaneInsets.leading == 344)
        #expect(!layout(book, type: .xxLarge).placement.showsInline(.illustrations))
        let centered = layout(CGRect(x: 400, y: 0, width: 0, height: 540))
        #expect(centered.placement.showsInline(.illustrations))
        #expect(centered.singlePaneInsets.trailing == 400)
        #expect(!layout(book, type: .accessibility5).placement.showsInline(.illustrations))
        let narrow = layout(book.offsetBy(dx: 200, dy: 0))
        #expect(!narrow.placement.showsInline(.illustrations))
        #expect(narrow.singlePaneInsets.trailing == 270)
        let horizontal = layout(CGRect(x: 0, y: 200, width: 800, height: 12))
        #expect(!horizontal.placement.showsInline(.illustrations))
        #expect(horizontal.singlePaneInsets.top == 212)
        #expect(layout(book.offsetBy(dx: -900, dy: 0)).singlePaneInsets == EdgeInsets())
    }

    @Test func tabletopNeedsTwoReadablePanesAndKeepsIllustrationsInTheSheet() {
        func layout(top: CGFloat = 210, bottom: CGFloat = 210, width: CGFloat = 300,
                    gap: CGFloat = 40, type: DynamicTypeSize = .large) -> ReaderCompanionLayout {
            let frame = CGRect(x: -10, y: top, width: width + 20, height: gap)
            return ReaderCompanionLayout(size: CGSize(width: width, height: top + gap + bottom),
                                         typeSize: type, divisions: [frame])
        }
        let tabletop = layout(top: 230, bottom: 290)
        #expect(tabletop.placement.showsInline(.audio))
        #expect(!tabletop.placement.showsInline(.illustrations))
        #expect(!tabletop.placement.showsInline(nil))
        #expect(tabletop.firstPaneExtent == 230)
        #expect(tabletop.divisionExtent == 40)
        #expect(tabletop.singlePaneInsets.top == 270)
        #expect(layout(gap: 0).placement == .stacked)
        #expect(layout(top: 209).placement == .single)
        #expect(layout(bottom: 209).placement == .single)
        #expect(layout(width: 299).placement == .single)
        #expect(layout(top: 270, bottom: 270, width: 360, type: .xxLarge).placement == .stacked)
        #expect(layout(top: 269, bottom: 270, width: 360, type: .xxLarge).placement == .single)
        #expect(layout(top: 360, bottom: 360, width: 500, type: .accessibility1).placement == .single)
    }

    @Test func onlyExplicitCompanionsTravelOutOfTabletop() {
        var panel = ReaderCompanionSelection()
        #expect(panel.selected(in: .stacked) == .audio)
        #expect(panel.selected(in: .beside) == nil)
        #expect(panel.selected(in: .single) == nil)
        panel.requested = .illustrations
        #expect(panel.selected(in: .stacked) == .illustrations)
        panel.close(in: .stacked)
        #expect(panel.selected(in: .stacked) == .audio)
        panel.close(in: .stacked)
        #expect(panel.selected(in: .stacked) == nil)
        panel.requested = .audio
        #expect(panel.selected(in: .stacked) == .audio)
        #expect(panel.selected(in: .beside) == .audio)
        #expect(panel.selected(in: .single) == .audio)
    }

    @Test func closingDuringResizeUsesTheVisiblePane() {
        var panel = ReaderCompanionSelection()
        #expect(panel.inline(in: .beside, settled: .stacked) == nil)
        panel.requested = .audio
        #expect(panel.inline(in: .stacked, settled: .beside) == .audio)
        panel.close(in: .stacked)
        #expect(panel.inline(in: .stacked, settled: .stacked) == nil)
        var leaving = ReaderCompanionSelection()
        leaving.requested = .audio
        #expect(leaving.inline(in: .beside, settled: .stacked) == .audio)
        leaving.close(in: .beside)
        #expect(leaving.selected(in: .stacked) == .audio)
    }

    @Test func textOnlyProvidesAudioInlineAndKeepsRequestedIllustrationsInASheet() {
        var panel = ReaderCompanionSelection()
        #expect(panel.inline(in: .beside, settled: .beside, textOnly: true) == .audio)
        panel.requested = .illustrations
        #expect(panel.inline(in: .beside, settled: .beside, textOnly: true) == nil)
        panel.close(in: .beside, textOnly: true)
        #expect(panel.inline(in: .beside, settled: .beside, textOnly: true) == .audio)
    }

    @Test func manualLayoutsRequireRoomAndRespectTheSystemDivision() {
        func layout(_ size: CGSize, _ preference: ReaderLayoutPreference, fold: CGRect? = nil,
                    type: DynamicTypeSize = .large) -> ReaderCompanionLayout {
            ReaderCompanionLayout(size: size, typeSize: type, divisions: fold.map { [$0] } ?? [], preference: preference)
        }
        let tall = CGSize(width: 650, height: 800)
        #expect(layout(tall, .automatic).placement == .single)
        #expect(layout(tall, .companion).placement == .beside)
        #expect(layout(tall, .companion, type: .xxLarge).placement == .single)
        #expect(layout(CGSize(width: 600, height: 800), .companion).placement == .single)
        #expect(layout(CGSize(width: 300, height: 421), .stacked).placement == .stacked)
        #expect(layout(CGSize(width: 300, height: 420), .stacked).placement == .single)
        #expect(layout(tall, .stacked, type: .accessibility1).placement == .single)
        let horizontal = CGRect(x: 0, y: 320, width: 650, height: 40)
        #expect(layout(tall, .companion, fold: horizontal).placement == .stacked)
        let single = layout(tall, .single, fold: horizontal)
        #expect(single.placement == .single)
        #expect(single.singlePaneInsets.top == 360)
        let vertical = CGRect(x: 300, y: 0, width: 40, height: 800)
        #expect(layout(tall, .stacked, fold: vertical).placement == .beside)
        #expect(layout(tall, .single, fold: vertical).singlePaneInsets.leading == 340)
    }

    @Test func manualSideBySideOpensIllustrationsUntilTheReaderClosesThem() {
        var panel = ReaderCompanionSelection()
        #expect(panel.selected(in: .beside, preference: .automatic) == nil)
        #expect(panel.selected(in: .beside, preference: .companion) == .illustrations)
        panel.requested = .audio
        #expect(panel.selected(in: .beside, preference: .companion) == .audio)
        panel.close(in: .beside, preference: .companion)
        #expect(panel.selected(in: .beside, preference: .companion) == nil)
        panel.restoreDefaults()
        #expect(panel.selected(in: .beside, preference: .companion) == .illustrations)
    }

    @Test func pannedIllustrationRestoresItsImageCoordinatesInTheNewViewport() {
        let wide = PlateViewport(canvas: CGSize(width: 400, height: 200), extent: CGSize(width: 800, height: 400))
        let folded = PlateViewport(canvas: CGSize(width: 200, height: 300), extent: CGSize(width: 600, height: 300))
        let center = wide.center(at: CGPoint(x: 300, y: 0), preserving: .center)
        #expect(center == UnitPoint(x: 0.625, y: 0.25))
        #expect(folded.offset(for: center) == CGPoint(x: 275, y: 0))
        let afterPan = folded.center(at: CGPoint(x: 125, y: 0), preserving: center)
        #expect(wide.offset(for: afterPan) == CGPoint(x: 100, y: 0))
    }

    @Test func loaderDownsamplesLocalRasterAndKeepsSizeSpecificCache() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let files = EditionFiles(directory: directory)
        try FileManager.default.createDirectory(at: files.resources.appending(path: "art"),
                                                withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let context = try #require(CGContext(data: nil, width: 800, height: 400, bitsPerComponent: 8,
                                              bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let input = try #require(context.makeImage())
        let file = files.resources.appending(path: "art/shared.png")
        let output = try #require(CGImageDestinationCreateWithURL(file as CFURL, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(output, input, nil)
        try #require(CGImageDestinationFinalize(output))
        let plate = try #require(ReachedArtwork(edition: edition([occurrence("first", 0)]), position: 0).plates.first)
        let loader = ArtImageLoader()
        let small = try await loader.image(for: plate, files: files, maxPixelSize: 100)
        #expect(small.width == 100)
        #expect(small.height == 50)
        let cached = try await loader.image(for: plate, files: files, maxPixelSize: 100)
        #expect(small === cached)
        let detail = try await loader.image(for: plate, files: files, maxPixelSize: 600)
        #expect(detail.width == 600)

        // A valid raster outside Resources would decode successfully if an
        // importer ever left a symlink here and the loader followed it.
        let outside = directory.appending(path: "outside.png")
        try FileManager.default.copyItem(at: file, to: outside)
        try FileManager.default.createSymbolicLink(at: files.resources.appending(path: "linked.png"),
                                                  withDestinationURL: outside)
        let linked = try #require(ReachedArtwork(edition: edition([occurrence("link", 0, path: "linked.png")]),
                                                 position: 0).plates.first)
        await #expect(throws: ArtImageLoader.Failure.self) {
            try await loader.image(for: linked, files: files, maxPixelSize: 100)
        }
    }

    @Test func loaderRejectsUnreadableOrEscapingResources() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let files = EditionFiles(directory: directory)
        try FileManager.default.createDirectory(at: files.resources, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data("not a picture".utf8).write(to: files.resources.appending(path: "broken.png"))
        let link = files.resources.appending(path: "link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: directory)
        let loader = ArtImageLoader()
        for path in ["../outside.png", "link/original.epub", "/tmp/plate.png", "https://invalid.test/a",
                     "", "broken.png", "missing.png"] {
            let plate = try #require(ReachedArtwork(edition: edition([occurrence("first", 0, path: path)]),
                                                    position: 0).plates.first)
            await #expect(throws: (any Error).self) {
                try await loader.image(for: plate, files: files, maxPixelSize: 128)
            }
        }
    }
}
