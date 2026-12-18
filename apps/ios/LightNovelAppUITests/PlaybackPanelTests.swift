import ReadiumZIPFoundation
import XCTest

final class PlaybackPanelTests: XCTestCase {
    @MainActor func testBookDetailsVoicePersistsAndMatchesListen() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--qa-reset-library"]
        app.launch()
        app.buttons["shelf.demo"].tap()
        let results = app.navigationBars["Import Results"]
        let done = results.buttons["Done"]
        XCTAssertTrue(app.staticTexts["Added to your Shelf."].waitForExistence(timeout: 15))
        XCTAssertTrue(done.wait(for: \.isHittable, toEqual: true, timeout: 10))
        XCTAssertTrue(done.isEnabled)
        done.tap()
        XCTAssertTrue(results.waitForNonExistence(timeout: 10))
        let picker = app.buttons["details.voice"]
        func openVoiceMenu() {
            app.tapShelfAction("shelf.book-details")
            XCTAssertTrue(app.navigationBars["The Lantern Ferry"].waitForExistence(timeout: 10))
            if !picker.isHittable { app.swipeUp() }
            XCTAssertTrue(picker.isHittable)
            picker.tap()
        }
        openVoiceMenu()
        let deviceDefault = app.buttons["Device default"]
        XCTAssertTrue(deviceDefault.isSelected)
        let prefix = "details.voice.choice."
        let choices = NSPredicate(format: "identifier BEGINSWITH %@", prefix)
        let first = app.buttons.matching(choices).firstMatch
        XCTAssertTrue(first.waitForExistence(timeout: 8))
        let option = app.buttons[first.identifier]
        let voiceID = String(first.identifier.dropFirst(prefix.count))
        option.tap()
        app.navigationBars["The Lantern Ferry"].buttons["Done"].tap()

