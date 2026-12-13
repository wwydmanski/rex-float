#!/bin/bash
# Regenerates Resources/AppIcon.icns from the drawing code (Sources/App/StatusIcon.swift).
set -euo pipefail
source "$(dirname "$0")/swift-env.sh"
cd "$ROOT"
WORK="$BUILD/icon"
mkdir -p "$WORK"
"$SWIFTC" "${SWIFT_FLAGS[@]}" Sources/App/StatusIcon.swift Tools/AppIcon/main.swift -o "$WORK/make-icon"
"$WORK/make-icon" "$WORK"
iconutil -c icns "$WORK/AppIcon.iconset" -o Resources/AppIcon.icns
echo "Resources/AppIcon.icns (preview: $WORK/AppIcon-preview.png)"
