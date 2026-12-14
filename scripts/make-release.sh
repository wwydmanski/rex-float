#!/bin/bash
# Builds the app and packs it as .build/RexFloat-<version>-macos-arm64.zip, a .dmg, and .build/update.json: what the
# app's updater reads from the latest release (version, zip URL, SHA-256, Ed25519 signature with the key that
# scripts/update-key.sh keeps in the Keychain). Upload all three. Optional RELEASE_NOTES=file: the update's tooltip.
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

# DMG: the app next to an Applications link, to drag it in.
DMG="$ROOT/.build/RexFloat-$VERSION.dmg"
STAGE_DMG=$(mktemp -d)
ditto "$APP" "$STAGE_DMG/RexFloat.app"
ln -s /Applications "$STAGE_DMG/Applications"
rm -f "$DMG"
hdiutil create -quiet -volname "Rex Float" -srcfolder "$STAGE_DMG" -fs HFS+ -format UDZO -ov "$DMG"
rm -rf "$STAGE_DMG"
echo "$DMG"

# update.json: the app installs the zip only if its signature matches the public key built into it.
TOOL="$ROOT/.build/sign-update"
[ -x "$TOOL" ] || scripts/update-key.sh >/dev/null
SIGNATURE=$(security find-generic-password -s rex-float-update -a rex-float -w | "$TOOL" sign "$OUT")
# Checked against the key the app was built with, so a key mismatch fails here, not on users' machines.
APP_KEY=$(sed -n 's/.*static let publicKey = "\(.*\)".*/\1/p' Sources/App/Updates.swift)
"$TOOL" verify "$OUT" "$SIGNATURE" "$APP_KEY" || { echo "update signature does not match Updates.swift's key" >&2; exit 1; }
VERSION="$VERSION" URL="https://github.com/wwydmanski/rex-float/releases/download/v$VERSION/$(basename "$OUT")" \
SHA=$(shasum -a 256 "$OUT" | cut -d' ' -f1) SIGNATURE="$SIGNATURE" NOTES_FILE="${RELEASE_NOTES:-}" \
python3 -I -c 'import json, os
notes = open(os.environ["NOTES_FILE"]).read().strip() if os.environ["NOTES_FILE"] else None
d = {k.lower(): os.environ[k] for k in ("VERSION", "URL", "SHA")}
d["sha256"] = d.pop("sha"); d["signature"] = os.environ["SIGNATURE"]
if notes: d["notes"] = notes
print(json.dumps(d, indent=1))' > "$ROOT/.build/update.json"
echo "$ROOT/.build/update.json"
