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
