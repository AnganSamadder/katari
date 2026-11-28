import XCTest

final class ShelfImportTests: XCTestCase {
    @MainActor func testDemoImportDetailsAndRelaunch() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--qa-reset-library"]
        app.launch()
        let demo = app.buttons["shelf.demo"]
        XCTAssertTrue(demo.waitForExistence(timeout: 15))
        demo.tap()
        let results = app.navigationBars["Import Results"]
        XCTAssertTrue(results.waitForExistence(timeout: 15))
        XCTAssertTrue(app.staticTexts["LanternFerry.epub"].exists)
        XCTAssertTrue(app.staticTexts["Added to your Shelf."].exists)
        results.buttons["Done"].tap()

        let book = app.buttons["shelf.book-details"]
        XCTAssertTrue(book.waitForExistence(timeout: 8))
        XCTAssertTrue(book.label.contains("The Lantern Ferry"))
        book.tap()
        let details = app.navigationBars["The Lantern Ferry"]
        XCTAssertTrue(details.waitForExistence(timeout: 8))
        XCTAssertEqual(app.textFields["Author"].value as? String, "Aki Mori")
        details.buttons["Done"].tap()

        app.terminate()
        app.launchArguments = ["--qa-library"]
        app.launch()
        XCTAssertTrue(book.waitForExistence(timeout: 15))
        XCTAssertEqual(app.buttons.matching(identifier: "shelf.book-details").count, 1)
        XCTAssertTrue(book.label.contains("The Lantern Ferry"))
        app.buttons["shelf.import"].tap()
        let cancel = app.buttons["Cancel"].firstMatch
        XCTAssertTrue(cancel.waitForExistence(timeout: 15))
        cancel.tap()
        XCTAssertTrue(cancel.waitForNonExistence(timeout: 8))
        XCTAssertTrue(book.isHittable)
    }
}
