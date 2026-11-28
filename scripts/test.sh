#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
: "${RUN_ID:?choose a unique run ID}"
: "${STANDARD_UDID:?select a standard iPhone simulator}"
: "${DUO_UDID:?select the official Duo simulator}"
case "$RUN_ID" in *[![:alnum:]_-]*|'') exit 2;; esac
root="$PWD/.artifacts/$RUN_ID"
mkdir -p "$PWD/.artifacts"
mkdir "$root"
git rev-parse HEAD > "$root/revision.txt"
common=(-project LightNovelApp.xcodeproj -scheme LightNovelApp -clonedSourcePackagesDirPath "$PWD/.artifacts/packages" -disableAutomaticPackageResolution -parallel-testing-enabled NO CODE_SIGNING_ALLOWED=NO)
for plan in Core Duo Release; do
    destination="$STANDARD_UDID"
    config=Debug
    if [[ "$plan" == Duo ]]; then destination="$DUO_UDID"; fi
    if [[ "$plan" == Release ]]; then config=ReleaseQA; fi
    xcodebuild "${common[@]}" -configuration "$config" -derivedDataPath "$root/dd" -destination "platform=iOS Simulator,id=$destination" -resultBundlePath "$root/$plan.xcresult" -testPlan "$plan" test
done
