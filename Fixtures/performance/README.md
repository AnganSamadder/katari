# Measure EPUB import and reopen

Choose a dedicated development iPhone simulator with no personal library and run the **ReaderPerformance** scheme’s Test action. The scheme installs a ReleaseQA test host and opens its QA library. Its test bundle generates an original illustrated EPUB with ten chapters. The fixture is confined to that test bundle.

For a command-line run, set `STANDARD_UDID` to the chosen simulator ID and choose an unused result path.

```sh
mkdir -p .artifacts
xcodebuild test -project LightNovelApp.xcodeproj -scheme ReaderPerformance \
  -destination "platform=iOS Simulator,id=$STANDARD_UDID" \
  -parallel-testing-enabled NO -resultBundlePath .artifacts/ImportPerformance.xcresult \
  CODE_SIGNING_ALLOWED=NO
```

The test times one first import and twenty subsequent imports into fresh libraries. Each interval starts before the production import call and ends when it returns. Store initialization and reopening are outside the interval. The test reads the reference EPUB bytes for comparison after each timed import. The process and filesystem can retain caches between imports, including before the first sample.

Each import must preserve the edition, chapter-ten position, original EPUB bytes and a readable rendition when the store reopens. The test result includes attachments with the fixture size, individual import times in milliseconds and the nearest-rank p95 for each group. There is no latency threshold.