        app.terminate()
        app.launchArguments = ["--qa-library"]
        app.launch()
        openVoiceMenu()
        XCTAssertTrue(option.waitForExistence(timeout: 8))
        XCTAssertTrue(option.isSelected)
        option.tap()
        let listen = app.buttons["details.listen"]
        if !listen.isHittable { app.swipeDown() }
        listen.tap()
        let toggle = app.buttons["player.toggle"]
        XCTAssertTrue(toggle.wait(for: \.label, toEqual: "Pause", timeout: 10))
        toggle.tap()
        app.buttons["Device voice"].tap()
        XCTAssertTrue(app.buttons["voice.choice." + voiceID].isSelected)
        app.buttons["voice.default"].tap()
        app.buttons["Apply"].tap()
        app.navigationBars["The Lantern Ferry"].buttons["Done"].tap()
        openVoiceMenu()
        XCTAssertTrue(deviceDefault.isSelected)
        XCTAssertFalse(option.isSelected)
    }

    @MainActor func testDeviceVoiceAppliesOnlyConfirmedChoicesAndRestoresThem() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--qa-reset-library"]
        app.launch()
        app.buttons["shelf.demo"].tap()
        let imported = app.navigationBars["Import Results"].buttons["Done"]
        XCTAssertTrue(imported.waitForExistence(timeout: 15))
        imported.tap()
        let listen = app.buttons["shelf.listen"]
        let toggle = app.buttons["player.toggle"]
        func openVoiceSelection() {
            let voice = app.buttons["Device voice"]
            XCTAssertTrue(voice.wait(for: \.isHittable, toEqual: true, timeout: 10))
            voice.tap()
            XCTAssertTrue(app.navigationBars["Device voice"].waitForExistence(timeout: 10))
        }
        listen.tap()
        XCTAssertTrue(toggle.wait(for: \.label, toEqual: "Pause", timeout: 10))
        toggle.tap()
        let passage = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Passage ")).firstMatch.label
        app.buttons["player.speed"].tap()
        app.buttons["0.5×"].tap()
        openVoiceSelection()
        let deviceDefault = app.buttons["voice.default"]
        XCTAssertTrue(deviceDefault.isSelected)
        XCTAssertFalse(toggle.isHittable)
        let first = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "voice.choice.")).firstMatch
        XCTAssertTrue(first.waitForExistence(timeout: 10))
        let choice = app.buttons[first.identifier]
        let preview = app.buttons["voice.preview." + first.identifier.dropFirst("voice.choice.".count)]
        let startLabel = preview.label
        XCTAssertTrue(startLabel.hasPrefix("Preview "))
        preview.tap()
        XCTAssertTrue(preview.wait(for: \.label, toEqual: "Stop preview", timeout: 5))
        XCTAssertTrue(deviceDefault.isSelected)
        preview.tap()
        XCTAssertTrue(preview.wait(for: \.label, toEqual: startLabel, timeout: 5))
        choice.tap()
        XCTAssertTrue(choice.isSelected)
        preview.tap()
        XCTAssertTrue(preview.wait(for: \.label, toEqual: "Stop preview", timeout: 5))
        app.buttons["Cancel"].tap()
        XCTAssertEqual(toggle.label, "Play")
        XCTAssertTrue(app.staticTexts[passage].exists)
        openVoiceSelection()
        XCTAssertTrue(deviceDefault.isSelected)
        choice.tap()
        preview.tap()
        XCTAssertTrue(preview.wait(for: \.label, toEqual: "Stop preview", timeout: 5))
        app.buttons["Apply"].tap()
        XCTAssertEqual(toggle.label, "Play")
        app.buttons["Done"].tap()
        app.terminate()
        app.launchArguments = ["--qa-library"]
        app.launch()
        listen.tap()
        openVoiceSelection()
        XCTAssertTrue(choice.isSelected)
        deviceDefault.tap()
        app.buttons["Apply"].tap()
        openVoiceSelection()
        XCTAssertTrue(deviceDefault.isSelected)
    }

    @MainActor func testMissingVoiceCanContinueReadingAtTheSelectedPassage() async throws {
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
        func replace(in path: String, _ old: String, with replacement: String) async throws {
            let entries = try await archive.entries()
            let entry = try XCTUnwrap(entries.first { $0.path == path })
            let file = folder.appendingPathComponent(URL(fileURLWithPath: path).lastPathComponent)
            _ = try await archive.extract(entry, to: file)
            let xml = try String(contentsOf: file, encoding: .utf8)
            XCTAssertTrue(xml.contains(old))
            let data = Data(xml.replacingOccurrences(of: old, with: replacement).utf8)
            try await archive.remove(entry)
            try await archive.addEntry(with: path, type: .file, uncompressedSize: Int64(data.count)) { start, length in
                data.subdata(in: Int(start)..<(Int(start) + length))
            }
        }
        try await replace(in: "OEBPS/content.opf", "<dc:language>en</dc:language>",
                          with: "<dc:language>qaa</dc:language>")
        let target = "In the morning, Mira unfolded the ticket."
        let firstLine = "The ferry left at dawn."
        let opening = String(repeating: "The ferry followed the bank past another landing, ", count: 60) + "then stopped."
        try await replace(in: "OEBPS/Text/ch2.xhtml", "<p>" + target,
                          with: "<p>" + firstLine + "</p><p>" + opening + "</p><p>" + target)
        app.launchArguments = ["--qa-library"]
        app.open(source)
        let ok = app.alerts["Import EPUB"].buttons["OK"]
        XCTAssertTrue(ok.waitForExistence(timeout: 15))
        ok.tap()
        let paragraph = app.webViews.descendants(matching: .staticText)
            .matching(NSPredicate(format: "label CONTAINS %@", target)).firstMatch
        app.buttons["shelf.read"].tap()
        let chapters = app.buttons["reader.chapters"]
        XCTAssertTrue(chapters.wait(for: \.isEnabled, toEqual: true, timeout: 15))
        chapters.tap()
        app.tapReaderOption("The morning ticket")
        let chapterOpening = app.webViews.staticTexts[firstLine]
        XCTAssertTrue(chapterOpening.wait(for: \.isHittable, toEqual: true, timeout: 15))
        XCTAssertFalse(paragraph.isHittable, "The target should be below the fold at the chapter opening")
        app.buttons["Done"].tap()
        let listen = app.buttons["shelf.listen"]
        XCTAssertTrue(listen.waitForExistence(timeout: 10))
        let shelfToggle = app.buttons["shelf.current-playback"]
        shelfToggle.tap()
        let missingVoice = "No compatible device voice is installed for qaa."
        XCTAssertTrue(app.staticTexts[missingVoice].waitForExistence(timeout: 10))
        XCTAssertEqual(shelfToggle.label, "Play")
        listen.tap()
        XCTAssertTrue(app.staticTexts[missingVoice].waitForExistence(timeout: 10))
        let next = app.buttons["Next passage"]
        let current = app.buttons["player.currentPassage"]
        // The transcript loads rows lazily. A line can briefly disappear as
        // the long paragraph scrolls past, so advance only on a confirmed step.
        func assertPassage(_ number: Int) {
            let label = NSPredicate(format: "label BEGINSWITH %@", "Passage \(number) of ")
            XCTAssertTrue(app.staticTexts.matching(label).firstMatch.waitForExistence(timeout: 5))
        }
        assertPassage(1)
        // Three sentences in the first chapter and two before the target in the second.
        for number in 2...6 {
            XCTAssertTrue(next.isEnabled)
            next.tap()
            assertPassage(number)
        }
        XCTAssertTrue(current.wait(for: \.label, toEqual: target, timeout: 6))
        XCTAssertTrue(current.isSelected)
        let fallback = app.buttons["Continue reading"]
        XCTAssertTrue(fallback.wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertGreaterThanOrEqual(fallback.frame.height, 43.5)
        fallback.tap()
        XCTAssertTrue(paragraph.wait(for: \.isHittable, toEqual: true, timeout: 20))
        XCTAssertTrue(app.buttons["reader.readHere"].wait(for: \.isEnabled, toEqual: true, timeout: 10))
        app.buttons["Done"].tap()
        XCTAssertTrue(listen.waitForExistence(timeout: 10))
        listen.tap()
        XCTAssertTrue(current.wait(for: \.label, toEqual: target, timeout: 10))
        app.buttons["Device voice"].tap()
        XCTAssertTrue(app.staticTexts["No compatible voices are installed for qaa."].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["Apply"].exists)
        XCTAssertEqual(app.buttons.matching(identifier: "Continue reading").count, 1)
        app.buttons["Continue reading"].tap()
        XCTAssertTrue(paragraph.wait(for: \.isHittable, toEqual: true, timeout: 20))
        // Browse away without changing the saved audio position, then recover inside the reader.
        chapters.tap()
        app.tapReaderOption("The last crossing")
        XCTAssertTrue(app.webViews.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "folded ticket"))
            .firstMatch.wait(for: \.isHittable, toEqual: true, timeout: 15))
        chapters.tap()
        app.buttons["Audio controls"].tap()
        app.buttons["Device voice"].tap()
        XCTAssertTrue(app.staticTexts["No compatible voices are installed for qaa."].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["Apply"].exists)
        app.buttons["Continue reading"].tap()
        XCTAssertTrue(paragraph.wait(for: \.isHittable, toEqual: true, timeout: 20))
        XCTAssertTrue(app.buttons["reader.readHere"].isEnabled)
        app.buttons["Done"].tap()
        XCTAssertTrue(listen.wait(for: \.isHittable, toEqual: true, timeout: 10))
    }

    @MainActor func testCurrentBookPlaysOnShelfAndReopensReaderWhileFiltered() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--qa-reset-library"]
        app.launch()
        app.buttons["shelf.demo"].tap()
        let results = app.navigationBars["Import Results"]
        XCTAssertTrue(results.waitForExistence(timeout: 20))
        results.buttons["Done"].tap()
        let book = app.buttons["shelf.current-book"]
        let playback = app.buttons["shelf.current-playback"]
        XCTAssertFalse(playback.exists)
        app.buttons["shelf.read"].tap()
        let chapters = app.buttons["reader.chapters"]
        XCTAssertTrue(chapters.wait(for: \.isEnabled, toEqual: true, timeout: 30))
        app.buttons["Done"].tap()
        XCTAssertTrue(book.waitForExistence(timeout: 10))
        app.terminate()
        app.launchArguments = ["--qa-library"]
        app.launch()
        XCTAssertTrue(book.waitForExistence(timeout: 15))
        XCTAssertEqual(book.label, "The Lantern Ferry")
        XCTAssertEqual(playback.label, "Play")
        XCTAssertGreaterThanOrEqual(playback.frame.height, 44)
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = "Current book on the Shelf"
        screenshot.lifetime = .keepAlways
        add(screenshot)

        playback.tap()
        XCTAssertTrue(playback.wait(for: \.label, toEqual: "Pause", timeout: 10))
        let saved = app.staticTexts["shelf.savedPassage"]
        let advanced = NSPredicate(format: "identifier == %@ AND label != %@", "shelf.savedPassage",
                                   "A folded ticket lay beneath the lantern.")
        XCTAssertTrue(app.staticTexts.matching(advanced).firstMatch.waitForExistence(timeout: 20))
        playback.tap()
        XCTAssertEqual(playback.label, "Play")
        let quote = saved.label
        XCTAssertFalse(quote.isEmpty)
        let search = app.textFields["Search your Shelf"]
        search.tap()
        search.typeText("No matching title")
        XCTAssertTrue(app.staticTexts["No matching books"].waitForExistence(timeout: 10))
        XCTAssertTrue(book.isHittable)
        book.tap()
        let passage = app.webViews.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", quote)).firstMatch
        XCTAssertTrue(passage.wait(for: \.isHittable, toEqual: true, timeout: 30))
        app.buttons["Done"].tap()
        XCTAssertTrue(playback.waitForExistence(timeout: 10))
        XCTAssertEqual(playback.label, "Play")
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
        let current = app.buttons["player.currentPassage"]
        XCTAssertEqual(current.label, "A folded ticket lay beneath the lantern.")
        next.tap()
        XCTAssertEqual(current.label, "From the far bank came the sound of a bell.")
        XCTAssertEqual(toggle.label, "Play")
        app.buttons["Done"].tap()
        XCTAssertTrue(listen.waitForExistence(timeout: 8))

        app.terminate()
        app.launchArguments = ["--qa-library"]
        app.launch()
        XCTAssertTrue(listen.waitForExistence(timeout: 10))
        listen.tap()
        XCTAssertTrue(current.wait(for: \.label, toEqual: "From the far bank came the sound of a bell.", timeout: 5))
        XCTAssertEqual(toggle.label, "Pause")
        app.buttons["Done"].tap()
        XCTAssertTrue(listen.waitForExistence(timeout: 8))
    }
}
