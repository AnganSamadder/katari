# Build and open Katari

## Run on an iPhone simulator

Open `LightNovelApp.xcodeproj` in Xcode 27.2 and let Swift Package Manager resolve the pinned dependencies. Select the **LightNovelApp** scheme and an iPhone simulator running iOS 27.1 or later. The default **Product > Run** builds Debug and opens the Shelf. Use a separate simulator for development if you already have a Release installation with the same bundle identifier.

The generated project and package lock are tracked. If you edit `project.yml`, run `xcodegen generate` from the repository root. With XcodeGen installed, `scripts/preflight.sh` lists the available SDKs, simulator runtimes and scheme destinations.

On the Shelf, **Import EPUB** opens the Files picker. An empty Shelf also offers an English and a Japanese demo. Tap **Done** on the import results, then **Read** to open the book. **Reader options** includes **Find in book**, **Bookmarks** and the publisher’s **Contents** when available. **Listen** on a book with spoken passages starts device narration. Local reading and device voices work without an account. To send book text for Premium narration, connect a provider key in Shelf Settings, enable **Allow cloud text submission** and approve the chapter estimate.

## Run the test plans

Run these commands at the repository root. Use dedicated simulators for QA. Some cases reset their test library and play narration. Check each simulator's audio output first.

```sh
scripts/preflight.sh
export STANDARD_UDID="your-iphone-simulator-udid"
export DUO_UDID="your-duo-simulator-udid"
export RUN_ID="reader-01"
scripts/test.sh
```

The script runs the Core and Duo plans in Debug, then the Release plan in ReleaseQA. Each plan writes its own result bundle under `.artifacts/$RUN_ID`. Use a fresh run ID each time. The plans live in `apps/ios/TestPlans` and refer to the root Xcode project.

## Verify a Release package

From a clean checkout, choose an iPhone simulator ID from the preflight output and a new run name. The following commands build with signing disabled and verify the retained executable. Replace the example ID before running them.

```sh
export STANDARD_UDID="your-simulator-udid"
export RUN_ID="release-check-01"
scripts/release-check.sh
(cd ".artifacts/$RUN_ID" && shasum -a 256 -c executable.sha256)
```

The verified bundle is `.artifacts/$RUN_ID/LightNovelApp.app`. The same directory holds `revision.txt` with the Git commit, `executable.sha256` with the executable checksums, and `Build.xcresult` with the Xcode build result. To use that package on the selected simulator, start the simulator, drag the verified app onto its Home Screen, then tap **Katari**.

## Update an existing installation

Keep the same bundle identifier when installing an update over an existing copy. The default is `dev.local.lightnovel.reader` in `apps/ios/Config/Base.xcconfig`. If you override `PRODUCT_BUNDLE_IDENTIFIER`, set `EXPECTED_BUNDLE_ID` to that identifier before running the Release check. The display name and icon are configured separately in `apps/ios/Config/Brand.xcconfig`.

Local settings are ignored by Git. The build reads an existing `Config/Local.xcconfig` at the repository root first, then `apps/ios/Config/Local.xcconfig`. When both set the same value, the app-specific file takes precedence. Check the resolved bundle identifier and audiobook service origin before upgrading an existing installation.

For an authorized production update on a physical iPhone, use the installation’s agreed signing team and bundle identity. In your local Xcode scheme, choose **Edit Scheme > Run > Info** and set **Build Configuration** to **Release** before running on the device. Keep the existing app and its library container in place. Before downgrading, preserve the container and original EPUBs and confirm the older version can read the library schema.
