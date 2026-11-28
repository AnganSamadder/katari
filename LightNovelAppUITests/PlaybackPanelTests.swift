import ReadiumZIPFoundation
import XCTest

final class PlaybackPanelTests: XCTestCase {
    @MainActor func testMissingVoiceCanContinueReadingAtTheSelectedChapter() async throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--qa-reset-library"]
        app.launch()
        XCTAssertTrue(app.buttons["shelf.demo"].waitForExistence(timeout: 15))
        app.terminate()

        // Use a reserved local-use language tag so this book has no installed system voice.
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("Ferry.epub")
        let demo = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "LanternFerry", withExtension: "epub"))
        try FileManager.default.copyItem(at: demo, to: source)
        let archive = try await Archive(url: source, accessMode: .update)
        let entries = try await archive.entries()
        let entry = try XCTUnwrap(entries.first { $0.path == "OEBPS/content.opf" })
        let package = folder.appendingPathComponent("content.opf")
        _ = try await archive.extract(entry, to: package)
        let xml = try String(contentsOf: package, encoding: .utf8)
        let data = Data(xml.replacingOccurrences(of: "<dc:language>en</dc:language>",
                                                 with: "<dc:language>qaa</dc:language>").utf8)
        try await archive.remove(entry)
        try await archive.addEntry(with: entry.path, type: .file, uncompressedSize: Int64(data.count)) { start, length in
            data.subdata(in: Int(start)..<(Int(start) + length))
        }
        app.launchArguments = ["--qa-library"]
        app.open(source)
        let ok = app.alerts["Import EPUB"].buttons["OK"]
        XCTAssertTrue(ok.waitForExistence(timeout: 15))
        ok.tap()
        let listen = app.buttons["shelf.listen"]
        listen.tap()
        XCTAssertTrue(app.staticTexts["No compatible device voice is installed for qaa."].waitForExistence(timeout: 10))
        let target = "In the morning, Mira unfolded the ticket."
        let next = app.buttons["Next passage"]
        for _ in 0..<7 {
            if app.staticTexts[target].exists { break }
            XCTAssertTrue(next.isEnabled)
            next.tap()
        }
        XCTAssertTrue(app.staticTexts[target].exists)
        app.buttons["Continue reading"].tap()
        let paragraph = app.webViews.descendants(matching: .staticText)
            .matching(NSPredicate(format: "label CONTAINS %@", target)).firstMatch
        XCTAssertTrue(paragraph.wait(for: \.isHittable, toEqual: true, timeout: 20))
        XCTAssertTrue(app.buttons["reader.readHere"].wait(for: \.isEnabled, toEqual: true, timeout: 10))
        app.buttons["Done"].tap()
        XCTAssertTrue(listen.waitForExistence(timeout: 10))
        listen.tap()
        XCTAssertTrue(app.staticTexts[target].waitForExistence(timeout: 10))
        app.buttons["Done"].tap()
        XCTAssertTrue(listen.wait(for: \.isHittable, toEqual: true, timeout: 10))
    }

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
