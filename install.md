# Installing Rex Float (instructions for an AI agent)

Follow these steps on the user's Mac. Run each command, check its result, and stop and tell the user if a check
fails. Do not change Rex's own configuration.

## 1. Check prerequisites

```sh
sw_vers -productVersion   # must be 15.0 or later
uname -m                  # must be arm64 (Apple Silicon)
command -v rex            # the Rex CLI must exist
rex ls                    # the Rex server must answer (lists sessions)
```

- If `rex` is missing or `rex ls` fails, tell the user to install Rex and start Rex.app first.
- If the Mac is Intel, or macOS is older than 15, stop. Rex Float does not support it.

## 2. Download and install the latest release

```sh
TMP=$(mktemp -d)
URL=$(curl -fsSL https://api.github.com/repos/wwydmanski/rex-float/releases/latest \
  | grep -o '"browser_download_url": *"[^"]*macos-arm64.zip"' | head -1 | cut -d'"' -f4)
curl -fL -o "$TMP/RexFloat.zip" "$URL"
ditto -x -k "$TMP/RexFloat.zip" "$TMP"
pkill -x RexFloat || true                    # stop an older copy, if any
rm -rf /Applications/RexFloat.app
mv "$TMP/RexFloat.app" /Applications/
xattr -dr com.apple.quarantine /Applications/RexFloat.app   # the app is not notarized
open /Applications/RexFloat.app
```

If moving the app to `/Applications` is not allowed, use `~/Applications` instead.

## 3. Verify

```sh
sleep 2; pgrep -x RexFloat && echo running
```

The app has no Dock icon; it shows an icon in the menu bar.

## 4. Optional: configuration

Only do this if the user asks for something other than the defaults, such as a different hotkey or panel size.
Create or edit `~/.config/rexfloat/config.json`. Every key is optional; the README lists them. Restart the app
afterwards: `pkill -x RexFloat; open /Applications/RexFloat.app`.

## 5. Tell the user

- Press **⌘⇧E** to show or hide the panel. If they changed `hotkey` in the config file, give them that key
  instead.
- To move the panel, drag the empty part of its tab bar.
- **⌘K** opens the session switcher.
- To start Rex Float at login: System Settings → General → Login Items → add RexFloat.

## Building from source instead

Use this if the user prefers it or the download fails. It needs Xcode or the Command Line Tools.

```sh
git clone https://github.com/wwydmanski/rex-float.git && cd rex-float
scripts/fetch-ghostty.sh && scripts/build-app.sh
rm -rf /Applications/RexFloat.app && cp -R .build/RexFloat.app /Applications/ && open /Applications/RexFloat.app
```
