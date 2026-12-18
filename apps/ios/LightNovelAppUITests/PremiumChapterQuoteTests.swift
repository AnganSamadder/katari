#if READER_QA
import ReadiumZIPFoundation
import XCTest

final class PremiumChapterQuoteScreenTests: XCTestCase {
    @MainActor func testPersonalBackupsCanRefreshAndDeleteWithoutConnectingAProvider() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--qa-reset-library", "--premium-qa", "--qa-private-backups"]
        app.launchEnvironment["KATARI_QA_NARRATION_RUN"] = UUID().uuidString
        app.launch()
        let settings = app.buttons["shelf.settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 15))
        settings.tap()
        app.buttons["Premium voice"].tap()
        let backups = app.buttons["Private backups"]
        for _ in 0..<3 where !backups.isHittable { app.swipeUp() }
        XCTAssertTrue(backups.isHittable)
        backups.tap()
        let row = app.buttons["Delete backup of The Paper Ferry"]
        XCTAssertTrue(row.waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts["iPhone · 1 of 2 clips"].exists)
        XCTAssertTrue(app.staticTexts["From passage 4 · Flash v2.5 · FixtureVoice"].exists)
        XCTAssertTrue(app.staticTexts["No clips waiting on this device."].exists)
        app.buttons["Retry backups and refresh"].tap()
        row.tap()
        let confirm = app.alerts["Delete this backup?"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        confirm.buttons["Cancel"].tap()
        XCTAssertTrue(row.exists)
        row.tap()
        confirm.buttons["Delete backup"].tap()
        XCTAssertTrue(app.staticTexts["No backups on this account."].waitForExistence(timeout: 5))
        XCTAssertFalse(row.exists)
    }

    @MainActor func testReviewDemoChapterFromReaderAndListen() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--qa-reset-library", "--premium-qa", "--qa-private-backups"]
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
        let restore = app.buttons["premium.restore"]
        XCTAssertTrue(restore.waitForExistence(timeout: 5))
        restore.tap()
        XCTAssertTrue(app.staticTexts["No matching clips in your private backups."].waitForExistence(timeout: 5))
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
    @MainActor private func configureVoice(in app: XCUIApplication, allowSaving: Bool = false) {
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
        if allowSaving {
            let link = app.buttons["Premium downloads"]
            if !link.isHittable { app.swipeUp() }
            link.tap()
            let permission = app.switches["premium.retention"]
            XCTAssertTrue(permission.waitForExistence(timeout: 10))
            permission.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
            let enabled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "1"), object: permission)
            XCTAssertEqual(XCTWaiter.wait(for: [enabled], timeout: 5), .completed)
            app.navigationBars["Premium downloads"].buttons.element(boundBy: 0).tap()
        }
        app.navigationBars["Premium voice"].buttons.element(boundBy: 0).tap()
        app.navigationBars["Settings"].buttons["Done"].tap()
    }

    @MainActor private func openReaderApproval(scenario: String) -> XCUIApplication {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--qa-reset-library", "--premium-qa", scenario]
        app.launchEnvironment["KATARI_QA_NARRATION_RUN"] = UUID().uuidString
        app.launch()
        let demo = app.buttons["shelf.demo"]
        XCTAssertTrue(demo.waitForExistence(timeout: 15))
        demo.tap()
        let done = app.navigationBars["Import Results"].buttons["Done"]
        XCTAssertTrue(done.waitForExistence(timeout: 15))
        done.tap()
        configureVoice(in: app)
        app.buttons["shelf.read"].tap()
        let menu = app.buttons["reader.chapters"]
        XCTAssertTrue(menu.wait(for: \.isEnabled, toEqual: true, timeout: 20))
        menu.tap()
        app.buttons["Premium voice"].tap()
        return app
    }

    @MainActor func testReaderCanApproveAgainWithTheSameTermsAfterOfflineFailure() {
        let app = openReaderApproval(scenario: "--qa-offline-first-two-approvals")
        let list = app.collectionViews["premium.chapterEstimate"]
        let approve = app.buttons["premium.approve"]
        XCTAssertTrue(app.staticTexts["The last crossing"].waitForExistence(timeout: 15))

        func quoteTerms() -> [String] {
            let prefixes = ["Passages ", "eleven_", "Audio available this session:", "Characters to send:",
                            "Request details (", "USD ", "Remaining local budget:"]
            return prefixes.map { prefix in
                let row = list.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", prefix)).firstMatch
                // Stop as soon as the row is available. A downward flick at the top dismisses a sheet.
                for _ in 0..<5 where !row.exists {
                    let upper = list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3))
                    let lower = list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.7))
                    if prefix == prefixes.first {
                        upper.press(forDuration: 0.1, thenDragTo: lower, withVelocity: .slow, thenHoldForDuration: 0.2)
                    } else {
                        lower.press(forDuration: 0.1, thenDragTo: upper, withVelocity: .slow, thenHoldForDuration: 0.2)
                    }
                }
                XCTAssertTrue(row.exists, prefix)
                return row.label
            }
        }
        let original = quoteTerms()
        for _ in 0..<2 {
            for _ in 0..<3 where !approve.isHittable { list.swipeUp() }
            XCTAssertTrue(approve.wait(for: \.isEnabled, toEqual: true, timeout: 10))
            approve.tap()
            let message = app.staticTexts["premium.status"]
            XCTAssertTrue(message.waitForExistence(timeout: 10))
            XCTAssertEqual(message.label, "Offline. Try again when connected.")
            XCTAssertTrue(approve.wait(for: \.isEnabled, toEqual: true, timeout: 10))
            XCTAssertEqual(quoteTerms(), original)
        }
        for _ in 0..<3 where !approve.isHittable { list.swipeUp() }
        XCTAssertTrue(approve.isEnabled)
        approve.tap()
        XCTAssertTrue(app.buttons["reader.toggle"].wait(for: \.label, toEqual: "Pause", timeout: 15))
    }

    @MainActor func testStopKeepsSubmittedAudioWithoutStartingPlayback() {
        let app = openReaderApproval(scenario: "--qa-delay-narration-response")
        let list = app.collectionViews["premium.chapterEstimate"]
        let approve = app.buttons["premium.approve"]
        XCTAssertTrue(app.staticTexts["The last crossing"].waitForExistence(timeout: 15))
        for _ in 0..<3 where !approve.isHittable { list.swipeUp() }
        approve.tap()
        let submitted = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Preparing request 1 of 1")).firstMatch
        XCTAssertTrue(submitted.waitForExistence(timeout: 10))
        let stop = app.buttons["Stop generation"]
        if !stop.isHittable { list.swipeUp() }
        stop.tap()
        XCTAssertTrue(stop.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.buttons["premium.replay"].waitForExistence(timeout: 45))
        XCTAssertFalse(approve.exists)
        app.navigationBars["Premium voice"].buttons["Done"].tap()
        XCTAssertNotEqual(app.buttons["reader.toggle"].label, "Pause")
    }

    @MainActor func testBackgroundStopsSubmittedChapterWithoutOfferingAnotherCharge() {
        let app = openReaderApproval(scenario: "--qa-delay-narration-response")
        let list = app.collectionViews["premium.chapterEstimate"]
        let approve = app.buttons["premium.approve"]
        XCTAssertTrue(app.staticTexts["The last crossing"].waitForExistence(timeout: 15))
        for _ in 0..<3 where !approve.isHittable { list.swipeUp() }
        approve.tap()
        let submitted = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Preparing request 1 of 1")).firstMatch
        XCTAssertTrue(submitted.waitForExistence(timeout: 10))

        let files = XCUIApplication(bundleIdentifier: "com.apple.DocumentsApp")
        files.activate()
        XCTAssertTrue(files.wait(for: .runningForeground, timeout: 10))
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 5) || app.state == .runningBackgroundSuspended,
                      "Katari state after switching to Files: \(app.state.rawValue)")
        app.activate()
        let stopped = app.staticTexts["premium.status"]
        for _ in 0..<3 where !stopped.exists { list.swipeUp() }
        XCTAssertTrue(stopped.waitForExistence(timeout: 5))
        XCTAssertEqual(stopped.label, "Generation stopped. A submitted request may still count toward your budget.")
        let recorded = app.staticTexts["premium.recordedAttempt"]
        for _ in 0..<3 where !recorded.isHittable { list.swipeDown() }
        XCTAssertTrue(recorded.exists)
        for _ in 0..<3 where !stopped.isHittable { list.swipeUp() }
        XCTAssertFalse(approve.exists)
        app.navigationBars["Premium voice"].buttons["Done"].tap()
        XCTAssertNotEqual(app.buttons["reader.toggle"].label, "Pause")
    }

    @MainActor private func checkCachedSize(_ bytes: Int, in app: XCUIApplication) {
        let size = app.staticTexts["premium.cachedSize"]
        XCTAssertTrue(size.waitForExistence(timeout: 10))
        XCTAssertEqual(size.label.filter(\.isNumber), String(bytes), size.label)
    }

    @MainActor func testApproveOnlyRemainingRequestAfterPartialRejection() async throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["--qa-reset-library", "--premium-qa"]
        app.launchEnvironment["KATARI_QA_NARRATION_RUN"] = UUID().uuidString
        app.launch()
        XCTAssertTrue(app.buttons["shelf.demo"].waitForExistence(timeout: 15))
        app.terminate()
        let source = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".epub")
        defer { try? FileManager.default.removeItem(at: source) }
        let demo = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "LanternFerry", withExtension: "epub"))
        try FileManager.default.copyItem(at: demo, to: source)
        let archive = try await Archive(url: source, accessMode: .update)
        let path = "OEBPS/Text/ch1.xhtml"
        let entries = try await archive.entries()
        try await archive.remove(XCTUnwrap(entries.first { $0.path == path }))
        let sentence = String(repeating: "a", count: 1_199) + "."
        let html = Data("<html xmlns=\"http://www.w3.org/1999/xhtml\"><head><title>Two requests</title></head><body><p>\(sentence)</p><p>Two.</p></body></html>".utf8)
        try await archive.addEntry(with: path, type: .file, uncompressedSize: Int64(html.count)) { start, length in
            html.subdata(in: Int(start)..<(Int(start) + length))
        }
        app.launchArguments = ["--qa-library", "--premium-qa", "--qa-reject-second-narration"]
        app.open(source)
        let receipt = app.alerts["Import EPUB"].buttons["OK"]
        XCTAssertTrue(receipt.waitForExistence(timeout: 15))
        receipt.tap()
        configureVoice(in: app)
        app.buttons["shelf.read"].tap()
        let options = app.buttons["reader.chapters"]
        XCTAssertTrue(options.wait(for: \.isEnabled, toEqual: true, timeout: 20))
        options.tap()
        app.buttons["Premium voice"].tap()
        let list = app.collectionViews["premium.chapterEstimate"]
        let approve = app.buttons["premium.approve"]
        func tapApproval(_ label: String) {
            for _ in 0..<3 where !approve.exists || !approve.isHittable { list.swipeUp() }
            XCTAssertEqual(approve.label, label)
            approve.tap()
        }
        let characters = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "Characters to send:")).firstMatch
        XCTAssertTrue(characters.waitForExistence(timeout: 15))
        XCTAssertEqual(characters.label.filter(\.isNumber), "1204", characters.label)
        checkCachedSize(0, in: app)
        tapApproval("Approve and play chapter")
        let remaining = app.staticTexts["Characters to send: 4"]
        for _ in 0..<3 where !remaining.isHittable { list.swipeDown() }
        XCTAssertTrue(remaining.waitForExistence(timeout: 15))
        XCTAssertTrue(app.staticTexts["Audio already available for 1 of 2 requests."].exists)
        // The local provider returns an 18-second, 8 kHz mono PCM file with a 44-byte header.
        checkCachedSize(44 + 18 * 8_000 * 2, in: app)
        let preview = app.buttons["premium.preview"]
        for _ in 0..<3 where !preview.exists || !preview.isHittable { list.swipeUp() }
        XCTAssertEqual(app.staticTexts["premium.status"].label,
                       "The provider reported a quota limit. Review the estimate before retrying.")
        preview.tap()
        XCTAssertTrue(preview.wait(for: \.label, toEqual: "Stop preview", timeout: 5))
        XCTAssertFalse(app.buttons["Stop generation"].exists)
        preview.tap()
        XCTAssertTrue(preview.wait(for: \.label, toEqual: "Preview cached sample", timeout: 10))
        if !approve.isHittable { list.swipeDown() }
        tapApproval("Approve remaining requests and play")
        XCTAssertTrue(app.buttons["reader.toggle"].wait(for: \.label, toEqual: "Pause", timeout: 15))
    }

    @MainActor func testApproveChapterFromReader() { approveChapter(fromReader: true) }
    @MainActor func testApproveChapterFromShelfListen() {
        let app = XCUIApplication()
        approveChapter(fromReader: false, app: app)
        let toggle = app.buttons["player.toggle"]
        toggle.tap()
        let slider = app.sliders["player.clipPosition"]
        XCTAssertTrue(slider.waitForExistence(timeout: 5))
        slider.adjust(toNormalizedSliderPosition: 0.45)
        XCTAssertEqual(toggle.label, "Play")
        let elapsed = app.staticTexts["player.clipElapsed"]
        let pausedAt = elapsed.label
        XCTAssertTrue(["0:07", "0:08", "0:09"].contains(pausedAt), "Paused at " + pausedAt)
        toggle.tap()
        XCTAssertTrue(toggle.wait(for: \.label, toEqual: "Pause", timeout: 4))
        let advances = NSPredicate(format: "label IN %@", (10...17).map { "0:" + String($0) })
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: advances, object: elapsed)],
                                     timeout: 7), .completed)
    }

    @MainActor func testConfirmAndSavePreparedChapterForOfflineReplay() {
        let app = XCUIApplication()
        approveChapter(fromReader: false, app: app)
        let toggle = app.buttons["player.toggle"]
        if toggle.label == "Pause" { toggle.tap() }
        app.buttons["Done"].tap()

        func openDownloads() {
            app.buttons["shelf.settings"].tap()
            app.buttons["Premium voice"].tap()
            let link = app.buttons["Premium downloads"]
            if !link.isHittable { app.swipeUp() }
            link.tap()
        }
        func closeDownloads() {
            app.navigationBars["Premium downloads"].buttons.element(boundBy: 0).tap()
            app.navigationBars["Premium voice"].buttons.element(boundBy: 0).tap()
            app.navigationBars["Settings"].buttons["Done"].tap()
        }
        func openChapter() {
            app.buttons["shelf.listen"].tap()
            XCTAssertTrue(toggle.waitForExistence(timeout: 15))
            if toggle.label == "Pause" { toggle.tap() }
            app.buttons["Chapters"].tap()
            app.buttons["The last crossing"].tap()
            app.buttons["Playback options"].tap()
            app.buttons["Premium voice"].tap()
        }
        openDownloads()
        let permission = app.switches["premium.retention"]
        XCTAssertTrue(permission.waitForExistence(timeout: 10))
        permission.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        let enabled = NSPredicate(format: "value == %@", "1")
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: enabled, object: permission)], timeout: 5), .completed)
        XCTAssertTrue(app.staticTexts["No saved premium clips"].exists)
        closeDownloads()
        openChapter()
        let save = app.buttons["premium.save"]
        XCTAssertTrue(save.waitForExistence(timeout: 10))
        save.tap()
        let alert = app.alerts["Save this chapter on this device?"]
        alert.buttons["Cancel"].tap()
        save.tap()
        alert.buttons["Save chapter"].tap()
        XCTAssertTrue(app.staticTexts["Chapter saved for offline playback."].waitForExistence(timeout: 10))
        app.terminate()
        app.launchArguments = ["--qa-library", "--premium-qa"]
        app.launch()
        openChapter()
        let replay = app.buttons["premium.replay"]
        XCTAssertTrue(replay.waitForExistence(timeout: 10))
        XCTAssertFalse(save.exists)
        replay.tap()
        XCTAssertTrue(app.staticTexts["player.premium"].waitForExistence(timeout: 10))
        if toggle.label == "Pause" { toggle.tap() }
        app.buttons["Done"].tap()
        app.buttons["shelf.settings"].tap()
        app.buttons["On-device storage"].tap()
        app.buttons["Manage downloaded narration"].tap()
        let saved = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Delete The Lantern Ferry, Chapter 1")).firstMatch
        XCTAssertTrue(saved.waitForExistence(timeout: 10))
        permission.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        let disable = app.alerts["Turn off storage and delete saved clips?"]
        disable.buttons["Cancel"].tap()
        XCTAssertTrue(saved.exists)
        permission.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        disable.buttons["Turn off and delete"].tap()
        XCTAssertTrue(app.staticTexts["No saved premium clips"].waitForExistence(timeout: 10))
    }

    @MainActor func testConfirmOfflineStorageDuringGeneration() {
        approveChapter(fromReader: false, saving: true)
    }

    @MainActor private func approveChapter(fromReader: Bool, saving: Bool = false, app: XCUIApplication = XCUIApplication()) {
        continueAfterFailure = false
        app.launchArguments = ["--qa-reset-library", "--premium-qa"]
        app.launchEnvironment["KATARI_QA_NARRATION_RUN"] = UUID().uuidString
        app.launch()
        let demo = app.buttons["shelf.demo"]
        XCTAssertTrue(demo.waitForExistence(timeout: 15))
        demo.tap()
        let imported = app.navigationBars["Import Results"].buttons["Done"]
        XCTAssertTrue(imported.waitForExistence(timeout: 15))
        imported.tap()
        configureVoice(in: app, allowSaving: saving)
        app.buttons[fromReader ? "shelf.read" : "shelf.listen"].tap()
        let menu = app.buttons[fromReader ? "reader.chapters" : "Playback options"]
        let toggle = app.buttons[fromReader ? "reader.toggle" : "player.toggle"]
        XCTAssertTrue(menu.waitForExistence(timeout: 20))
        XCTAssertTrue(menu.wait(for: \.isEnabled, toEqual: true, timeout: 20))
        if !fromReader && toggle.label == "Pause" { toggle.tap() }
        menu.tap()
        app.buttons["Premium voice"].tap()
        let approve = app.buttons[saving ? "premium.generateAndSave" : "premium.approve"]
        let estimate = app.collectionViews["premium.chapterEstimate"]
        XCTAssertTrue(app.staticTexts["The last crossing"].waitForExistence(timeout: 15))
        // A short sheet creates lower list rows only as the user scrolls them into view.
        for _ in 0..<3 where !approve.exists || !approve.isHittable {
            estimate.swipeUp()
        }
        XCTAssertTrue(approve.isHittable)
        approve.tap()
        if saving {
            let alert = app.alerts["Generate and save this chapter?"]
            XCTAssertTrue(alert.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "The Lantern Ferry")).firstMatch.exists)
            alert.buttons["Cancel"].tap()
            XCTAssertTrue(approve.isHittable)
            approve.tap()
            alert.buttons["Approve and save"].tap()
        }
        XCTAssertTrue(toggle.wait(for: \.label, toEqual: "Pause", timeout: 15))
        if !fromReader { XCTAssertTrue(app.staticTexts["player.premium"].exists) }
        toggle.tap()
        XCTAssertNotEqual(toggle.label, "Pause")
        app.buttons["Done"].tap()
        if saving {
            app.terminate()
            app.launchArguments = ["--qa-library", "--premium-qa"]
            app.launch()
        }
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
        checkCachedSize(44 + 18 * 8_000 * 2, in: app)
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
