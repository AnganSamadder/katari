import ImageIO
import SwiftUI
import Testing
import UniformTypeIdentifiers
@testable import LightNovelApp

@MainActor
struct ArtPanelRenderTests {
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
