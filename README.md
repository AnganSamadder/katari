<img src="apps/ios/LightNovelApp/Brand/Assets.xcassets/AppIcon.appiconset/Folio.png" width="64" height="64" alt="">

# Katari

Katari reads reflowable EPUBs on iPhone. Import a book from Files, read its text and illustrations, or listen with an installed device voice. Reading and listening share a saved passage for each edition.

## Run the iPhone app

1. Open [LightNovelApp.xcodeproj](LightNovelApp.xcodeproj) in Xcode 27.2. The generated project and Swift package pins are checked in.
2. Select **LightNovelApp**, choose an iPhone simulator running iOS 27.1 or later and choose **Product > Run**.
3. On an empty Shelf, choose **Try the demo** or **Try the Japanese demo**. Tap **Done**, then **Read** or **Listen**.

Reading and device narration work without running the backend or installing Node dependencies.

## Repository map

| Path | What lives here |
| --- | --- |
| [apps/ios](apps/ios) | SwiftUI app, build settings, test plans and native tests |
| [apps/backend](apps/backend) | Optional audiobook service, Convex functions, Mac narration tools and offline tests |
| [packages/KatariEPUBNavigator](packages/KatariEPUBNavigator) | Local Swift package for EPUB rendering and navigation |
| [assets](assets) | Source artwork for the project icon |
| [fixtures](fixtures) | [Demo books](fixtures/books/README.md), [narration samples](fixtures/narration/README.md) and [performance cases](fixtures/performance/README.md) |
| [scripts](scripts) | Mac narration command, builds and release checks |
| [docs/runbooks](docs/runbooks) | [Install and update](docs/runbooks/install.md), [personal narration](docs/runbooks/personal-narration.md), [series direction](docs/runbooks/series-direction.md), [audiobook setup](docs/runbooks/audiobooks.md) and [private backups](docs/runbooks/private-archive.md) |

## Work from the repository root

The backend uses npm workspaces and one [lockfile](package-lock.json). Use Node 24 or 26 with npm 11. Run `npm ci` once, then `npm run ci` to type-check and run the offline tests. The iOS checks run separately on a Mac.

| Command | Purpose |
| --- | --- |
| `npm run check` | Type-check the backend |
| `npm test` | Run the backend tests with local fixtures |
| `scripts/katari-voices --help` | List the Mac narration commands |
| `npm run ios:generate` | Regenerate the Xcode project from [project.yml](project.yml) with XcodeGen |
| `npm run ios:preflight` | List the installed SDKs, runtimes and available simulator destinations |
| `npm run ios:test` | Run Core, Duo and ReleaseQA in sequence with [dedicated simulators](docs/runbooks/install.md#run-the-test-plans) |
| `npm run ios:release-check` | Build and inspect an unsigned simulator Release package |

Keep local iOS overrides in `apps/ios/Config/Local.xcconfig`. Existing checkouts can still use `Config/Local.xcconfig`. Keep backend environment files in `apps/backend` and local build results in `.artifacts`.

When adding a Swift source or a resource, update [project.yml](project.yml) if its folder is outside the existing target paths. Regenerate the Xcode project and commit it with the change.

To check the Mac importer offline, resolve the app's Swift packages once in Xcode, then run `scripts/katari-voices estimate fixtures/narration/PaperFerry-en.epub --json`. This reads an original sample and reports estimates without generating audio.

Created in [T3 Code](https://t3.codes).
