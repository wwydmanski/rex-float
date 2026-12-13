#!/bin/bash
# Contract test of the Swift protocol stack against the live local Rex server.
set -euo pipefail
source "$(dirname "$0")/swift-env.sh"
cd "$ROOT"
rex --autostart=false ls --quiet >/dev/null
"$SWIFTC" "${SWIFT_FLAGS[@]}" -parse-as-library -module-name RexProtocol -emit-module \
    -emit-module-path "$BUILD/RexProtocol.swiftmodule" -emit-library -static \
    Sources/RexProtocol/*.swift -o "$BUILD/libRexProtocol.a"
"$SWIFTC" "${SWIFT_FLAGS[@]}" -parse-as-library -module-name RexModel -I "$BUILD" -emit-module \
    -emit-module-path "$BUILD/RexModel.swiftmodule" -emit-library -static \
    Sources/RexModel/*.swift -o "$BUILD/libRexModel.a"
"$SWIFTC" "${SWIFT_FLAGS[@]}" -I "$BUILD" Tests/Live/main.swift "$BUILD/libRexModel.a" "$BUILD/libRexProtocol.a" -o "$BUILD/live-tests"
REXFLOAT_LIVE=1 "$BUILD/live-tests"

# F20: reconnect after the connection to the server is cut (through Tests/Support/relay.py).
"$SWIFTC" "${SWIFT_FLAGS[@]}" -I "$BUILD" Tests/LiveReconnect/main.swift "$BUILD/libRexModel.a" "$BUILD/libRexProtocol.a" -o "$BUILD/live-reconnect"
REXFLOAT_LIVE=1 "$BUILD/live-reconnect"
