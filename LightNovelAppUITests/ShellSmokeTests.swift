import XCTest

final class ShellSmokeTests: XCTestCase {
    @MainActor func testSettingsControlAccentInLightAndDarkAppearance() throws {
        continueAfterFailure = false
        let device = XCUIDevice.shared
        let original = device.appearance
        defer { device.appearance = original }
        let app = XCUIApplication()
        app.launchArguments = ["--qa-library", "-audio.private", "YES"]
        let appearances: [(XCUIDevice.Appearance, [Int])] = [(.light, [45, 87, 77]), (.dark, [165, 208, 190])]
        for (appearance, rgb) in appearances {
            device.appearance = appearance
            app.launch()
            let settings = app.buttons["shelf.settings"]
            XCTAssertTrue(settings.waitForExistence(timeout: 15))
            settings.tap()
            let toggle = app.switches["settings.private-lock-screen"]
            if !toggle.isHittable { app.swipeUp() }
            XCTAssertEqual(toggle.value as? String, "1")
            XCTAssertTrue(toggle.isHittable)
            let image = try XCTUnwrap(toggle.screenshot().image.cgImage)
            let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
            let context = try XCTUnwrap(CGContext(data: nil, width: image.width, height: image.height,
                                                  bitsPerComponent: 8, bytesPerRow: image.width * 4, space: space,
                                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue))
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            let pixels = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
            let matches = stride(from: 0, to: image.width * image.height * 4, by: 4).filter { offset in
                (0..<3).allSatisfy { abs(Int(pixels[offset + $0]) - rgb[$0]) <= 6 }
            }
            XCTAssertGreaterThan(matches.count, 20, "Expected the enabled switch to display the control accent in \(appearance)")
            app.terminate()
        }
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
