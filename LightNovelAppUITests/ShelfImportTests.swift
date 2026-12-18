import XCTest

final class ShelfImportTests: XCTestCase {
    @MainActor func testAboutShowsAppVersionAndBundledLicenses() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--qa-library"]
        app.launch()
        let settings = app.buttons["shelf.settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 15))
        settings.tap()
        let name = app.label
        let about = app.buttons["About \(name)"]
        app.revealSettingsRow(about)
        about.tap()
        let page = app.navigationBars["About"]
        XCTAssertTrue(page.waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts[name].exists)
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label MATCHES %@", #"Version [0-9]+(\.[0-9]+){0,2}"#)).firstMatch.exists)
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "The Lantern Ferry")).firstMatch.exists)
        app.buttons["Open-source licenses"].tap()
        let licenses = app.navigationBars["Licenses"]
        XCTAssertTrue(licenses.waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["CryptoSwift"].isHittable)
        let copyright = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Marcin Krzyżanowski")).firstMatch
        XCTAssertTrue(copyright.isHittable)
        let nextPackage = app.staticTexts["DifferenceKit"]
        for _ in 0..<6 where !nextPackage.isHittable { app.scrollViews.firstMatch.swipeUp(velocity: .slow) }
        XCTAssertTrue(nextPackage.isHittable)
        licenses.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(page.waitForExistence(timeout: 10))
        page.buttons.element(boundBy: 0).tap()
        app.navigationBars["Settings"].buttons["Done"].tap()
        XCTAssertTrue(settings.waitForExistence(timeout: 10))
    }

    @MainActor func testPrivacyInstructionsLeadToRemovalAndPreserveSourceEPUB() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--qa-reset-library", "--qa-private-backups"]
        app.launch()
        let settings = app.buttons["shelf.settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 15))
        settings.tap()
        let privacy = app.buttons["Data and privacy"]
        if !privacy.isHittable { app.swipeUp() }
        privacy.tap()
        let page = app.navigationBars["Data and privacy"]
        XCTAssertTrue(page.waitForExistence(timeout: 10))
        let disclosures = [
            ["stored on this device"],
            ["voice installed on this device"],
            ["When you approve the chapter, Katari sends the passage text to ElevenLabs",
             "Allow cloud text submission", "estimated cost"],
            ["With a personal key", "Katari’s operator", "excludes your key and the original text"],
            ["Pending clips", "leaves backups in place", "Private backups"],
            ["Manage downloaded narration", "On-device storage", "Premium voice", "Disconnect"],
            ["source EPUB in Files is kept"]
        ]
        for terms in disclosures {
            let row = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", terms[0])).firstMatch
            if !row.isHittable { app.swipeUp() }
            XCTAssertTrue(row.isHittable, terms[0])
            for term in terms.dropFirst() { XCTAssertTrue(row.label.contains(term), term) }
        }
        page.buttons.element(boundBy: 0).tap()
        app.navigationBars["Settings"].buttons["Done"].tap()
        app.terminate()

        let sample = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "LanternFerry", withExtension: "epub"))
        let source = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".epub")
        let bytes = try Data(contentsOf: sample)
        try bytes.write(to: source)
        defer { try? FileManager.default.removeItem(at: source) }
        app.launchArguments = ["--qa-library"]
        app.open(source)
        let receipt = app.alerts["Import EPUB"]
        XCTAssertTrue(receipt.buttons["OK"].waitForExistence(timeout: 15))
        receipt.buttons["OK"].tap()
        let book = app.buttons["shelf.book-details"]
        XCTAssertTrue(book.waitForExistence(timeout: 10))
        book.tap()
        let remove = app.buttons["Remove Book"]
        for _ in 0..<8 where !remove.isHittable {
            app.collectionViews.firstMatch.swipeUp(velocity: .fast)
        }
        remove.tap()
        let confirm = app.alerts["Remove The Lantern Ferry?"].buttons["Remove Book"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 10))
        confirm.tap()
        XCTAssertTrue(app.staticTexts["Your first book"].waitForExistence(timeout: 10))
        XCTAssertEqual(try Data(contentsOf: source), bytes)
        app.terminate()
        app.launch()
        XCTAssertTrue(app.staticTexts["Your first book"].waitForExistence(timeout: 10))
    }

    @MainActor func testCancelingRemovalInLandscapeKeepsTheBookmarkedPassage() {
        continueAfterFailure = false
        let device = XCUIDevice.shared
        device.orientation = .portrait
        addTeardownBlock { @MainActor in XCUIDevice.shared.orientation = .portrait }
        let app = XCUIApplication()
        app.launchArguments = ["--qa-reset-library"]
        app.launch()
        app.buttons["shelf.demo"].tap()
        let imported = app.navigationBars["Import Results"].buttons["Done"]
        XCTAssertTrue(imported.waitForExistence(timeout: 15))
        imported.tap()

        app.buttons["shelf.read"].tap()
        let contents = app.buttons["reader.chapters"]
        XCTAssertTrue(contents.wait(for: \.isEnabled, toEqual: true, timeout: 20))
        contents.tap()
        app.tapReaderOption("Find in book")
        let query = app.textFields["find.query"]
        query.tap()
        query.typeText("blue stamp\n")
        let quote = "A neat blue stamp marked the return crossing."
        let match = NSPredicate(format: "identifier BEGINSWITH %@ AND label CONTAINS %@", "find.passage.", quote)
        let result = app.buttons.matching(match).firstMatch
        XCTAssertTrue(result.waitForExistence(timeout: 10))
        result.tap()

        let visible = app.webViews.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", quote)).firstMatch
        XCTAssertTrue(visible.wait(for: \.isHittable, toEqual: true, timeout: 20))
        contents.tap()
        app.tapReaderOption("Bookmarks")
        app.buttons["bookmarks.add"].tap()
        let saved = NSPredicate(format: "identifier BEGINSWITH %@ AND label CONTAINS %@", "bookmarks.passage.", quote)
        let bookmark = app.buttons.matching(saved).firstMatch
        XCTAssertTrue(bookmark.waitForExistence(timeout: 8))
        let bookmarks = app.navigationBars["Bookmarks"]
        bookmarks.buttons["Done"].tap()
        XCTAssertTrue(bookmarks.waitForNonExistence(timeout: 8))
        app.buttons["Done"].tap()
        let savedPassage = app.staticTexts["shelf.savedPassage"]
        XCTAssertTrue(savedPassage.wait(for: \.label, toEqual: quote, timeout: 10))
        app.buttons["shelf.book-details"].tap()

        device.orientation = .landscapeRight
        let remove = app.buttons["Remove Book"]
        XCTAssertTrue(app.navigationBars["The Lantern Ferry"].waitForExistence(timeout: 8))
        for _ in 0..<8 where !remove.isHittable {
            app.collectionViews.firstMatch.swipeUp(velocity: .fast)
        }
        remove.tap()
        let confirmation = app.alerts["Remove The Lantern Ferry?"]
        let cancel = confirmation.buttons["Cancel"]
        XCTAssertTrue(cancel.wait(for: \.isHittable, toEqual: true, timeout: 8))
        cancel.tap()
        XCTAssertTrue(confirmation.waitForNonExistence(timeout: 8))
        device.orientation = .portrait
        app.navigationBars["The Lantern Ferry"].buttons["Done"].tap()
        app.terminate()
        app.launchArguments = ["--qa-library"]
        app.launch()
        XCTAssertTrue(savedPassage.wait(for: \.label, toEqual: quote, timeout: 15))
        app.buttons["shelf.read"].tap()
        XCTAssertTrue(visible.wait(for: \.isHittable, toEqual: true, timeout: 20))
        XCTAssertTrue(contents.wait(for: \.isEnabled, toEqual: true, timeout: 20))
        contents.tap()
        app.tapReaderOption("Bookmarks")
        XCTAssertTrue(bookmark.waitForExistence(timeout: 8))
    }

    @MainActor func testReaderHelpOpensFromSettingsAndReturnsToShelf() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--qa-reset-library"]
        app.launch()
        let settings = app.buttons["shelf.settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 15))
        settings.tap()
        let help = app.buttons["Help"]
        if !help.isHittable { app.swipeUp() }
        help.tap()
        XCTAssertTrue(app.navigationBars["Help"].waitForExistence(timeout: 10))
        for terms in [["Import EPUB", "DRM-free"], ["Listen Here", "Find in book", "Bookmarks"],
                      ["Follow audio", "Read Here"], ["Illustrations", "Art only", "Illustrated"]] {
            let text = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", terms[1])).firstMatch
            if !text.isHittable { app.swipeUp() }
            XCTAssertTrue(text.isHittable)
            for term in terms { XCTAssertTrue(text.label.contains(term), text.label) }
        }
        app.navigationBars["Help"].buttons.element(boundBy: 0).tap()
        app.navigationBars["Settings"].buttons["Done"].tap()
        XCTAssertTrue(app.buttons["shelf.import"].waitForExistence(timeout: 10))
    }

    @MainActor func testOnDeviceStorageBeforeAndAfterImport() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--qa-reset-library"]
        app.launch()
        let zero = Int64(0).formatted(.byteCount(style: .file))
        func openStorage() {
            let settings = app.buttons["shelf.settings"]
            XCTAssertTrue(settings.waitForExistence(timeout: 15))
            settings.tap()
            app.buttons["On-device storage"].tap()
        }
        func value(_ label: String) throws -> String {
            let row = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", label)).firstMatch
            XCTAssertTrue(row.waitForExistence(timeout: 10))
            return try XCTUnwrap(row.value as? String)
        }
        openStorage()
        XCTAssertEqual(try value("Books"), 0.formatted())
        XCTAssertEqual(try value("Original EPUBs"), zero)
        XCTAssertEqual(try value("Reading copies and artwork"), zero)
        app.navigationBars["On-device storage"].buttons.element(boundBy: 0).tap()
        app.navigationBars["Settings"].buttons["Done"].tap()
        app.buttons["shelf.demo"].tap()
        let done = app.navigationBars["Import Results"].buttons["Done"]
        XCTAssertTrue(done.waitForExistence(timeout: 15))
        done.tap()
        openStorage()
        let sample = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "LanternFerry", withExtension: "epub"))
        let bytes = try XCTUnwrap(sample.resourceValues(forKeys: [.fileSizeKey]).fileSize)
        XCTAssertEqual(try value("Books"), 1.formatted())
        XCTAssertEqual(try value("Original EPUBs"), Int64(bytes).formatted(.byteCount(style: .file)))
        XCTAssertNotEqual(try value("Reading copies and artwork"), zero)
    }

    @MainActor func testShelfReadingPreferencesReachTheReaderAndReflectItsEdits() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--qa-reset-library"]
        app.launch()
        let settings = app.buttons["shelf.settings"]
        func openSettings() {
            XCTAssertTrue(settings.wait(for: \.isHittable, toEqual: true, timeout: 15))
            settings.tap()
            app.buttons["Appearance and reading"].tap()
            XCTAssertTrue(app.navigationBars["Appearance and reading"].waitForExistence(timeout: 10))
        }
        openSettings()
        let theme = app.buttons["appearance.theme"]
        theme.tap()
        app.buttons["Sepia"].tap()
        app.buttons["Reset text size"].tap()
        let size = app.steppers["reader.text-size"]
        size.buttons["reader.text-size-Increment"].tap()
        app.buttons["Done"].tap()

        app.buttons["shelf.demo"].tap()
        let done = app.navigationBars["Import Results"].buttons["Done"]
        XCTAssertTrue(done.waitForExistence(timeout: 15))
        done.tap()
        app.terminate()
        app.launchArguments = ["--qa-library"]
        app.launch()
        app.buttons["shelf.read"].tap()
        let options = app.buttons["reader.chapters"]
        XCTAssertTrue(options.wait(for: \.isEnabled, toEqual: true, timeout: 15))
        options.tap()
        let readerTheme = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Theme")).firstMatch
        XCTAssertTrue(readerTheme.label.contains("Sepia"))
        readerTheme.tap()
        app.buttons["Follow system"].tap()
        options.tap()
        app.buttons["Text size"].tap()
        XCTAssertEqual(app.staticTexts["reader.text-size"].label, "110%")
        app.buttons["Reset text size"].tap()
        app.buttons["Apply"].tap()
        XCTAssertTrue(app.buttons["Apply"].waitForNonExistence(timeout: 10))
        app.buttons["Done"].tap()
        openSettings()
        XCTAssertTrue(theme.label.contains("Follow system") || (theme.value as? String) == "Follow system")
        XCTAssertTrue(size.label.contains("100%") || (size.value as? String)?.contains("100%") == true)
        app.buttons["Done"].tap()
        XCTAssertTrue(app.buttons["shelf.read"].waitForExistence(timeout: 10))
    }

    @MainActor func testOpeningAnEPUBFromAnotherApp() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--qa-reset-library"]
        app.launch()
        XCTAssertTrue(app.buttons["shelf.demo"].waitForExistence(timeout: 15))
        app.terminate()

        let sample = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "LanternFerry", withExtension: "epub"))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("Incoming.EPUB")
        let bytes = try Data(contentsOf: sample)
        try bytes.write(to: source)
        app.launchArguments = ["--qa-library"]
        app.open(source)
        let receipt = app.alerts["Import EPUB"]
        XCTAssertTrue(receipt.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Added to your Shelf."))
            .firstMatch.waitForExistence(timeout: 15))
        receipt.buttons["OK"].tap()
        let book = app.buttons["shelf.book-details"]
        XCTAssertTrue(book.label.contains("The Lantern Ferry"))

        app.open(source)
        XCTAssertTrue(receipt.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Already on your Shelf."))
            .firstMatch.waitForExistence(timeout: 15))
        receipt.buttons["OK"].tap()
        XCTAssertEqual(app.buttons.matching(identifier: "shelf.book-details").count, 1)
        XCTAssertEqual(try Data(contentsOf: source), bytes)

        let damaged = folder.appendingPathComponent("Damaged.epub")
        try Data("Incomplete book".utf8).write(to: damaged)
        app.open(damaged)
        XCTAssertTrue(receipt.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "damaged or incomplete"))
            .firstMatch.waitForExistence(timeout: 15))
        receipt.buttons["OK"].tap()
        XCTAssertEqual(app.buttons.matching(identifier: "shelf.book-details").count, 1)
    }

    @MainActor func testCollectionEditingKeepsShelfSearchAndMembership() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--qa-reset-library"]
        app.launch()
        app.buttons["shelf.demo"].tap()
        let results = app.navigationBars["Import Results"]
        XCTAssertTrue(results.waitForExistence(timeout: 15))
        results.buttons["Done"].tap()

        let search = app.textFields["Search your Shelf"]
        let keyboard = app.keyboards.firstMatch
        let all = app.buttons["All Books"]
        let book = app.buttons["shelf.book-details"]
        let name = app.textFields["Name"]
        let collection = app.buttons["Crossings"]
        search.tap()
        search.typeText("Lan")
        XCTAssertTrue(keyboard.waitForExistence(timeout: 5), "Begin creating the collection with the search keyboard visible")
        all.tap()
        app.buttons["New Collection"].tap()
        XCTAssertTrue(name.waitForExistence(timeout: 8))
        name.tap()
        name.typeText("Crossings")
        app.navigationBars["New Collection"].buttons["Save"].tap()
        XCTAssertTrue(name.waitForNonExistence(timeout: 8))
        XCTAssertEqual(search.value as? String, "Lan")
        XCTAssertTrue(keyboard.waitForNonExistence(timeout: 5))

        all.tap()
        collection.tap()
        let noMatches = app.staticTexts["No matching books"]
        XCTAssertTrue(noMatches.waitForExistence(timeout: 8))
        XCTAssertFalse(book.exists)
        collection.tap()
        all.tap()
        XCTAssertTrue(book.waitForExistence(timeout: 8))
        func toggleMembership(_ collectionName: String, from oldValue: String, to newValue: String) {
            book.tap()
            let done = app.navigationBars["The Lantern Ferry"].buttons["Done"]
            XCTAssertTrue(done.waitForExistence(timeout: 8))
            let details = app.collectionViews.firstMatch
            let member = details.switches[collectionName]
            for _ in 0..<6 where !(member.exists && member.isHittable) {
                details.swipeUp(velocity: .slow)
            }
            XCTAssertTrue(member.isHittable)
            XCTAssertEqual(member.value as? String, oldValue)
            member.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.5)).tap()
            XCTAssertEqual(member.value as? String, newValue)
            done.tap()
        }
        toggleMembership("Crossings", from: "0", to: "1")
        all.tap()
        collection.tap()
        XCTAssertTrue(book.waitForExistence(timeout: 8))

        search.tap()
        search.typeText("tern")
        XCTAssertTrue(keyboard.waitForExistence(timeout: 5), "Begin renaming the collection with the search keyboard visible")
        XCTAssertEqual(search.value as? String, "Lantern")
        collection.tap()
        app.buttons["Edit Collection"].tap()
        XCTAssertTrue(name.waitForExistence(timeout: 8))
        XCTAssertEqual(name.value as? String, "Crossings")
        name.tap()
        name.typeText(" East")
        app.navigationBars["Edit Collection"].buttons["Save"].tap()
        XCTAssertTrue(app.buttons["Crossings East"].waitForExistence(timeout: 8))
        XCTAssertEqual(search.value as? String, "Lantern")
        XCTAssertTrue(keyboard.waitForNonExistence(timeout: 5))
        toggleMembership("Crossings East", from: "1", to: "0")

        XCTAssertTrue(noMatches.waitForExistence(timeout: 8))
        XCTAssertFalse(book.exists)
        app.buttons["Clear search"].tap()
        XCTAssertTrue(app.staticTexts["Empty collection"].waitForExistence(timeout: 8))
        app.buttons["Crossings East"].tap()
        all.tap()
        XCTAssertTrue(book.waitForExistence(timeout: 8))
        XCTAssertTrue(book.label.contains("The Lantern Ferry"))
    }

    @MainActor func testCancelAndConfirmCollectionDeletionKeepsMemberBook() {
        continueAfterFailure = false
        let device = XCUIDevice.shared
        device.orientation = .portrait
        addTeardownBlock { @MainActor in XCUIDevice.shared.orientation = .portrait }
        let app = XCUIApplication()
        app.launchArguments = ["--qa-reset-library"]
        app.launch()
        app.buttons["shelf.demo"].tap()
        let imported = app.navigationBars["Import Results"].buttons["Done"]
        XCTAssertTrue(imported.waitForExistence(timeout: 15))
        imported.tap()

        let all = app.buttons["All Books"]
        let collection = app.buttons["Crossings"]
        all.tap()
        app.buttons["New Collection"].tap()
        let name = app.textFields["Name"]
        name.tap()
        name.typeText("Crossings")
        app.navigationBars["New Collection"].buttons["Save"].tap()
        let book = app.buttons["shelf.book-details"]
        book.tap()
        let member = app.switches["Crossings"]
        for _ in 0..<6 where !member.isHittable { app.collectionViews.firstMatch.swipeUp() }
        member.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.5)).tap()
        XCTAssertEqual(member.value as? String, "1")
        app.navigationBars["The Lantern Ferry"].buttons["Done"].tap()
        all.tap()
        collection.tap()
        XCTAssertTrue(book.waitForExistence(timeout: 8))
        let search = app.textFields["Search your Shelf"]
        search.tap()
        search.typeText("Lantern")
        let editor = app.navigationBars["Edit Collection"]
        func openEditor() {
            collection.tap()
            app.buttons["Edit Collection"].tap()
            XCTAssertTrue(editor.waitForExistence(timeout: 8))
        }
        openEditor()
        device.orientation = .landscapeRight
        let remove = app.buttons["Delete Collection"]
        remove.tap()
        let confirmation = app.alerts["Delete Collection?"]
        XCTAssertTrue(confirmation.staticTexts["The books in this collection will stay on your Shelf."].waitForExistence(timeout: 8))
        let cancel = confirmation.buttons["Cancel"]
        XCTAssertTrue(cancel.wait(for: \.isHittable, toEqual: true, timeout: 8))
        cancel.tap()
        XCTAssertTrue(confirmation.waitForNonExistence(timeout: 8))
        device.orientation = .portrait
        editor.buttons["Cancel"].tap()
        XCTAssertTrue(editor.waitForNonExistence(timeout: 8))
        XCTAssertTrue(collection.exists)
        XCTAssertEqual(search.value as? String, "Lantern")
        XCTAssertTrue(book.exists)

        openEditor()
        remove.tap()
        confirmation.buttons["Delete Collection"].tap()
        XCTAssertTrue(editor.waitForNonExistence(timeout: 8))
        XCTAssertTrue(all.exists)
        XCTAssertEqual(search.value as? String, "Lantern")
        XCTAssertTrue(book.exists)
        app.terminate()
        app.launchArguments = ["--qa-library"]
        app.launch()
        XCTAssertTrue(book.waitForExistence(timeout: 15))
        XCTAssertTrue(book.label.contains("The Lantern Ferry"))
        all.tap()
        XCTAssertTrue(app.buttons["New Collection"].waitForExistence(timeout: 8))
        XCTAssertFalse(collection.exists)
    }

    @MainActor func testDemoImportDetailsAndRelaunch() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--qa-reset-library"]
        app.launch()
        let demo = app.buttons["shelf.demo"]
        XCTAssertTrue(demo.waitForExistence(timeout: 15))
        XCTAssertTrue(app.staticTexts["Your first book"].isHittable)
        XCTAssertTrue(app.buttons["shelf.import"].isHittable)
        XCTAssertEqual(app.buttons.matching(identifier: "shelf.import").count, 1)
        XCTAssertTrue(app.buttons["shelf.demo.japanese"].exists)
        attachShelf(app, named: "Empty Shelf")
        demo.tap()
        let results = app.navigationBars["Import Results"]
        XCTAssertTrue(results.waitForExistence(timeout: 15))
        XCTAssertTrue(app.staticTexts["LanternFerry.epub"].exists)
        XCTAssertTrue(app.staticTexts["Added to your Shelf."].exists)
        results.buttons["Done"].tap()

        let book = app.buttons["shelf.book-details"]
        XCTAssertTrue(book.waitForExistence(timeout: 8))
        XCTAssertEqual(book.label.components(separatedBy: "The Lantern Ferry").count, 2)
        XCTAssertEqual(book.label.components(separatedBy: "Aki Mori").count, 2)
        XCTAssertEqual(app.buttons.matching(identifier: "shelf.import").count, 1)
        attachShelf(app, named: "Shelf with demo book")
        book.tap()
        let details = app.navigationBars["The Lantern Ferry"]
        XCTAssertTrue(details.waitForExistence(timeout: 8))
        XCTAssertEqual(app.textFields["Author"].value as? String, "Aki Mori")
        let edits = [("Title", " Revisited"), ("Author", " Editor"), ("Series", "Crossings")]
        var drafts: [String: String] = [:]
        let keyboard = app.keyboards.firstMatch
        let save = app.buttons["Save Metadata"]
        for (label, text) in edits {
            let field = app.textFields[label]
            field.tap()
            field.typeText(text)
            let draft = try XCTUnwrap(field.value as? String)
            XCTAssertTrue(draft.contains(text.trimmingCharacters(in: .whitespaces)))
            drafts[label] = draft.trimmingCharacters(in: .whitespacesAndNewlines)
            XCTAssertTrue(keyboard.waitForExistence(timeout: 5))
            save.tap()
            XCTAssertTrue(keyboard.waitForNonExistence(timeout: 5), "Save should end editing \(label)")
        }
        app.buttons["Done"].tap()
        XCTAssertTrue(book.waitForExistence(timeout: 10))
        XCTAssertEqual(book.label.components(separatedBy: "Revisited").count, 2)
        attachShelf(app, named: "Shelf with edited title")

        app.terminate()
        app.launchArguments = ["--qa-library"]
        app.launch()
        XCTAssertTrue(book.waitForExistence(timeout: 15))
        XCTAssertEqual(app.buttons.matching(identifier: "shelf.book-details").count, 1)
        XCTAssertTrue(book.label.contains("Revisited"))
        book.tap()
        let edited = app.navigationBars[try XCTUnwrap(drafts["Title"])]
        XCTAssertTrue(edited.waitForExistence(timeout: 8))
        for (label, value) in drafts {
            XCTAssertEqual(app.textFields[label].value as? String, value)
        }
        edited.buttons["Done"].tap()
        XCTAssertTrue(edited.waitForNonExistence(timeout: 8))
        app.buttons["shelf.import"].tap()
        let cancel = app.buttons["Cancel"].firstMatch
        XCTAssertTrue(cancel.waitForExistence(timeout: 30), "Files did not present its Cancel button")
        // Files exposes Cancel while its sheet is still scaling into place on Duo.
        var previousFrame: CGRect?
        let cancelIsReady = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            guard cancel.exists, cancel.isHittable else {
                previousFrame = nil
                return false
            }
            let frame = cancel.frame
            defer { previousFrame = frame }
            return !frame.isEmpty && frame == previousFrame
        }, object: nil)
        wait(for: [cancelIsReady], timeout: 10)
        cancel.tap()
        XCTAssertTrue(cancel.waitForNonExistence(timeout: 8))
        XCTAssertTrue(book.wait(for: \.isHittable, toEqual: true, timeout: 8))
    }

    @MainActor func testBookDetailsOpensReaderAndPlayerAtTheSavedPassage() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--qa-reset-library"]
        app.launch()
        app.buttons["shelf.demo"].tap()
        let results = app.navigationBars["Import Results"]
        let done = results.buttons["Done"]
        let added = app.staticTexts["Added to your Shelf."]
        XCTAssertTrue(added.waitForExistence(timeout: 15))
        XCTAssertTrue(done.wait(for: \.isHittable, toEqual: true, timeout: 10))
        XCTAssertTrue(done.isEnabled)
        done.tap()
        XCTAssertTrue(results.waitForNonExistence(timeout: 10))
        let book = app.buttons["shelf.book-details"]
        XCTAssertTrue(book.wait(for: \.isHittable, toEqual: true, timeout: 10))
        book.tap()
        XCTAssertTrue(app.navigationBars["The Lantern Ferry"].waitForExistence(timeout: 10))
        let read = app.buttons["details.read"]
        let listen = app.buttons["details.listen"]
        XCTAssertEqual(read.label, "Read")
        XCTAssertEqual(listen.label, "Listen")
        let title = app.textFields["Title"]
        title.tap()
        title.typeText(" Revisited\n")
        app.buttons["Save Metadata"].tap()
        let edited = app.navigationBars["The Lantern Ferry Revisited"]
        XCTAssertTrue(edited.waitForExistence(timeout: 8))
        if !read.isHittable { app.swipeDown() }
        read.tap()

        let contents = app.buttons["reader.chapters"]
        XCTAssertTrue(contents.wait(for: \.isEnabled, toEqual: true, timeout: 30))
        contents.tap()
        app.tapReaderOption("Find in book")
        let query = app.textFields["find.query"]
        query.tap()
        query.typeText("blue stamp\n")
        let quote = "A neat blue stamp marked the return crossing."
        let match = NSPredicate(format: "identifier BEGINSWITH %@ AND label CONTAINS %@", "find.passage.", quote)
        let result = app.buttons.matching(match).firstMatch
        XCTAssertTrue(result.waitForExistence(timeout: 10))
        result.tap()
        let passage = app.webViews.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", quote)).firstMatch
        XCTAssertTrue(passage.wait(for: \.isHittable, toEqual: true, timeout: 20))
        app.buttons["Done"].tap()
        let saved = app.staticTexts["shelf.savedPassage"]
        XCTAssertTrue(saved.wait(for: \.label, toEqual: quote, timeout: 10))

        app.terminate()
        app.launchArguments = ["--qa-library"]
        app.launch()
        XCTAssertTrue(book.waitForExistence(timeout: 15))
        book.tap()
        XCTAssertTrue(edited.waitForExistence(timeout: 8))
        XCTAssertEqual(read.label, "Continue Reading")
        XCTAssertEqual(listen.label, "Continue Listening")
        read.tap()
        XCTAssertTrue(passage.wait(for: \.isHittable, toEqual: true, timeout: 20))
        XCTAssertTrue(contents.wait(for: \.isEnabled, toEqual: true, timeout: 20))
        contents.tap()
        app.tapReaderOption("Bookmarks")
        let bookmarks = app.navigationBars["Bookmarks"]
        XCTAssertTrue(bookmarks.waitForExistence(timeout: 10))
        XCTAssertTrue(app.cells.staticTexts[quote].exists)
        bookmarks.buttons["Done"].tap()
        XCTAssertTrue(bookmarks.waitForNonExistence(timeout: 8))
        app.buttons["Done"].tap()
        book.tap()
        listen.tap()
        let spoken = app.scrollViews.staticTexts.matching(
            NSPredicate(format: "label == %@ AND identifier != %@", quote, "shelf.savedPassage")
        ).firstMatch
        XCTAssertTrue(spoken.waitForExistence(timeout: 8))
        XCTAssertEqual(app.buttons["player.toggle"].label, "Pause")
        XCTAssertTrue(edited.exists)
    }

    @MainActor func testShelfShowsAndResumesTheSavedPassage() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--qa-reset-library"]
        app.launch()
        app.buttons["shelf.demo"].tap()
        let results = app.navigationBars["Import Results"]
        XCTAssertTrue(results.waitForExistence(timeout: 20))
        results.buttons["Done"].tap()
        let read = app.buttons["shelf.read"]
        let listen = app.buttons["shelf.listen"]
        let saved = app.staticTexts["shelf.savedPassage"]
        let chapter = app.staticTexts["shelf.savedChapter"]
        XCTAssertEqual(read.label, "Read")
        XCTAssertEqual(listen.label, "Listen")
        XCTAssertFalse(saved.exists)

        read.tap()
        let options = app.buttons["reader.chapters"]
        XCTAssertTrue(options.wait(for: \.isEnabled, toEqual: true, timeout: 30))
        app.buttons["Done"].tap()
        XCTAssertTrue(saved.waitForExistence(timeout: 10))
        XCTAssertEqual(saved.label, "A folded ticket lay beneath the lantern.")
        XCTAssertEqual(chapter.label, "The last crossing")
        XCTAssertEqual(read.label, "Continue Reading")
        XCTAssertEqual(listen.label, "Continue Listening")
        XCTAssertGreaterThanOrEqual(read.frame.height, 44)
        XCTAssertGreaterThanOrEqual(listen.frame.height, 44)

        app.terminate()
        app.launchArguments = ["--qa-library"]
        app.launch()
        XCTAssertTrue(saved.wait(for: \.label, toEqual: "A folded ticket lay beneath the lantern.", timeout: 15))
        XCTAssertEqual(chapter.label, "The last crossing")
        XCTAssertTrue(read.isHittable)
        XCTAssertEqual(listen.label, "Continue Listening")
        XCTAssertFalse(app.buttons["player.toggle"].exists)

        read.tap()
        XCTAssertTrue(options.wait(for: \.isEnabled, toEqual: true, timeout: 30))
        options.tap()
        app.tapReaderOption("Find in book")
        let query = app.textFields["find.query"]
        query.tap()
        query.typeText("In the morning\n")
        let quote = "In the morning, Mira unfolded the ticket."
        let match = NSPredicate(format: "identifier BEGINSWITH %@ AND label CONTAINS %@", "find.passage.", quote)
        let result = app.buttons.matching(match).firstMatch
        XCTAssertTrue(result.waitForExistence(timeout: 10))
        result.tap()
        let target = app.webViews.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", quote)).firstMatch
        XCTAssertTrue(target.wait(for: \.isHittable, toEqual: true, timeout: 20))
        app.buttons["Done"].tap()
        XCTAssertTrue(saved.wait(for: \.label, toEqual: quote, timeout: 10))
        app.terminate()
        app.launchArguments = ["--qa-library"]
        app.launch()
        XCTAssertTrue(saved.wait(for: \.label, toEqual: quote, timeout: 15))
        XCTAssertEqual(chapter.label, "The morning ticket")
        attachShelf(app, named: "Saved chapter and passage")
        read.tap()
        XCTAssertTrue(target.wait(for: \.isHittable, toEqual: true, timeout: 30))
        app.buttons["Done"].tap()
        listen.tap()
        let spokenText = NSPredicate(format: "label == %@ AND identifier != %@", quote, "shelf.savedPassage")
        XCTAssertTrue(app.scrollViews.staticTexts.matching(spokenText).firstMatch.waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["player.toggle"].isHittable)
    }

    @MainActor private func attachShelf(_ app: XCUIApplication, named name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
