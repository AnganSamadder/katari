#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
git rev-parse HEAD
xcodebuild -version
xcodebuild -showsdks
xcodegen --version
xcrun simctl list runtimes
xcodebuild -project LightNovelApp.xcodeproj -scheme LightNovelApp -clonedSourcePackagesDirPath "$PWD/.artifacts/packages" -showdestinations
