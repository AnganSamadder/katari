#!/bin/bash
# Build the same macOS-compatible importer used by the reader. No network or Xcode project changes.
set -euo pipefail
umask 077
ulimit -c 0
cd "$(dirname "$0")/../../.."
rev=4f8ac5b26ed781ce48deff08bd47222f3e220d06
app=apps/ios/LightNovelApp
sources=("$app"/EPUB/*.swift "$app/Domain/Edition.swift" "$app/Domain/BookInformation.swift"
         "$app/Premium/AudiobookSelection.swift" apps/backend/personal/Extract.swift)
hash="$( { printf '%s\n' "$rev" "$MACHTYPE"; shasum -a 256 apps/backend/personal/extract.sh "${sources[@]}"; } | shasum -a 256 | cut -d' ' -f1)"
cache=".artifacts/personal-narration/$hash"
if [ ! -x "$cache/extract" ]; then
    repo=""
    for archive in "$HOME"/Library/Caches/org.swift.swiftpm/repositories/ZIPFoundation-* .artifacts/packages/repositories/ZIPFoundation-*; do
        if git --git-dir="$archive" cat-file -e "$rev:Sources/ZIPFoundation" 2>/dev/null; then
            repo="$archive"
            break
        fi
    done
    if [ -z "$repo" ]; then
        echo "Resolve the app's Swift packages once in Xcode to cache Readium ZIPFoundation." >&2
        exit 66
    fi
    mkdir -p "$cache"
    build="$(mktemp -d "$cache/build.XXXXXXXX")"
    trap 'rm -rf "$build"' EXIT
    git --git-dir="$repo" archive "$rev" Sources/ZIPFoundation | tar -xf - -C "$build"
    swiftc -swift-version 5 -parse-as-library -module-name ReadiumZIPFoundation -emit-module \
        -emit-module-path "$build/ReadiumZIPFoundation.swiftmodule" -emit-library -static \
        -o "$build/libReadiumZIPFoundation.a" "$build"/Sources/ZIPFoundation/*.swift
    swiftc -swift-version 5 -I "$build" -L "$build" -lReadiumZIPFoundation "${sources[@]}" -o "$build/extract"
    mv "$build/extract" "$cache/extract"
fi
"$cache/extract" "$@"
