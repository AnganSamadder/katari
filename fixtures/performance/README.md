# Measure EPUB import, chapter navigation and reader memory

Choose a dedicated development iPhone simulator with no personal library and run the **ReaderPerformance** scheme’s Test action. The scheme installs a ReleaseQA test host and opens its QA library. The two test bundles generate the same original illustrated EPUB with ten chapters. Each UI test resets the dedicated QA library before it opens the book.

For a command-line run, set `STANDARD_UDID` to the chosen simulator ID and choose an unused result path.

```sh
mkdir -p .artifacts
xcodebuild test -project LightNovelApp.xcodeproj -scheme ReaderPerformance \
  -destination "platform=iOS Simulator,id=$STANDARD_UDID" \
  -parallel-testing-enabled NO -resultBundlePath .artifacts/ReaderPerformance.xcresult \
  CODE_SIGNING_ALLOWED=NO
```

The import test times one first import and twenty subsequent imports into fresh libraries. Each interval starts before the production import call and ends when it returns. Store initialization and reopening are outside the interval. The test reads the reference EPUB bytes for comparison after each timed import. The process and filesystem can retain caches between imports, including before the first sample.

Each import must preserve the edition, chapter-ten position, original EPUB bytes and a readable rendition when the store reopens. The test result includes attachments with the fixture size, individual import times in milliseconds and the nearest-rank p95 for each group. There is no latency threshold.

The navigation test times the first open from the Shelf, nine first visits from Reader options, and thirty revisits in the same reader session. Each interval begins at the XCTest tap and ends when the chapter-specific opening text is hittable inside the WebView. Times include interaction, menu dismissal and XCTest observation overhead. Menu scrolling happens before the tap. After timing, the test reopens the book to check that browsing preserved the original saved place. It then saves chapter ten’s opening sentence through Find in book, relaunches Katari and checks that the Reader restores it.

The memory test opens every chapter once, then traverses chapters one through ten in order within the same reader session. Each visit waits for that chapter’s opening text to become hittable. XCTest discards the first traversal inside its measurement block and records the next three. The result bundle contains the app process’s memory measurements for each recorded traversal. WebKit process memory and physical-device behavior need separate measurements.
