import ReadiumZIPFoundation
import XCTest

final class EPUBReaderTests: XCTestCase {
    @MainActor private func keepReaderScreen(_ name: String) {
        let screen = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        screen.name = name
        screen.lifetime = .keepAlways
        add(screen)
    }

    #if READER_QA && targetEnvironment(simulator)
    @MainActor func testRecoveringBookmarkOpensChosenChapterAndRestoresItAfterRelaunch() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--qa-reset-library"]
        app.launch()
        app.buttons["shelf.demo"].tap()
        let imported = app.navigationBars["Import Results"].buttons["Done"]
        XCTAssertTrue(imported.waitForExistence(timeout: 15))
        imported.tap()
        app.terminate()
        app.launchArguments = ["--qa-library", "--qa-unresolved-bookmark"]
        app.launch()
        let read = app.buttons["shelf.read"]
        XCTAssertTrue(read.waitForExistence(timeout: 15))
        read.tap()

        let opening = "A folded ticket lay beneath the lantern."
        let target = "In the morning, Mira unfolded the ticket."
        let menu = app.buttons["reader.chapters"]
        let bookmarks = app.navigationBars["Bookmarks"]
        let recovery = app.navigationBars["Recover passage"]
        let lost = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Recover saved bookmark")).firstMatch
        func openBookmarks() {
            XCTAssertTrue(menu.wait(for: \.isEnabled, toEqual: true, timeout: 20))
            menu.tap()
            app.tapReaderOption("Bookmarks")
            XCTAssertTrue(bookmarks.waitForExistence(timeout: 8))
        }
        openBookmarks()
        lost.tap()
        recovery.buttons["Cancel"].tap()
        XCTAssertTrue(recovery.waitForNonExistence(timeout: 8))
        XCTAssertTrue(lost.wait(for: \.isHittable, toEqual: true, timeout: 8))
        XCTAssertTrue(app.cells.staticTexts[opening].exists)
        bookmarks.buttons["Done"].tap()
        XCTAssertTrue(bookmarks.waitForNonExistence(timeout: 8))
        let openingPage = app.webViews.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", opening)).firstMatch
        XCTAssertTrue(openingPage.wait(for: \.isHittable, toEqual: true, timeout: 20))
        openBookmarks()
        lost.tap()
        app.buttons["The morning ticket"].tap()
        XCTAssertTrue(recovery.waitForNonExistence(timeout: 8))
        XCTAssertTrue(bookmarks.waitForNonExistence(timeout: 8))
        let page = app.webViews.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", target)).firstMatch
        XCTAssertTrue(page.wait(for: \.isHittable, toEqual: true, timeout: 20))
        XCTAssertTrue(app.buttons["reader.jumpBack"].wait(for: \.isEnabled, toEqual: true, timeout: 10))
        app.buttons["Done"].tap()
        let saved = app.staticTexts["shelf.savedPassage"]
        XCTAssertTrue(saved.wait(for: \.label, toEqual: target, timeout: 10))
        app.terminate()
        app.launchArguments = ["--qa-library"]
        app.launch()
        XCTAssertTrue(saved.wait(for: \.label, toEqual: target, timeout: 15))
        read.tap()
        XCTAssertTrue(page.wait(for: \.isHittable, toEqual: true, timeout: 20))
        openBookmarks()
        let repaired = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@ AND label CONTAINS %@",
                                                         "bookmarks.passage.", target)).firstMatch
        XCTAssertTrue(repaired.waitForExistence(timeout: 8))
        XCTAssertFalse(lost.exists)
    }
    #endif

    @MainActor func testShelfAndRenderedReaderAtAccessibilityExtraLarge() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--qa-reset-library", "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryL"]
        app.launch()
        let heading = app.staticTexts["Your first book"]
        XCTAssertTrue(heading.waitForExistence(timeout: 15))
        let standardHeight = heading.frame.height
        app.terminate()
        app.launchArguments = ["--qa-library", "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXL"]
        app.launch()
        XCTAssertTrue(heading.waitForExistence(timeout: 15))
        XCTAssertGreaterThan(heading.frame.height, standardHeight)
        XCTAssertTrue(app.buttons["shelf.import"].wait(for: \.isHittable, toEqual: true, timeout: 15))
        try app.performAccessibilityAudit(for: [.contrast, .dynamicType, .hitRegion, .textClipped])

        func reveal(_ button: XCUIElement) {
            for _ in 0..<6 where !button.isHittable { app.scrollViews.firstMatch.swipeUp() }
            XCTAssertTrue(button.isHittable)
        }
        let demo = app.buttons["shelf.demo"]
        reveal(demo)
        demo.tap()
        let done = app.navigationBars["Import Results"].buttons["Done"]
        XCTAssertTrue(done.waitForExistence(timeout: 15))
        done.tap()
        let readHere = app.buttons["reader.readHere"]
        func openReader() {
            let read = app.buttons["shelf.read"]
            reveal(read)
            read.tap()
            XCTAssertTrue(readHere.wait(for: \.isEnabled, toEqual: true, timeout: 30))
        }
        openReader()
        let prose = app.webViews.staticTexts.matching(
            NSPredicate(format: "label CONTAINS %@", "A folded ticket lay beneath the lantern.")
        ).firstMatch
        XCTAssertTrue(prose.wait(for: \.isHittable, toEqual: true, timeout: 30))
        try app.performAccessibilityAudit(for: [.contrast, .dynamicType, .textClipped])

        // The audit cycles content sizes. Exercise transport in a fresh reader at the requested size.
        app.terminate()
        app.launch()
        openReader()
        let listen = app.buttons["reader.listenHere"]
        listen.tap()
        let transport = app.buttons["reader.toggle"]
        XCTAssertTrue(transport.wait(for: \.label, toEqual: "Pause", timeout: 15))
        XCTAssertTrue(readHere.wait(for: \.isEnabled, toEqual: true, timeout: 15))
        XCTAssertTrue(listen.isHittable)
        XCTAssertTrue(readHere.isHittable)
        readHere.tap()
        XCTAssertTrue(transport.wait(for: \.label, toEqual: "Resume", timeout: 10))
        app.buttons["Done"].tap()
        XCTAssertTrue(app.buttons["shelf.import"].waitForExistence(timeout: 10))
    }

    @MainActor func testReadAndBrowseWithoutMovingNarration() {
        checkReader(demo: "shelf.demo", firstChapter: "The last crossing", opening: "A folded ticket lay beneath the lantern.",
                    chapter: "The morning ticket", passage: "In the morning, Mira unfolded the ticket.")
    }

    @MainActor func testReadJapaneseEdition() {
        checkReader(demo: "shelf.demo.japanese", firstChapter: "最後の渡し", opening: "折り畳んだ切符があった",
                    chapter: "朝の切符", passage: "翌朝、ミラは切符の裏を見た")
    }

    @MainActor func testTapRenderedSentenceStartsNarrationAtThatOccurrence() async throws {
        let sentence = "Orchid petals floated " + String(repeating: "past the ferry and ", count: 12) + "out to sea."
        let app = try await openMarkerReader(secondChapterOpening: sentence,
                                             firstChapter: "<p>First landing.</p><p>\(sentence)</p>")
        let chapters = app.buttons["reader.chapters"]
        XCTAssertTrue(chapters.wait(for: \.isEnabled, toEqual: true, timeout: 15))
        chapters.tap()
        app.tapReaderOption("The morning ticket")
        XCTAssertTrue(app.webViews.staticTexts["The boat landed."].waitForExistence(timeout: 15))
        let text = app.webViews.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Orchid petals")).firstMatch
        XCTAssertTrue(text.wait(for: \.isHittable, toEqual: true, timeout: 10))
        text.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: 8, dy: 10)).tap()
        let transport = app.buttons["reader.toggle"]
        XCTAssertTrue(transport.wait(for: \.label, toEqual: "Pause", timeout: 8))
        XCTAssertEqual(transport.value as? String, sentence)
        XCTAssertTrue((app.staticTexts["reader.narrationPassage"].value as? String)?.hasPrefix("Passage 3 of ") == true)
        transport.tap()
        app.buttons["reader.jumpBack"].tap()
        XCTAssertTrue(app.buttons["reader.jumpBack"].waitForNonExistence(timeout: 10))
        XCTAssertEqual(transport.value as? String, "First landing.")
    }

    @MainActor func testListenFromHereUsesTheNativeTextSelection() async throws {
        let sentence = "Orchid petals floated " + String(repeating: "past the ferry and ", count: 16) + "out to sea."
        let app = try await openMarkerReader(secondChapterOpening: sentence,
                                             firstChapter: "<p>First landing.</p><p>\(sentence)</p><p>Final landing.</p>")
        let chapters = app.buttons["reader.chapters"]
        XCTAssertTrue(chapters.wait(for: \.isEnabled, toEqual: true, timeout: 15))
        chapters.tap()
        app.tapReaderOption("The morning ticket")
        let morning = app.webViews.staticTexts["The boat landed."]
        XCTAssertTrue(morning.waitForExistence(timeout: 15))
        let text = app.webViews.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Orchid petals")).firstMatch
        XCTAssertTrue(text.wait(for: \.isHittable, toEqual: true, timeout: 10))
        text.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: 20, dy: 10)).press(forDuration: 1)
        let action = app.menuItems["Listen from here"]
        XCTAssertTrue(action.waitForExistence(timeout: 8))
        action.tap()
        let transport = app.buttons["reader.toggle"]
        XCTAssertTrue(transport.wait(for: \.label, toEqual: "Pause", timeout: 10))
        XCTAssertEqual(transport.value as? String, sentence)
        XCTAssertTrue((app.staticTexts["reader.narrationPassage"].value as? String)?.hasPrefix("Passage 4 of ") == true)
        transport.tap()
        let back = app.buttons["reader.jumpBack"]
        back.tap()
        XCTAssertTrue(back.waitForNonExistence(timeout: 10))
        XCTAssertEqual(transport.value as? String, "First landing.")
    }

    @MainActor func testHideAndShowControlsPreservesPlaybackAndBrowsing() async throws {
        let app = try await openMarkerReader(longFirstMarker: true)
        let menu = app.buttons["reader.chapters"]
        let restore = app.buttons["reader.show-controls"]
        let listen = app.buttons["reader.listenHere"]
        let toggle = app.buttons["reader.toggle"]
        let caption = app.staticTexts["reader.narrationPassage"]
        let page = app.webViews.firstMatch

        func hide() {
            XCTAssertTrue(menu.wait(for: \.isEnabled, toEqual: true, timeout: 10))
            menu.tap()
            app.buttons["Hide controls"].tap()
            XCTAssertTrue(restore.wait(for: \.isHittable, toEqual: true, timeout: 10))
            XCTAssertEqual(restore.label, "Show controls")
            XCTAssertGreaterThanOrEqual(restore.frame.width, 44)
            XCTAssertGreaterThanOrEqual(restore.frame.height, 44)
            for control in [menu, listen, toggle, caption, app.buttons["reader.readHere"], app.buttons["reader.follow"]] {
                XCTAssertFalse(control.exists && control.isHittable)
            }
        }

        XCTAssertTrue(listen.wait(for: \.isEnabled, toEqual: true, timeout: 15))
        listen.tap()
        XCTAssertTrue(toggle.wait(for: \.label, toEqual: "Pause", timeout: 10))
        hide()
        restore.tap()
        XCTAssertTrue(toggle.wait(for: \.label, toEqual: "Pause", timeout: 10))
        toggle.tap()
        XCTAssertTrue(toggle.wait(for: \.label, toEqual: "Resume", timeout: 10))
        let sentence = try XCTUnwrap(toggle.value as? String)
        let position = try XCTUnwrap(caption.value as? String)
        XCTAssertEqual(caption.label, sentence)
        keepReaderScreen("Reader following a long sentence")
        page.swipeUp()
        page.swipeUp()
        let browsed = try visibleMarkers(in: app)
        XCTAssertFalse(browsed.isEmpty)
        XCTAssertFalse(browsed.contains(sentence))
        let marker = browsed[browsed.count / 2]
        hide()
        XCTAssertTrue(try visibleMarkers(in: app).contains(marker))
        restore.tap()
        XCTAssertTrue(restore.waitForNonExistence(timeout: 5))
        XCTAssertTrue(try visibleMarkers(in: app).contains(marker))
        XCTAssertEqual(toggle.label, "Resume")
        XCTAssertEqual(toggle.value as? String, sentence)
        XCTAssertEqual(caption.value as? String, position)
        XCTAssertTrue(app.buttons["reader.follow"].isEnabled)
        keepReaderScreen("Reader browsing away from narration")
        app.buttons["Done"].tap()
        XCTAssertTrue(app.buttons["shelf.read"].waitForExistence(timeout: 10))
    }

    @MainActor func testReaderNarrationControlsKeepTheSamePassageOnInkAfterRotation() async throws {
        let device = XCUIDevice.shared
        let original = device.orientation
        defer { device.orientation = original.isValidInterfaceOrientation ? original : .portrait }
        device.orientation = .portrait
        let app = try await openMarkerReader(longFirstMarker: true, automaticFollow: true,
                                             launchArguments: ["-reading.theme", "ink", "-reading.layout", "single"])
        let listen = app.buttons["reader.listenHere"]
        let read = app.buttons["reader.readHere"]
        let toggle = app.buttons["reader.toggle"]
        let follow = app.buttons["reader.follow"]
        let passage = app.staticTexts["reader.narrationPassage"]
        XCTAssertTrue(listen.wait(for: \.isEnabled, toEqual: true, timeout: 15))
        listen.tap()
        XCTAssertTrue(toggle.wait(for: \.label, toEqual: "Pause", timeout: 10))
        toggle.tap()
        XCTAssertTrue(toggle.wait(for: \.label, toEqual: "Resume", timeout: 10))
        let quote = try XCTUnwrap(toggle.value as? String)
        let position = try XCTUnwrap(passage.value as? String)
        let window = app.windows.containing(.button, identifier: "reader.toggle").firstMatch
        for orientation in [UIDeviceOrientation.portrait, .landscapeLeft, .portrait] {
            device.orientation = orientation
            let laidOut = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                let bounds = window.frame
                return !bounds.isEmpty && (bounds.width > bounds.height) == orientation.isLandscape
            }, object: nil)
            await fulfillment(of: [laidOut], timeout: 10)
            XCTAssertTrue(listen.wait(for: \.isEnabled, toEqual: true, timeout: 10))
            for control in [read, toggle, listen, follow] {
                XCTAssertTrue(control.isHittable)
                XCTAssertGreaterThanOrEqual(control.frame.height, 43.5)
                XCTAssertGreaterThanOrEqual(control.frame.width, 43.5)
                XCTAssertTrue(window.frame.contains(control.frame))
            }
            XCTAssertFalse(read.frame.intersects(toggle.frame))
            XCTAssertFalse(listen.frame.intersects(toggle.frame))
            XCTAssertEqual(read.label, "Read Here")
            XCTAssertEqual(listen.label, "Listen Here")
            XCTAssertEqual(passage.label, quote)
            XCTAssertEqual(passage.value as? String, position)
            XCTAssertEqual(toggle.label, "Resume")
            XCTAssertGreaterThan(app.webViews.firstMatch.frame.height, 80)
            keepReaderScreen(orientation.isLandscape ? "Reader on Ink in landscape" : "Reader on Ink in portrait")
        }
        toggle.tap()
        XCTAssertTrue(toggle.wait(for: \.label, toEqual: "Pause", timeout: 6))
        toggle.tap()
    }

    @MainActor func testHideAndShowControlsKeepsDeepVerticalPassageVisible() async throws {
        let app = try await openMarkerReader(vertical: true)
        let menu = app.buttons["reader.chapters"]
        XCTAssertTrue(menu.wait(for: \.isEnabled, toEqual: true, timeout: 15))
        menu.tap()
        app.tapReaderOption("Find in book")
        let query = app.textFields["find.query"]
        query.tap()
        query.typeText("Marker 70\n")
        let result = app.buttons["find.passage.69"]
        XCTAssertTrue(result.waitForExistence(timeout: 10))
        result.tap()
        XCTAssertTrue(app.navigationBars["Find in book"].waitForNonExistence(timeout: 10))
        let target = app.webViews.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Marker 70 ")).firstMatch
        XCTAssertTrue(target.wait(for: \.isHittable, toEqual: true, timeout: 15))
        XCTAssertGreaterThan(target.frame.height, target.frame.width)
        menu.tap()
        app.buttons["Hide controls"].tap()
        let restore = app.buttons["reader.show-controls"]
        XCTAssertTrue(restore.wait(for: \.isHittable, toEqual: true, timeout: 10))
        XCTAssertTrue(try visibleMarkers(in: app).contains { $0.hasPrefix("Marker 70 ") })
        restore.tap()
        XCTAssertTrue(menu.wait(for: \.isHittable, toEqual: true, timeout: 10))
        XCTAssertTrue(try visibleMarkers(in: app).contains { $0.hasPrefix("Marker 70 ") })
    }

    @MainActor func testThemeSelectionKeepsBrowsedPassageAndPersistsOnRelaunch() async throws {
        let app = try await openMarkerReader()
        let options = app.buttons["reader.chapters"]
        let theme = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Theme")).firstMatch
        func openOptions() {
            XCTAssertTrue(options.wait(for: \.isEnabled, toEqual: true, timeout: 15))
            options.tap()
            XCTAssertTrue(theme.waitForExistence(timeout: 5))
        }
        openOptions()
        theme.tap()
        app.buttons["Paper"].tap()
        XCTAssertTrue(options.wait(for: \.isEnabled, toEqual: true, timeout: 15))
        keepReaderScreen("Reader on Paper")
        app.webViews.firstMatch.swipeUp()
        app.webViews.firstMatch.swipeUp()
        let markers = try visibleMarkers(in: app)
        XCTAssertFalse(markers.isEmpty)
        XCTAssertFalse(markers.contains { $0.hasPrefix("Marker 1 ") })
        let middle = markers[markers.count / 2]
        openOptions()
        theme.tap()
        app.buttons["Sepia"].tap()
        XCTAssertTrue(try visibleMarkers(in: app).contains(middle))
        keepReaderScreen("Reader on Sepia")

        app.terminate()
        app.launch()
        app.buttons["shelf.read"].tap()
        openOptions()
        XCTAssertTrue(theme.label.contains("Sepia"))
        theme.tap()
        app.buttons["Follow system"].tap()
        openOptions()
        XCTAssertTrue(theme.label.contains("Follow system"))
    }

    @MainActor func testTextSizeChangesRenderedProseAndPersistsUntilReset() async throws {
        let app = try await openMarkerReader(fixedParagraphSize: true)
        let menu = app.buttons["reader.chapters"]
        let size = app.staticTexts["reader.text-size"]
        func openSize() {
            XCTAssertTrue(menu.wait(for: \.isEnabled, toEqual: true, timeout: 15))
            menu.tap()
            app.buttons["Text size"].tap()
            XCTAssertTrue(size.waitForExistence(timeout: 10))
        }

        openSize()
        app.buttons["Reset text size"].tap()
        app.buttons["Apply"].tap()
        menu.tap()
        app.tapReaderOption("Find in book")
        let query = app.textFields["find.query"]
        query.tap()
        query.typeText("Marker 70\n")
        let result = app.buttons["find.passage.69"]
        XCTAssertTrue(result.waitForExistence(timeout: 10))
        result.tap()
        let paragraph = app.webViews.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Marker 70 ")).firstMatch
        XCTAssertTrue(paragraph.wait(for: \.isHittable, toEqual: true, timeout: 15))
        let originalHeight = paragraph.frame.height
        openSize()
        for _ in 0..<3 { app.buttons["Increase text size"].tap() }
        XCTAssertEqual(size.label, "130%")
        app.buttons["Apply"].tap()
        XCTAssertTrue(paragraph.wait(for: \.isHittable, toEqual: true, timeout: 10))
        XCTAssertGreaterThan(paragraph.frame.height, originalHeight * 1.15)
        app.terminate()
        app.launch()
        app.buttons["shelf.read"].tap()
        XCTAssertTrue(paragraph.wait(for: \.isHittable, toEqual: true, timeout: 15))
        XCTAssertGreaterThan(paragraph.frame.height, originalHeight * 1.15)

        openSize()
        XCTAssertEqual(size.label, "130%")
        app.buttons["Reset text size"].tap()
        app.buttons["Cancel"].tap()
        openSize()
        XCTAssertEqual(size.label, "130%")
        app.buttons["Reset text size"].tap()
        XCTAssertEqual(size.label, "100%")
        app.buttons["Apply"].tap()
        XCTAssertTrue(paragraph.wait(for: \.isHittable, toEqual: true, timeout: 10))
        XCTAssertEqual(paragraph.frame.height, originalHeight, accuracy: 2)
    }

    @MainActor func testTextSizeKeepsActiveFollowAndDetachedBrowsing() async throws {
        try await checkTextReflow(option: "Text size")
    }

    @MainActor func testLineSpacingKeepsActiveFollowAndPersistsAfterBrowsing() async throws {
        try await checkTextReflow(option: "Line spacing", persisted: ("reader.line-spacing", "1.6×", "1.5×"))
    }

    @MainActor func testPageMarginsKeepActiveFollowAndPersistAfterBrowsing() async throws {
        try await checkTextReflow(option: "Page margins", persisted: ("reader.page-margins", "24 pt", "20 pt"))
    }

    @MainActor func testTypefaceKeepsFollowAndRestoresTheSavedChoice() async throws {
        try await checkTextReflow(option: "Typeface")
    }

    @MainActor private func checkTextReflow(option: String,
                                            persisted: (identifier: String, edited: String, reset: String)? = nil) async throws {
        let app = try await openMarkerReader(longFirstMarker: true)
        let menu = app.buttons["reader.chapters"]
        let toggle = app.buttons["reader.toggle"]
        let follow = app.buttons["reader.follow"]
        let resetButton = app.buttons["Reset " + option.lowercased()]
        let apply = app.buttons["Apply"]
        func edit(reset: Bool) {
            menu.tap()
            app.buttons[option].tap()
            XCTAssertTrue(apply.waitForExistence(timeout: 10))
            if option == "Typeface" {
                app.buttons[reset ? "Publisher’s font" : "Reader serif"].tap()
            } else {
                resetButton.tap()
                if !reset { app.buttons["Increase " + option.lowercased()].tap() }
            }
            apply.tap()
            XCTAssertTrue(apply.waitForNonExistence(timeout: 10))
        }

        // Choose the long first sentence explicitly. Listen Here can select a later, short sentence on a tall screen.
        XCTAssertTrue(menu.wait(for: \.isEnabled, toEqual: true, timeout: 15))
        if option == "Typeface" { edit(reset: true) }
        menu.tap()
        app.tapReaderOption("Find in book")
        let query = app.textFields["find.query"]
        query.tap()
        query.typeText("Marker 1 stands\n")
        let result = app.buttons["find.passage.0"]
        XCTAssertTrue(result.waitForExistence(timeout: 10))
        result.press(forDuration: 1)
        app.buttons["Listen from here"].tap()
        XCTAssertTrue(toggle.wait(for: \.label, toEqual: "Pause", timeout: 10))
        XCTAssertTrue((toggle.value as? String)?.hasPrefix("Marker 1 stands") == true)
        if follow.label == "Follow audio" { follow.tap() }
        XCTAssertTrue(follow.wait(for: \.label, toEqual: "Following audio", timeout: 10))
        edit(reset: false)
        XCTAssertEqual(toggle.label, "Pause")
        XCTAssertTrue(follow.wait(for: \.label, toEqual: "Following audio", timeout: 10))
        toggle.tap()
        XCTAssertTrue(toggle.wait(for: \.label, toEqual: "Resume", timeout: 10))
        let saved = try XCTUnwrap(toggle.value as? String)
        let page = app.webViews.firstMatch
        page.swipeUp()
        page.swipeUp()
        let browsed = try visibleMarkers(in: app)
        XCTAssertFalse(browsed.isEmpty)
        XCTAssertFalse(browsed.contains(saved))
        let marker = browsed[browsed.count / 2]
        edit(reset: true)
        XCTAssertEqual(toggle.label, "Resume")
        XCTAssertEqual(toggle.value as? String, saved)
        XCTAssertTrue(follow.isEnabled)
        XCTAssertTrue(try visibleMarkers(in: app).contains(marker))
        if persisted != nil || option == "Typeface" {
            edit(reset: false)
            app.terminate()
            app.launch()
            app.buttons["shelf.read"].tap()
            XCTAssertTrue(menu.wait(for: \.isEnabled, toEqual: true, timeout: 15))
            menu.tap()
            app.buttons[option].tap()
            func expectEditedAndSelectDefault() {
                if let persisted {
                    let value = app.staticTexts[persisted.identifier]
                    XCTAssertTrue(value.waitForExistence(timeout: 10))
                    XCTAssertEqual(value.label, persisted.edited)
                    resetButton.tap()
                    XCTAssertEqual(value.label, persisted.reset)
                } else {
                    let serif = app.buttons["Reader serif"]
                    XCTAssertTrue(serif.waitForExistence(timeout: 10))
                    XCTAssertTrue(serif.isSelected)
                    app.buttons["Publisher’s font"].tap()
                }
            }
            expectEditedAndSelectDefault()
            app.buttons["Cancel"].tap()
            menu.tap()
            app.buttons[option].tap()
            expectEditedAndSelectDefault()
            app.buttons["Apply"].tap()
            XCTAssertTrue(apply.waitForNonExistence(timeout: 10))
        }
    }

    @MainActor func testReadHereAfterLongSwipeResumesAtVisibleMarker() async throws {
        let app = try await openMarkerReader()
        let action = app.buttons["reader.readHere"]
        XCTAssertTrue(action.wait(for: \.isEnabled, toEqual: true, timeout: 15))
        let page = app.webViews.firstMatch
        page.swipeUp()
        page.swipeUp()
        let visible = try visibleMarkers(in: app)
        XCTAssertFalse(visible.isEmpty)
        XCTAssertFalse(visible.contains { $0.hasPrefix("Marker 1 ") })
        action.tap()
        app.buttons["Done"].tap()
        XCTAssertTrue(app.buttons["shelf.read"].waitForExistence(timeout: 10))
        app.terminate()
        app.launch()
        app.buttons["shelf.listen"].tap()
        let spoken = app.buttons["player.currentPassage"]
        XCTAssertTrue(spoken.waitForExistence(timeout: 10))
        XCTAssertTrue(spoken.isSelected)
        XCTAssertTrue(visible.contains(spoken.label), "Playback opened on \(spoken.label); visible before saving: \(visible)")
    }

    @MainActor func testActiveNarrationUsesTheBrowsedMarkerForReadAndListenHere() async throws {
        let app = try await openMarkerReader(twoSentences: true)
        let listen = app.buttons["reader.listenHere"]
        let read = app.buttons["reader.readHere"]
        let toggle = app.buttons["reader.toggle"]
        let caption = app.staticTexts["reader.narrationPassage"]
        // The second sentence repeats verbatim, so its text alone cannot identify the marker.
        func reportsVisibleMarker(_ paragraphs: [String]) -> Bool {
            let label = caption.label
            let value = caption.value as? String ?? ""
            let fields = value.split(separator: " ")
            guard fields.count == 4, let passage = Int(fields[1]) else { return false }
            return paragraphs.contains { $0.hasPrefix("Marker \((passage + 1) / 2) ") && $0.contains(label) }
        }
        let page = app.webViews.firstMatch
        XCTAssertTrue(listen.wait(for: \.isEnabled, toEqual: true, timeout: 15))
        listen.tap()
        XCTAssertTrue(toggle.wait(for: \.label, toEqual: "Pause", timeout: 10))

        page.swipeUp()
        page.swipeUp()
        let forward = try visibleMarkers(in: app)
        XCTAssertTrue(app.buttons["reader.follow"].isEnabled, "A pan detaches the visible page from narration")
        XCTAssertFalse(forward.isEmpty)
        XCTAssertFalse(reportsVisibleMarker(forward), "Browse away from the playing marker before choosing Read Here")
        read.tap()
        XCTAssertTrue(toggle.wait(for: \.label, toEqual: "Resume", timeout: 10))
        XCTAssertTrue(reportsVisibleMarker(forward), "Paused on \(caption.label); visible: \(forward)")

        toggle.tap()
        XCTAssertTrue(toggle.wait(for: \.label, toEqual: "Pause", timeout: 10))
        page.swipeDown()
        page.swipeDown()
        let backward = try visibleMarkers(in: app)
        XCTAssertFalse(backward.isEmpty)
        XCTAssertFalse(reportsVisibleMarker(backward), "Browse away from the playing marker before choosing Listen Here")
        listen.tap()
        let deadline = ContinuousClock.now + .seconds(10)
        while !reportsVisibleMarker(backward) && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertTrue(reportsVisibleMarker(backward), "Playing \(caption.label); visible: \(backward)")
        XCTAssertEqual(toggle.label, "Pause")
        toggle.tap()
        XCTAssertTrue(toggle.wait(for: \.label, toEqual: "Resume", timeout: 10))
        let paused = caption.value as? String
        app.buttons["reader.chapters"].tap()
        app.tapReaderOption("The morning ticket")
        let otherChapter = app.webViews.staticTexts.matching(
            NSPredicate(format: "label CONTAINS %@", "In the morning, Mira unfolded the ticket.")
        ).firstMatch
        XCTAssertTrue(otherChapter.wait(for: \.isHittable, toEqual: true, timeout: 15))
        let follow = app.buttons["reader.follow"]
        XCTAssertTrue(follow.isEnabled)
        follow.tap()
        let marker = try XCTUnwrap(paused?.split(separator: " ").dropFirst().first.flatMap { Int($0) })
        let restored = app.webViews.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@",
                                                                      "Marker \((marker + 1) / 2) ")).firstMatch
        XCTAssertTrue(restored.wait(for: \.isHittable, toEqual: true, timeout: 15))
        XCTAssertEqual(caption.value as? String, paused)
        XCTAssertEqual(toggle.label, "Resume")
        app.buttons["Done"].tap()
        XCTAssertTrue(app.buttons["shelf.read"].waitForExistence(timeout: 10))
    }

    @MainActor func testJumpBackRestoresTheSavedSentenceWithoutAPlayer() async throws {
        let app = try await openMarkerReader()
        let back = app.buttons["reader.jumpBack"]
        let read = app.buttons["reader.readHere"]
        XCTAssertTrue(read.wait(for: \.isEnabled, toEqual: true, timeout: 15))
        XCTAssertFalse(back.exists)
        app.buttons["reader.chapters"].tap()
        app.tapReaderOption("The morning ticket")
        let morning = app.webViews.staticTexts.matching(NSPredicate(format: "label CONTAINS %@",
                                                                    "In the morning, Mira unfolded the ticket.")).firstMatch
        XCTAssertTrue(morning.wait(for: \.isHittable, toEqual: true, timeout: 15))
        XCTAssertFalse(back.exists)
        XCTAssertNotEqual(read.value as? String, "Saved")
        let saved = app.buttons.matching(identifier: "reader.readHere").matching(NSPredicate(format: "value == %@", "Saved")).firstMatch
        read.tap()
        XCTAssertTrue(saved.waitForExistence(timeout: 5))
        XCTAssertEqual(read.label, "Read Here")
        keepReaderScreen("Read Here confirms a saved position")
        XCTAssertTrue(back.wait(for: \.isEnabled, toEqual: true, timeout: 10))
        XCTAssertTrue(saved.waitForNonExistence(timeout: 6))
        read.tap() // Selecting the same sentence keeps the previous return point.
        XCTAssertTrue(saved.waitForExistence(timeout: 5))
        XCTAssertTrue(back.isEnabled)
        back.tap()
        XCTAssertTrue(back.waitForNonExistence(timeout: 10))
        XCTAssertNotEqual(read.value as? String, "Saved")
        XCTAssertTrue(try visibleMarkers(in: app).contains { $0.hasPrefix("Marker 1 ") })
        XCTAssertFalse(app.buttons["reader.toggle"].exists)
        app.buttons["Done"].tap()
        app.terminate()
        app.launch()
        app.buttons["shelf.listen"].tap()
        let first = app.buttons["player.currentPassage"]
        XCTAssertTrue(first.waitForExistence(timeout: 10))
        XCTAssertTrue(first.isSelected)
        XCTAssertTrue(first.label.hasPrefix("Marker 1 "))
    }

    @MainActor func testJumpBackAfterListenHereReplacesThePreviousReturnPoint() async throws {
        // Keep the selected sentence speaking while XCTest checks the return point on a tall screen.
        let opening = "Mira unfolded the ticket" + String(repeating: " and watched the returning ferry", count: 55) + "."
        let app = try await openMarkerReader(secondChapterOpening: opening)
        let listen = app.buttons["reader.listenHere"]
        let toggle = app.buttons["reader.toggle"]
        let caption = app.staticTexts["reader.narrationPassage"]
        XCTAssertTrue(listen.wait(for: \.isEnabled, toEqual: true, timeout: 15))
        app.webViews.firstMatch.swipeUp()
        app.webViews.firstMatch.swipeUp()
        listen.tap()
        XCTAssertTrue(toggle.wait(for: \.label, toEqual: "Pause", timeout: 10))
        toggle.tap()
        XCTAssertTrue(toggle.wait(for: \.label, toEqual: "Resume", timeout: 10))
        let previous = caption.label
        let ordinal = try XCTUnwrap(caption.value as? String)
        XCTAssertFalse(previous.hasPrefix("Marker 1 "))
        app.buttons["reader.chapters"].tap()
        app.tapReaderOption("The morning ticket")
        let morning = app.webViews.staticTexts.matching(NSPredicate(format: "label == %@", opening)).firstMatch
        XCTAssertTrue(morning.wait(for: \.isHittable, toEqual: true, timeout: 15))
        listen.tap()
        XCTAssertTrue(toggle.wait(for: \.label, toEqual: "Pause", timeout: 10))
        XCTAssertEqual(caption.label, opening)
        XCTAssertNotEqual(caption.value as? String, ordinal)
        let back = app.buttons["reader.jumpBack"]
        back.tap()
        XCTAssertTrue(back.waitForNonExistence(timeout: 10))
        XCTAssertEqual(toggle.label, "Resume")
        XCTAssertEqual(caption.value as? String, ordinal)
        XCTAssertEqual(caption.label, previous)
        XCTAssertTrue(try visibleMarkers(in: app).contains(previous))
    }

    @MainActor func testBookmarkUsesCommittedSentenceAndSurvivesRelaunch() async throws {
        let app = try await openMarkerReader(longFirstMarker: true)
        let chapters = app.buttons["reader.chapters"]
        func openBookmarks() {
            XCTAssertTrue(chapters.wait(for: \.isEnabled, toEqual: true, timeout: 15))
            chapters.tap()
            app.tapReaderOption("Bookmarks")
        }
        let morning = app.webViews.staticTexts.matching(NSPredicate(format: "label CONTAINS %@",
                                                                    "In the morning, Mira unfolded the ticket.")).firstMatch
        XCTAssertTrue(chapters.wait(for: \.isEnabled, toEqual: true, timeout: 15))
        chapters.tap()
        app.tapReaderOption("The morning ticket")
        XCTAssertTrue(morning.wait(for: \.isHittable, toEqual: true, timeout: 15))
        openBookmarks()
        XCTAssertTrue(app.staticTexts["No bookmarks"].exists)
        let preview = app.buttons["bookmarks.current-passage"]
        let quote = preview.label
        XCTAssertTrue(quote.hasPrefix("Marker 1 ") && quote.hasSuffix("and watch the tide."))
        preview.tap()
        let passage = app.navigationBars["Passage"]
        XCTAssertTrue(passage.waitForExistence(timeout: 5))
        let fullPassage = app.staticTexts.matching(NSPredicate(format: "label == %@", quote)).firstMatch
        XCTAssertTrue(fullPassage.waitForExistence(timeout: 5), "The full sentence remains available from its preview")
        passage.buttons.firstMatch.tap()
        XCTAssertTrue(app.navigationBars["Bookmarks"].waitForExistence(timeout: 5))
        let add = app.buttons["bookmarks.add"]
        add.tap()
        let first = app.buttons["bookmarks.passage.0"]
        XCTAssertTrue(first.waitForExistence(timeout: 5))
        XCTAssertTrue(first.label.contains("Marker 1 "))
        XCTAssertFalse(add.isEnabled)
        app.navigationBars["Bookmarks"].buttons["Done"].tap()
        app.buttons["reader.readHere"].tap()
        XCTAssertTrue(app.buttons["reader.jumpBack"].wait(for: \.isEnabled, toEqual: true, timeout: 10))
        app.buttons["Done"].tap()
        app.terminate()
        app.launch()
        app.buttons["shelf.read"].tap()
        XCTAssertTrue(morning.wait(for: \.isHittable, toEqual: true, timeout: 15))
        openBookmarks()
        first.tap()
        let back = app.buttons["reader.jumpBack"]
        XCTAssertTrue(back.wait(for: \.isEnabled, toEqual: true, timeout: 15))
        XCTAssertTrue(try visibleMarkers(in: app).contains { $0.hasPrefix("Marker 1 ") })
        XCTAssertFalse(app.buttons["reader.toggle"].exists)
        back.tap()
        XCTAssertTrue(back.waitForNonExistence(timeout: 10))
        XCTAssertTrue(morning.isHittable)

        openBookmarks()
        first.press(forDuration: 1)
        app.buttons["Listen from here"].tap()
        let toggle = app.buttons["reader.toggle"]
        XCTAssertTrue(toggle.wait(for: \.label, toEqual: "Pause", timeout: 10))
        let caption = app.staticTexts["reader.narrationPassage"]
        XCTAssertTrue(caption.label.hasPrefix("Marker 1 "))
        XCTAssertTrue((caption.value as? String)?.hasPrefix("Passage 1 of ") == true)
        // Browse away while that long bookmarked sentence is still playing.
        chapters.tap()
        app.tapReaderOption("The morning ticket")
        XCTAssertTrue(morning.wait(for: \.isHittable, toEqual: true, timeout: 15))
        openBookmarks()
        let savedRowCenter = first.frame.midY
        XCTAssertFalse(add.isEnabled, "The audible sentence is already bookmarked")
        first.swipeLeft()
        let remove = app.buttons["Remove bookmark"]
        XCTAssertTrue(remove.waitForExistence(timeout: 10))
        XCTAssertTrue(add.wait(for: \.isEnabled, toEqual: true, timeout: 90),
                      "Narration must advance to an unbookmarked sentence with the swipe action open")
        XCTAssertEqual(first.frame.midY, savedRowCenter, accuracy: 2,
                       "A new current sentence must keep the saved row under the user's finger")
        remove.tap()
        XCTAssertTrue(app.staticTexts["No bookmarks"].waitForExistence(timeout: 5))
        app.navigationBars["Bookmarks"].buttons["Done"].tap()
        app.buttons["Done"].tap()
        app.terminate()
        app.launch()
        app.buttons["shelf.read"].tap()
        openBookmarks()
        XCTAssertTrue(app.staticTexts["No bookmarks"].exists)
    }

    @MainActor func testListenChapterSelectionPreservesPlaybackAndSavesTheOpeningSentence() async throws {
        let opening = "The morning ferry crossed the bay" + String(repeating: " and followed the shore", count: 35) + "."
        let app = try await openMarkerReader(markerCount: 3, longFirstMarker: true, secondChapterOpening: opening)
        XCTAssertTrue(app.buttons["reader.listenHere"].wait(for: \.isEnabled, toEqual: true, timeout: 15))
        app.buttons["Done"].tap()
        app.buttons["shelf.listen"].tap()
        let toggle = app.buttons["player.toggle"]
        let chapters = app.buttons["player.chapters"]
        let timer = app.buttons["player.sleep"]
        let current = app.buttons["player.currentPassage"]
        let sheet = app.navigationBars["Chapters"]
        func chooseChapter(_ title: String) {
            XCTAssertTrue(chapters.wait(for: \.isHittable, toEqual: true, timeout: 6))
            chapters.tap()
            XCTAssertTrue(sheet.waitForExistence(timeout: 6))
            app.buttons[title].tap()
            XCTAssertTrue(sheet.waitForNonExistence(timeout: 6))
            XCTAssertTrue(chapters.wait(for: \.isHittable, toEqual: true, timeout: 6))
            XCTAssertEqual(chapters.value as? String, title)
        }
        XCTAssertTrue(toggle.wait(for: \.label, toEqual: "Pause", timeout: 10))
        toggle.tap()
        chooseChapter("The morning ticket")
        XCTAssertTrue(current.wait(for: \.label, toEqual: opening, timeout: 6))
        XCTAssertTrue(current.isSelected)
        keepReaderScreen("Chapter selection with paused narration")
        XCTAssertEqual(toggle.label, "Play")
        timer.tap()
        app.buttons["15 minutes"].tap()
        toggle.tap()
        chooseChapter("The last crossing")
        XCTAssertTrue(current.label.hasPrefix("Marker 1 stands"))
        XCTAssertEqual(toggle.label, "Pause")
        XCTAssertEqual(timer.label, "Sleep timer · 15 min")
        toggle.tap()

        timer.tap()
        app.buttons["End of chapter"].tap()
        chooseChapter("The morning ticket")
        XCTAssertTrue(current.wait(for: \.label, toEqual: opening, timeout: 6))
        XCTAssertEqual(toggle.label, "Play")
        XCTAssertEqual(timer.label, "Sleep timer")
        app.buttons["Done"].tap()
        app.terminate()
        app.launch()
        app.buttons["shelf.listen"].tap()
        XCTAssertTrue(current.wait(for: \.label, toEqual: opening, timeout: 10))
        XCTAssertEqual(toggle.label, "Pause")
    }

    @MainActor func testReaderNightstandReturnsToTheInspectedArtOnlyPlate() async throws {
        let app = try await openMarkerReader(firstChapter: """
            <p>The ferry waits.</p>
            <figure><img src="../Images/landing.jpg" alt="Harbor ropes"/></figure>
            <p>The ferry departs.</p>
            """)
        let options = app.buttons["reader.chapters"]
        func choose(_ item: String) {
            XCTAssertTrue(options.wait(for: \.isEnabled, toEqual: true, timeout: 15))
            options.tap()
            app.tapReaderOption(item)
        }
        choose("Find in book")
        let field = app.textFields["find.query"]
        field.tap()
        field.typeText("ferry departs\n")
        app.buttons["find.passage.1"].tap()
        XCTAssertTrue(app.buttons["reader.jumpBack"].wait(for: \.isEnabled, toEqual: true, timeout: 15))
        choose("reader.layout")
        app.buttons["Art only"].tap()
        let inspect = app.buttons["Inspect"]
        XCTAssertTrue(inspect.wait(for: \.isHittable, toEqual: true, timeout: 15))
        inspect.tap()
        let zoom = app.buttons["Zoom in"]
        XCTAssertTrue(zoom.wait(for: \.isEnabled, toEqual: true, timeout: 10))
        zoom.tap()
        app.buttons["Audio controls"].tap()
        app.buttons["Nightstand"].tap()
        let screen = app.scrollViews["nightstand.scroll"]
        XCTAssertTrue(screen.buttons["player.toggle"].wait(for: \.label, toEqual: "Play", timeout: 10))
        screen.buttons["Exit nightstand"].tap()
        let audio = app.navigationBars["Audio controls"]
        XCTAssertTrue(audio.waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["reader.audio.position"].label.hasPrefix("Passage 2 of "))
        app.buttons["Device voice"].tap()
        XCTAssertTrue(app.buttons["voice.default"].waitForExistence(timeout: 10))
        app.buttons["Cancel"].tap()
        XCTAssertTrue(audio.waitForExistence(timeout: 10))
        audio.buttons["Done"].tap()
        XCTAssertTrue(app.buttons["Zoom out"].wait(for: \.isEnabled, toEqual: true, timeout: 10))
        XCTAssertTrue(app.buttons["Go to figure"].isHittable)
        XCTAssertFalse(app.webViews.firstMatch.exists)
    }

    @MainActor func testReaderVoicePreviewAndApplyShareTheNarrationSession() async throws {
        let app = try await openMarkerReader(longFirstMarker: true)
        let options = app.buttons["reader.chapters"]
        XCTAssertTrue(options.wait(for: \.isEnabled, toEqual: true, timeout: 15))
        options.tap()
        app.buttons["Audio controls"].tap()
        let entry = app.buttons["Device voice"]
        let toggle = app.buttons["player.toggle"]
        func openPicker() {
            let controls = app.scrollViews.containing(.button, identifier: "Nightstand").firstMatch
            for _ in 0..<3 where !entry.isHittable { controls.swipeUp() }
            entry.tap()
            XCTAssertTrue(app.navigationBars["Device voice"].waitForExistence(timeout: 10))
            XCTAssertFalse(toggle.isHittable)
        }
        openPicker()
        let deviceDefault = app.buttons["voice.default"]
        XCTAssertTrue(deviceDefault.isSelected)
        let first = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "voice.choice.")).firstMatch
        XCTAssertTrue(first.waitForExistence(timeout: 10))
        let choice = app.buttons[first.identifier]
        let preview = app.buttons["voice.preview." + first.identifier.dropFirst("voice.choice.".count)]
        choice.tap()
        preview.tap()
        XCTAssertTrue(preview.wait(for: \.label, toEqual: "Stop preview", timeout: 5))
        app.buttons["Cancel"].tap()
        XCTAssertTrue(toggle.wait(for: \.label, toEqual: "Play", timeout: 10))
        let passage = app.staticTexts["reader.audio.position"].label
        toggle.tap()
        openPicker()
        XCTAssertTrue(deviceDefault.isSelected)
        choice.tap()
        preview.tap()
        XCTAssertTrue(preview.wait(for: \.label, toEqual: "Stop preview", timeout: 5))
        app.buttons["Apply"].tap()
        XCTAssertTrue(toggle.wait(for: \.label, toEqual: "Pause", timeout: 10))
        XCTAssertEqual(app.staticTexts["reader.audio.position"].label, passage)
        toggle.tap()
        openPicker()
        XCTAssertTrue(choice.isSelected)
        deviceDefault.tap()
        app.buttons["Apply"].tap()
        openPicker()
        XCTAssertTrue(deviceDefault.isSelected)
        app.buttons["Cancel"].tap()
        XCTAssertTrue(toggle.wait(for: \.label, toEqual: "Play", timeout: 10))
    }

    @MainActor func testReaderNightstandKeepsPlaybackAndTimerAcrossRotation() async throws {
        let device = XCUIDevice.shared
        let original = device.orientation
        defer { device.orientation = original.isValidInterfaceOrientation ? original : .portrait }
        device.orientation = .portrait
        let app = try await openMarkerReader(longFirstMarker: true, automaticFollow: false,
                                             launchArguments: ["-reading.layout", "automatic"])
        let options = app.buttons["reader.chapters"]
        XCTAssertTrue(options.wait(for: \.isEnabled, toEqual: true, timeout: 15))
        options.tap()
        app.tapReaderOption("The morning ticket")
        let browsed = app.webViews.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Mira unfolded")).firstMatch
        XCTAssertTrue(browsed.wait(for: \.isHittable, toEqual: true, timeout: 15))
        options.tap()
        app.buttons["Audio controls"].tap()
        let enter = app.buttons["Nightstand"]
        XCTAssertTrue(enter.wait(for: \.isHittable, toEqual: true, timeout: 10))
        // Accessibility converts window coordinates to points and can introduce rounding error.
        XCTAssertGreaterThanOrEqual(enter.frame.height, 44 - 0.001)
        let audioSheet = app.navigationBars["Audio controls"]
        let closePane = app.buttons["Close audio controls"]
        let startsInSheet = audioSheet.exists
        let controlsWindow = app.windows.containing(.button, identifier: "Nightstand").firstMatch
        XCTAssertTrue(controlsWindow.exists)
        if controlsWindow.horizontalSizeClass == .compact && controlsWindow.frame.height > controlsWindow.frame.width {
            XCTAssertTrue(startsInSheet, "A compact portrait reader should open audio controls in a sheet.")
        }
        let portraitClose = startsInSheet ? audioSheet.buttons["Done"] : closePane
        XCTAssertTrue(portraitClose.isHittable)
        enter.tap()
        let screen = app.scrollViews["nightstand.scroll"]
        let nightstandWindow = app.windows.containing(.scrollView, identifier: "nightstand.scroll").firstMatch
        let toggle = screen.buttons["player.toggle"]
        let timer = screen.buttons["player.sleep"]
        let exit = screen.buttons["Exit nightstand"]
        func rotate(to orientation: UIDeviceOrientation) async {
            let previous = screen.frame.size
            device.orientation = orientation
            var lastFrame: CGRect?
            let laidOut = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                let previousSample = lastFrame
                lastFrame = nil
                guard device.orientation == orientation, nightstandWindow.exists else { return false }
                // The app and its rotated window can report different coordinate spaces on Duo.
                let window = nightstandWindow.frame
                let frame = screen.frame
                guard !frame.isEmpty, window.insetBy(dx: -1, dy: -1).contains(frame) else { return false }
                // An unfolded reader can already be wide before the device turns.
                if startsInSheet && ((window.width > window.height) != orientation.isLandscape || frame.size == previous) {
                    return false
                }
                lastFrame = frame
                return frame == previousSample
            }, object: nil)
            await fulfillment(of: [laidOut], timeout: 10)
        }
        func reveal(_ control: XCUIElement) {
            for _ in 0..<4 where !control.isHittable { screen.swipeUp() }
            XCTAssertTrue(control.isHittable)
        }
        XCTAssertTrue(toggle.wait(for: \.label, toEqual: "Play", timeout: 15))
        XCTAssertFalse(app.webViews.firstMatch.exists)
        toggle.tap()
        XCTAssertTrue(toggle.wait(for: \.label, toEqual: "Pause", timeout: 10))
        timer.tap()
        let fiveMinutes = screen.buttons["5 minutes"]
        reveal(fiveMinutes)
        fiveMinutes.tap()
        await rotate(to: .landscapeLeft)
        XCTAssertTrue(screen.waitForExistence(timeout: 10))
        reveal(timer)
        XCTAssertTrue(try XCTUnwrap(timer.value as? String).contains("minute"))
        reveal(exit)
        exit.tap()

        XCTAssertTrue(closePane.wait(for: \.isHittable, toEqual: true, timeout: 15))
        XCTAssertFalse(audioSheet.exists)
        let position = app.staticTexts["reader.audio.position"]
        XCTAssertTrue(position.waitForExistence(timeout: 15))
        XCTAssertTrue(position.label.hasPrefix("Passage 1 of "))
        let sharedToggle = app.buttons["player.toggle"]
        XCTAssertTrue(sharedToggle.wait(for: \.label, toEqual: "Pause", timeout: 10))
        XCTAssertTrue(app.buttons["player.sleep"].label.contains("5 min"))
        let controls = app.scrollViews.containing(.button, identifier: "Nightstand").firstMatch
        for _ in 0..<3 where !enter.isHittable { controls.swipeUp() }
        enter.tap()
        XCTAssertTrue(toggle.wait(for: \.label, toEqual: "Pause", timeout: 10))
        toggle.tap()
        XCTAssertEqual(toggle.label, "Play")
        await rotate(to: .portrait)
        reveal(timer)
        XCTAssertTrue(try XCTUnwrap(timer.value as? String).contains("minute"))
        reveal(exit)
        exit.tap()
        XCTAssertTrue(portraitClose.wait(for: \.isHittable, toEqual: true, timeout: 10))
        XCTAssertTrue(app.buttons["player.sleep"].label.contains("5 min"))
        portraitClose.tap()
        XCTAssertTrue(app.buttons["reader.toggle"].wait(for: \.label, toEqual: "Resume", timeout: 10))
        XCTAssertEqual(app.buttons["reader.follow"].label, "Follow audio")
        XCTAssertTrue(browsed.wait(for: \.isHittable, toEqual: true, timeout: 15))
    }

    @MainActor func testNightstandSharesPlaybackAndTimerInAShortWindow() async throws {
        let app = try await openMarkerReader(markerCount: 3, longFirstMarker: true)
        XCTAssertTrue(app.buttons["reader.listenHere"].wait(for: \.isEnabled, toEqual: true, timeout: 15))
        app.buttons["Done"].tap()
        app.buttons["shelf.listen"].tap()
        let playerToggle = app.buttons["player.toggle"]
        let playerTimer = app.buttons["player.sleep"]
        let chapters = app.buttons["player.chapters"]
        XCTAssertTrue(playerToggle.wait(for: \.label, toEqual: "Pause", timeout: 10))
        playerTimer.tap()
        app.buttons["15 minutes"].tap()
        app.buttons["Nightstand"].tap()
        let screen = app.scrollViews["nightstand.scroll"]
        let toggle = screen.buttons["player.toggle"]
        let timer = screen.buttons["player.sleep"]
        let exit = screen.buttons["Exit nightstand"]
        XCTAssertTrue(exit.waitForExistence(timeout: 5))
        XCTAssertFalse(chapters.isHittable)
        screen.swipeDown()
        XCTAssertTrue(exit.isHittable)
        XCTAssertEqual(screen.buttons.matching(identifier: "player.toggle").count, 1)
        XCTAssertEqual(toggle.label, "Pause")
        toggle.tap()
        XCTAssertEqual(toggle.label, "Play")
        XCTAssertTrue(try XCTUnwrap(timer.value as? String).contains("minute"))

        func rotate(to orientation: UIDeviceOrientation) async {
            XCUIDevice.shared.orientation = orientation
            let expected = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                XCUIDevice.shared.orientation == orientation
            }, object: nil)
            await fulfillment(of: [expected], timeout: 8)
        }
        func revealBelow(_ element: XCUIElement) {
            for _ in 0..<4 where !element.isHittable { screen.swipeUp() }
            XCTAssertTrue(element.isHittable)
        }

        addTeardownBlock {
            await MainActor.run { XCUIDevice.shared.orientation = .portrait }
        }
        await rotate(to: .landscapeLeft)
        revealBelow(timer)
        timer.tap()
        let fiveMinutes = screen.buttons["5 minutes"]
        revealBelow(fiveMinutes)
        fiveMinutes.tap()
        XCTAssertNotNil(try XCTUnwrap(timer.value as? String).range(of: #"\b[45] minutes?\b"#, options: .regularExpression))
        XCTAssertFalse(fiveMinutes.exists)
        timer.tap()
        let off = screen.buttons["Turn off timer"]
        revealBelow(off)
        off.tap()
        XCTAssertEqual(timer.label, "Sleep timer")
        XCTAssertTrue((timer.value as? String ?? "").isEmpty)
        timer.tap()
        let chapterEnd = screen.buttons["End of chapter"]
        revealBelow(chapterEnd)
        chapterEnd.tap()
        revealBelow(exit)
        exit.tap()
        XCTAssertTrue(screen.waitForNonExistence(timeout: 5))
        await rotate(to: .portrait)
        XCTAssertTrue(chapters.wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertEqual(app.buttons.matching(identifier: "player.toggle").count, 1)
        XCTAssertEqual(playerTimer.label, "Sleep at chapter end")
        XCTAssertEqual(playerToggle.label, "Play")
        let current = app.buttons["player.currentPassage"]
        XCTAssertTrue(current.waitForExistence(timeout: 5))
        XCTAssertTrue(current.isSelected)
        XCTAssertTrue(current.label.hasPrefix("Marker 1 stands"))
    }

    @MainActor func testSleepTimerInListenPanelAndReader() async throws {
        let app = try await openMarkerReader(longFirstMarker: true)
        let listen = app.buttons["reader.listenHere"]
        XCTAssertTrue(listen.wait(for: \.isEnabled, toEqual: true, timeout: 15))
        app.buttons["Done"].tap()
        app.buttons["shelf.listen"].tap()
        let timer = app.buttons["player.sleep"]
        let toggle = app.buttons["player.toggle"]
        XCTAssertTrue(toggle.wait(for: \.label, toEqual: "Pause", timeout: 10))
        XCTAssertTrue(timer.isHittable)
        timer.tap()
        app.buttons["15 minutes"].tap()
        XCTAssertEqual(timer.label, "Sleep timer · 15 min")
        XCTAssertEqual(toggle.label, "Pause")
        timer.tap()
        app.buttons["End of chapter"].tap()
        XCTAssertEqual(timer.label, "Sleep at chapter end")
        app.buttons["Done"].tap()
        let shelfToggle = app.buttons["shelf.current-playback"]
        XCTAssertTrue(shelfToggle.wait(for: \.label, toEqual: "Pause", timeout: 10))
        app.buttons["shelf.read"].tap()
        XCTAssertTrue(listen.wait(for: \.isEnabled, toEqual: true, timeout: 15))
        let readerToggle = app.buttons["reader.toggle"]
        XCTAssertTrue(readerToggle.wait(for: \.label, toEqual: "Pause", timeout: 10))
        readerToggle.tap()
        let options = app.buttons["reader.chapters"]
        options.tap()
        XCTAssertEqual(timer.label, "Sleep at chapter end")
        timer.tap()
        app.buttons["5 minutes"].tap()
        options.tap()
        XCTAssertEqual(timer.label, "Sleep timer · 5 min")
        timer.tap()
        app.buttons["Turn off timer"].tap()
        XCTAssertEqual(readerToggle.label, "Resume")
        app.buttons["Done"].tap()
        XCTAssertTrue(shelfToggle.wait(for: \.label, toEqual: "Play", timeout: 10))
        shelfToggle.tap()
        XCTAssertTrue(shelfToggle.wait(for: \.label, toEqual: "Pause", timeout: 10))
        app.buttons["shelf.listen"].tap()
        XCTAssertTrue(toggle.wait(for: \.label, toEqual: "Pause", timeout: 10))
        XCTAssertEqual(timer.label, "Sleep timer")
        toggle.tap()
        app.buttons["Done"].tap()
        XCTAssertTrue(shelfToggle.wait(for: \.label, toEqual: "Play", timeout: 10))
    }

    @MainActor func testResetPreferencesRequiresConfirmationAndKeepsBookData() async throws {
        let app = try await openMarkerReader(markerCount: 3)
        let options = app.buttons["reader.chapters"]
        func openOptions() {
            XCTAssertTrue(options.wait(for: \.isEnabled, toEqual: true, timeout: 15))
            options.tap()
        }
        let theme = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Theme")).firstMatch
        openOptions()
        theme.tap()
        app.buttons["Sepia"].tap()
        openOptions()
        app.tapReaderOption("Find in book")
        let query = app.textFields["find.query"]
        query.tap()
        query.typeText("Marker 2 stands\n")
        app.buttons["find.passage.1"].tap()
        XCTAssertTrue(app.buttons["reader.jumpBack"].wait(for: \.isEnabled, toEqual: true, timeout: 15))
        openOptions()
        app.tapReaderOption("Bookmarks")
        app.buttons["bookmarks.add"].tap()
        let bookmark = app.buttons["bookmarks.passage.1"]
        XCTAssertTrue(bookmark.waitForExistence(timeout: 10))
        app.navigationBars["Bookmarks"].buttons["Done"].tap()

        func openBookVoice() {
            openOptions()
            app.buttons["Audio controls"].tap()
            let position = app.staticTexts["reader.audio.position"]
            XCTAssertTrue(position.waitForExistence(timeout: 10))
            XCTAssertTrue(position.label.hasPrefix("Passage 2 of "))
            app.buttons["Device voice"].tap()
            XCTAssertTrue(app.navigationBars["Device voice"].waitForExistence(timeout: 10))
        }
        openBookVoice()
        let first = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "voice.choice.")).firstMatch
        XCTAssertTrue(first.waitForExistence(timeout: 10))
        let voice = app.buttons[first.identifier]
        voice.tap()
        app.buttons["Apply"].tap()
        let audio = app.navigationBars["Audio controls"]
        if audio.exists { audio.buttons["Done"].tap() }
        else { app.buttons["Close audio controls"].tap() }
        app.buttons["Done"].tap()

        app.buttons["shelf.settings"].tap()
        let rate = app.buttons["settings.speech-rate"]
        rate.tap()
        app.buttons["1.75×"].tap()
        let privacy = app.switches["settings.private-lock-screen"]
        app.revealSettingsRow(privacy)
        if privacy.value as? String != "0" {
            privacy.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        }
        let reset = app.buttons["Reset preferences"]
        let confirmation = app.alerts["Reset reading and audio defaults?"]
        app.revealSettingsRow(reset)
        reset.tap()
        confirmation.buttons["Cancel"].tap()
        app.revealSettingsRow(rate, towardTop: true)
        XCTAssertTrue(rate.label.hasSuffix("1.75×"))
        app.revealSettingsRow(privacy)
        XCTAssertEqual(privacy.value as? String, "0")
        app.revealSettingsRow(reset)
        reset.tap()
        confirmation.buttons["Reset preferences"].tap()
        app.revealSettingsRow(rate, towardTop: true)
        XCTAssertTrue(rate.wait(for: \.label, toEqual: "Default speech rate, 1×", timeout: 10))
        app.revealSettingsRow(privacy)
        XCTAssertEqual(privacy.value as? String, "1")
        app.buttons["Done"].tap()

        app.terminate()
        app.launchArguments = ["--qa-library"]
        app.launch()
        app.tapShelfAction("shelf.read")
        openOptions()
        XCTAssertTrue(theme.label.contains("Follow system"))
        app.tapReaderOption("Bookmarks")
        XCTAssertTrue(bookmark.label.contains("Marker 2 stands"))
        app.navigationBars["Bookmarks"].buttons["Done"].tap()
        openBookVoice()
        XCTAssertTrue(voice.isSelected)
    }

    @MainActor func testShelfNarrationDefaultsReachNewSessionsAndSharePrivacyChanges() async throws {
        let app = try await openMarkerReader(longFirstMarker: true)
        let listenHere = app.buttons["reader.listenHere"]
        XCTAssertTrue(listenHere.wait(for: \.isEnabled, toEqual: true, timeout: 15))
        app.buttons["Done"].tap()
        let settings = app.buttons["shelf.settings"]
        settings.tap()
        let defaultRate = app.buttons["settings.speech-rate"]
        XCTAssertTrue(defaultRate.waitForExistence(timeout: 10))
        // The native menu picker includes the selected speed in its accessibility label.
        let previousRate = try XCTUnwrap(defaultRate.label.split(separator: " ").last.map(String.init))
        XCTAssertTrue(previousRate.hasSuffix("×"), defaultRate.label)
        let rate = previousRate == "1.75×" ? "1.25×" : "1.75×"
        defaultRate.tap()
        app.buttons[rate].tap()
        let privacy = app.switches["settings.private-lock-screen"]
        app.revealSettingsRow(privacy)
        let previousPrivacy = try XCTUnwrap(privacy.value as? String)
        privacy.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        XCTAssertEqual(privacy.value as? String, previousPrivacy == "1" ? "0" : "1")
        app.buttons["Done"].tap()
        app.terminate()
        app.launchArguments = ["--qa-library"]
        app.launch()

        app.tapShelfAction("shelf.listen")
        let speed = app.buttons["player.speed"]
        XCTAssertTrue(speed.wait(for: \.label, toEqual: "Speed · " + rate, timeout: 10))
        app.buttons["player.toggle"].tap()
        speed.tap()
        app.buttons["0.5×"].tap()
        XCTAssertEqual(speed.label, "Speed · 0.5×")
        app.buttons["Playback options"].tap()
        app.buttons["Hide book details on Lock Screen"].tap()
        app.buttons["Done"].tap()

        app.tapShelfAction("shelf.read")
        XCTAssertTrue(listenHere.wait(for: \.isEnabled, toEqual: true, timeout: 15))
        listenHere.tap()
        let toggle = app.buttons["reader.toggle"]
        XCTAssertTrue(toggle.wait(for: \.label, toEqual: "Pause", timeout: 10))
        toggle.tap()
        app.buttons["reader.chapters"].tap()
        app.revealReaderOption(speed)
        XCTAssertTrue(speed.wait(for: \.label, toEqual: "Speed · 0.5×", timeout: 10))
        speed.tap()
        app.buttons[rate].tap()
        app.buttons["Done"].tap()

        settings.tap()
        XCTAssertTrue(defaultRate.label.hasSuffix(" " + rate), defaultRate.label)
        app.revealSettingsRow(privacy)
        XCTAssertEqual(privacy.value as? String, previousPrivacy)
        app.revealSettingsRow(defaultRate, towardTop: true)
        defaultRate.tap()
        app.buttons[previousRate].tap()
        app.buttons["Done"].tap()
    }

    @MainActor func testNarrationSpeedInListenPanelAndReader() async throws {
        let app = try await openMarkerReader(longFirstMarker: true)
        XCTAssertTrue(app.buttons["reader.listenHere"].wait(for: \.isEnabled, toEqual: true, timeout: 15))
        app.buttons["Done"].tap()
        app.buttons["shelf.listen"].tap()
        let toggle = app.buttons["player.toggle"]
        XCTAssertTrue(toggle.wait(for: \.label, toEqual: "Pause", timeout: 10))
        let speed = app.buttons["player.speed"]
        XCTAssertTrue(speed.isHittable, "Speed should be reachable even for a long passage")
        speed.tap()
        app.buttons["1.5×"].tap()
        XCTAssertTrue(speed.label.contains("1.5×"))
        XCTAssertEqual(toggle.label, "Pause")
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Passage 1 of ")).firstMatch.exists)
        toggle.tap()
        speed.tap()
        app.buttons["0.75×"].tap()
        XCTAssertTrue(speed.label.contains("0.75×"))
        XCTAssertEqual(toggle.label, "Play")
        app.buttons["Done"].tap()

        app.buttons["shelf.read"].tap()
        let listen = app.buttons["reader.listenHere"]
        XCTAssertTrue(listen.wait(for: \.isEnabled, toEqual: true, timeout: 15))
        listen.tap()
        let readerToggle = app.buttons["reader.toggle"]
        XCTAssertTrue(readerToggle.wait(for: \.label, toEqual: "Pause", timeout: 10))
        readerToggle.tap()
        let caption = app.staticTexts["reader.narrationPassage"]
        let paused = try XCTUnwrap(caption.value as? String)
        let options = app.buttons["reader.chapters"]
        options.tap()
        speed.tap()
        app.buttons["2×"].tap()
        XCTAssertEqual(readerToggle.label, "Resume")
        XCTAssertEqual(caption.value as? String, paused)
        options.tap()
        XCTAssertTrue(speed.label.contains("2×"))
    }

    @MainActor func testFindReadsAndListensToTheSelectedOccurrence() async throws {
        let app = try await openMarkerReader(twoSentences: true, markerCount: 20)
        let menu = app.buttons["reader.chapters"]
        func search(_ term: String) {
            XCTAssertTrue(menu.wait(for: \.isEnabled, toEqual: true, timeout: 15))
            menu.tap()
            app.tapReaderOption("Find in book")
            let field = app.textFields["find.query"]
            field.tap()
            field.typeText(term + "\n")
        }
        search("boat returns")
        // Each paragraph has the same second sentence. Choose the third occurrence.
        let third = app.buttons["find.passage.5"]
        XCTAssertTrue(third.waitForExistence(timeout: 10))
        XCTAssertTrue(third.label.contains("Passage 6"))
        third.press(forDuration: 1)
        app.buttons["Listen from here"].tap()
        let toggle = app.buttons["reader.toggle"]
        XCTAssertTrue(toggle.wait(for: \.label, toEqual: "Pause", timeout: 15))
        let caption = app.staticTexts["reader.narrationPassage"]
        XCTAssertTrue((caption.value as? String)?.hasPrefix("Passage 6 of ") == true)
        XCTAssertTrue(caption.label.hasPrefix("A boat returns"))
        toggle.tap()
        XCTAssertTrue(toggle.wait(for: \.label, toEqual: "Resume", timeout: 10))
        let previous = try XCTUnwrap(caption.value as? String)

        search("MARKER 15")
        let later = app.buttons["find.passage.28"]
        XCTAssertTrue(later.waitForExistence(timeout: 10))
        later.tap()
        XCTAssertTrue(app.navigationBars["Find in book"].waitForNonExistence(timeout: 10))
        let focused = NSPredicate(format: "value BEGINSWITH %@", "Passage 29 of ")
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: focused, object: caption)], timeout: 10), .completed)
        XCTAssertTrue(caption.label.hasPrefix("Marker 15 "))
        XCTAssertTrue(try visibleMarkers(in: app).contains { $0.hasPrefix("Marker 15 ") })
        XCTAssertEqual(toggle.label, "Resume")
        app.buttons["reader.jumpBack"].tap()
        let returned = NSPredicate(format: "value == %@", previous)
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: returned, object: caption)], timeout: 10), .completed)
    }

    @MainActor func testAutomaticFollowPreferenceSurvivesRelaunchAndExplicitFollowRestoresIt() async throws {
        let spoken = "The last ferry crossed the bay" + String(repeating: " beneath the clouds", count: 30) + "."
        let app = try await openMarkerReader(markerCount: 2, longFirstMarker: true, secondChapterOpening: spoken)
        let options = app.buttons["reader.chapters"]
        let follow = app.buttons["reader.follow"]
        let transport = app.buttons["reader.toggle"]
        let listen = app.buttons["reader.listenHere"]
        let secondChapter = app.webViews.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "The last ferry crossed")).firstMatch
        func changePreference() {
            options.tap()
            app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Automatically follow audio")).firstMatch.tap()
        }

        // Start on a known long sentence so changing the setting happens during playback.
        XCTAssertTrue(options.wait(for: \.isEnabled, toEqual: true, timeout: 15))
        options.tap()
        app.tapReaderOption("Find in book")
        let field = app.textFields["find.query"]
        field.tap()
        field.typeText("Marker 1 stands\n")
        let first = app.buttons["find.passage.0"]
        first.press(forDuration: 1)
        app.buttons["Listen from here"].tap()
        XCTAssertTrue(transport.wait(for: \.label, toEqual: "Pause", timeout: 10))
        // An interrupted run may have left the shared preference off.
        if follow.isEnabled { follow.tap() }
        XCTAssertTrue(follow.wait(for: \.label, toEqual: "Following audio", timeout: 10))
        changePreference()
        XCTAssertTrue(follow.wait(for: \.label, toEqual: "Follow audio", timeout: 10))
        XCTAssertEqual(transport.label, "Pause")
        XCTAssertTrue((transport.value as? String)?.hasPrefix("Marker 1 stands") == true)
        transport.tap()
        XCTAssertTrue(transport.wait(for: \.label, toEqual: "Resume", timeout: 10))
        let paused = try XCTUnwrap(transport.value as? String)
        changePreference()
        XCTAssertTrue(follow.wait(for: \.label, toEqual: "Following audio", timeout: 10))
        XCTAssertEqual(transport.label, "Resume")
        XCTAssertEqual(transport.value as? String, paused)
        changePreference()
        XCTAssertTrue(follow.wait(for: \.label, toEqual: "Follow audio", timeout: 10))
        app.terminate()
        app.launch()
        app.buttons["shelf.read"].tap()
        XCTAssertTrue(listen.wait(for: \.isEnabled, toEqual: true, timeout: 15))
        // Choose the short last sentence in chapter one and let speech advance into chapter two.
        options.tap()
        app.tapReaderOption("Find in book")
        field.tap()
        field.typeText("Marker 2 stands\n")
        app.buttons["find.passage.1"].press(forDuration: 1)
        app.buttons["Listen from here"].tap()
        let reachedChapter = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", spoken), object: transport)
        XCTAssertEqual(XCTWaiter.wait(for: [reachedChapter], timeout: 45), .completed)
        transport.tap()
        XCTAssertTrue(transport.wait(for: \.label, toEqual: "Resume", timeout: 10))
        XCTAssertTrue(follow.isEnabled)
        XCTAssertFalse(secondChapter.isHittable)
        XCTAssertTrue(try visibleMarkers(in: app).contains { $0.hasPrefix("Marker 2 stands") })

        follow.tap()
        XCTAssertTrue(secondChapter.wait(for: \.isHittable, toEqual: true, timeout: 15))
        XCTAssertEqual(transport.label, "Resume")
        XCTAssertEqual(transport.value as? String, spoken)
        options.tap()
        app.tapReaderOption("The last crossing")
        XCTAssertTrue(follow.wait(for: \.isEnabled, toEqual: true, timeout: 10))
        XCTAssertFalse(secondChapter.isHittable)
        // Browsing detached just this page. The setting is still on, including after reopening.
        app.terminate()
        app.launch()
        app.buttons["shelf.read"].tap()
        XCTAssertTrue(listen.wait(for: \.isEnabled, toEqual: true, timeout: 15))
        listen.tap()
        XCTAssertTrue(follow.wait(for: \.label, toEqual: "Following audio", timeout: 10))
    }

    @MainActor func testFollowAudioShowsTheNextSpokenChapter() async throws {
        // Keep narration on this sentence while XCTest checks the newly visible chapter.
        let quote = "As the fog lifted, Mira waited on the quay" + String(repeating: " and watched the distant ferry", count: 30) + "."
        let markup = quote.replacingOccurrences(of: "quay", with: "<ruby>quay<rt>key</rt></ruby>")
        let app = try await openMarkerReader(markerCount: 2, secondChapterOpening: markup, automaticFollow: true)
        let listen = app.buttons["reader.listenHere"]
        XCTAssertTrue(listen.wait(for: \.isEnabled, toEqual: true, timeout: 15))
        let target = app.webViews.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "As the fog lifted")).firstMatch
        XCTAssertFalse(target.isHittable)
        listen.tap()
        let toggle = app.buttons["reader.toggle"]
        XCTAssertTrue(toggle.wait(for: \.label, toEqual: "Pause", timeout: 10))
        toggle.tap()
        XCTAssertTrue(toggle.wait(for: \.label, toEqual: "Resume", timeout: 10))
        app.buttons["Done"].tap()
        app.buttons["shelf.read"].tap()
        XCTAssertTrue(listen.wait(for: \.isEnabled, toEqual: true, timeout: 20))
        XCTAssertEqual(toggle.label, "Resume")
        XCTAssertTrue(app.buttons["reader.follow"].wait(for: \.label, toEqual: "Following audio", timeout: 8))
        toggle.tap()
        XCTAssertTrue(target.wait(for: \.isHittable, toEqual: true, timeout: 45))
        XCTAssertTrue(app.buttons["reader.readHere"].wait(for: \.isEnabled, toEqual: true, timeout: 10))
        XCTAssertFalse(app.buttons["reader.follow"].isEnabled)
        XCTAssertEqual(toggle.value as? String, quote)
        toggle.tap()
        XCTAssertTrue(toggle.wait(for: \.label, toEqual: "Resume", timeout: 10))
        app.buttons["reader.chapters"].tap()
        app.tapReaderOption("The last crossing")
        let firstChapter = app.webViews.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Marker 1 ")).firstMatch
        XCTAssertTrue(firstChapter.wait(for: \.isHittable, toEqual: true, timeout: 15))
        XCTAssertEqual(toggle.value as? String, quote)
        app.buttons["Done"].tap()
    }

    @MainActor func testPublisherContentsOpensNestedFragmentWhileKeepingNarrationPosition() async throws {
        let app = try await openMarkerReader(nestedContents: true)
        let options = app.buttons["reader.chapters"]
        let read = app.buttons["reader.readHere"]
        let listen = app.buttons["reader.listenHere"]
        let toggle = app.buttons["reader.toggle"]
        func contents(chapter: String?) {
            XCTAssertTrue(options.wait(for: \.isEnabled, toEqual: true, timeout: 15))
            let label = chapter.map { "Reader options, current chapter: \($0)" } ?? "Reader options"
            XCTAssertTrue(options.wait(for: \.label, toEqual: label, timeout: 5), options.label)
            options.tap()
            app.buttons["Contents"].tap()
            XCTAssertTrue(app.navigationBars["Contents"].waitForExistence(timeout: 10))
            XCTAssertTrue(app.buttons["Morning"].waitForExistence(timeout: 5))
            let current = app.staticTexts["reader.contents.chapter"]
            if let chapter {
                XCTAssertTrue(current.wait(for: \.label, toEqual: "Current chapter: \(chapter)", timeout: 5))
            } else {
                XCTAssertFalse(current.exists, "A document with several destinations cannot identify the active fragment.")
            }
        }
        func selectPier(from chapter: String?) {
            contents(chapter: chapter)
            app.buttons["Expand Morning"].tap()
            app.buttons["Expand Harbor"].tap()
            XCTAssertTrue(app.buttons["Bank"].exists)
            app.buttons["Pier"].tap()
        }

        XCTAssertTrue(listen.wait(for: \.isEnabled, toEqual: true, timeout: 15))
        listen.tap()
        XCTAssertTrue(toggle.wait(for: \.label, toEqual: "Pause", timeout: 10))
        toggle.tap()
        XCTAssertTrue(toggle.wait(for: \.label, toEqual: "Resume", timeout: 10))
        let paused = try XCTUnwrap(toggle.value as? String)
        let pier = app.webViews.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Marker 70 stands")).firstMatch
        selectPier(from: nil)
        XCTAssertTrue(pier.wait(for: \.isHittable, toEqual: true, timeout: 15))
        XCTAssertTrue(app.buttons["reader.follow"].isEnabled)
        contents(chapter: nil)
        keepReaderScreen("Contents separates browsing from saving")
        app.buttons["Morning"].tap()
        let chart = app.webViews.images.matching(NSPredicate(format: "label CONTAINS %@", "Harbor chart")).firstMatch
        XCTAssertTrue(chart.wait(for: \.isHittable, toEqual: true, timeout: 15))
        selectPier(from: "Morning")
        XCTAssertTrue(pier.wait(for: \.isHittable, toEqual: true, timeout: 15))
        XCTAssertTrue(read.wait(for: \.isEnabled, toEqual: true, timeout: 10))
        XCTAssertEqual(toggle.label, "Resume")
        XCTAssertEqual(toggle.value as? String, paused)
    }

    @MainActor func testPlayAndPauseWhileInspectingAnIllustration() async throws {
        let device = XCUIDevice.shared
        let original = device.orientation
        defer { device.orientation = original.isValidInterfaceOrientation ? original : .portrait }
        device.orientation = .portrait
        let passage = "The gate opens" + String(repeating: " beside the quiet river", count: 35) + "."
        let app = try await openMarkerReader(firstChapter: """
            <p>The ferry waits.</p>
            <figure><img src="../Images/landing.jpg" alt="Harbor ropes"/></figure>
            <p>\(passage)</p>
            """, automaticFollow: true)
        let options = app.buttons["reader.chapters"]
        XCTAssertTrue(options.wait(for: \.isEnabled, toEqual: true, timeout: 15))
        options.tap()
        app.tapReaderOption("Find in book")
        let query = app.textFields["find.query"]
        query.tap()
        query.typeText("gate opens\n")
        app.buttons["find.passage.1"].tap()
        XCTAssertTrue(app.buttons["reader.jumpBack"].wait(for: \.isEnabled, toEqual: true, timeout: 15))
        options.tap()
        app.buttons["Illustrations"].tap()
        app.buttons["Inspect"].tap()
        let toggle = app.buttons["illustrations.playback"]
        XCTAssertTrue(toggle.wait(for: \.isHittable, toEqual: true, timeout: 10))
        XCTAssertEqual(toggle.label, "Play")
        toggle.tap()
        XCTAssertTrue(toggle.wait(for: \.label, toEqual: "Pause", timeout: 10))
        toggle.tap()
        XCTAssertTrue(toggle.wait(for: \.label, toEqual: "Play", timeout: 10))
        XCTAssertTrue(app.buttons["Zoom in"].isHittable)
        toggle.tap()
        XCTAssertTrue(toggle.wait(for: \.label, toEqual: "Pause", timeout: 10))
        app.closeIllustrations()
        let transport = app.buttons["reader.toggle"]
        XCTAssertTrue(transport.wait(for: \.label, toEqual: "Pause", timeout: 10))
        XCTAssertTrue((transport.value as? String)?.hasPrefix("The gate opens") == true)
        let follow = app.buttons["reader.follow"]
        XCTAssertTrue(follow.wait(for: \.label, toEqual: "Following audio", timeout: 8))
        transport.tap()
        XCTAssertTrue(transport.wait(for: \.label, toEqual: "Resume", timeout: 10))

        app.webViews.firstMatch.swipeUp()
        XCTAssertTrue(follow.wait(for: \.label, toEqual: "Follow audio", timeout: 10))
        options.tap()
        app.buttons["Illustrations"].tap()
        XCTAssertTrue(toggle.wait(for: \.isHittable, toEqual: true, timeout: 10))
        toggle.tap()
        XCTAssertTrue(toggle.wait(for: \.label, toEqual: "Pause", timeout: 10))
        app.closeIllustrations()
        XCTAssertTrue(transport.wait(for: \.label, toEqual: "Pause", timeout: 10))
        XCTAssertEqual(follow.label, "Follow audio")
        transport.tap()
    }

    @MainActor func testIllustrationsStartFollowingAfterPreparingAnIdlePlayer() async throws {
        let device = XCUIDevice.shared
        let original = device.orientation
        defer { device.orientation = original.isValidInterfaceOrientation ? original : .portrait }
        device.orientation = .portrait
        let app = try await openMarkerReader(longFirstMarker: true, automaticFollow: true)
        let options = app.buttons["reader.chapters"]
        XCTAssertTrue(options.wait(for: \.isEnabled, toEqual: true, timeout: 15))
        options.tap()
        app.buttons["Premium voice"].tap()
        app.navigationBars["Premium voice"].buttons["Done"].tap()
        let transport = app.buttons["reader.toggle"]
        XCTAssertTrue(transport.wait(for: \.label, toEqual: "Resume", timeout: 10))
        let follow = app.buttons["reader.follow"]
        XCTAssertEqual(follow.label, "Follow audio")
        options.tap()
        app.buttons["Illustrations"].tap()
        let toggle = app.buttons["illustrations.playback"]
        XCTAssertTrue(toggle.wait(for: \.isHittable, toEqual: true, timeout: 10))
        toggle.tap()
        XCTAssertTrue(toggle.wait(for: \.label, toEqual: "Pause", timeout: 10))
        if app.buttons["Close illustrations"].exists {
            XCTAssertTrue(follow.wait(for: \.label, toEqual: "Following audio", timeout: 10))
        }
        app.closeIllustrations()
        XCTAssertTrue(follow.wait(for: \.label, toEqual: "Following audio", timeout: 10))
        transport.tap()
    }

    @MainActor func testInspectReachedIllustrationsAndReturnToTheSavedPassage() async throws {
        let device = XCUIDevice.shared
        let original = device.orientation
        defer { device.orientation = original.isValidInterfaceOrientation ? original : .portrait }
        device.orientation = .portrait
        let app = try await openMarkerReader(firstChapter: """
            <p>The ferry waits.</p>
            <figure><img src="../Images/landing.jpg" alt="Harbor ropes"/></figure>
            <p>The gate opens.</p>
            <figure><img src="../Images/landing.jpg" alt="The river bend"/></figure>
            <p>The ferry departs.</p>
            <figure><img src="../Images/landing.jpg" alt="Night landing"/></figure>
            <p>The lamps glow.</p>
            """)
        let menu = app.buttons["reader.chapters"]
        func openIllustrations() {
            XCTAssertTrue(menu.wait(for: \.isEnabled, toEqual: true, timeout: 15))
            menu.tap()
            app.buttons["Illustrations"].tap()
        }
        let emptyState = app.staticTexts["No reached illustrations"]
        openIllustrations()
        XCTAssertTrue(emptyState.waitForExistence(timeout: 10))
        app.closeIllustrations()

        menu.tap()
        app.tapReaderOption("Find in book")
        let field = app.textFields["find.query"]
        field.tap()
        field.typeText("ferry departs\n")
        app.buttons["find.passage.2"].tap()
        XCTAssertTrue(app.buttons["reader.jumpBack"].wait(for: \.isEnabled, toEqual: true, timeout: 15))
        openIllustrations()
        XCTAssertTrue(app.staticTexts["The river bend"].waitForExistence(timeout: 10))
        app.buttons["Reached illustrations"].tap()
        let rows = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Illustration "))
        XCTAssertEqual(rows.count, 2)
        XCTAssertFalse(rows.containing(NSPredicate(format: "label CONTAINS %@", "Night landing")).firstMatch.exists)
        rows.element(boundBy: 0).tap()
        XCTAssertTrue(app.staticTexts["Harbor ropes"].exists)
        let zoomIn = app.buttons["Zoom in"]
        XCTAssertTrue(zoomIn.waitForExistence(timeout: 10))
        zoomIn.tap()
        XCTAssertTrue(app.buttons["Zoom out"].isEnabled)
        app.buttons["Fit"].tap()
        XCTAssertFalse(app.buttons["Zoom out"].isEnabled)
        app.buttons["Back"].tap()
        XCTAssertEqual(rows.count, 2)
        rows.element(boundBy: 0).tap()
        let closePane = app.buttons["Close illustrations"]
        let inspectingInline = closePane.exists
        app.buttons["Go to figure"].tap()
        let image = app.webViews.images["Harbor ropes"].firstMatch
        XCTAssertTrue(image.wait(for: \.isHittable, toEqual: true, timeout: 15))
        let back = app.buttons["reader.jumpBack"]
        XCTAssertTrue(back.wait(for: \.isEnabled, toEqual: true, timeout: 15))
        back.tap()
        let sentence = app.webViews.staticTexts["The ferry departs."].firstMatch
        XCTAssertTrue(sentence.wait(for: \.isHittable, toEqual: true, timeout: 15))
        XCTAssertTrue(back.wait(for: \.isEnabled, toEqual: true, timeout: 15))

        // The earlier search still has its own return after the visual round trip.
        app.buttons["reader.jumpBack"].tap()
        XCTAssertTrue(app.buttons["reader.jumpBack"].waitForNonExistence(timeout: 15))
        if inspectingInline {
            XCTAssertTrue(closePane.wait(for: \.isHittable, toEqual: true, timeout: 10))
            closePane.tap()
        }
        openIllustrations()
        XCTAssertTrue(emptyState.waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["Inspect"].exists)
    }

    @MainActor func testReturningFromInspectionKeepsTheReachedListPosition() async throws {
        let figures = (1...35).map { index in
            #"<figure><img src="../Images/landing.jpg" alt="Pier marker \#(index)"/></figure>"#
        }.joined()
        let app = try await openMarkerReader(firstChapter: "<p>The tide rises.</p>" + figures + "<p>The ferry arrives.</p>")
        let menu = app.buttons["reader.chapters"]
        XCTAssertTrue(menu.wait(for: \.isEnabled, toEqual: true, timeout: 15))
        menu.tap()
        app.tapReaderOption("Find in book")
        let field = app.textFields["find.query"]
        field.tap()
        field.typeText("ferry arrives\n")
        app.buttons["find.passage.1"].tap()
        XCTAssertTrue(app.buttons["reader.jumpBack"].wait(for: \.isEnabled, toEqual: true, timeout: 15))
        menu.tap()
        app.buttons["Illustrations"].tap()
        app.buttons["Reached illustrations"].tap()
        let list = app.scrollViews["illustrations.list"]
        let row = list.buttons.matching(NSPredicate(format: "label ENDSWITH %@", "Pier marker 25")).firstMatch
        for _ in 0..<8 {
            if row.isHittable { break }
            list.swipeUp(velocity: .slow)
        }
        XCTAssertTrue(row.isHittable)
        row.tap()
        XCTAssertTrue(app.staticTexts["Pier marker 25"].waitForExistence(timeout: 10))
        app.buttons["Back"].tap()
        XCTAssertTrue(row.wait(for: \.isHittable, toEqual: true, timeout: 10))
    }

    @MainActor func testArtOnlyShowsReachedPlatesAndReturnsToTheFigure() async throws {
        try await inspectReachedArtAndReturnToFigure()
    }

    @MainActor func testArtOnlyInspectsReachedPlatesInAShortWindow() async throws {
        let device = XCUIDevice.shared
        let original = device.orientation
        defer { device.orientation = original.isValidInterfaceOrientation ? original : .portrait }
        device.orientation = .landscapeRight
        try await inspectReachedArtAndReturnToFigure()
    }

    @MainActor private func inspectReachedArtAndReturnToFigure() async throws {
        let app = try await openMarkerReader(firstChapter: """
            <p>The ferry waits.</p>
            <figure><img src="../Images/landing.jpg" alt="Harbor ropes"/></figure>
            <p>The ferry departs.</p>
            <figure><img src="../Images/landing.jpg" alt="Night landing"/></figure>
            <p>The lamps glow.</p>
            """)
        let options = app.buttons["reader.chapters"]
        func choose(_ title: String) {
            XCTAssertTrue(options.wait(for: \.isEnabled, toEqual: true, timeout: 15))
            options.tap()
            app.tapReaderOption(title)
        }
        func openArtOnly() {
            choose("reader.layout")
            app.buttons["Art only"].tap()
        }
        let inspect = app.buttons["Inspect"]
        func revealInspect() {
            XCTAssertTrue(inspect.waitForExistence(timeout: 15))
            let gallery = app.scrollViews.containing(.button, identifier: "Inspect").firstMatch
            for _ in 0..<3 where !inspect.isHittable { gallery.swipeUp(velocity: .slow) }
            XCTAssertTrue(inspect.isHittable)
        }
        let returnToReading = app.buttons["Return to reading"]
        openArtOnly()
        XCTAssertTrue(app.staticTexts["No reached illustrations"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.webViews.firstMatch.exists)
        XCTAssertFalse(app.buttons["reader.readHere"].exists)
        returnToReading.tap()
        choose("Find in book")
        let field = app.textFields["find.query"]
        field.tap()
        field.typeText("ferry departs\n")
        app.buttons["find.passage.1"].tap()
        XCTAssertTrue(app.buttons["reader.jumpBack"].wait(for: \.isEnabled, toEqual: true, timeout: 15))
        openArtOnly()
        revealInspect()
        XCTAssertTrue(app.staticTexts["Harbor ropes"].exists)
        XCTAssertFalse(app.staticTexts["Night landing"].exists)
        inspect.tap()
        let zoomIn = app.buttons["Zoom in"]
        XCTAssertTrue(zoomIn.wait(for: \.isEnabled, toEqual: true, timeout: 10))
        zoomIn.tap()
        app.buttons["Audio controls"].tap()
        XCTAssertTrue(app.staticTexts["reader.audio.position"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["reader.audio.position"].label.hasPrefix("Passage 2 of "))
        app.navigationBars["Audio controls"].buttons["Done"].tap()
        XCTAssertTrue(app.buttons["Zoom out"].wait(for: \.isEnabled, toEqual: true, timeout: 10))

        app.buttons["Done"].tap()
        app.buttons["shelf.read"].tap()
        revealInspect()
        XCTAssertTrue(returnToReading.exists)
        inspect.tap()
        app.buttons["Go to figure"].tap()
        let figure = app.webViews.images["Harbor ropes"].firstMatch
        XCTAssertTrue(figure.wait(for: \.isHittable, toEqual: true, timeout: 15))
        let back = app.buttons["reader.jumpBack"]
        XCTAssertTrue(back.wait(for: \.isEnabled, toEqual: true, timeout: 10))
        back.tap()
        XCTAssertTrue(app.webViews.staticTexts["The ferry departs."].firstMatch.wait(for: \.isHittable, toEqual: true, timeout: 15))
    }

    @MainActor func testArtOnlyRestoresAutomaticFollowOnSwitchingToIllustrated() async throws {
        let app = try await openMarkerReader(longFirstMarker: true, automaticFollow: true)
        let options = app.buttons["reader.chapters"]
        func layout(_ mode: String) {
            XCTAssertTrue(options.wait(for: \.isEnabled, toEqual: true, timeout: 15))
            options.tap()
            app.buttons["reader.layout"].tap()
            app.buttons[mode].tap()
        }
        layout("Art only")
        app.buttons["Audio controls"].tap()
        app.buttons["Play from saved passage"].tap()
        let transport = app.buttons["player.toggle"]
        XCTAssertTrue(transport.wait(for: \.label, toEqual: "Pause", timeout: 10))
        transport.tap()
        app.buttons["Next passage"].tap()
        app.navigationBars["Audio controls"].buttons["Done"].tap()
        layout("Illustrated")
        let follow = app.buttons["reader.follow"]
        XCTAssertTrue(follow.wait(for: \.label, toEqual: "Following audio", timeout: 10))
        let second = app.webViews.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Marker 2 stands")).firstMatch
        XCTAssertTrue(second.wait(for: \.isHittable, toEqual: true, timeout: 15))
        layout("Art only")
        layout("Text only")
        XCTAssertTrue(second.wait(for: \.isHittable, toEqual: true, timeout: 15))
        XCTAssertTrue(follow.wait(for: \.label, toEqual: "Following audio", timeout: 10))
    }

    @MainActor func testReturnFromArtOnlyPausesAtTheSpokenPassageWhenFollowIsOff() async throws {
        let refrain = String(repeating: " and watch the tide", count: 35)
        let app = try await openMarkerReader(firstChapter: """
            <p>The passengers wait\(refrain).</p>
            <figure><img src="../Images/landing.jpg" alt="Harbor ropes"/></figure>
            <p>The crew waits\(refrain).</p>
            """, automaticFollow: false)
        let options = app.buttons["reader.chapters"]
        func choose(_ control: String) {
            XCTAssertTrue(options.wait(for: \.isEnabled, toEqual: true, timeout: 15))
            options.tap()
            app.tapReaderOption(control)
        }
        choose("reader.layout")
        app.buttons["Text only"].tap()
        choose("The morning ticket")
        let morning = app.webViews.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Mira unfolded")).firstMatch
        XCTAssertTrue(morning.wait(for: \.isHittable, toEqual: true, timeout: 15))
        choose("reader.layout")
        app.buttons["Art only"].tap()
        app.buttons["Audio controls"].tap()
        app.buttons["Play from saved passage"].tap()
        let transport = app.buttons["player.toggle"]
        XCTAssertTrue(transport.wait(for: \.label, toEqual: "Pause", timeout: 10))
        app.buttons["Next passage"].tap()
        XCTAssertTrue(app.staticTexts["reader.audio.position"].label.hasPrefix("Passage 2 of "))
        app.navigationBars["Audio controls"].buttons["Done"].tap()
        XCTAssertTrue(app.staticTexts["Harbor ropes"].waitForExistence(timeout: 10))
        XCTAssertEqual(app.buttons["reader.toggle"].label, "Pause")
        app.buttons["Return to reading"].tap()
        let spoken = app.webViews.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "The crew waits")).firstMatch
        XCTAssertTrue(spoken.wait(for: \.isHittable, toEqual: true, timeout: 15))
        XCTAssertEqual(app.buttons["reader.toggle"].label, "Resume")
        XCTAssertEqual(app.buttons["reader.follow"].label, "Follow audio")
        XCTAssertTrue(app.webViews.images["Harbor ropes"].firstMatch.exists)
    }

    @MainActor func testTextOnlyHidesChapterImagesAndRestoresTheReachedFigure() async throws {
        let departure = "The ferry departs" + String(repeating: " into the morning mist", count: 35) + "."
        let app = try await openMarkerReader(firstChapter: """
            <p>The ferry waits.</p>
            <figure><img src="../Images/landing.jpg" alt="Harbor ropes"/></figure>
            <p>\(departure)</p>
            """, automaticFollow: true)
        let menu = app.buttons["reader.chapters"]
        func choose(_ control: String) {
            XCTAssertTrue(menu.wait(for: \.isEnabled, toEqual: true, timeout: 15))
            menu.tap()
            app.tapReaderOption(control)
        }
        func choosePresentation(_ title: String) {
            choose("reader.layout")
            app.buttons[title].tap()
        }
        let firstFigure = app.webViews.images["Harbor ropes"].firstMatch
        XCTAssertTrue(firstFigure.waitForExistence(timeout: 15))
        choose("Find in book")
        let field = app.textFields["find.query"]
        field.tap()
        field.typeText("ferry departs\n")
        app.buttons["find.passage.1"].tap()
        XCTAssertTrue(app.buttons["reader.jumpBack"].wait(for: \.isEnabled, toEqual: true, timeout: 15))
        choosePresentation("Text only")
        XCTAssertTrue(firstFigure.waitForNonExistence(timeout: 10))
        choose("The morning ticket")
        let morning = app.webViews.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Mira unfolded")).firstMatch
        XCTAssertTrue(morning.wait(for: \.isHittable, toEqual: true, timeout: 15))
        let secondFigure = app.webViews.images["A lantern at the ferry landing."].firstMatch
        XCTAssertFalse(secondFigure.exists)
        choosePresentation("Show page illustrations")
        XCTAssertTrue(secondFigure.waitForExistence(timeout: 10))
        choosePresentation("Text only")
        XCTAssertTrue(secondFigure.waitForNonExistence(timeout: 10))
        app.buttons["Done"].tap()
        app.buttons["shelf.read"].tap()
        XCTAssertTrue(menu.wait(for: \.isEnabled, toEqual: true, timeout: 15))
        let savedSentence = app.webViews.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "The ferry departs")).firstMatch
        XCTAssertTrue(savedSentence.wait(for: \.isHittable, toEqual: true, timeout: 15))
        XCTAssertFalse(firstFigure.exists)
        choose("The morning ticket")
        XCTAssertTrue(morning.wait(for: \.isHittable, toEqual: true, timeout: 15))
        choose("Illustrations")
        XCTAssertTrue(app.staticTexts["Harbor ropes"].waitForExistence(timeout: 10))
        app.buttons["Inspect"].tap()
        let playback = app.buttons["illustrations.playback"]
        playback.tap()
        XCTAssertTrue(playback.wait(for: \.label, toEqual: "Pause", timeout: 10))
        playback.tap()
        XCTAssertTrue(playback.wait(for: \.label, toEqual: "Play", timeout: 10))
        app.buttons["Go to figure"].tap()
        XCTAssertTrue(firstFigure.wait(for: \.isHittable, toEqual: true, timeout: 15))
        let back = app.buttons["reader.jumpBack"]
        XCTAssertTrue(back.wait(for: \.isEnabled, toEqual: true, timeout: 10))
        back.tap()
        XCTAssertTrue(morning.wait(for: \.isHittable, toEqual: true, timeout: 15))
    }

    @MainActor func testReaderLayoutChoiceSurvivesRelaunchAndAdaptsToTheWindow() async throws {
        let device = XCUIDevice.shared
        let original = device.orientation
        defer { device.orientation = original.isValidInterfaceOrientation ? original : .portrait }
        device.orientation = .portrait
        let app = try await openMarkerReader(firstChapter: """
            <p>The ferry waits.</p>
            <figure><img src="../Images/landing.jpg" alt="Harbor ropes"/></figure>
            <p>The ferry departs.</p>
            """)
        let options = app.buttons["reader.chapters"]
        let layout = app.buttons["reader.layout"]
        func openLayoutMenu() {
            XCTAssertTrue(options.wait(for: \.isEnabled, toEqual: true, timeout: 15))
            options.tap()
            layout.tap()
        }
        func choose(_ title: String) {
            openLayoutMenu()
            app.buttons[title].tap()
        }
        XCTAssertTrue(options.wait(for: \.isEnabled, toEqual: true, timeout: 15))
        options.tap()
        let saved = try XCTUnwrap(layout.label.components(separatedBy: " · ").last)
        app.tapReaderOption("Find in book")
        let field = app.textFields["find.query"]
        field.tap()
        field.typeText("ferry departs\n")
        app.buttons["find.passage.1"].tap()
        XCTAssertTrue(app.buttons["reader.jumpBack"].wait(for: \.isEnabled, toEqual: true, timeout: 15))
        choose("Stacked")
        addTeardownBlock { @MainActor in
            if !options.exists {
                app.terminate()
                app.launch()
                app.buttons["shelf.read"].tap()
            }
            choose(saved)
            device.orientation = original.isValidInterfaceOrientation ? original : .portrait
        }
        let panel = app.buttons["Close audio controls"]
        let page = app.webViews.firstMatch
        XCTAssertTrue(panel.wait(for: \.isHittable, toEqual: true, timeout: 10))
        XCTAssertLessThan(page.frame.maxY, panel.frame.minY)
        XCTAssertTrue(app.buttons["Play from saved passage"].isHittable)

        app.terminate()
        app.launch()
        app.buttons["shelf.read"].tap()
        XCTAssertTrue(panel.wait(for: \.isHittable, toEqual: true, timeout: 15))
        XCTAssertLessThan(page.frame.maxY, panel.frame.minY)
        let portraitFitsTwoPanes = page.frame.width >= 601
        choose("Side by side")
        XCTAssertTrue(panel.waitForNonExistence(timeout: 10))
        let art = app.buttons["Close illustrations"]
        if portraitFitsTwoPanes {
            XCTAssertTrue(art.wait(for: \.isHittable, toEqual: true, timeout: 10))
            XCTAssertLessThan(page.frame.maxX, art.frame.minX)
        } else {
            XCTAssertFalse(art.exists)
        }
        device.orientation = .landscapeLeft
        XCTAssertTrue(art.wait(for: \.isHittable, toEqual: true, timeout: 10))
        XCTAssertLessThan(page.frame.maxX, art.frame.minX)
        let inspect = app.buttons["Inspect"]
        XCTAssertTrue(inspect.waitForExistence(timeout: 10))
        inspect.tap()
        let zoomIn = app.buttons["Zoom in"]
        XCTAssertTrue(zoomIn.wait(for: \.isHittable, toEqual: true, timeout: 10))
        zoomIn.tap()
        choose("Single pane")
        let illustrations = app.navigationBars["Illustrations"]
        XCTAssertTrue(illustrations.waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["Zoom out"].wait(for: \.isEnabled, toEqual: true, timeout: 10))
        app.buttons["Back"].tap()
        XCTAssertTrue(inspect.waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Harbor ropes"].exists)
        illustrations.buttons["Done"].tap()
        XCTAssertTrue(art.waitForNonExistence(timeout: 10))
        options.tap()
        app.buttons["Audio controls"].tap()
        let done = app.navigationBars["Audio controls"].buttons["Done"]
        XCTAssertTrue(done.wait(for: \.isHittable, toEqual: true, timeout: 10))
        done.tap()
    }

    @MainActor func testAudioControlsShareTheReaderSessionAcrossSheetAndCompanion() async throws {
        let device = XCUIDevice.shared
        let original = device.orientation
        defer { device.orientation = original.isValidInterfaceOrientation ? original : .portrait }
        device.orientation = .portrait
        let app = try await openMarkerReader(longFirstMarker: true, nestedContents: true, automaticFollow: true,
                                             launchArguments: ["-reading.layout", "automatic"])
        let options = app.buttons["reader.chapters"]
        XCTAssertTrue(options.wait(for: \.isEnabled, toEqual: true, timeout: 15))
        options.tap()
        app.buttons["Audio controls"].tap()
        let sheet = app.navigationBars["Audio controls"]
        let close = app.buttons["Close audio controls"]
        let play = app.buttons["Play from saved passage"]
        XCTAssertTrue(play.wait(for: \.isHittable, toEqual: true, timeout: 10))
        let startsInline = close.exists && close.isHittable
        if startsInline {
            XCTAssertFalse(sheet.exists)
            XCTAssertTrue(app.webViews.firstMatch.isHittable)
        } else {
            XCTAssertTrue(sheet.buttons["Done"].isHittable)
        }
        XCTAssertFalse(app.buttons["player.toggle"].exists)
        XCTAssertTrue(app.staticTexts["reader.audio.position"].label.hasPrefix("Passage 1 of "))
        play.tap()
        let toggle = app.buttons["player.toggle"]
        XCTAssertTrue(toggle.wait(for: \.label, toEqual: "Pause", timeout: 10))
        if !startsInline { device.orientation = .landscapeLeft }
        XCTAssertTrue(close.wait(for: \.isHittable, toEqual: true, timeout: 10))
        XCTAssertFalse(sheet.exists)
        XCTAssertTrue(app.webViews.firstMatch.isHittable)
        let readerToggle = app.buttons["reader.toggle"]
        XCTAssertEqual(readerToggle.label, "Pause")
        XCTAssertEqual(toggle.label, "Pause")
        readerToggle.tap()
        XCTAssertTrue(toggle.wait(for: \.label, toEqual: "Play", timeout: 10))
        let follow = app.buttons["reader.follow"]
        XCTAssertEqual(follow.label, "Following audio")
        let previous = app.buttons["Previous passage"]
        let position = app.staticTexts["reader.audio.position"]
        XCTAssertTrue(position.label.hasPrefix("Passage 1 of "))
        options.tap()
        app.buttons["Contents"].tap()
        app.buttons["Morning"].tap()
        let chart = app.webViews.images.matching(NSPredicate(format: "label CONTAINS %@", "Harbor chart")).firstMatch
        XCTAssertTrue(chart.wait(for: \.isHittable, toEqual: true, timeout: 15))
        XCTAssertTrue(follow.wait(for: \.label, toEqual: "Follow audio", timeout: 10))
        let next = app.buttons["Next passage"]
        XCTAssertTrue(next.wait(for: \.isEnabled, toEqual: true, timeout: 10))
        next.tap()
        XCTAssertTrue(follow.wait(for: \.label, toEqual: "Following audio", timeout: 10))
        let spoken = app.webViews.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Marker 2 stands")).firstMatch
        XCTAssertTrue(spoken.wait(for: \.isHittable, toEqual: true, timeout: 15))
        XCTAssertTrue(position.label.hasPrefix("Passage 2 of "))
        XCTAssertEqual(app.staticTexts["reader.narrationPassage"].value as? String, position.label)
        previous.tap()
        XCTAssertTrue(position.label.hasPrefix("Passage 1 of "))
        XCTAssertFalse(previous.isEnabled)
        options.tap()
        app.buttons["Illustrations"].tap()
        XCTAssertTrue(app.buttons["Close illustrations"].waitForExistence(timeout: 10))
        XCTAssertFalse(position.exists)
        options.tap()
        app.buttons["Audio controls"].tap()
        XCTAssertTrue(position.waitForExistence(timeout: 10))
        XCTAssertEqual(toggle.label, "Play")
        if !startsInline { device.orientation = .portrait }
        let dismiss = startsInline ? close : sheet.buttons["Done"]
        XCTAssertTrue(dismiss.wait(for: \.isHittable, toEqual: true, timeout: 10))
        XCTAssertTrue(position.label.hasPrefix("Passage 1 of "))
        dismiss.tap()
        XCTAssertTrue(position.waitForNonExistence(timeout: 10))
        XCTAssertEqual(readerToggle.label, "Resume")
    }

    @MainActor func testAudioControlsRespectDisabledAutomaticFollow() async throws {
        let app = try await openMarkerReader(longFirstMarker: true, automaticFollow: false)
        let options = app.buttons["reader.chapters"]
        XCTAssertTrue(options.wait(for: \.isEnabled, toEqual: true, timeout: 15))
        options.tap()
        app.buttons["Audio controls"].tap()
        app.buttons["Play from saved passage"].tap()
        let transport = app.buttons["player.toggle"]
        XCTAssertTrue(transport.wait(for: \.label, toEqual: "Pause", timeout: 10))
        transport.tap()
        app.buttons["Next passage"].tap()
        let position = app.staticTexts["reader.audio.position"]
        XCTAssertTrue(position.label.hasPrefix("Passage 2 of "))
        let done = app.navigationBars["Audio controls"].buttons["Done"]
        if done.exists { done.tap() } else { app.buttons["Close audio controls"].tap() }
        let follow = app.buttons["reader.follow"]
        XCTAssertTrue(follow.wait(for: \.label, toEqual: "Follow audio", timeout: 10))
        XCTAssertTrue(follow.isEnabled)
        XCTAssertEqual(app.buttons["reader.toggle"].label, "Resume")
    }

    @MainActor func testPannedIllustrationKeepsTheSameDetailAfterRotation() async throws {
        let device = XCUIDevice.shared
        let initialOrientation = device.orientation
        defer {
            let restore = initialOrientation.isValidInterfaceOrientation ? initialOrientation : .portrait
            if device.orientation != restore { device.orientation = restore }
        }
        device.orientation = .portrait
        // The central pixel's red channel identifies its horizontal position within the image.
        let size = CGSize(width: 1024, height: 128)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let ramp = UIGraphicsImageRenderer(size: size, format: format).image { renderer in
            for x in 0..<256 {
                UIColor(red: CGFloat(x) / 255, green: 0.2, blue: 0.6, alpha: 1).setFill()
                renderer.fill(CGRect(x: x * 4, y: 0, width: 4, height: 128))
            }
        }
        let jpeg = try XCTUnwrap(ramp.jpegData(compressionQuality: 1))
        let app = try await openMarkerReader(firstChapter: """
            <p>A passenger boards.</p><figure><img src="../Images/landing.jpg" alt="Harbor map"/></figure>
            <p>The ferry departs.</p>
            """, illustration: jpeg, launchArguments: ["-reading.layout", "automatic"])
        let menu = app.buttons["reader.chapters"]
        XCTAssertTrue(menu.wait(for: \.isEnabled, toEqual: true, timeout: 15))
        menu.tap()
        app.tapReaderOption("Find in book")
        let field = app.textFields["find.query"]
        field.tap()
        field.typeText("ferry departs\n")
        app.buttons["find.passage.1"].tap()
        XCTAssertTrue(app.buttons["reader.jumpBack"].wait(for: \.isEnabled, toEqual: true, timeout: 15))
        menu.tap()
        app.buttons["Illustrations"].tap()
        app.buttons["Inspect"].tap()
        let zoom = app.buttons["Zoom in"]
        XCTAssertTrue(zoom.waitForExistence(timeout: 10))
        let canvas = app.scrollViews["artwork.canvas"]
        let canvasWindow = app.windows.containing(.scrollView, identifier: "artwork.canvas").firstMatch
        let figure = app.buttons["Go to figure"]
        let back = app.buttons["Back"]
        let done = app.navigationBars["Illustrations"].buttons["Done"]
        let closeCompanion = app.buttons["Close illustrations"]
        let startsInSheet = done.exists
        if canvasWindow.horizontalSizeClass == .compact && canvasWindow.frame.height > canvasWindow.frame.width {
            XCTAssertTrue(startsInSheet, "A compact portrait reader should inspect artwork in a sheet.")
        }
        let portraitClose = startsInSheet ? done : closeCompanion
        XCTAssertTrue(portraitClose.isHittable)
        func redAtCenter() throws -> Int {
            // The scroll view can extend into the trailing safe area. The inspection controls
            // share the image's usable pane and have equal padding on its two edges.
            let paneMidX = (back.frame.minX + figure.frame.maxX) / 2
            let frame = canvas.frame
            let screenshot = canvas.screenshot()
            let image = screenshot.image
            // UIKit draws the oriented image; a raw CGImage can have its axes rotated.
            let sample = UIGraphicsImageRenderer(size: CGSize(width: 1, height: 1), format: format).image { _ in
                image.draw(in: CGRect(x: 0.5 - (paneMidX - frame.minX), y: 0.5 - frame.height / 2,
                                      width: frame.width, height: frame.height))
            }
            let pixel = try XCTUnwrap(sample.cgImage)
            let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
            let context = try XCTUnwrap(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8,
                                                  bytesPerRow: 4, space: space,
                                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue))
            context.draw(pixel, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            let rgb = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
            if abs(Int(rgb[1]) - 51) > 5 || abs(Int(rgb[2]) - 153) > 5 {
                let attachment = XCTAttachment(screenshot: screenshot)
                attachment.name = "Canvas \(frame), sampling x \(paneMidX), image \(image.size), orientation \(image.imageOrientation.rawValue)"
                add(attachment)
            }
            XCTAssertEqual(Int(rgb[1]), 51, accuracy: 5)
            XCTAssertEqual(Int(rgb[2]), 153, accuracy: 5)
            return Int(rgb[0])
        }
        XCTAssertEqual(try redAtCenter(), 128, accuracy: 5)
        for _ in 0..<4 { zoom.tap() }
        let initial = try redAtCenter()
        let start = canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.82, dy: 0.5))
        let end = canvas.coordinate(withNormalizedOffset: CGVector(dx: 0.12, dy: 0.5))
        start.press(forDuration: 0.1, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.3)
        let panned = try redAtCenter()
        XCTAssertGreaterThan(panned, initial + 15)
        let portraitSize = canvas.frame.size
        let portraitWindowSize = canvasWindow.frame.size
        func rotate(to orientation: UIDeviceOrientation) async {
            device.orientation = orientation
            var lastFrame: CGRect?
            let resized = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                let previous = lastFrame
                lastFrame = nil
                guard device.orientation == orientation, canvasWindow.exists else { return false }
                let window = canvasWindow.frame
                let frame = canvas.frame
                guard !frame.isEmpty, window.insetBy(dx: -1, dy: -1).contains(frame) else { return false }
                if orientation == .portrait {
                    guard window.size == portraitWindowSize, frame.size == portraitSize, portraitClose.isHittable else {
                        return false
                    }
                } else {
                    guard closeCompanion.isHittable else { return false }
                    if startsInSheet && (window.width <= window.height || frame.size == portraitSize) { return false }
                }
                lastFrame = frame
                return frame == previous
            }, object: nil)
            await fulfillment(of: [resized], timeout: 10)
        }
        continueAfterFailure = true
        await rotate(to: .landscapeLeft)
        XCTAssertTrue(closeCompanion.wait(for: \.isHittable, toEqual: true, timeout: 10))
        let reader = app.webViews.firstMatch
        XCTAssertTrue(reader.isHittable)
        XCTAssertLessThanOrEqual(reader.frame.maxX, canvas.frame.minX + 1)
        XCTAssertTrue(menu.isEnabled)
        XCTAssertEqual(try redAtCenter(), panned, accuracy: 7)
        await rotate(to: .portrait)
        XCTAssertTrue(portraitClose.wait(for: \.isHittable, toEqual: true, timeout: 10))
        XCTAssertEqual(try redAtCenter(), panned, accuracy: 7)
        app.buttons["Fit"].tap()
        func showsZoom(_ percent: String) -> Bool {
            app.staticTexts.matching(NSPredicate(format: "label == %@ AND value == %@", "Zoom level", percent))
                .firstMatch.waitForExistence(timeout: 5)
        }
        XCTAssertTrue(showsZoom("100%"))
        XCTAssertEqual(try redAtCenter(), 128, accuracy: 5)
        zoom.tap()
        XCTAssertTrue(showsZoom("150%"))
        XCTAssertEqual(try redAtCenter(), 128, accuracy: 5)
        await rotate(to: .landscapeLeft)
        XCTAssertTrue(figure.wait(for: \.isEnabled, toEqual: true, timeout: 10))
        figure.tap()
        let jumpBack = app.buttons["reader.jumpBack"]
        XCTAssertTrue(jumpBack.wait(for: \.isEnabled, toEqual: true, timeout: 15))
        XCTAssertTrue(reader.images["Harbor map"].firstMatch.wait(for: \.isHittable, toEqual: true, timeout: 10))
        jumpBack.tap()
        XCTAssertTrue(reader.staticTexts["The ferry departs."].firstMatch.wait(for: \.isHittable, toEqual: true, timeout: 15))
        closeCompanion.tap()
        XCTAssertTrue(canvas.waitForNonExistence(timeout: 10))
        XCTAssertTrue(app.buttons["reader.jumpBack"].isEnabled)
        menu.tap()
        app.buttons["Illustrations"].tap()
        XCTAssertTrue(app.buttons["Inspect"].waitForExistence(timeout: 10))
        XCTAssertFalse(canvas.exists)

        // A reader settings sheet takes precedence if the companion no longer fits.
        app.buttons["Inspect"].tap()
        menu.tap()
        app.buttons["Text size"].tap()
        let cancel = app.buttons["Cancel"]
        XCTAssertTrue(cancel.waitForExistence(timeout: 10))
        let editorWindow = app.windows.containing(.button, identifier: "Cancel").firstMatch
        device.orientation = .portrait
        let portraitEditor = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            device.orientation == .portrait && editorWindow.exists &&
                editorWindow.frame.size == portraitWindowSize && cancel.isHittable
        }, object: nil)
        await fulfillment(of: [portraitEditor], timeout: 10)
        XCTAssertFalse(done.exists && done.isHittable)
        cancel.tap()
        XCTAssertTrue(portraitClose.wait(for: \.isHittable, toEqual: true, timeout: 10))
        XCTAssertTrue(app.buttons["Fit"].isHittable)
    }

    @MainActor func testUnavailableIllustrationHasAVisibleLabelInTheReader() async throws {
        let app = try await openMarkerReader(firstChapter: """
            <p>Before the map.</p><figure><svg role="img"><desc>The secret destination.</desc></svg></figure>
            <p>After the map.</p>
            """)
        let image = app.webViews.images["Illustration unavailable"].firstMatch
        XCTAssertTrue(image.wait(for: \.isHittable, toEqual: true, timeout: 20))
        XCTAssertTrue(app.webViews.staticTexts["After the map."].firstMatch.isHittable)
    }

    @MainActor private func openMarkerReader(twoSentences: Bool = false, markerCount: Int = 90,
                                            longFirstMarker: Bool = false, secondChapterOpening: String? = nil,
                                            vertical: Bool = false, fixedParagraphSize: Bool = false, nestedContents: Bool = false,
                                            firstChapter: String? = nil, illustration: Data? = nil,
                                            automaticFollow: Bool? = nil, launchArguments: [String] = []) async throws -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--qa-reset-library"]
        app.launch()
        XCTAssertTrue(app.buttons["shelf.demo"].waitForExistence(timeout: 15))
        app.terminate()
        let demoName = vertical ? "LanternFerryJA" : "LanternFerry"
        let demo = try XCTUnwrap(Bundle(for: Self.self).url(forResource: demoName, withExtension: "epub"))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".epub")
        defer { try? FileManager.default.removeItem(at: url) }
        try FileManager.default.copyItem(at: demo, to: url)
        let archive = try await Archive(url: url, accessMode: .update)
        func replaceEntry(_ path: String, with data: Data) async throws {
            let entries = try await archive.entries()
            try await archive.remove(XCTUnwrap(entries.first { $0.path == path }))
            try await archive.addEntry(with: path, type: .file, uncompressedSize: Int64(data.count)) { start, length in
                data.subdata(in: Int(start)..<(Int(start) + length))
            }
        }
        if let illustration { try await replaceEntry("OEBPS/Images/landing.jpg", with: illustration) }
        func replaceChapter(_ path: String, paragraphs: String) async throws {
            let link = vertical ? "<link rel=\"stylesheet\" href=\"../Styles/book.css\"/>" : ""
            let style = fixedParagraphSize ? "<style>p {font-size: 15px}</style>" : ""
            let html = Data(("<html><head>" + link + style + "</head><body>" + paragraphs + "</body></html>").utf8)
            try await replaceEntry(path, with: html)
        }
        let second = twoSentences ? " A boat returns from the other side with the last passengers of the afternoon." : ""
        let anchors = [1: "bank", 70: "桟橋"]
        let lines = (1...markerCount).map { index in
            if vertical {
                return "<p>Marker \(index) " + String(repeating: "船が岸辺に戻るのを待つ", count: 12) + "。</p>"
            }
            let extra = longFirstMarker && index == 1 ? String(repeating: " and watch the tide", count: 35) : ""
            let id = nestedContents ? anchors[index].map { " id=\"\($0)\"" } ?? "" : ""
            return "<p\(id)>Marker \(index) stands on the bank where the passengers wait for the returning ferry\(extra).\(second)</p>"
        }
        try await replaceChapter("OEBPS/Text/ch1.xhtml", paragraphs: firstChapter ?? lines.joined())
        if nestedContents {
            try await replaceChapter("OEBPS/Text/ch2.xhtml", paragraphs:
                #"<figure id="plate"><img src="../Images/landing.jpg" alt="Harbor chart"/></figure>"#)
            try await replaceChapter("OEBPS/Text/nav.xhtml", paragraphs: """
                <nav xmlns:ops="http://www.idpf.org/2007/ops" ops:type="toc"><ol>
                <li><a href="ch2.xhtml#plate">Morning</a><ol><li><span>Harbor</span><ol>
                <li><a href="ch1.xhtml#bank">Bank</a></li>
                <li><a href="ch1.xhtml#%E6%A1%9F%E6%A9%8B">Pier</a></li></ol></li></ol></li></ol></nav>
                """)
        }
        if let secondChapterOpening {
            try await replaceChapter("OEBPS/Text/ch2.xhtml", paragraphs: "<p>\(secondChapterOpening)</p><p>The boat landed.</p>")
        }
        app.launchArguments = ["--qa-library"] + launchArguments
        if let automaticFollow { app.launchArguments += ["-reading.follow", automaticFollow ? "YES" : "NO"] }
        app.open(url)
        let receipt = app.alerts["Import EPUB"].buttons["OK"]
        XCTAssertTrue(receipt.waitForExistence(timeout: 15))
        receipt.tap()
        app.buttons["shelf.read"].tap()
        return app
    }

    @MainActor private func visibleMarkers(in app: XCUIApplication) throws -> [String] {
        let page = app.webViews.firstMatch
        let snapshot = try page.snapshot()
        let viewport = snapshot.frame.intersection(app.frame)
        func visibleMarkers(_ node: XCUIElementSnapshot) -> [String] {
            let visible = node.elementType == .staticText && node.label.hasPrefix("Marker ") &&
                viewport.intersects(node.frame) && !node.frame.isEmpty
            return (visible ? [node.label] : []) + node.children.flatMap(visibleMarkers)
        }
        return visibleMarkers(snapshot)
    }

    @MainActor private func checkReader(demo: String, firstChapter: String, opening: String,
                                       chapter: String, passage: String) {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--qa-reset-library"]
        app.launch()
        let demo = app.buttons[demo]
        XCTAssertTrue(demo.waitForExistence(timeout: 15))
        demo.tap()
        let done = app.navigationBars["Import Results"].buttons["Done"]
        XCTAssertTrue(done.waitForExistence(timeout: 15))
        done.tap()
        let read = app.buttons["shelf.read"]
        read.tap()
        XCTAssertFalse(app.buttons["Try Again"].exists)
        func passageElement(_ text: String) -> XCUIElement {
            app.webViews.descendants(matching: .staticText).matching(
                NSPredicate(format: "label CONTAINS %@", text)).firstMatch
        }
        let options = app.buttons["reader.chapters"]
        func checkChapter(_ title: String) {
            XCTAssertTrue(options.wait(for: \.isEnabled, toEqual: true, timeout: 10))
            XCTAssertTrue(options.wait(for: \.label, toEqual: "Reader options, current chapter: \(title)", timeout: 5),
                          options.label)
        }
        XCTAssertTrue(passageElement(opening).wait(for: \.isHittable, toEqual: true, timeout: 20))
        checkChapter(firstChapter)
        options.tap()
        app.tapReaderOption(chapter)
        XCTAssertTrue(passageElement(passage).wait(for: \.isHittable, toEqual: true, timeout: 20))
        checkChapter(chapter)
        options.tap()
        app.revealReaderOption(app.buttons[chapter])
        keepReaderScreen("Current browsed chapter")
        app.buttons[chapter].tap()
        XCTAssertTrue(options.wait(for: \.isEnabled, toEqual: true, timeout: 10))
        app.buttons["Done"].tap()
        read.tap()
        XCTAssertTrue(passageElement(opening).wait(for: \.isHittable, toEqual: true, timeout: 20))
        checkChapter(firstChapter)
    }
}

