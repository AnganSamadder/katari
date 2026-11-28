import XCTest

final class ShellSmokeTests: XCTestCase {
    @MainActor func testLaunchIntoShelf() {
        let app = XCUIApplication()
        app.launch()
        XCTAssertTrue(app.navigationBars["Shelf"].waitForExistence(timeout: 12))
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Shelf on launch"
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }
}
