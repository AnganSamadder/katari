#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

: "${STANDARD_UDID:?select an iPhone simulator}"
: "${RUN_ID:?choose a new output directory name}"
case "$RUN_ID" in *[![:alnum:]_-]*|packages) echo "Invalid RUN_ID" >&2; exit 2;; esac

status_before="$(git status --porcelain)"
if [[ -n "$status_before" ]]; then
    echo "Commit the candidate changes before verifying its Release package." >&2
    exit 1
fi
revision="$(git rev-parse HEAD)"
root="$PWD/.artifacts/$RUN_ID"
mkdir -p "$PWD/.artifacts"
mkdir "$root"
derived_data="${RELEASE_DERIVED_DATA:-$root/dd}"
packages="${RELEASE_PACKAGES_DIR:-$PWD/.artifacts/packages}"

# Keep this run's products separate even when reusing compiler intermediates.
xcodebuild -project LightNovelApp.xcodeproj -scheme LightNovelApp -configuration Release \
    -destination "platform=iOS Simulator,id=$STANDARD_UDID" \
    -clonedSourcePackagesDirPath "$packages" -disableAutomaticPackageResolution \
    -jobs 2 -derivedDataPath "$derived_data" -resultBundlePath "$root/Build.xcresult" \
    CONFIGURATION_BUILD_DIR="$root/products" ONLY_ACTIVE_ARCH=YES CODE_SIGNING_ALLOWED=NO build

app="$root/products/LightNovelApp.app"
python3 - "$app" "${EXPECTED_BUNDLE_ID:-dev.local.lightnovel.reader}" <<'PY'
import plistlib
import sys
from pathlib import Path

app = Path(sys.argv[1])
with (app / "Info.plist").open("rb") as stream:
    info = plistlib.load(stream)

expected = {
    "CFBundleDisplayName": "Katari",
    "CFBundleExecutable": "LightNovelApp",
    "CFBundleIdentifier": sys.argv[2],
    "CFBundleSupportedPlatforms": ["iPhoneSimulator"],
    "MinimumOSVersion": "27.1",
}
for key, value in expected.items():
    if info.get(key) != value:
        raise SystemExit(f"Unexpected {key}: {info.get(key)!r}; expected {value!r}")
if "audio" not in info.get("UIBackgroundModes", []):
    raise SystemExit("Missing background audio capability")
icon = info.get("CFBundleIcons", {}).get("CFBundlePrimaryIcon", {})
if icon.get("CFBundleIconName") != "AppIcon":
    raise SystemExit("Missing primary AppIcon")

for name in ("Assets.car", "LanternFerry.epub", "LanternFerryJA.epub", "PrivacyInfo.xcprivacy", "Acknowledgements.txt"):
    resource = app / name
    if not resource.is_file() or not resource.stat().st_size:
        raise SystemExit(f"Missing or empty bundled resource: {name}")

privacy = plistlib.loads((app / "PrivacyInfo.xcprivacy").read_bytes())
collected = {entry["NSPrivacyCollectedDataType"]: entry for entry in privacy.get("NSPrivacyCollectedDataTypes", [])}
for category in ("AudioData", "OtherUserContent", "UserID"):
    entry = collected.get("NSPrivacyCollectedDataType" + category, {})
    if (entry.get("NSPrivacyCollectedDataTypeLinked") is not True
            or entry.get("NSPrivacyCollectedDataTypeTracking") is not False
            or "NSPrivacyCollectedDataTypePurposeAppFunctionality" not in entry.get("NSPrivacyCollectedDataTypePurposes", [])):
        raise SystemExit(f"Missing private narration disclosure for {category}")

# Release recognizes some test launch arguments to disable Premium. Look for
# controls specific to the fixture implementations instead.
qa_controls = (
    b"UITestLibrary",
    b"--qa-unresolved-bookmark",
    b"KATARI_QA_NARRATION_RUN",
    b"KATARI_QA_BUDGET_JSON",
    b"--qa-delay-narration-response",
    b"--qa-reject-second-narration",
    b"--qa-offline-first-two-approvals",
    b"--audiobook-qa",
    b"--qa-audiobook-catalog",
    b"--qa-audiobook-expire-on-vote",
    b"--qa-private-backups",
)
executable = app / info["CFBundleExecutable"]
for binary in [executable, *app.glob("*.debug.dylib")]:
    data = binary.read_bytes()
    if not data:
        raise SystemExit(f"Empty binary: {binary.name}")
    for control in qa_controls:
        if control in data:
            raise SystemExit(f"Found QA control {control.decode()} in {binary.name}")
PY

status_after="$(git status --porcelain)"
if [[ "$(git rev-parse HEAD)" != "$revision" || -n "$status_after" ]]; then
    echo "The checkout changed during verification." >&2
    exit 1
fi
(
    cd "$root/products"
    shopt -s nullglob dotglob
    shasum -a 256 LightNovelApp.app/LightNovelApp LightNovelApp.app/*.debug.dylib
) > "$root/executable.sha256"
printf '%s\n' "$revision" > "$root/revision.txt"
# The final bundle path is the success marker. Publish it only after both receipts exist.
mv "$app" "$root/LightNovelApp.app"
printf 'Verified %s at %s\n' "$revision" "$root/LightNovelApp.app"