extension XCUIApplication {
    @MainActor func tapShelfAction(_ identifier: String) {
        let shelf = scrollViews.containing(.button, identifier: "shelf.import").firstMatch
        let action = shelf.buttons[identifier]
        XCTAssertTrue(shelf.waitForExistence(timeout: 10))
        func isVisible() -> Bool {
            guard action.exists, !action.frame.isEmpty else { return false }
            let center = CGPoint(x: action.frame.midX, y: action.frame.midY)
            return shelf.frame.contains(center) && action.isHittable
        }
        for _ in 0..<4 {
            if isVisible() { break }
            if action.exists && action.frame.midY < shelf.frame.minY {
                shelf.swipeDown(velocity: .slow)
            } else {
                shelf.swipeUp(velocity: .slow)
            }
        }
        XCTAssertTrue(isVisible(), identifier)
        action.tap()
    }

    @MainActor fileprivate func closeIllustrations() {
        let sheet = navigationBars["Illustrations"]
        let close = sheet.exists ? sheet.buttons["Done"] : buttons["Close illustrations"]
        XCTAssertTrue(close.wait(for: \.isHittable, toEqual: true, timeout: 10))
        close.tap()
    }

    @MainActor func revealSettingsRow(_ row: XCUIElement, towardTop: Bool = false) {
        let form = collectionViews["settings.form"]
        XCTAssertTrue(form.waitForExistence(timeout: 5))
        for _ in 0..<6 {
            if row.exists && row.isHittable { return }
            if towardTop { form.swipeDown(velocity: .slow) } else { form.swipeUp(velocity: .slow) }
        }
        XCTAssertTrue(row.isHittable)
    }

