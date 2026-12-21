# Rex Float

A floating macOS panel for Rex (by Superlogical) terminal sessions. Press a hotkey to show it over any
app, including fullscreen Spaces, and press it again to hide it. It connects to your local Rex server and shows the
same sessions, tabs and panes as Rex.app: switching sessions, remote hosts, splits, activity, and the same theme
and font.

Unofficial. Not affiliated with Superlogical.

![Rex Float: a Rex session with two panes, its tabs and the session selector](images/rex-float.png)

## Prerequisites

- macOS 15 or later on Apple Silicon.
- Rex installed and its server running. Tested with Rex 1.0.1 (API rev 31).
- Remote sessions only: a host added in Rex (`rex hosts`), reachable with `ssh` and key-based login with no
  password prompt.
- Building from source only: Xcode or the Command Line Tools (`xcode-select --install`).

## Ask your agent to install Rex Float

Tell your coding agent (Claude Code or similar):

> Install Rex Float by following https://github.com/wwydmanski/rex-float/blob/main/install.md

## Install manually

Download `RexFloat-*.dmg` from [Releases](../../releases), open it and drag Rex Float to Applications. A zip is
there too. The app is not notarized, so remove the quarantine flag once:

```sh
xattr -dr com.apple.quarantine /Applications/RexFloat.app
open /Applications/RexFloat.app
```

### Build from source

```sh
scripts/fetch-ghostty.sh     # pinned GhosttyNextKit renderer (~140 MB, SHA-256 checked)
scripts/build-app.sh         # -> .build/RexFloat.app
open .build/RexFloat.app
```

## Usage

The app runs from the menu bar and has no Dock icon.

- **⌘⇧E** shows or hides the panel; change it in **Settings** (**⌘,** in the panel, or Settings… in the menu bar menu). **⌘⇧P** pins it: with `hideOnFocusLoss` on, a pinned panel stays open when you click elsewhere.
- **Updates**: when a new version is out, an **Update to …** button appears at the right of the tab bar. One click
  downloads it, checks it and restarts Rex Float; your sessions keep running in Rex. **Check for Updates…** in the
  menu bar menu checks right away. Turn automatic checks off in **Settings** (⌘,).
- Hold **⌘** for a second to see each tab's shortcut (⌘1…⌘8, ⌘9 the last tab). The name with ⌃⌄ on the left, before the divider, is the session selector (⌘K), not a tab.
- **⌘F** finds text in the focused pane, scrollback included (the selection seeds the field). Return or **⌘G** goes to the next match, ⇧Return or **⌘⇧G** to the previous one, Esc closes. ⌃F stays with the terminal (forward a character, page down in less and vim).
- **Remote hosts** are managed in **Settings** (⌘,): drag rows (or use the arrows) to reorder, double-click a name or address to change it, **+** adds one (installing Rex there if you agree), **−** takes one off the list (nothing on the host changes). In the switcher, drag a host's header to reorder. The order is Rex Float's own (in `state.json`); names, addresses and removals go to Rex's host list, so Rex.app sees them too.
- To move the panel, drag the empty part of the tab bar. To resize it, drag its edges. Its position is
  remembered. To put it back in the default place, use Reset Panel Position in the menu bar menu.
- Session name (top left) or **⌘K**: session switcher. **⌘1–⌘9** opens a session, **⌘N** creates a new one, and
  "Add Remote Host…" takes `user@host`: it checks the ssh login and, if Rex is missing there, offers to install it (`rex server install`: Linux with systemd, no sudo, starts at boot). ssh must work without prompts (key in ssh-agent, host key already trusted).
