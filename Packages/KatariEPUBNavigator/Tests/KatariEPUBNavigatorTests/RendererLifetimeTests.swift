import ReadiumShared
import UIKit
import XCTest
@testable import KatariEPUBNavigator

@MainActor
final class RendererLifetimeTests: XCTestCase {
    private func reader() -> EPUBNavigatorViewModel {
        let publication = Publication(manifest: Manifest(metadata: Metadata(title: "Reader test")))
        return EPUBNavigatorViewModel(publication: publication, readingOrder: [], config: .init())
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