    @MainActor fileprivate func revealReaderOption(_ option: XCUIElement) {
        guard !(option.exists && option.isHittable) else { return }
        let window = windows.containing(.button, identifier: "reader.layout").firstMatch
        guard window.exists, let snapshot = try? window.snapshot() else { return }

        // The collection can report its entire content height. Its enclosing
        // popover clips that frame to the part that actually accepts a drag.
        func viewport(in node: XCUIElementSnapshot, clippedTo bounds: CGRect, collection: CGRect? = nil) -> CGRect? {
            if node.identifier == "reader.layout" { return collection }
            let visible = node.frame.isEmpty ? bounds : bounds.intersection(node.frame)
            for child in node.children {
                if let match = viewport(in: child, clippedTo: visible,
                                        collection: node.elementType == .collectionView ? visible : collection) {
                    return match
                }
            }
            return nil
        }
        guard let menu = viewport(in: snapshot, clippedTo: snapshot.frame), !menu.isEmpty else { return }
        guard let list = window.collectionViews.allElementsBoundByAccessibilityElement.first(where: { $0.buttons["reader.layout"].exists }) else { return }
        let layout = list.buttons["reader.layout"]
        let appFrame = frame
        let origin = coordinate(withNormalizedOffset: .zero)
        var useNativeSwipe = false
        for _ in 0..<5 {
            if option.exists && option.isHittable { return }
            guard list.exists else { return }
            let keyboard = keyboards.firstMatch
            // The keyboard may stay in the hierarchy after it moves below the window.
            let keyboardFrame = keyboard.exists ? keyboard.frame.intersection(snapshot.frame) : .null
            if useNativeSwipe && !list.frame.intersects(keyboardFrame) {
                list.swipeUp(velocity: .slow)
                continue
            }
            var bottom = menu.maxY
            if !keyboardFrame.isNull {
                let covered = menu.intersection(keyboardFrame)
                if !covered.isEmpty && (covered.minX...covered.maxX).contains(menu.midX) { bottom = covered.minY }
            }
            let height = bottom - menu.minY
            guard height > 0 else { return }
            let x = menu.midX - appFrame.minX
            let y = menu.minY - appFrame.minY
            let start = origin.withOffset(CGVector(dx: x, dy: y + height * 0.8))
            let end = origin.withOffset(CGVector(dx: x, dy: y + height * 0.2))
            let previousY = layout.exists ? layout.frame.minY : nil
            start.press(forDuration: 0.05, thenDragTo: end)
            if option.exists && option.isHittable { return }
            // An unfolded display can translate an app-coordinate drag outside
            // the list. Switch gesture only if the same menu row stayed put.
            if let previousY, layout.exists && abs(layout.frame.minY - previousY) < 1 {
                useNativeSwipe = true
            }
        }
    }

    @MainActor func tapReaderOption(_ title: String) {
        let option = buttons[title]
        revealReaderOption(option)
        option.tap()
    }
}
