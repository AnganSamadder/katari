#if READER_QA && targetEnvironment(simulator)
import XCTest

@MainActor
final class FilesBatchTests: XCTestCase {
    func testNativeFilesBatchRetryAndDuplicate() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--qa-reset-library"]
        app.launch()
        openPicker(in: app)

        let samples = try stageSamples()
        let folder = samples.lastPathComponent
        let englishFile = "LanternFerry-" + folder
        let japaneseFile = "LanternFerryJA-" + folder
        let unreadableFile = "Unreadable-" + folder
        let original = samples.appendingPathComponent(englishFile + ".epub")
        let originalBytes = try Data(contentsOf: original)
        select([englishFile, japaneseFile, unreadableFile], from: folder, in: app)
        let results = app.navigationBars["Import Results"]
        XCTAssertTrue(results.waitForExistence(timeout: 20))
        let added = "Added to your Shelf."
        let damaged = "This EPUB is damaged or incomplete."
        let english = outcome(for: englishFile, in: app)
        let japanese = outcome(for: japaneseFile, in: app)
        let unreadable = outcome(for: unreadableFile, in: app)
        XCTAssertEqual(english.label, added)
        XCTAssertEqual(japanese.label, added)
        XCTAssertEqual(unreadable.label, damaged)
        let retained = [english.identifier, japanese.identifier]
        let failedAttempt = unreadable.identifier
        app.buttons["Retry Failed Files"].tap()
        XCTAssertTrue(app.staticTexts[failedAttempt].waitForNonExistence(timeout: 12))
        XCTAssertTrue(unreadable.waitForExistence(timeout: 10))
        XCTAssertNotEqual(unreadable.identifier, failedAttempt)
        XCTAssertEqual(unreadable.label, damaged)
        XCTAssertEqual([english.identifier, japanese.identifier], retained)
        XCTAssertEqual([english.label, japanese.label], [added, added])
        let outcomes = NSPredicate(format: "identifier BEGINSWITH %@", "import.outcome.")
        XCTAssertEqual(app.staticTexts.matching(outcomes).count, 3)
        results.buttons["Done"].tap()
        assertBothBooks(in: app)

        openPicker(in: app)
        select([englishFile], from: folder, in: app)
        XCTAssertTrue(results.waitForExistence(timeout: 20))
        XCTAssertEqual(english.label, "Already on your Shelf.")
        app.buttons["View Existing Book"].tap()
        let details = app.navigationBars["The Lantern Ferry"]
        XCTAssertTrue(details.waitForExistence(timeout: 10))
        let remove = app.buttons["Remove Book"]
        for _ in 0..<8 where !remove.isHittable {
            app.collectionViews.firstMatch.swipeUp(velocity: .fast)
        }
        remove.tap()
        let confirm = app.alerts["Remove The Lantern Ferry?"].buttons["Remove Book"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 10))
        confirm.tap()
        let englishRow = row("The Lantern Ferry", in: app)
        XCTAssertTrue(details.waitForNonExistence(timeout: 10))
        XCTAssertFalse(englishRow.exists)
        XCTAssertTrue(row("灯の渡し舟", in: app).exists)

        XCTAssertEqual(try Data(contentsOf: original), originalBytes)
        openPicker(in: app)
        select([englishFile], from: folder, in: app)
        XCTAssertTrue(results.waitForExistence(timeout: 20))
        XCTAssertEqual(english.label, added)
        results.buttons["Done"].tap()
        assertBothBooks(in: app)
    }

    // The simulator's Files picker cannot resolve the UI runner's temporary directory.
    // Stage only generated samples in a fresh folder under its local Files provider.
    private func stageSamples() throws -> URL {
        let manager = FileManager.default
        let root = try XCTUnwrap(ProcessInfo.processInfo.environment["SIMULATOR_SHARED_RESOURCES_DIRECTORY"])
        let groups = URL(fileURLWithPath: root).appendingPathComponent("Containers/Shared/AppGroup")
        let containers = try manager.contentsOfDirectory(at: groups, includingPropertiesForKeys: nil)
        let provider = try XCTUnwrap(containers.first { container in
            let metadata = container.appendingPathComponent(".com.apple.mobile_container_manager.metadata.plist")
            guard let data = try? Data(contentsOf: metadata),
                  let values = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
            else { return false }
            return values["MCMMetadataIdentifier"] as? String == "group.com.apple.FileProvider.LocalStorage"
        }, "Simulator local Files provider unavailable")
        let storage = provider.appendingPathComponent("File Provider Storage", isDirectory: true)
        let folder = storage.appendingPathComponent("Katari-" + UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: folder, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: folder) }

        for name in ["LanternFerry", "LanternFerryJA"] {
            let source = try XCTUnwrap(Bundle(for: Self.self).url(forResource: name, withExtension: "epub"))
            let destination = folder.appendingPathComponent(name + "-" + folder.lastPathComponent + ".epub")
            try manager.copyItem(at: source, to: destination)
        }
        let unreadable = folder.appendingPathComponent("Unreadable-" + folder.lastPathComponent + ".epub")
        try Data("An unreadable local sample.".utf8).write(to: unreadable, options: .withoutOverwriting)
        return folder
    }

    private func outcome(for name: String, in app: XCUIApplication) -> XCUIElement {
        let cell = app.cells.containing(.staticText, identifier: name + ".epub").firstMatch
        return cell.staticTexts.matching(NSPredicate(format: "identifier BEGINSWITH %@", "import.outcome.")).firstMatch
    }

    private func row(_ title: String, in app: XCUIApplication) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "identifier == %@ AND label CONTAINS %@", "shelf.book-details", title)).firstMatch
    }

    private func assertBothBooks(in app: XCUIApplication) {
        XCTAssertTrue(row("The Lantern Ferry", in: app).waitForExistence(timeout: 10))
        XCTAssertTrue(row("灯の渡し舟", in: app).exists)
        XCTAssertEqual(app.buttons.matching(identifier: "shelf.book-details").count, 2)
    }

    private func openPicker(in app: XCUIApplication) {
        let importButton = app.buttons["shelf.import"]
        XCTAssertTrue(importButton.waitForExistence(timeout: 10))
        importButton.tap()
        let picker = app.navigationBars["FullDocumentManagerViewControllerNavigationBar"]
        XCTAssertTrue(picker.waitForExistence(timeout: 45))
    }

    private func select(_ names: [String], from folderName: String, in app: XCUIApplication) {
        let grid = app.collectionViews["File View"]
        func tile(_ name: String) -> XCUIElement {
            let labels = NSPredicate(format: "label IN %@", [name, name + ".epub"])
            return grid.cells.containing(labels).firstMatch.images.firstMatch
        }
        if !names.allSatisfy({ tile($0).exists }) {
            let local = app.staticTexts["On My iPhone"].firstMatch
            if !local.exists || !local.isHittable {
                let browse = app.buttons["Browse"].firstMatch
                XCTAssertTrue(browse.waitForExistence(timeout: 8))
                browse.tap()
                if !local.exists || !local.isHittable { browse.tap() }
            }
            local.tap()
            let samples = grid.cells.containing(NSPredicate(format: "label == %@", folderName)).firstMatch
            XCTAssertTrue(samples.waitForExistence(timeout: 10), "Missing test folder in On My iPhone")
            samples.tap()
        }
        for name in names {
            let file = tile(name)
            XCTAssertTrue(file.waitForExistence(timeout: 10), name)
            file.tap()
        }
        let open = app.buttons["Open"].firstMatch
        XCTAssertTrue(open.wait(for: \.isEnabled, toEqual: true, timeout: 10))
        open.tap()
    }
}
#endif
