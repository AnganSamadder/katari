import ReadiumZIPFoundation
import XCTest

final class EPUBReaderTests: XCTestCase {
    @MainActor func testReadAndBrowseWithoutMovingNarration() {
        checkReader(demo: "shelf.demo", opening: "A folded ticket lay beneath the lantern.",
                    chapter: "The morning ticket", passage: "In the morning, Mira unfolded the ticket.")
    }

    @MainActor func testReadJapaneseEdition() {
        checkReader(demo: "shelf.demo.japanese", opening: "折り畳んだ切符があった",
                    chapter: "朝の切符", passage: "翌朝、ミラは切符の裏を見た")
    }

    @MainActor func testReadHereAfterLongSwipeResumesAtVisibleMarker() async throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--qa-reset-library"]
        app.launch()
        XCTAssertTrue(app.buttons["shelf.demo"].waitForExistence(timeout: 15))
        app.terminate()
        let demo = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "LanternFerry", withExtension: "epub"))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".epub")
        defer { try? FileManager.default.removeItem(at: url) }
        try FileManager.default.copyItem(at: demo, to: url)
        let archive = try await Archive(url: url, accessMode: .update)
        let path = "OEBPS/Text/ch1.xhtml"
        let entries = try await archive.entries()
        try await archive.remove(XCTUnwrap(entries.first { $0.path == path }))
        let lines = (1...90).map { "<p>Marker \($0) stands on the bank where the passengers wait for the returning ferry.</p>" }
        let html = Data(("<html><body>" + lines.joined() + "</body></html>").utf8)
        try await archive.addEntry(with: path, type: .file, uncompressedSize: Int64(html.count)) { start, length in
            html.subdata(in: Int(start)..<(Int(start) + length))
        }
        app.launchArguments = ["--qa-library"]
        app.open(url)
        let receipt = app.alerts["Import EPUB"].buttons["OK"]
        XCTAssertTrue(receipt.waitForExistence(timeout: 15))
        receipt.tap()
        app.buttons["shelf.read"].tap()
        let action = app.buttons["reader.readHere"]
        XCTAssertTrue(action.wait(for: \.isEnabled, toEqual: true, timeout: 15))
        let page = app.webViews.firstMatch
        page.swipeUp()
        page.swipeUp()
        let snapshot = try page.snapshot()
        let viewport = snapshot.frame.intersection(app.frame)
        func visibleMarkers(_ node: XCUIElementSnapshot) -> [String] {
            let visible = node.elementType == .staticText && node.label.hasPrefix("Marker ") &&
                viewport.intersects(node.frame) && !node.frame.isEmpty
            return (visible ? [node.label] : []) + node.children.flatMap(visibleMarkers)
        }
        let visible = visibleMarkers(snapshot)
        XCTAssertFalse(visible.isEmpty)
        XCTAssertFalse(visible.contains { $0.hasPrefix("Marker 1 ") })
        action.tap()
        XCTAssertTrue(action.wait(for: \.isEnabled, toEqual: true, timeout: 10))
        XCTAssertFalse(app.alerts["Reader"].exists)
        app.buttons["Done"].tap()
        app.terminate()
        app.launch()
        app.buttons["shelf.listen"].tap()
        let spoken = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Marker ")).firstMatch
        XCTAssertTrue(spoken.waitForExistence(timeout: 10))
        XCTAssertTrue(visible.contains(spoken.label), "Playback opened on \(spoken.label); visible before saving: \(visible)")
    }

    @MainActor private func checkReader(demo: String, opening: String, chapter: String, passage: String) {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--qa-reset-library"]
        app.launch()
        let demo = app.buttons[demo]
        XCTAssertTrue(demo.waitForExistence(timeout: 15))
        demo.tap()
        let done = app.navigationBars["Import Results"].buttons["Done"]
        XCTAssertTrue(done.waitForExistence(timeout: 15))
        done.tap()
        let read = app.buttons["shelf.read"]
        read.tap()
        func passageElement(_ text: String) -> XCUIElement {
            app.webViews.descendants(matching: .staticText).matching(
                NSPredicate(format: "label CONTAINS %@", text)).firstMatch
        }
        XCTAssertTrue(passageElement(opening).wait(for: \.isHittable, toEqual: true, timeout: 20))
        app.buttons["reader.chapters"].tap()
        app.buttons[chapter].tap()
        XCTAssertTrue(passageElement(passage).wait(for: \.isHittable, toEqual: true, timeout: 20))
        app.buttons["Done"].tap()
        read.tap()
        XCTAssertTrue(passageElement(opening).wait(for: \.isHittable, toEqual: true, timeout: 20))
    }
}
