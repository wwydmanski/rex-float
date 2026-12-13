#!/bin/bash
# Downloads the pinned GhosttyNextKit (MIT, github.com/manaflow-ai/ghostty-next) into .build and checks its SHA-256.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd -P)
TAG=xcframework-75b1fa096ece582a98cc4e8b2dbc32beb3d8281b-apple-v6
SHA=90904c5553dd4e487d2c71a3d1885416a8b493d437bb12a3747b81d3dae38e38
DEST="$ROOT/.build/ghostty-next-artifact"
[ -d "$DEST/GhosttyNextKit.xcframework" ] && { echo "GhosttyNextKit already present"; exit 0; }
mkdir -p "$DEST"
curl -fL --progress-bar -o "$DEST/GhosttyNextKit.xcframework.zip" \
    "https://github.com/manaflow-ai/ghostty-next/releases/download/$TAG/GhosttyNextKit.xcframework.zip"
echo "$SHA  $DEST/GhosttyNextKit.xcframework.zip" | shasum -a 256 -c -
ditto -x -k "$DEST/GhosttyNextKit.xcframework.zip" "$DEST"
echo "GhosttyNextKit ready"
