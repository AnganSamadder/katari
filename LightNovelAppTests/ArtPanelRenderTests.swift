import ImageIO
import SwiftUI
import Testing
import UniformTypeIdentifiers
@testable import LightNovelApp

@MainActor
struct ArtPanelRenderTests {
    @Observable fileprivate final class PaneSettings {
        var selection: ReaderCompanion?
        var typeSize = DynamicTypeSize.large
    }

    private struct Probe: UIViewRepresentable {
        let created: (UIView) -> Void
        func makeUIView(context: Context) -> UIView {
            let view = UIView()
            created(view)
            return view
        }
        func updateUIView(_ view: UIView, context: Context) {}
    }

    @Test(arguments: [LayoutDirection.leftToRight, .rightToLeft], [false, true])
    func companionsRespectTheDivisionWithoutReplacingTheReader(_ direction: LayoutDirection,
                                                                syntheticTabletop: Bool) async throws {
        let settings = PaneSettings()
        var container: UIView?
        var primary: UIView?
        weak var secondary: UIView?
        let tabletop = CGRect(x: 0, y: 230, width: 400, height: 40)
        let content = GeometryReader { geometry in
            let layout = syntheticTabletop
                ? ReaderCompanionLayout(size: geometry.size, typeSize: settings.typeSize, divisions: [tabletop])
                : ReaderCompanionLayout(geometry: geometry, typeSize: settings.typeSize)
            ReaderCompanionPanes(layout: layout, selection: settings.selection) {
                Probe { primary = $0 }
            } companion: {
                Probe { secondary = $0 }
            }
        }
        .background(Probe { container = $0 })
        .frame(width: syntheticTabletop ? 400 : nil, height: syntheticTabletop ? 620 : nil)
        .environment(\.layoutDirection, direction)
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: content)
        window.isHidden = false
        defer { window.isHidden = true }
        window.layoutIfNeeded()
        let root = try #require(container)
        let original = try #require(primary)
        func framesMatch() -> Bool {
            // Compare actual UIKit frames in one coordinate space with the system's reserved regions.
            func fromLeading(_ rect: CGRect) -> CGRect {
                guard direction == .rightToLeft else { return rect }
                return CGRect(x: root.bounds.width - rect.maxX, y: rect.minY, width: rect.width, height: rect.height)
            }
            let rects = syntheticTabletop ? [tabletop] : root.reservedRegions(kind: .division).map { fromLeading($0.frame) }
            let layout = ReaderCompanionLayout(size: root.bounds.size, typeSize: settings.typeSize, divisions: rects)
            let inline = layout.placement.showsInline(settings.selection)
            let stacked = inline && layout.placement == .tabletop
            let insets = inline ? EdgeInsets() : layout.singlePaneInsets
            let observed = fromLeading(original.convert(original.bounds, to: root))
            let width = root.bounds.width - insets.leading - insets.trailing
            let height = root.bounds.height - insets.top - insets.bottom
            let expected = CGRect(x: insets.leading, y: insets.top,
                                  width: inline && !stacked ? layout.firstPaneExtent ?? width / 2 : width,
                                  height: stacked ? layout.firstPaneExtent ?? height / 2 : height)
            guard primary === original, abs(observed.minX - expected.minX) < 1,
                  abs(observed.minY - expected.minY) < 1, abs(observed.width - expected.width) < 1,
                  abs(observed.height - expected.height) < 1 else { return false }
            guard inline else { return secondary?.window == nil }
            guard let secondary, secondary.window === window else { return false }
            let panel = fromLeading(secondary.convert(secondary.bounds, to: root))
            if stacked {
                return abs(panel.minY - observed.maxY - layout.divisionExtent) < 1 &&
                    abs(panel.maxY - root.bounds.maxY) < 1 && abs(panel.width - root.bounds.width) < 1
            }
            return abs(panel.maxX - root.bounds.maxX) < 1 && abs(panel.minX - observed.maxX - layout.divisionExtent) <= 1
        }
        func verify() async throws {
            let deadline = ContinuousClock.now + .seconds(2)
            while !framesMatch() && ContinuousClock.now < deadline {
                window.layoutIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(framesMatch())
        }
        try await verify()
        settings.selection = .illustrations
        try await verify()
        settings.selection = .audio
        try await verify()
        settings.typeSize = .accessibility5
        try await verify()
        settings.selection = nil
        try await verify()
    }

