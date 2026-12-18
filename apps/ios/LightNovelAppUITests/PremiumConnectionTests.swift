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

    @MainActor func testDownloadsAreAvailableWithoutConnecting() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--qa-library"]
        app.launchEnvironment["KATARI_QA_NARRATION_RUN"] = UUID().uuidString
        app.launch()
        openConnection(app)
        app.buttons["Premium downloads"].tap()
        XCTAssertTrue(app.staticTexts["No saved premium clips"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["Delete all saved clips"].exists)
    }

    @MainActor func testManageDownloadedNarrationFromStorageWithoutConnecting() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--qa-library"]
        app.launchEnvironment["KATARI_QA_NARRATION_RUN"] = UUID().uuidString
        app.launch()
        let settings = app.buttons["shelf.settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 15))
        settings.tap()
        app.buttons["On-device storage"].tap()
        let manage = app.buttons["Manage downloaded narration"]
        XCTAssertTrue(manage.wait(for: \.isHittable, toEqual: true, timeout: 5))
        manage.tap()
        XCTAssertTrue(app.staticTexts["No saved premium clips"].waitForExistence(timeout: 10))
        let downloads = app.navigationBars["Premium downloads"]
        XCTAssertTrue(downloads.exists)
        downloads.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(app.navigationBars["On-device storage"].waitForExistence(timeout: 10))
        XCTAssertTrue(manage.isHittable)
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

    @MainActor func testVoiceAndModelPersistWhileDisconnectClearsPermission() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--qa-reset-library", "--premium-qa"]
        app.launch()
        openConnection(app)

        let consent = app.switches["premium.consent"]
        let model = app.buttons["premium.model"]
        let voice = app.textFields["Provider voice ID"]
        XCTAssertFalse(consent.isEnabled)
        model.tap()
        app.buttons["Multilingual v2"].tap()
        voice.tap()
        voice.typeText("FixtureVoice")
        let back = app.navigationBars["Premium voice"].buttons.element(boundBy: 0)
        back.tap()
        app.buttons["Premium voice"].tap()
        XCTAssertEqual(voice.value as? String, "FixtureVoice")

        let key = app.secureTextFields["ElevenLabs API key"]
        key.tap()
        key.typeText("fixture")
        app.buttons["Validate and connect"].tap()
        XCTAssertTrue(app.staticTexts["Key connected"].waitForExistence(timeout: 10))
        if !consent.isHittable { app.swipeUp() }
        XCTAssertEqual(consent.value as? String, "0")
        XCTAssertTrue(consent.isEnabled)
        let thumb = consent.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5))
        thumb.tap()
        XCTAssertEqual(consent.value as? String, "1")
        thumb.tap()
        XCTAssertEqual(consent.value as? String, "0")
        thumb.tap()
        XCTAssertEqual(consent.value as? String, "1")
        let disconnect = app.buttons["Disconnect"]
        if !disconnect.isHittable { app.swipeDown() }
        disconnect.tap()
        let alert = app.alerts["Disconnect ElevenLabs?"]
        alert.buttons["Cancel"].tap()
        XCTAssertEqual(consent.value as? String, "1")
        disconnect.tap()
        alert.buttons["Disconnect"].tap()
        XCTAssertTrue(key.waitForExistence(timeout: 10))
        XCTAssertFalse(consent.isEnabled)
        XCTAssertEqual(consent.value as? String, "0")

        app.terminate()
        app.launchArguments = ["--qa-library", "--premium-qa"]
        app.launch()
        openConnection(app)
        XCTAssertEqual(voice.value as? String, "FixtureVoice")
        XCTAssertTrue(model.label.contains("Multilingual v2") || (model.value as? String) == "Multilingual v2")
        XCTAssertFalse(consent.isEnabled)
        XCTAssertEqual(consent.value as? String, "0")
    }

    @MainActor func testQABuildWithoutFixtureOffersNoConnection() {
        let app = XCUIApplication()
        app.launchArguments = ["--qa-library"]
        app.launch()
        openConnection(app)
        XCTAssertTrue(app.staticTexts["Premium voice connection is unavailable in this build."].exists)
        XCTAssertFalse(app.secureTextFields["ElevenLabs API key"].exists)
        XCTAssertFalse(app.textFields["Provider voice ID"].exists)
        XCTAssertFalse(app.switches["premium.consent"].exists)
    }
}
#endif
