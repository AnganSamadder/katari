import ReadiumShared
import UIKit
import WebKit
import XCTest
@testable import KatariEPUBNavigator

@MainActor
final class RendererLifetimeTests: XCTestCase {
    private func reader() -> EPUBNavigatorViewModel {
        let publication = Publication(manifest: Manifest(metadata: Metadata(title: "Reader test")))
        return EPUBNavigatorViewModel(publication: publication, readingOrder: [], config: .init())
    }

    func testSpareReplacesOneDistantSpreadAndKeepsImmediateNeighbors() {
        XCTAssertEqual(PaginationView.rangeWithRendererSpare(0...8, current: 2), 0...7)
        XCTAssertEqual(PaginationView.rangeWithRendererSpare(7...9, current: 9), 8...9)
        XCTAssertEqual(PaginationView.rangeWithRendererSpare(3...5, current: 4), 3...5)
        XCTAssertEqual(PaginationView.rangeWithRendererSpare(0...0, current: 0), 0...0)
    }

    func testPreloadingLeavesTheSpareForTheSelectedChapter() async throws {
        let chapters = ["one.xhtml", "two.xhtml"].map { Link(href: $0, mediaType: .xhtml) }
        let publication = Publication(manifest: Manifest(readingOrder: chapters))
        let model = EPUBNavigatorViewModel(publication: publication, readingOrder: chapters, config: .init())
        let navigator = EPUBNavigatorViewController(
            viewModel: model, initialLocation: nil, readingOrder: chapters,
            positionsByReadingOrder: { .success([]) }
        )
        navigator.loadViewIfNeeded()
        let deadline = Date().addingTimeInterval(5)
        while !navigator.view.subviews.contains(where: { $0 is PaginationView }), Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let pages = try XCTUnwrap(navigator.view.subviews.compactMap { $0 as? PaginationView }.first)
        XCTAssertEqual(pages.currentIndex, 0)
        guard pages.pageCount == 2 else {
            return XCTFail("Expected one spread per chapter")
        }

        model.discardRenderer()
        let spare = WebView(editingActions: model.editingActions)
        model.retainRenderer(spare, from: model.rendererGeneration)
        let preload = try XCTUnwrap(navigator.paginationView(pages, pageViewAtIndex: 1) as? EPUBSpreadView)
        let selected = try XCTUnwrap(navigator.paginationView(pages, pageViewAtIndex: 0) as? EPUBSpreadView)
        XCTAssertFalse(preload.webView === spare)
        XCTAssertTrue(selected.webView === spare)
        XCTAssertNil(model.takeRenderer())
    }

    func testOnlyOneDetachedRendererReturnsToItsOwnPublication() {
        let first = reader()
        let second = reader()
        let page = WebView(editingActions: first.editingActions)
        let otherPage = WebView(editingActions: first.editingActions)
        let visibleSpread = UIView()
        visibleSpread.addSubview(page)
        first.retainRenderer(page, from: first.rendererGeneration)
        XCTAssertNil(first.takeRenderer())

        page.removeFromSuperview()
        first.retainRenderer(page, from: first.rendererGeneration)
        first.retainRenderer(otherPage, from: first.rendererGeneration)
        XCTAssertNil(second.takeRenderer())
        XCTAssertTrue(first.takeRenderer() === page)
        XCTAssertNil(first.takeRenderer())
    }

    func testMemoryWarningAndLeavingTheForegroundReleaseTheSpare() {
        let model = reader()
        let navigator = EPUBNavigatorViewController(
            viewModel: model,
            initialLocation: nil,
            readingOrder: [],
            positionsByReadingOrder: { .success([]) }
        )
        let page = WebView(editingActions: model.editingActions)
        let firstGeneration = model.rendererGeneration
        model.retainRenderer(page, from: firstGeneration)
        navigator.didReceiveMemoryWarning()
        XCTAssertNil(model.takeRenderer())
        model.retainRenderer(page, from: firstGeneration)
        XCTAssertNil(model.takeRenderer())

        let nextGeneration = model.rendererGeneration
        model.retainRenderer(page, from: nextGeneration)
        NotificationCenter.default.post(name: UIApplication.willResignActiveNotification, object: nil)
        XCTAssertNil(model.takeRenderer())
        model.retainRenderer(page, from: nextGeneration)
        XCTAssertNil(model.takeRenderer())
        withExtendedLifetime(navigator) {}
    }

    func testRetiredRendererReleasesCustomWorldHandlersAfterLeavingTheSpare() async throws {
        final class Handler: NSObject, WKScriptMessageHandler {
            func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {}
        }

        let model = reader()
        let configuration = WKWebViewConfiguration()
        let controller = configuration.userContentController
        weak var handler: Handler?
        weak var renderer: WebView?
        autoreleasepool {
            let page = WebView(editingActions: model.editingActions, configuration: configuration)
            let receiver = Handler()
            controller.add(receiver, contentWorld: .world(name: "ReaderTest"), name: "sentence")
            handler = receiver
            renderer = page
            model.retainRenderer(page, from: model.rendererGeneration)
        }
        XCTAssertNotNil(renderer)
        XCTAssertNotNil(handler)

        model.discardRenderer()
        let deadline = Date().addingTimeInterval(3)
        while (renderer != nil || handler != nil) && Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertNil(renderer)
        XCTAssertNil(handler)
        withExtendedLifetime(controller) {}
    }

    func testDiscardReleasesTheSpareAndRejectsLateReturns() {
        let model = reader()
        let generation = model.rendererGeneration
        let inFlight = WebView(editingActions: model.editingActions)
        weak var spare: WebView?
        autoreleasepool {
            let page = WebView(editingActions: model.editingActions)
            spare = page
            model.retainRenderer(page, from: generation)
        }
        XCTAssertNotNil(spare)
        model.discardRenderer()
        XCTAssertNil(model.takeRenderer())
        model.retainRenderer(inFlight, from: generation)
        XCTAssertNil(model.takeRenderer())
        model.retainRenderer(inFlight, from: model.rendererGeneration)
        XCTAssertTrue(model.takeRenderer() === inFlight)
    }
}
