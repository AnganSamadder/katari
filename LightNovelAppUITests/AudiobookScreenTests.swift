#if READER_QA
import XCTest

@MainActor final class AudiobookScreenTests: XCTestCase {
    private func open(_ catalog: Bool = false, personalFirst: Bool = false) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--qa-reset-library", "--audiobook-qa"]
        if personalFirst { app.launchArguments += ["--premium-qa", "--qa-private-backups"] }
        if catalog { app.launchArguments += ["--qa-audiobook-catalog", "--qa-audiobook-expire-on-vote"] }
        app.launch()
        let demo = app.buttons["shelf.demo"]
        XCTAssertTrue(demo.waitForExistence(timeout: 15))
        demo.tap()
        let done = app.navigationBars["Import Results"].buttons["Done"]
        XCTAssertTrue(done.waitForExistence(timeout: 15))
        done.tap()
        let listen = app.buttons["shelf.listen"]
        XCTAssertTrue(listen.waitForExistence(timeout: 10))
        listen.tap()
        let options = app.buttons["Playback options"]
        XCTAssertTrue(options.waitForExistence(timeout: 10))
        options.tap()
        app.buttons["Premium voice"].tap()
        if personalFirst {
            XCTAssertTrue(app.navigationBars["Premium voice"].waitForExistence(timeout: 10))
            app.navigationBars["Premium voice"].buttons["Audiobook"].tap()
        }
        XCTAssertTrue(app.navigationBars["Audiobook"].waitForExistence(timeout: 10))
        return app
    }

    func testNewBookOpensPersonalModeWithAnArchiveConfigured() {
        let app = open(personalFirst: true)
        XCTAssertTrue(app.buttons["Personal key"].exists)
    }

    private func tap(_ id: String, in app: XCUIApplication) {
        let button = app.buttons[id]
        XCTAssertTrue(button.waitForExistence(timeout: 8), id)
        for _ in 0..<3 where !button.isHittable { app.swipeUp() }
        XCTAssertTrue(button.isHittable, id)
        button.tap()
    }

    func testPreviewNeedsApprovalThenSavesAndPlaysFromListen() {
        let app = open()
        app.buttons["Preview"].tap()
        tap("audiobook.check", in: app)
        tap("audiobook.review", in: app)
        let prompt = app.alerts["Create this audiobook?"]
        XCTAssertTrue(prompt.waitForExistence(timeout: 5))
        XCTAssertTrue(prompt.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "operator")).firstMatch.exists)
        prompt.buttons["Cancel"].tap()
        XCTAssertFalse(app.buttons["audiobook.play"].exists)
        tap("audiobook.review", in: app)
        prompt.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Approve '")).firstMatch.tap()
        XCTAssertTrue(app.staticTexts["audiobook.recording"].waitForExistence(timeout: 8))
        tap("audiobook.download", in: app)
        XCTAssertTrue(app.buttons["audiobook.removeDownload"].waitForExistence(timeout: 8))
        XCTAssertFalse(app.buttons["audiobook.offer"].exists)
        XCTAssertFalse(app.buttons["audiobook.withdraw"].exists)
        tap("audiobook.play", in: app)
        XCTAssertTrue(app.staticTexts["player.premium"].waitForExistence(timeout: 10))
    }

    func testCatalogFromListenHasNoChargeOrOfflineCopy() {
        let app = open(true)
        tap("audiobook.check", in: app)
        tap("audiobook.free", in: app)
        XCTAssertTrue(app.buttons["audiobook.play"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["audiobook.download"].exists)
        XCTAssertFalse(app.buttons["audiobook.offer"].exists)
        XCTAssertFalse(app.buttons["audiobook.review"].exists)
        tap("audiobook.recommend", in: app)
        let retract = app.buttons["audiobook.recommend"]
        XCTAssertTrue(retract.wait(for: \.label, toEqual: "Withdraw narrator vote", timeout: 5))
        XCTAssertTrue(app.buttons["audiobook.play"].waitForNonExistence(timeout: 5))
        tap("audiobook.recommend", in: app)
        XCTAssertTrue(retract.waitForNonExistence(timeout: 5))
        tap("audiobook.delete", in: app)
        app.alerts["Delete this recording?"].buttons["Delete"].tap()
        XCTAssertTrue(app.buttons["audiobook.delete"].waitForNonExistence(timeout: 5))
    }
}
#endif
