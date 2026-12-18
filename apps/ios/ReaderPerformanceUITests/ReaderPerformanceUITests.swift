import Foundation
import XCTest

final class ReaderPerformanceUITests: XCTestCase {
    @MainActor
    func testChapterOpenAndResume() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        let firstOpen = try openFixture(in: app)
        var firstVisits: [Double] = []
        var revisits: [Double] = []
        for chapter in 2...10 {
            firstVisits.append(openChapter(chapter, in: app))
        }
        for _ in 0..<3 {
            for chapter in 1...10 {
                revisits.append(openChapter(chapter, in: app))
            }
        }
        attach("First reader open", [firstOpen])
        attach("First visits in this reader", firstVisits)
        attach("Revisits in this reader", revisits)

        // Chapter browsing leaves the saved passage alone. Select the opening sentence to save it.
        app.buttons["Done"].tap()
        let read = app.buttons["shelf.read"]
        XCTAssertTrue(read.wait(for: \.isHittable, toEqual: true, timeout: 10))
        read.tap()
        waitForChapter(1, in: app)
        openOptions(in: app)
        app.buttons["Find in book"].tap()
        let query = app.textFields["find.query"]
        query.tap()
        query.typeText("Harbor marker 10\n")
        let result = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND label CONTAINS %@",
                                                       "find.passage.", markerText(10))).firstMatch
        XCTAssertTrue(result.waitForExistence(timeout: 10))
        result.tap()
        waitForChapter(10, in: app)
        app.buttons["Done"].tap()
        XCTAssertTrue(read.wait(for: \.isHittable, toEqual: true, timeout: 10))
        app.terminate()
        app.launch()
        XCTAssertTrue(read.wait(for: \.isHittable, toEqual: true, timeout: 10))
        read.tap()
        waitForChapter(10, in: app)
    }

    @MainActor
    func testMemoryAcrossRepeatedTenChapterTraversals() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        _ = try openFixture(in: app)
        for chapter in 2...10 {
            openChapter(chapter, in: app)
        }

        let options = XCTMeasureOptions()
        options.iterationCount = 3
        measure(metrics: [XCTMemoryMetric(application: app)], options: options) {
            for chapter in 1...10 {
                openChapter(chapter, in: app)
            }
        }
    }

    @MainActor
    private func openFixture(in app: XCUIApplication) throws -> Double {
        app.launchArguments = ["--qa-reset-library"]
        app.launch()
        XCTAssertTrue(app.buttons["shelf.demo"].waitForExistence(timeout: 15))
        app.terminate()

        let fixture = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "HarborPerformance", withExtension: "epub"))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".epub")
        try FileManager.default.copyItem(at: fixture, to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        app.launchArguments = ["--qa-library"]
        app.open(url)
        let receipt = app.alerts["Import EPUB"].buttons["OK"]
        XCTAssertTrue(receipt.waitForExistence(timeout: 30))
        receipt.tap()

        let read = app.buttons["shelf.read"]
        XCTAssertTrue(read.wait(for: \.isHittable, toEqual: true, timeout: 10))
        return elapsedToChapter(1, afterTapping: read, in: app)
    }

    @MainActor
    private func openOptions(in app: XCUIApplication) {
        let menu = app.buttons["reader.chapters"]
        XCTAssertTrue(menu.wait(for: \.isEnabled, toEqual: true, timeout: 15))
        menu.tap()
    }

    @MainActor
    @discardableResult
    private func openChapter(_ chapter: Int, in app: XCUIApplication) -> Double {
        openOptions(in: app)
        let row = app.buttons[String(format: "Harbor %02d", chapter)].firstMatch
        for _ in 0..<4 {
            if row.isHittable { break }
            app.swipeUp()
        }
        XCTAssertTrue(row.isHittable, "Chapter \(chapter) is unavailable in Reader options")
        return elapsedToChapter(chapter, afterTapping: row, in: app)
    }

    @MainActor
    private func elapsedToChapter(_ chapter: Int, afterTapping control: XCUIElement, in app: XCUIApplication) -> Double {
        let start = ProcessInfo.processInfo.systemUptime
        control.tap()
        waitForChapter(chapter, in: app)
        return (ProcessInfo.processInfo.systemUptime - start) * 1_000
    }

    @MainActor
    private func waitForChapter(_ chapter: Int, in app: XCUIApplication) {
        let marker = app.webViews.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", markerText(chapter))).firstMatch
        XCTAssertTrue(marker.wait(for: \.isHittable, toEqual: true, timeout: 25), "Chapter \(chapter) marker is offscreen")
    }

    private func markerText(_ chapter: Int) -> String {
        String(format: "Harbor marker %02d stands beside the morning ferry.", chapter)
    }

    private func attach(_ name: String, _ samples: [Double]) {
        let sorted = samples.sorted()
        let p95 = sorted[Int(ceil(Double(samples.count) * 0.95)) - 1]
        let attachment = XCTAttachment(string: "Samples: \(samples.count)\np95 ms: \(p95)\nRaw ms: \(samples)")
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
