#!/bin/bash
# Builds .build/sign-update and makes sure the update signing key exists: the private key lives in the login
# Keychain (service rex-float-update), created by /usr/bin/security so that it alone reads it back without a
# prompt. Prints the public key, the one in Sources/App/Updates.swift. Run once per machine that makes releases.
# Back the key up (security find-generic-password -s rex-float-update -w): without it no installed copy can update.
set -euo pipefail
source "$(dirname "$0")/swift-env.sh"
cd "$ROOT"
TOOL="$BUILD/sign-update"
"$SWIFTC" "${SWIFT_FLAGS[@]}" -O Tools/SignUpdate/main.swift -o "$TOOL" >&2
if ! security find-generic-password -s rex-float-update -a rex-float >/dev/null 2>&1; then
    # The key goes to security on stdin (its interactive mode), so it never shows up in a process list.
    printf 'add-generic-password -a rex-float -s rex-float-update -l rex-float-update-signing-key -T /usr/bin/security -w %s\n' \
        "$("$TOOL" generate)" | security -i >/dev/null
    echo "Created the update signing key in the login Keychain (service rex-float-update)." >&2
fi
security find-generic-password -s rex-float-update -a rex-float -w | "$TOOL" public
