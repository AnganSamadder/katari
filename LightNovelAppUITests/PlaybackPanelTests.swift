import XCTest

final class PlaybackPanelTests: XCTestCase {
    @MainActor func testListenPauseAndMoveBetweenPassages() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--qa-reset-library"]
        app.launch()
        let demo = app.buttons["shelf.demo"]
        XCTAssertTrue(demo.waitForExistence(timeout: 15))
        demo.tap()
        let results = app.navigationBars["Import Results"]
        XCTAssertTrue(results.waitForExistence(timeout: 15))
        results.buttons["Done"].tap()

        let listen = app.buttons["shelf.listen"]
        XCTAssertTrue(listen.waitForExistence(timeout: 10))
        listen.tap()
        let toggle = app.buttons["player.toggle"]
        XCTAssertTrue(toggle.wait(for: \.label, toEqual: "Pause", timeout: 10))
        let laterPassage = app.staticTexts.matching(NSPredicate(format: "label MATCHES %@", "Passage ([2-9]|[0-9]{2,}) of [0-9]+"))
            .firstMatch
        XCTAssertTrue(laterPassage.waitForExistence(timeout: 20))
        toggle.tap()
        XCTAssertTrue(toggle.wait(for: \.label, toEqual: "Play", timeout: 8))
        let next = app.buttons["Next passage"]
        let previous = app.buttons["Previous passage"]
        for _ in 0..<8 {
            if !previous.isEnabled { break }
            previous.tap()
        }
        let first = app.staticTexts["A folded ticket lay beneath the lantern."]
        XCTAssertTrue(first.exists)
        next.tap()
        XCTAssertTrue(app.staticTexts["From the far bank came the sound of a bell."].exists)
        XCTAssertEqual(toggle.label, "Play")
        app.buttons["Done"].tap()
        XCTAssertTrue(listen.waitForExistence(timeout: 8))

        app.terminate()
        app.launchArguments = ["--qa-library"]
        app.launch()
        XCTAssertTrue(listen.waitForExistence(timeout: 10))
        listen.tap()
        XCTAssertTrue(app.staticTexts["From the far bank came the sound of a bell."].waitForExistence(timeout: 5))
        XCTAssertEqual(toggle.label, "Pause")
        app.buttons["Done"].tap()
        XCTAssertTrue(listen.waitForExistence(timeout: 8))
    }
}