- **Drop files** on a pane to type their paths, shell-escaped, as in Rex. In a remote session the files are uploaded to that host first (Rex keeps them in its uploads folder there, and removes them with the session), and the remote paths are typed once all of them have arrived. Folders can't be dropped on a remote pane: use `rex cp -r`. Dropped text is pasted.
- **Activity sounds**: a sound when a program in any session finishes (Glass), needs you (Ping) or fails (Basso), as reported through Rex's program status (Claude Code and other agents report it). The local server is always watched; a remote host while a session there is open. Turn it off in Settings.
- **⌘V** pastes files copied in Finder the same way (their paths, or uploads in a remote session). A picture alone on the clipboard, such as a screenshot taken with ⌃ held, is saved as a PNG in a private temporary folder (removed after a day) and pasted as a file.
- **⌘-click** a link to open it. This works in programs that capture the mouse too. In a remote session, ⌘-clicking a file path (`/x`, `./x`, `~/x`, `dir/x`, with an optional `:line`) opens the file in `less` in a new pane on the right; `q` closes it.
- Tabs: **⌘T** new, **⌘1–⌘9** go to tab, **⌘[** / **⌘]** previous / next. Double-click a tab to rename it, drag it to reorder. **⌘⇧T** brings back the pane or tab you closed last (within about a minute). Closing the last tab of a session closes the session, and that can't be undone. The tab icon follows the program in the focused pane, using the program glyphs of the installed Rex.app.
- Panes: **⌘D** split right, **⌘⇧D** split down, **⌘W** close, **⌘⇧↩** zoom, **⌘⌥ arrows** move focus. Drag a
  divider to resize.
- The eye button opens Show Activity, which lists panes that are working, waiting for input, done or failed, across
  all sessions.

### Config file

The optional config file is `~/.config/rexfloat/config.json`. Every key is optional, and the app never writes to
this file.

```json
{
  "hotkey": "cmd+shift+e",
  "widthPercent": 80,
  "heightPercent": 80,
  "edge": "center",
  "hideOnFocusLoss": false,
  "sessionCache": 5,
  "fontSize": 13
}
```

`edge` can be `center`, `top`, `bottom`, `left` or `right`. `sessionCache` is how many sessions stay connected in
the background so that switching to them is instant.

## Limitations

- Supports only Apple Silicon. The app is ad-hoc signed and not notarized.
- Depends on Rex's internal API and snapshot format, so a new Rex version may break it. When a server runs a Rex
  version other than the one Rex Float was tested with (1.0.1), the menu bar menu says so, and the panel shows a
  notice once per version.
- Not implemented yet:
  - floating panes (they are shown but can't be moved);
  - the keymap button and Rex's custom key bindings;
  - tab bar position settings.
- It reads theme and font from Rex.app's settings, and follows the system's light and dark appearance (Rex's light
  and dark themes) without a restart. Changing the theme or font in Rex.app still needs one.
- Only one Rex Float client can own a pane at a time, just like a second Rex window.
- To keep switching instant, it connects in the background to the first few sessions in the switcher. For remote
  hosts, this means it opens ssh connections to them at startup.
- It connects only to the local Rex socket, and to remote hosts only through ssh tunnels to their Unix sockets. It
  opens no TCP ports, sends no telemetry and never writes terminal content to disk.
- Update checks fetch `update.json` from this repository's latest GitHub release every 6 hours (and the zip when you
  click Update), with no identifiers or cookies. An update is installed only if it is signed with the release key
  (Ed25519), has a newer version, the same bundle ID and a valid code signature. Rex Float must be in a folder you
  can write to (as in /Applications for an admin user).

## Development

Releases: `scripts/update-key.sh` once per machine (keeps the signing key in the login Keychain), then
`RELEASE_NOTES=notes.txt scripts/make-release.sh`, and upload the dmg, the zip and `.build/update.json` to the release.

```sh
scripts/test-unit.sh                                 # offline protocol checks
scripts/test-live.sh                                 # against the running Rex server (creates and removes test sessions)
REXFLOAT_TEST_HOST=<host> scripts/test-live.sh       # also the remote-host checks
# REXFLOAT_TEST_REFUSED_LOGIN=1 adds a login as a nonexistent user: fail2ban counts it, so not repeatedly
```

## License

MIT. The bundled renderer is [GhosttyNextKit](https://github.com/manaflow-ai/ghostty-next), a fork of
[Ghostty](https://ghostty.org) (MIT). See [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