    @Test func rewindWithdrawsInspectedPixels() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let files = EditionFiles(directory: directory)
        try FileManager.default.createDirectory(at: files.resources, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        var book = Edition(id: "en", title: "", author: "", language: "en", chapters: [], passages: [], artwork: [])
        for (index, color) in [CGColor(red: 0, green: 1, blue: 0, alpha: 1),
                               CGColor(red: 1, green: 0, blue: 1, alpha: 1)].enumerated() {
            let path = "\(index).png"
            let context = try #require(CGContext(data: nil, width: 80, height: 80, bitsPerComponent: 8,
                                                  bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            context.setFillColor(color)
            context.fill(CGRect(x: 0, y: 0, width: 80, height: 80))
            let output = try #require(CGImageDestinationCreateWithURL(files.resources.appending(path: path) as CFURL,
                                                                       UTType.png.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(output, try #require(context.makeImage()), nil)
            try #require(CGImageDestinationFinalize(output))
            let anchor = BookAnchor(editionID: "en", href: "chapter", spineIndex: 0, selector: "#p\(index)",
                                    offset: 0, length: 1, quote: "a")
            book.passages.append(Passage(anchor: anchor, spokenText: "a"))
            book.artwork.append(ArtOccurrence(id: path, editionID: "en", reachedAt: index, resourcePath: path,
                                              alt: "Plate \(index)", narrative: true))
        }
        book.renditionVersion = EPUBImporter.renditionVersion
        let preparedBook = book
        let store = try LibraryStore(root: directory.appending(path: "shelf")) { _, stage in
            let staged = EditionFiles(directory: stage)
            try FileManager.default.copyItem(at: files.resources, to: staged.resources)
            try Data().write(to: staged.original)
            try Data().write(to: staged.rendition)
            return preparedBook
        }
        let imported = try await store.importBook(directory.appending(path: "art.epub")).edition
        try #require(store.setPosition(1, in: imported))
        let state = ArtPanelState()
        state.inspect(try #require(ReachedArtwork(edition: imported, position: 1).plates.last))
        state.zoom = 2

        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let host = UIHostingController(rootView: Color.clear.sheet(isPresented: .constant(true)) {
            IllustrationsView(edition: imported, store: store, state: state, canGoToFigure: true) { _ in }
        })
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true }
        func capture() throws -> CGImage {
            window.layoutIfNeeded()
            return try #require(UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
                window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
            }.cgImage)
        }

        // Sample actual image pixels; a stale view can survive even when its
        // selected occurrence has already been removed from the route model.
        func waitForPlate(magenta: Bool) async throws -> Bool {
            let deadline = ContinuousClock.now + .seconds(3)
            let context = try #require(CGContext(data: nil, width: 32, height: 32, bitsPerComponent: 8,
                                                  bytesPerRow: 128, space: CGColorSpaceCreateDeviceRGB(),
                                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue |
                                                  CGBitmapInfo.byteOrder32Big.rawValue))
            let samples = try #require(context.data?.assumingMemoryBound(to: UInt8.self))
            repeat {
                try await Task.sleep(for: .milliseconds(30))
                context.draw(try capture(), in: CGRect(x: 0, y: 0, width: 32, height: 32))
                var greenPixels = 0
                var magentaPixels = 0
                for i in stride(from: 0, to: 4096, by: 4) {
                    let (r, g, b) = (samples[i], samples[i + 1], samples[i + 2])
                    if r < 70 && g > 200 && b < 70 { greenPixels += 1 }
                    if r > 200 && g < 70 && b > 200 { magentaPixels += 1 }
                }
                if magenta ? magentaPixels > 10 && greenPixels == 0 : greenPixels > 10 && magentaPixels == 0 {
                    return true
                }
            } while ContinuousClock.now < deadline
            return false
        }

        try #require(await waitForPlate(magenta: true))
        try #require(store.setPosition(0, in: imported))
        #expect(try await waitForPlate(magenta: false))
        #expect(state.route == .latest)
    }
}
