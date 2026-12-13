#!/bin/bash
# Builds the app and packs it as .build/RexFloat-<version>-macos-arm64.zip.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd -P)
cd "$ROOT"
scripts/fetch-ghostty.sh
APP=$(scripts/build-app.sh | tail -1)
mkdir -p "$APP/Contents/Resources"
cp LICENSE THIRD_PARTY_NOTICES.md "$APP/Contents/Resources/"
codesign --force --sign - "$APP" >/dev/null
VERSION=$(/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" "$APP/Contents/Info.plist")
OUT="$ROOT/.build/RexFloat-$VERSION-macos-arm64.zip"
rm -f "$OUT"
ditto -c -k --keepParent "$APP" "$OUT"
echo "$OUT"
