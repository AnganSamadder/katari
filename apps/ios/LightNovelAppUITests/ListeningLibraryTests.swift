import ReadiumZIPFoundation
import UIKit
import XCTest

/// Exercise the actual document-open path with an off-spine jacket, credits,
/// two front plates, an inline illustration and a separate translated EPUB.
@MainActor
final class ListeningLibraryTests: XCTestCase {
    private let first = "Mira stood on the landing, watching the dark river carry the last lights out to sea."
    private let second = "There was still time to catch the ferry."

    private func attach(_ source: XCUIScreenshotProviding, _ name: String) {
        let image = XCTAttachment(screenshot: source.screenshot())
        image.name = name
        image.lifetime = .keepAlways
        add(image)
    }

    private func start() -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--qa-reset-library"]
        app.launch()
        XCTAssertTrue(app.buttons["shelf.demo"].waitForExistence(timeout: 15))
        app.terminate()
        app.launchArguments = ["--qa-library"]
        return app
    }

    private func open(_ file: URL, in app: XCUIApplication) {
        app.open(file)
        let receipt = app.alerts["Import EPUB"]
        let added = receipt.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Added to your Shelf.")).firstMatch
        XCTAssertTrue(added.waitForExistence(timeout: 15))
        receipt.buttons["OK"].tap()
        XCTAssertTrue(receipt.waitForNonExistence(timeout: 5))
    }

    private func openLookup(_ app: XCUIApplication) {
        XCTAssertTrue(app.navigationBars["The Lantern Ferry"].waitForExistence(timeout: 5))
        let lookup = app.buttons["details.lookup"]
        if !lookup.exists || !lookup.isHittable || lookup.frame.maxY > app.frame.maxY - 44 {
            app.swipeUp(velocity: .slow)
        }
        XCTAssertTrue(lookup.wait(for: \.isHittable, toEqual: true, timeout: 5))
        lookup.tap()
        XCTAssertTrue(app.navigationBars["Find book details"].waitForExistence(timeout: 8))
    }

    func testLanguageSwitchChangesTheEditionAndLookupCanBeCancelledOffline() async throws {
        let app = start()
        let english = try await makeBook()
        let japanese = try await makeBook(japanese: true)
        open(english, in: app)
        let ja = app.buttons["shelf.language.ja"]
        let en = app.buttons["shelf.language.en"]
        XCTAssertTrue(ja.waitForExistence(timeout: 10))
        XCTAssertFalse(ja.isEnabled)
        XCTAssertTrue(en.isSelected)
        XCTAssertEqual(ja.value as? String, "Not imported")
        attach(app, "Shelf before importing the translation")
        for target in [en, ja, app.buttons["shelf.read"], app.buttons["shelf.listen"]] {
            XCTAssertGreaterThanOrEqual(target.frame.height, 43.5, target.identifier)
            XCTAssertGreaterThanOrEqual(target.frame.width, 43.5, target.identifier)
        }
        open(japanese, in: app)
        let title = app.buttons["shelf.book-details"]
        XCTAssertEqual(app.buttons.matching(identifier: "shelf.book-details").count, 1)
        XCTAssertTrue(ja.isEnabled)
        XCTAssertNotEqual(ja.value as? String, "Not imported")
        ja.tap()
        XCTAssertTrue(title.label.contains("灯の渡し舟"))
        XCTAssertTrue(ja.isSelected)
        attach(app, "Shelf Japanese edition")
        en.tap()
        XCTAssertTrue(title.label.contains("The Lantern Ferry"))
        XCTAssertTrue(title.label.contains("River Almanac, Volume 1"))
        XCTAssertTrue(en.isSelected)
        attach(app, "Shelf English edition")
        title.tap()
        XCTAssertTrue(app.navigationBars["The Lantern Ferry"].waitForExistence(timeout: 8))
        XCTAssertEqual(app.textFields["Series"].value as? String, "River Almanac")
        XCTAssertEqual(app.textFields["Volume"].value as? String, "1")
        attach(app, "Imported book details")
        openLookup(app)
        XCTAssertEqual(app.textFields["catalog.lookup.term"].value as? String, "The Lantern Ferry")
        attach(app, "Optional catalog search before submission")
        let lookupBar = app.navigationBars["Find book details"]
        lookupBar.buttons["Cancel"].tap()
        XCTAssertTrue(lookupBar.waitForNonExistence(timeout: 5))
        app.navigationBars["The Lantern Ferry"].buttons["Done"].tap()
        XCTAssertTrue(title.waitForExistence(timeout: 8))
        let search = app.textFields["Search your Shelf"]
        search.tap()
        search.typeText("Hazel Press\n")
        XCTAssertTrue(title.waitForExistence(timeout: 8))
        XCTAssertTrue(title.label.contains("The Lantern Ferry"))
    }

    func testReviewedMatchAddsMissingDetailsAndSurvivesRelaunch() async throws {
        let app = start()
        app.launchEnvironment["KATARI_QA_CATALOG_JSON"] = """
        {"docs":[
          {"key":"OL2W","title":"The Lantern Ferry","series_name":["River Almanac"],"series_position":["4"]},
          {"key":"OL1W","title":"The Lantern Ferry","author_name":["Aki Mori"],"series_name":["River Almanac"],
           "series_position":["1"],"subject":["River travel"],"editions":{"docs":[
             {"title":"The Lantern Ferry","language":["eng"],"publisher":["Another Press"],"publish_date":["2021"]}
           ]}}
        ]}
        """
        // Launch with the offline catalog before delivering the document.
        app.launch()
        XCTAssertTrue(app.buttons["shelf.demo"].waitForExistence(timeout: 10))
        open(try await makeBook(), in: app)
        let book = app.buttons["shelf.book-details"]
        XCTAssertTrue(book.waitForExistence(timeout: 8))
        book.tap()
        openLookup(app)
        let search = app.buttons["catalog.lookup.search"]
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        search.tap()
        let best = app.buttons["catalog.lookup.best"]
        XCTAssertTrue(best.waitForExistence(timeout: 8))
        XCTAssertTrue(best.label.contains("Aki Mori"))
        XCTAssertTrue(best.label.contains("River Almanac · Vol. 1"))
        attach(app, "Best matching volume")
        best.tap()
        XCTAssertTrue(app.navigationBars["Review match"].waitForExistence(timeout: 5))
        attach(app, "Review new details before saving")
        for (label, expected) in [("Published", "2021"), ("Subjects", "River travel")] {
            let row = app.descendants(matching: .any).matching(identifier: "catalog.match.\(label.lowercased())").element
            XCTAssertTrue(row.waitForExistence(timeout: 5), label)
            XCTAssertEqual(row.label, label)
            XCTAssertEqual(row.value as? String, expected, label)
        }
        let save = app.buttons["Save match"]
        if !save.isHittable { app.swipeUp() }
        save.tap()
        XCTAssertTrue(app.navigationBars["Review match"].waitForNonExistence(timeout: 6))
        app.navigationBars["The Lantern Ferry"].buttons["Done"].tap()
        app.terminate()
        app.launch()
        XCTAssertTrue(book.waitForExistence(timeout: 8))
        let query = app.textFields["Search your Shelf"]
        query.tap()
        query.typeText("Hazel Press River travel 2021\n")
        XCTAssertTrue(book.wait(for: \.isHittable, toEqual: true, timeout: 5))
        XCTAssertTrue(book.label.contains("The Lantern Ferry"))
    }

    func testCurrentLineStaysCenteredWhenTheCoverExpires() async throws {
        let app = start()
        open(try await makeBook(includeGallery: false), in: app)
        app.terminate()
        app.launchArguments += ["-audio.minimum", "10", "-audio.maximum", "10"]
        app.launch()
        app.tapShelfAction("shelf.listen")
        let art = app.buttons["player.illustration"]
        let transcript = app.scrollViews["player.transcript"]
        let line = app.buttons["player.currentPassage"]
        XCTAssertTrue(art.waitForExistence(timeout: 8))
        XCTAssertTrue(line.waitForExistence(timeout: 5))
        XCTAssertTrue(art.waitForNonExistence(timeout: 16))
        let play = app.buttons["player.toggle"]
        XCTAssertEqual(play.label, "Pause")
        play.tap()
        XCTAssertTrue(play.wait(for: \.label, toEqual: "Play", timeout: 5))
        XCTAssertTrue(transcript.waitForExistence(timeout: 5))
        XCTAssertTrue(line.waitForExistence(timeout: 5))
        XCTAssertTrue(line.isSelected)
        let viewport = transcript.frame
        XCTAssertGreaterThan(viewport.height, 0)
        XCTAssertLessThanOrEqual(abs(line.frame.midY - viewport.midY), max(12, viewport.height * 0.08))
        attach(app, "Following after the cover fades")
    }

    func testManualBrowsingSurvivesTheLastPictureFadingInLandscape() async throws {
        let app = start()
        open(try await makeBook(includeGallery: false), in: app)
        app.terminate()
        let device = XCUIDevice.shared
        let original = device.orientation
        defer { device.orientation = original.isValidInterfaceOrientation ? original : .portrait }
        device.orientation = .landscapeLeft
        app.launchArguments += ["-audio.minimum", "10", "-audio.maximum", "10"]
        app.launch()
        app.tapShelfAction("shelf.listen")
        let art = app.buttons["player.illustration"]
        XCTAssertTrue(art.waitForExistence(timeout: 8))
        let transcript = app.scrollViews["player.transcript"]
        transcript.swipeUp()
        let follow = app.buttons["player.follow"]
        XCTAssertTrue(follow.waitForExistence(timeout: 4))
        XCTAssertTrue(art.waitForNonExistence(timeout: 16))
        XCTAssertTrue(follow.isHittable)
        XCTAssertEqual(app.buttons["player.toggle"].label, "Pause")
        attach(XCUIScreen.main, "Browsing after the illustration fades")
        let window = app.windows.containing(.scrollView, identifier: "player.transcript").firstMatch.frame
        XCTAssertGreaterThan(window.width, window.height)
        follow.tap()
        XCTAssertTrue(follow.waitForNonExistence(timeout: 5))
        app.buttons["player.toggle"].tap()
    }

    func testLongPassageStartsInViewAtAccessibilitySize() async throws {
        let app = start()
        open(try await makeBook(), in: app)
        app.terminate()
        app.launchArguments += ["-UIPreferredContentSizeCategoryName", UIContentSizeCategory.accessibilityExtraLarge.rawValue]
        app.launch()
        app.tapShelfAction("shelf.listen")
        let play = app.buttons["player.toggle"]
        XCTAssertTrue(play.wait(for: \.label, toEqual: "Pause", timeout: 10))
        play.tap()
        let transcript = app.scrollViews["player.transcript"]
        let line = app.buttons["player.currentPassage"]
        XCTAssertTrue(line.wait(for: \.label, toEqual: first, timeout: 5))
        XCTAssertTrue(line.isSelected)
        XCTAssertTrue(app.buttons["player.illustration"].waitForExistence(timeout: 8))
        XCTAssertTrue(transcript.waitForExistence(timeout: 5))
        let title = app.staticTexts["player.title"]
        XCTAssertEqual(title.label, "The Lantern Ferry")
        XCTAssertFalse(title.frame.intersects(app.buttons["Nightstand"].frame))
        let chapters = app.buttons["player.chapters"]
        XCTAssertTrue(chapters.isHittable)
        XCTAssertEqual(chapters.value as? String, "The last crossing")
        XCTAssertGreaterThanOrEqual(chapters.frame.height, 43.5)
        XCTAssertGreaterThanOrEqual(chapters.frame.width, 43.5)
        XCTAssertFalse(chapters.frame.intersects(transcript.frame))
        XCTAssertGreaterThanOrEqual(line.frame.minY, transcript.frame.minY - 2)
        XCTAssertGreaterThan(line.frame.intersection(transcript.frame).height, 44)
        // The fixture's full opening fits at this size on the compact portrait phone.
        // Longer passages and smaller viewports must still scroll from the first line.
        let window = app.windows.containing(.scrollView, identifier: "player.transcript").firstMatch.frame
        if window.width >= 390, window.height >= 844, window.width < window.height {
            XCTAssertLessThanOrEqual(line.frame.maxY, transcript.frame.maxY + 2)
        }
        XCTAssertFalse(transcript.frame.intersects(play.frame))
        attach(app, "Large type listening")
    }

    func testListenSkipsCreditsQueuesPicturesAndFollowsSelectedLines() async throws {
        let app = start()
        open(try await makeBook(), in: app)
        app.buttons["shelf.listen"].tap()
        let play = app.buttons["player.toggle"]
        let line = app.buttons["player.currentPassage"]
        let art = app.buttons["player.illustration"]
        let done = app.navigationBars["The Lantern Ferry"].buttons["Done"]
        func checkExit(_ step: String, file: StaticString = #filePath, line: UInt = #line) {
            XCTAssertTrue(done.wait(for: \.isHittable, toEqual: true, timeout: 6),
                          "The player lost its Done button after \(step)", file: file, line: line)
            XCTAssertEqual(app.staticTexts["player.title"].label, "The Lantern Ferry", file: file, line: line)
        }
        XCTAssertTrue(play.wait(for: \.label, toEqual: "Pause", timeout: 10))
        play.tap()
        XCTAssertTrue(line.wait(for: \.label, toEqual: first, timeout: 6))
        XCTAssertTrue(art.wait(for: \.label, toEqual: "Book cover", timeout: 8))
        XCTAssertGreaterThan(art.frame.height, 60)
        let embeddedHeight = art.frame.height
        attach(app, "Listening with publisher cover")
        let expanded = app.buttons["player.illustration.expanded"]
        art.tap()
        XCTAssertTrue(expanded.wait(for: \.isHittable, toEqual: true, timeout: 6))
        XCTAssertEqual(expanded.label, "Book cover")
        XCTAssertGreaterThan(expanded.frame.height, embeddedHeight)
        attach(app, "Listening cover inspection")
        expanded.tap()
        XCTAssertTrue(expanded.waitForNonExistence(timeout: 6))
        XCTAssertTrue(art.wait(for: \.isHittable, toEqual: true, timeout: 6))
        XCTAssertEqual(line.label, first)
        XCTAssertEqual(play.label, "Play")
        play.tap()
        XCTAssertTrue(art.wait(for: \.label, toEqual: "A ferry under the moon.", timeout: 19))
        play.tap()
        XCTAssertTrue(play.wait(for: \.label, toEqual: "Play", timeout: 5))
        attach(app, "Listening after opening queue advanced")
        let transcript = app.scrollViews["player.transcript"]
        let paused = line.label
        art.tap()
        XCTAssertTrue(expanded.wait(for: \.isHittable, toEqual: true, timeout: 6))
        XCTAssertEqual(expanded.label, "A ferry under the moon.")
        let originalZoom = try XCTUnwrap(expanded.value as? String)
        expanded.pinch(withScale: 2, velocity: 1.5)
        let zoomed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value != %@", originalZoom), object: expanded)
        await fulfillment(of: [zoomed], timeout: 6)
        attach(app, "Listening illustration magnified")
        let close = app.buttons["player.illustration.close"]
        XCTAssertTrue(close.isHittable)
        close.tap()
        XCTAssertTrue(expanded.waitForNonExistence(timeout: 6))
        XCTAssertTrue(art.wait(for: \.isHittable, toEqual: true, timeout: 6))
        XCTAssertEqual(art.label, "A ferry under the moon.")
        XCTAssertEqual(line.label, paused)
        XCTAssertEqual(play.label, "Play")
        checkExit("closing a magnified illustration")
        transcript.swipeUp()
        let follow = app.buttons["player.follow"]
        XCTAssertTrue(follow.waitForExistence(timeout: 5))
        checkExit("scrolling the transcript")
        XCTAssertGreaterThanOrEqual(follow.frame.height, 43.5)
        follow.tap()
        XCTAssertTrue(follow.waitForNonExistence(timeout: 5))
        XCTAssertTrue(line.wait(for: \.label, toEqual: paused, timeout: 6))
        XCTAssertEqual(play.label, "Play")
        checkExit("returning to narration")
        let chapterTitle = app.buttons["player.chapters"]
        XCTAssertEqual(chapterTitle.value as? String, "The last crossing")
        XCTAssertGreaterThan(chapterTitle.frame.width, 95)
        XCTAssertGreaterThanOrEqual(chapterTitle.frame.minY, transcript.frame.maxY - 1)
        XCTAssertGreaterThanOrEqual(chapterTitle.frame.height, 43.5)
        chapterTitle.tap()
        let chapters = app.navigationBars["Chapters"]
        XCTAssertTrue(chapters.waitForExistence(timeout: 6))
        let current = app.buttons["The last crossing"]
        XCTAssertTrue(current.wait(for: \.isSelected, toEqual: true, timeout: 6))
        XCTAssertTrue(app.buttons["The morning ticket"].exists)
        XCTAssertFalse(app.buttons["Copyright"].exists)
        XCTAssertFalse(app.buttons["Illustrations"].exists)
        attach(app, "Listening chapters with active selection")
        current.tap()
        XCTAssertTrue(chapters.waitForNonExistence(timeout: 6))
        XCTAssertTrue(line.wait(for: \.label, toEqual: first, timeout: 8))
        XCTAssertTrue(art.wait(for: \.label, toEqual: "Book cover", timeout: 6))
        let next = app.buttons["player.line.2"]
        XCTAssertTrue(next.wait(for: \.isHittable, toEqual: true, timeout: 6))
        XCTAssertEqual(next.label, second)
        next.tap()
        XCTAssertTrue(line.wait(for: \.label, toEqual: second, timeout: 6))
        XCTAssertTrue(line.isSelected)
        XCTAssertEqual(art.label, "Book cover")
        XCTAssertEqual(play.label, "Play")
        func setIllustrations(_ enabled: Bool) {
            app.buttons["Playback options"].tap()
            app.buttons["Listening display"].tap()
            let settings = app.navigationBars["Listening display"]
            XCTAssertTrue(settings.waitForExistence(timeout: 6))
            let toggle = app.switches["listening.illustrations"]
            XCTAssertTrue(toggle.wait(for: \.isHittable, toEqual: true, timeout: 6))
            XCTAssertEqual(toggle.value as? String, enabled ? "0" : "1")
            if !enabled { attach(app, "Illustration timing and transcript settings") }
            toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
            let value = NSPredicate(format: "value == %@", enabled ? "1" : "0")
            XCTAssertTrue(app.switches.matching(value).matching(identifier: "listening.illustrations").firstMatch
                .waitForExistence(timeout: 5))
            settings.buttons["Done"].tap()
            XCTAssertTrue(settings.waitForNonExistence(timeout: 6))
        }
        setIllustrations(false)
        let hidden = art.waitForNonExistence(timeout: 5)
        let textOnlyPassage = line.label
        attach(app, "Text only listening")
        // Restore the preference before asserting. A failure must not leave
        // later illustration cases running in text-only mode.
        setIllustrations(true)
        XCTAssertTrue(hidden)
        XCTAssertEqual(textOnlyPassage, second)
        XCTAssertTrue(art.waitForExistence(timeout: 6))
        checkExit("restoring illustrations")

        // With no maximum the previous picture stays until the new one is
        // reached, even if we jump chapters or tap back across the change.
        app.buttons["player.chapters"].tap()
        XCTAssertTrue(chapters.waitForExistence(timeout: 6))
        app.buttons["The morning ticket"].tap()
        XCTAssertTrue(chapters.waitForNonExistence(timeout: 6))
        XCTAssertTrue(line.wait(for: \.label, toEqual: "In the morning, Mira unfolded the ticket.", timeout: 6))
        XCTAssertTrue(art.wait(for: \.label, toEqual: "The lantern on the far bank.", timeout: 6))
        let nextPassage = app.buttons["Next passage"]
        nextPassage.tap()
        XCTAssertTrue(line.wait(for: \.label, toEqual: "A neat blue stamp marked the return crossing.", timeout: 6))
        XCTAssertEqual(art.label, "The lantern on the far bank.")
        nextPassage.tap()
        XCTAssertTrue(art.wait(for: \.label, toEqual: "A lantern at the ferry landing.", timeout: 8))
        XCTAssertEqual(line.label, "The water held its breath.")
        XCTAssertEqual(play.label, "Play")
        attach(app, "Illustration at the second chapter cue")
        app.buttons["Previous passage"].tap()
        XCTAssertTrue(art.wait(for: \.label, toEqual: "The lantern on the far bank.", timeout: 6))
        XCTAssertEqual(line.label, "A neat blue stamp marked the return crossing.")
        checkExit("changing chapters and stepping back")
        done.tap()
        XCTAssertTrue(play.waitForNonExistence(timeout: 6))
        XCTAssertTrue(app.buttons["shelf.listen"].wait(for: \.isHittable, toEqual: true, timeout: 6))
    }

    func testPausedTranscriptTapsRebuildOpeningPicturesAndTextOnlyGap() async throws {
        let app = start()
        open(try await makeBook(), in: app)
        app.terminate()
        // Use a slow voice and a short, finite window so adjacent transcript
        // lines cross the boundaries without waiting for a timed narration run.
        app.launchArguments += ["-audio.minimum", "10", "-audio.maximum", "10"]
        app.launch()
        app.tapShelfAction("shelf.listen")
        let toggle = app.buttons["player.toggle"]
        let current = app.buttons["player.currentPassage"]
        let art = app.buttons["player.illustration"]
        XCTAssertTrue(toggle.wait(for: \.label, toEqual: "Pause", timeout: 10))
        toggle.tap()
        XCTAssertTrue(current.wait(for: \.label, toEqual: first, timeout: 6))
        XCTAssertTrue(art.wait(for: \.label, toEqual: "Book cover", timeout: 6))
        let speed = app.buttons["player.speed"]
        speed.tap()
        app.buttons["0.5×"].tap()
        XCTAssertTrue(speed.wait(for: \.label, toEqual: "Speed · 0.5×", timeout: 6))
        let window = app.windows.containing(.scrollView, identifier: "player.transcript").firstMatch.frame
        let fullSize = min(window.width, window.height) >= 390 && max(window.width, window.height) >= 844
        func tapLine(_ index: Int, expecting label: String, picture: String, capture: String? = nil) {
            let target = app.buttons["player.line.\(index)"]
            XCTAssertTrue(target.wait(for: \.isHittable, toEqual: true, timeout: 6))
            if index == 2, fullSize {
                // Keep a full next-line tap target clear of both fades,
                // including on the wide inner display after unfolding.
                let pane = app.scrollViews["player.transcript"].frame
                let readable = pane.insetBy(dx: 0, dy: pane.height * 0.14)
                XCTAssertFalse(art.frame.intersects(readable))
                let next = target.frame
                let visible = next.intersection(readable).height
                if capture != nil {
                    attach(app, "Opening transcript with \(String(format: "%.1f", visible)) pt of the next passage")
                }
                XCTAssertGreaterThanOrEqual(visible, 43.5,
                    "Window \(window), transcript \(pane), current \(current.frame), next \(next)")
            }
            target.tap()
            // Capture the tap response before XCTest's label polling can mask
            // a stale picture. The later attachment records the settled state.
            if let capture { attach(app, capture) }
            XCTAssertTrue(current.wait(for: \.label, toEqual: label, timeout: 6))
            XCTAssertTrue(art.wait(for: \.label, toEqual: picture, timeout: 6))
            XCTAssertEqual(toggle.label, "Play")
        }
        tapLine(2, expecting: second, picture: "A ferry under the moon.", capture: "Ferry tap before polling")
        attach(app, "Paused jump to the second picture")
        tapLine(1, expecting: first, picture: "Book cover")
        attach(app, "Rewound to the jacket")
        tapLine(2, expecting: second, picture: "A ferry under the moon.")
        let next = app.buttons["Next passage"]
        next.tap()
        XCTAssertTrue(current.wait(for: \.label, toEqual: "Behind her, a match flared and went out.", timeout: 6))
        tapLine(4, expecting: "The boatman had seen her, after all.", picture: "Lanterns gathered on the water.")
        attach(app, "Third picture before the text gap")
        next.tap()
        XCTAssertTrue(current.wait(for: \.label, toEqual: "He lifted his lantern.", timeout: 6))
        XCTAssertTrue(art.waitForNonExistence(timeout: 6))
        attach(app, "Text between pictures after the maximum")
        tapLine(4, expecting: "The boatman had seen her, after all.", picture: "Lanterns gathered on the water.",
                capture: "Rewind from text before polling")
        attach(app, "Picture restored by rewinding out of the gap")
    }

    func testPlayingTranscriptTapRewindsThePictureAndKeepsReading() async throws {
        let app = start()
        open(try await makeBook(), in: app)
        app.terminate()
        app.launchArguments += ["-audio.minimum", "10", "-audio.maximum", "0"]
        app.launch()
        app.tapShelfAction("shelf.listen")
        let toggle = app.buttons["player.toggle"]
        let current = app.buttons["player.currentPassage"]
        let art = app.buttons["player.illustration"]
        XCTAssertTrue(toggle.wait(for: \.label, toEqual: "Pause", timeout: 10))
        toggle.tap()
        let speed = app.buttons["player.speed"]
        speed.tap()
        app.buttons["0.5×"].tap()
        XCTAssertTrue(speed.wait(for: \.label, toEqual: "Speed · 0.5×", timeout: 6))
        let next = app.buttons["player.line.2"]
        XCTAssertTrue(next.wait(for: \.isHittable, toEqual: true, timeout: 6))
        toggle.tap()
        XCTAssertEqual(toggle.label, "Pause")
        XCTAssertEqual(current.label, first)
        next.tap()
        XCTAssertTrue(current.wait(for: \.label, toEqual: second, timeout: 6))
        // Polling each element separately can outlast the sentence and let
        // auto-follow scroll the rewind target offscreen.
        XCTAssertEqual(art.label, "A ferry under the moon.")
        XCTAssertEqual(toggle.label, "Pause")
        let prior = app.buttons["player.line.1"]
        XCTAssertTrue(prior.isHittable)

        prior.tap()
        XCTAssertTrue(current.wait(for: \.label, toEqual: first, timeout: 6))
        XCTAssertTrue(art.wait(for: \.label, toEqual: "Book cover", timeout: 6))
        XCTAssertEqual(toggle.label, "Pause")
        attach(app, "Playing after tapping the opening sentence")
        // Require actual progression, not just a playing indicator.
        XCTAssertTrue(current.wait(for: \.label, toEqual: second, timeout: 40),
                      "No advance after forward and backward taps. Control \(toggle.label), passage \(current.label)")
        XCTAssertEqual(toggle.label, "Pause")
        toggle.tap()
        XCTAssertTrue(toggle.wait(for: \.label, toEqual: "Play", timeout: 6))
    }

    func testChangingTheMinimumAndMaximumWhilePausedRecomputesTheSameLine() async throws {
        let app = start()
        open(try await makeBook(), in: app)
        app.tapShelfAction("shelf.listen")
        let toggle = app.buttons["player.toggle"]
        XCTAssertTrue(toggle.wait(for: \.label, toEqual: "Pause", timeout: 10))
        toggle.tap()
        let speed = app.buttons["player.speed"]
        speed.tap()
        app.buttons["0.5×"].tap()
        XCTAssertTrue(speed.wait(for: \.label, toEqual: "Speed · 0.5×", timeout: 6))
        app.buttons["Next passage"].tap()
        let current = app.buttons["player.currentPassage"]
        XCTAssertTrue(current.wait(for: \.label, toEqual: second, timeout: 6))

        let settings = app.navigationBars["Listening display"]
        let minimum = app.buttons["listening.minimum"]
        let maximum = app.buttons["listening.maximum"]
        func openSettings() {
            app.buttons["Playback options"].tap()
            app.buttons["Listening display"].tap()
            XCTAssertTrue(minimum.wait(for: \.isHittable, toEqual: true, timeout: 6))
        }
        func choose(_ picker: XCUIElement, _ option: String) {
            let title = picker.label.prefix { $0 != "," }
            let expected = "\(title), \(option)"
            if picker.label == expected { return }
            picker.tap()
            app.buttons[option].tap()
            XCTAssertTrue(picker.wait(for: \.label, toEqual: expected, timeout: 5))
        }
        func closeSettings() {
            settings.buttons["Done"].tap()
            XCTAssertTrue(settings.waitForNonExistence(timeout: 6))
        }
        openSettings()
        let oldMinimum = try XCTUnwrap(minimum.label.components(separatedBy: ", ").dropFirst().first)
        let oldMaximum = try XCTUnwrap(maximum.label.components(separatedBy: ", ").dropFirst().first)
        let art = app.buttons["player.illustration"]
        choose(maximum, "No limit")
        choose(minimum, "20 seconds")
        closeSettings()
        let longer = art.wait(for: \.label, toEqual: "Book cover", timeout: 6)
        openSettings()
        choose(minimum, "10 seconds")
        closeSettings()
        let shorter = art.wait(for: \.label, toEqual: "A ferry under the moon.", timeout: 6)
        let sameLine = current.label == second

        for _ in 0..<3 { app.buttons["Next passage"].tap() }
        let later = "He lifted his lantern."
        XCTAssertTrue(current.wait(for: \.label, toEqual: later, timeout: 6))
        let picture = "Lanterns gathered on the water."
        let unlimited = art.wait(for: \.label, toEqual: picture, timeout: 6)
        openSettings()
        choose(maximum, "10 seconds")
        closeSettings()
        let expired = art.waitForNonExistence(timeout: 6)
        openSettings()
        choose(maximum, "No limit")
        closeSettings()
        let restored = art.wait(for: \.label, toEqual: picture, timeout: 6)
        openSettings()
        choose(minimum, oldMinimum)
        choose(maximum, oldMaximum)
        closeSettings()
        XCTAssertTrue(longer)
        XCTAssertTrue(shorter)
        XCTAssertTrue(sameLine)
        XCTAssertTrue(unlimited)
        XCTAssertTrue(expired)
        XCTAssertTrue(restored)
        XCTAssertEqual(current.label, later)
        XCTAssertEqual(toggle.label, "Play")
    }

    func testChapterMenuJumpsAcrossAPublisherDividerAndOpeningPicture() async throws {
        let app = start()
        let pages = [
            ("Welcome", "<p>Begin Reading</p><p>Table of Contents</p><p>Copyright Page</p>"),
            ("Prologue: Low tide", "<p>\(first)</p>"),
            ("Chapter 1: Departure", "<p>At the pier.</p>"),
            ("4", "<p>By the lanterns.</p>"), ("5", "<p>Under the bridge.</p>"),
            ("8", "<p>In the harbor, the tide was turning and the last of the boats were coming in.</p>"),
            ("Chapter 2: Shore", "<h1>Chapter 2: Shore</h1>"),
            ("Section 8", #"<figure><img src="../Images/landing.jpg" alt="Jetty at dawn"/></figure>"#),
            ("River Almanac", "<p>Past the bridge.</p>"),
            ("River Almanac", "<p>The jetty appeared.</p>")
        ]
        open(try await makeBook(includeGallery: false, openingPages: pages), in: app)
        app.tapShelfAction("shelf.listen")
        let play = app.buttons["player.toggle"]
        let line = app.buttons["player.currentPassage"]
        let art = app.buttons["player.illustration"]
        let chapters = app.buttons["player.chapters"]
        XCTAssertTrue(play.wait(for: \.label, toEqual: "Pause", timeout: 10))
        play.tap()
        XCTAssertTrue(line.wait(for: \.label, toEqual: first, timeout: 6))
        XCTAssertEqual(chapters.value as? String, "Prologue")
        chapters.tap()
        let list = app.navigationBars["Chapters"]
        XCTAssertTrue(list.waitForExistence(timeout: 6))
        XCTAssertTrue(app.buttons["Prologue"].isSelected)
        XCTAssertTrue(app.buttons["Chapter 1: Departure"].exists)
        let shore = app.buttons["Chapter 2: Shore"]
        XCTAssertTrue(shore.isHittable)
        for noise in ["Welcome", "Prologue: Low tide", "4", "5", "8", "Section 8", "River Almanac"] {
            XCTAssertFalse(app.buttons[noise].exists, noise)
        }
        attach(app, "Story chapters without publisher navigation")
        shore.tap()
        XCTAssertTrue(list.waitForNonExistence(timeout: 6))
        XCTAssertTrue(line.wait(for: \.label, toEqual: "Past the bridge.", timeout: 6))
        XCTAssertTrue(art.wait(for: \.label, toEqual: "Jetty at dawn", timeout: 8))
        XCTAssertEqual(chapters.value as? String, "Chapter 2: Shore")
        XCTAssertEqual(play.label, "Play")
        attach(app, "Opening picture after jumping past a divider")
    }

    private func makeBook(japanese: Bool = false, includeGallery: Bool = true,
                          openingPages: [(title: String, body: String)] = []) async throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let source = try XCTUnwrap(Bundle(for: Self.self).url(forResource: japanese ? "LanternFerryJA" : "LanternFerry",
                                                                withExtension: "epub"))
        let url = folder.appendingPathComponent("River.epub")
        try FileManager.default.copyItem(at: source, to: url)
        let archive = try await Archive(url: url, accessMode: .update)
        func add(_ path: String, _ data: Data) async throws {
            try await archive.addEntry(with: path, type: .file, uncompressedSize: Int64(data.count)) { start, length in
                data.subdata(in: Int(start)..<(Int(start) + length))
            }
        }
        func edit(_ path: String, _ change: (String) -> String) async throws {
            let contents = try await archive.entries()
            let entry = try XCTUnwrap(contents.first { $0.path == path })
            let file = folder.appendingPathComponent(URL(fileURLWithPath: path).lastPathComponent)
            _ = try await archive.extract(entry, to: file)
            let text = try String(contentsOf: file, encoding: .utf8)
            try await archive.remove(entry)
            try await add(path, Data(change(text).utf8))
        }
        let gallery = includeGallery ? #"<itemref idref="gallery"/>"# : ""
        var manifest = "", spine = ""
        for (index, page) in openingPages.enumerated() {
            let id = "opening\(index)"
            let html = "<html><head><title>\(page.title)</title></head><body>\(page.body)</body></html>"
            try await add("OEBPS/Text/\(id).xhtml", Data(html.utf8))
            manifest += #"<item id="\#(id)" href="Text/\#(id).xhtml" media-type="application/xhtml+xml"/>"#
            spine += #"<itemref idref="\#(id)"/>"#
        }
        try await edit("OEBPS/content.opf") { content in
            content.replacingOccurrences(of: "</metadata>", with: """
              <dc:publisher>\(japanese ? "川文庫" : "Hazel Press")</dc:publisher>
              <meta property="belongs-to-collection" id="river">River Almanac</meta>
              <meta refines="#river" property="collection-type">series</meta>
              <meta refines="#river" property="group-position">01</meta></metadata>
              """)
                .replacingOccurrences(of: "</manifest>", with: """
                  <item id="cover" properties="cover-image" href="Images/book.jpg" media-type="image/jpeg"/>
                  <item id="lanterns" href="Images/lanterns.png" media-type="image/png"/>
                  <item id="credits" href="Text/start.xhtml" media-type="application/xhtml+xml"/>
                  <item id="gallery" href="Text/plates.xhtml" media-type="application/xhtml+xml"/>\(manifest)</manifest>
                  """)
                .replacingOccurrences(of: #"<itemref idref="one"/>"#,
                                      with: #"<itemref idref="credits"/>\#(gallery)\#(spine)<itemref idref="one"/>"#)
        }
        let opening = """
        <html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops"><head><title>Copyright</title></head>
        <body epub:type="copyright-page"><p>All rights reserved.</p></body></html>
        """
        let plates = """
        <html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops"><head><title>Illustrations</title></head>
        <body epub:type="frontmatter">
        <img src="../Images/landing.jpg" alt="A ferry under the moon."/>
        <img src="../Images/lanterns.png" alt="Lanterns gathered on the water."/></body></html>
        """
        try await add("OEBPS/Text/start.xhtml", Data(opening.utf8))
        try await add("OEBPS/Text/plates.xhtml", Data(plates.utf8))
        try await add("OEBPS/Images/book.jpg", jacket(japanese: japanese))
        try await add("OEBPS/Images/lanterns.png", lanterns())
        if !japanese {
            let paragraphs = [first, second, "Behind her, a match flared and went out.",
                              "The boatman had seen her, after all.", "He lifted his lantern.",
                              "The light traced a little path on the water.", "She took the ticket from her pocket."]
            let prose = Array(repeating: paragraphs, count: 5).joined().map { "<p>\($0)</p>" }.joined()
            try await edit("OEBPS/Text/ch1.xhtml") { text in
                text.replacingOccurrences(of: #"<p id="ticket">A folded ticket lay beneath the lantern.</p>"#, with: prose)
                    .replacingOccurrences(of: "A lantern at the ferry landing.", with: "The lantern on the far bank.")
                    .replacingOccurrences(of: "</section>", with: "<p>They stayed on the bank until the last light had faded from the river and the stars came out above the bridge.</p></section>")
            }
        }
        return url
    }

    // Distinct square art so screenshots can catch a stale bitmap even when
    // the accessibility label has already advanced to the right passage.
    private func lanterns() -> Data {
        let size = CGSize(width: 480, height: 480)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).pngData { renderer in
            UIColor(red: 0.18, green: 0.14, blue: 0.34, alpha: 1).setFill()
            renderer.fill(CGRect(origin: .zero, size: size))
            UIColor(red: 0.10, green: 0.10, blue: 0.23, alpha: 1).setFill()
            renderer.fill(CGRect(x: 0, y: 216, width: 480, height: 264))
            let light = UIColor(red: 1, green: 0.78, blue: 0.39, alpha: 1)
            let lanterns: [(CGFloat, CGFloat, CGFloat)] = [(84, 201, 23), (218, 114, 42), (370, 176, 30)]
            for (x, y, radius) in lanterns {
                light.setFill()
                renderer.cgContext.fillEllipse(in: CGRect(x: x - radius, y: y - radius, width: radius * 2, height: radius * 2))
                for i in 0..<8 {
                    let width = radius * (2 - CGFloat(i) / 5)
                    light.withAlphaComponent(0.72 - CGFloat(i) * 0.08).setFill()
                    renderer.fill(CGRect(x: x - width / 2, y: 240 + CGFloat(i) * 26, width: width, height: 5))
                }
            }
        }
    }

    private func jacket(japanese: Bool) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: 510, height: 750), format: format).jpegData(withCompressionQuality: 0.92) { renderer in
            let ink = UIColor(red: 1, green: 0.94, blue: 0.77, alpha: 1)
            let sky = japanese ? UIColor(red: 0.4, green: 0.13, blue: 0.13, alpha: 1)
                               : UIColor(red: 0.04, green: 0.27, blue: 0.33, alpha: 1)
            sky.setFill()
            renderer.fill(CGRect(x: 0, y: 0, width: 510, height: 750))
            ink.setFill()
            renderer.cgContext.fillEllipse(in: CGRect(x: 232, y: 284, width: 204, height: 204))
            for i in 0..<14 {
                let y = CGFloat(401 + 15 * i)
                let wave = UIBezierPath()
                wave.move(to: CGPoint(x: 0, y: y))
                wave.addCurve(to: CGPoint(x: 510, y: y),
                              controlPoint1: CGPoint(x: 160, y: y - 68), controlPoint2: CGPoint(x: 340, y: y + 52))
                wave.addLine(to: CGPoint(x: 510, y: y + 12))
                wave.addLine(to: CGPoint(x: 0, y: y + 12))
                sky.setFill()
                wave.fill()
                ink.withAlphaComponent(0.72).setStroke()
                wave.stroke()
            }
            let name = japanese ? "灯の渡し舟" : "The Lantern\nFerry"
            name.draw(at: CGPoint(x: 34, y: 40), withAttributes: [
                .font: UIFont(name: "Georgia", size: 76) ?? UIFont.systemFont(ofSize: 76), .foregroundColor: ink
            ])
            "A K I   M O R I".draw(at: CGPoint(x: 38, y: 658), withAttributes: [
                .font: UIFont.systemFont(ofSize: 26, weight: .medium), .foregroundColor: ink
            ])
        }
    }
}
