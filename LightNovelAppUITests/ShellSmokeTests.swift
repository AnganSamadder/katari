import XCTest

final class ShellSmokeTests: XCTestCase {
    @MainActor func testSettingsSwitchUsesTheAccentForItsAppearance() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--qa-library", "-audio.private", "YES"]
        app.launch()
        let settings = app.buttons["shelf.settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 15))
        settings.tap()

        let toggle = app.switches["settings.private-lock-screen"]
        if !toggle.isHittable { app.swipeUp() }
        XCTAssertTrue(toggle.isHittable)
        XCTAssertEqual(toggle.value as? String, "1")
        let row = app.cells.containing(.switch, identifier: "settings.private-lock-screen").firstMatch
        let screenshot = row.screenshot()
        let image = try XCTUnwrap(screenshot.image.cgImage)
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try XCTUnwrap(CGContext(data: nil, width: image.width, height: image.height,
                                              bitsPerComponent: 8, bytesPerRow: image.width * 4, space: space,
                                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let pixels = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        let offsets = stride(from: 0, to: image.width * image.height * 4, by: 4)
        // The row background occupies most of the image in either appearance.
        let brightPixels = offsets.count { pixels[$0 + 1] > 128 }
        let light = brightPixels > image.width * image.height / 2
        let rgb = light ? [45, 87, 77] : [165, 208, 190]
        let accentPixels = offsets.count { offset in
            (0..<3).allSatisfy { abs(Int(pixels[offset + $0]) - rgb[$0]) <= 6 }
        }
        let attachment = XCTAttachment(screenshot: screenshot)
        attachment.name = light ? "Settings switch in light appearance" : "Settings switch in dark appearance"
        attachment.lifetime = .keepAlways
        add(attachment)
        XCTAssertGreaterThan(accentPixels, 20, attachment.name ?? "Settings switch")
    }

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
