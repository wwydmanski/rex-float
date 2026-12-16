#!/bin/bash
# Builds .build/RexFloat.app (accessory app, arm64, macOS 15+) with swiftc.
set -euo pipefail
source "$(dirname "$0")/swift-env.sh"
cd "$ROOT"
KIT="$ROOT/.build/ghostty-next-artifact/GhosttyNextKit.xcframework/macos-arm64_x86_64"
[ -d "$KIT" ] || { echo "GhosttyNextKit missing: run scripts/fetch-ghostty.sh" >&2; exit 1; }
STAGE="$BUILD/app-stage"
rm -rf "$STAGE"; mkdir -p "$STAGE"
MODS=(RexProtocol RexModel Chrome TerminalSurface FloatPanel)
for module in "${MODS[@]}"; do
    extra=()
    [ "$module" = TerminalSurface ] && extra=(-I "$KIT/Headers")
    "$SWIFTC" "${SWIFT_FLAGS[@]}" -O -parse-as-library -module-name "$module" -I "$STAGE" ${extra[@]+"${extra[@]}"} \
        -emit-module -emit-module-path "$STAGE/$module.swiftmodule" -emit-library -static \
        Sources/$module/*.swift -o "$STAGE/lib$module.a"
done
"$SWIFTC" "${SWIFT_FLAGS[@]}" -O -parse-as-library -module-name RexFloat -I "$STAGE" -I "$KIT/Headers" \
    Sources/App/*.swift \
    "$STAGE/libTerminalSurface.a" "$STAGE/libChrome.a" "$STAGE/libFloatPanel.a" "$STAGE/libRexModel.a" "$STAGE/libRexProtocol.a" \
    "$KIT/libghostty-internal.a" \
    -Xlinker -framework -Xlinker AppKit -Xlinker -framework -Xlinker Carbon \
    -Xlinker -framework -Xlinker CoreText -Xlinker -framework -Xlinker CoreVideo \
    -Xlinker -framework -Xlinker QuartzCore -Xlinker -framework -Xlinker IOSurface \
    -Xlinker -framework -Xlinker Metal -Xlinker -framework -Xlinker CoreGraphics -Xlinker -framework -Xlinker CryptoKit \
    -Xlinker -lc++ -o "$STAGE/RexFloat"
APP="$BUILD/RexFloat.app"
rm -rf "$APP"; mkdir -p "$APP/Contents/MacOS"
cp "$STAGE/RexFloat" "$APP/Contents/MacOS/RexFloat"
mkdir -p "$APP/Contents/Resources"
cp Resources/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>local.rexfloat</string>
<key>CFBundleName</key><string>Rex Float</string>
<key>CFBundleExecutable</key><string>RexFloat</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>0.1.14</string>
<key>LSMinimumSystemVersion</key><string>15.0</string>
<key>LSUIElement</key><true/>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
codesign --force --sign - "$APP" >/dev/null 2>&1 || true
echo "$APP"
