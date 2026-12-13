#!/bin/bash
# Offline unit checks for RexProtocol (no server needed).
set -euo pipefail
source "$(dirname "$0")/swift-env.sh"
cd "$ROOT"
"$SWIFTC" "${SWIFT_FLAGS[@]}" -parse-as-library -module-name RexProtocol -emit-module \
    -emit-module-path "$BUILD/RexProtocol.swiftmodule" -emit-library -static \
    Sources/RexProtocol/*.swift -o "$BUILD/libRexProtocol.a"
"$SWIFTC" "${SWIFT_FLAGS[@]}" -I "$BUILD" Tests/Standalone/main.swift "$BUILD/libRexProtocol.a" -o "$BUILD/unit-tests"
"$BUILD/unit-tests"
