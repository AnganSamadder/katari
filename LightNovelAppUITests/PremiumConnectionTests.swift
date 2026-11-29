#if READER_QA
import XCTest

final class PremiumConnectionSettingsTests: XCTestCase {
    @MainActor private func openConnection(_ app: XCUIApplication) {
        let settings = app.buttons["shelf.settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 15))
        settings.tap()
        app.buttons["Premium voice"].tap()
        XCTAssertTrue(app.navigationBars["Premium voice"].waitForExistence(timeout: 10))
    }

    @MainActor func testQAConnectionRejectsThenConnectsAndConfirmsDisconnect() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--qa-library", "--premium-qa"]
        app.launch()
        openConnection(app)
        let field = app.secureTextFields["ElevenLabs API key"]
        let connect = app.buttons["Validate and connect"]
        XCTAssertFalse(connect.isEnabled)
        field.tap()
        field.typeText("rejected")
        connect.tap()
        XCTAssertTrue(app.staticTexts["The provider rejected the key. Check the key and its permissions."].waitForExistence(timeout: 10))
        XCTAssertFalse(connect.isEnabled)
        field.tap()
        field.typeText("fixture")
        connect.tap()
        XCTAssertTrue(app.staticTexts["Key connected"].waitForExistence(timeout: 10))
        app.navigationBars["Premium voice"].buttons.element(boundBy: 0).tap()
        app.buttons["Premium voice"].tap()
        let disconnect = app.buttons["Disconnect"]
        disconnect.tap()
        let alert = app.alerts["Disconnect ElevenLabs?"]
        alert.buttons["Cancel"].tap()
        XCTAssertTrue(app.staticTexts["Key connected"].exists)
        disconnect.tap()
        alert.buttons["Disconnect"].tap()
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        XCTAssertFalse(connect.isEnabled)
    }

    @MainActor func testQABuildWithoutFixtureOffersNoConnection() {
        let app = XCUIApplication()
        app.launchArguments = ["--qa-library"]
        app.launch()
        openConnection(app)
        XCTAssertTrue(app.staticTexts["Premium voice connection is unavailable in this build."].exists)
        XCTAssertFalse(app.secureTextFields["ElevenLabs API key"].exists)
    }
}
#endif
