# Sourced by build scripts (bash). Sets SWIFTC and SWIFT_FLAGS for macOS 15 arm64.
# Some Command Line Tools installs ship two module maps defining SwiftBridging; mask the duplicate
# for this build only through a temporary VFS overlay. Full Xcode needs none of this.
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
BUILD="$ROOT/.build"
mkdir -p "$BUILD"
SWIFTC=$(xcrun --find swiftc)
SDK=$(xcrun --sdk macosx --show-sdk-path)
SWIFT_FLAGS=(-sdk "$SDK" -target arm64-apple-macos15.0 -swift-version 5)
clt_swift_include=/Library/Developer/CommandLineTools/usr/include/swift
if [ "$SWIFTC" = /Library/Developer/CommandLineTools/usr/bin/swiftc ] &&
   [ -f "$clt_swift_include/module.modulemap" ] && [ -f "$clt_swift_include/bridging.modulemap" ] &&
   grep -q '^module SwiftBridging ' "$clt_swift_include/module.modulemap" &&
   grep -q '^module SwiftBridging ' "$clt_swift_include/bridging.modulemap"; then
    OVERLAY_DIR=$(mktemp -d /private/tmp/rexfloat-overlay.XXXXXX)
    touch "$OVERLAY_DIR/empty.modulemap"
    cat > "$OVERLAY_DIR/overlay.json" <<JSON
{"version":0,"roots":[{"type":"file","name":"$clt_swift_include/bridging.modulemap","external-contents":"$OVERLAY_DIR/empty.modulemap"}]}
JSON
    SWIFT_FLAGS+=(-vfsoverlay "$OVERLAY_DIR/overlay.json")
    trap 'rm -rf "$OVERLAY_DIR"' EXIT
fi
export CLANG_MODULE_CACHE_PATH="$BUILD/module-cache"
