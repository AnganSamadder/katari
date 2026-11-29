#if READER_QA
import XCTest

final class PremiumChapterQuoteScreenTests: XCTestCase {
    @MainActor func testReviewDemoChapterFromReaderAndListen() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--qa-reset-library", "--premium-qa"]
        // A historical attempt for the first chapter of the bundled English demo with FixtureVoice.
        let request = "3f1df95abd73cfdc70f10a381d26fc72a32c3c20a1679e4db46cc0f5b9e5ca31"
        app.launchEnvironment["KATARI_QA_BUDGET_JSON"] = #"{"consent":true,"retain":false,"spent":5360,"attempts":["\#(request)"]}"#
        app.launch()
        let demo = app.buttons["shelf.demo"]
        XCTAssertTrue(demo.waitForExistence(timeout: 15))
        demo.tap()
        let imported = app.navigationBars["Import Results"].buttons["Done"]
        XCTAssertTrue(imported.waitForExistence(timeout: 15))
        imported.tap()
        let readerOptions = app.buttons["reader.chapters"]
        func openReaderQuote() {
            app.buttons["shelf.read"].tap()
            XCTAssertTrue(readerOptions.wait(for: \.isEnabled, toEqual: true, timeout: 15))
            readerOptions.tap()
            app.buttons["Premium voice"].tap()
        }
        let quote = app.navigationBars["Premium voice"]
        openReaderQuote()
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "connect a key")).firstMatch.waitForExistence(timeout: 10))
        quote.buttons["Done"].tap()
        app.buttons["Done"].tap()
        configureVoice(in: app)
        openReaderQuote()
        let selector = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "voice FixtureVoice")).firstMatch
        XCTAssertTrue(selector.waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["The last crossing"].exists)
        let priorRequest = app.staticTexts["premium.recordedAttempt"]
        XCTAssertTrue(priorRequest.exists)
        let details = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Request details")).firstMatch
        details.tap()
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Request 1")).firstMatch.exists)
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "per 1,000 characters")).firstMatch.exists)
        let budget = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Remaining local budget: USD")).firstMatch
        if !budget.isHittable { app.swipeUp() }
        XCTAssertTrue(budget.exists)
        quote.buttons["Done"].tap()
        app.buttons["Done"].tap()

        app.buttons["shelf.listen"].tap()
        let menu = app.buttons["Playback options"]
        XCTAssertTrue(menu.waitForExistence(timeout: 10))
        menu.tap()
        app.buttons["Premium voice"].tap()
        XCTAssertTrue(selector.waitForExistence(timeout: 10))
        XCTAssertTrue(priorRequest.exists)
        quote.buttons["Done"].tap()
        XCTAssertTrue(menu.waitForExistence(timeout: 10))
    }
    @MainActor private func configureVoice(in app: XCUIApplication) {
        app.buttons["shelf.settings"].tap()
        app.buttons["Premium voice"].tap()
        let key = app.secureTextFields["ElevenLabs API key"]
        key.tap()
        key.typeText("fixture")
        app.buttons["Validate and connect"].tap()
        XCTAssertTrue(app.staticTexts["Key connected"].waitForExistence(timeout: 10))
        let consent = app.switches["premium.consent"]
        if !consent.isHittable { app.swipeUp() }
        consent.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        XCTAssertEqual(consent.value as? String, "1")
        let voice = app.textFields["Provider voice ID"]
        if !voice.isHittable { app.swipeDown() }
        voice.tap()
        voice.typeText("FixtureVoice")
        app.navigationBars["Premium voice"].buttons.element(boundBy: 0).tap()
        app.navigationBars["Settings"].buttons["Done"].tap()
    }

    @MainActor func testApproveChapterFromReader() { approveChapter(fromReader: true) }
    @MainActor func testApproveChapterFromShelfListen() { approveChapter(fromReader: false) }

    @MainActor private func approveChapter(fromReader: Bool) {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--qa-reset-library", "--premium-qa"]
        app.launchEnvironment["KATARI_QA_NARRATION_RUN"] = UUID().uuidString
        app.launch()
        let demo = app.buttons["shelf.demo"]
        XCTAssertTrue(demo.waitForExistence(timeout: 15))
        demo.tap()
        let imported = app.navigationBars["Import Results"].buttons["Done"]
        XCTAssertTrue(imported.waitForExistence(timeout: 15))
        imported.tap()
        configureVoice(in: app)
        app.buttons[fromReader ? "shelf.read" : "shelf.listen"].tap()
        let menu = app.buttons[fromReader ? "reader.chapters" : "Playback options"]
        let toggle = app.buttons[fromReader ? "reader.toggle" : "player.toggle"]
        XCTAssertTrue(menu.waitForExistence(timeout: 20))
        XCTAssertTrue(menu.wait(for: \.isEnabled, toEqual: true, timeout: 20))
        if !fromReader && toggle.label == "Pause" { toggle.tap() }
        menu.tap()
        app.buttons["Premium voice"].tap()
        let approve = app.buttons["premium.approve"]
        let estimate = app.collectionViews["premium.chapterEstimate"]
        XCTAssertTrue(app.staticTexts["The last crossing"].waitForExistence(timeout: 15))
        // A short sheet creates lower list rows only as the user scrolls them into view.
        for _ in 0..<3 where !approve.exists || !approve.isHittable {
            estimate.swipeUp()
        }
        XCTAssertTrue(approve.isHittable)
        approve.tap()
        XCTAssertTrue(toggle.wait(for: \.label, toEqual: "Pause", timeout: 15))
        if !fromReader { XCTAssertTrue(app.staticTexts["player.premium"].exists) }
        toggle.tap()
        XCTAssertNotEqual(toggle.label, "Pause")
        app.buttons["Done"].tap()
        if fromReader {
            app.buttons["shelf.settings"].tap()
            app.buttons["Premium voice"].tap()
            let consent = app.switches["premium.consent"]
            if !consent.isHittable { app.swipeUp() }
            consent.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
            XCTAssertEqual(consent.value as? String, "0")
            app.navigationBars["Premium voice"].buttons.element(boundBy: 0).tap()
            app.navigationBars["Settings"].buttons["Done"].tap()
        }
        app.buttons[fromReader ? "shelf.read" : "shelf.listen"].tap()
        XCTAssertTrue(menu.wait(for: \.isEnabled, toEqual: true, timeout: 20))
        if !fromReader && toggle.label == "Pause" { toggle.tap() }
        menu.tap()
        app.buttons["Premium voice"].tap()
        let replay = app.buttons["premium.replay"]
        XCTAssertTrue(replay.waitForExistence(timeout: 15))
        XCTAssertFalse(approve.exists)
        let preview = app.buttons["premium.preview"]
        preview.tap()
        XCTAssertTrue(preview.wait(for: \.label, toEqual: "Stop preview", timeout: 5))
        if !fromReader { preview.tap() }
        XCTAssertTrue(preview.wait(for: \.label, toEqual: "Preview cached sample", timeout: 15))
        XCTAssertTrue(app.navigationBars["Premium voice"].exists)
        replay.tap()
        XCTAssertTrue(toggle.wait(for: \.label, toEqual: "Pause", timeout: 15))
        if !fromReader { XCTAssertTrue(app.staticTexts["player.premium"].exists) }
    }

}
#endif
