# PiloTV

An Omarchy bar widget that pairs with and drives an Android/Google TV —
D-pad, playback, volume, and an app launcher, all from a bar popup.

- **Pair and remember** — enter a pairing code once; the TLS cert is cached per IP (owner-only, mode 600), so reconnects skip pairing
- **mDNS discovery** — scan the network for TVs advertising the Android TV Remote v2 service instead of typing an IP
- **Full remote layout** — power, volume, mute, D-pad, playback transport, channel, color keys, and an app launcher (YouTube, SmartTube, Netflix, Prime Video, Spotify)
- **Type on the TV** — a text box mirrors what you type into the TV's focused text field (search boxes, logins). When the TV reports its keyboard is open, text is set via the IME protocol, so any character works, Polish letters included; otherwise it falls back to key presses (ASCII letters, digits, common punctuation, lowercase only)
- **Keyboard passthrough** — once connected, arrow keys, enter, backspace, space, and a few letter shortcuts drive the TV directly
- **Now playing** — the foreground app and the TV's volume / mute state show under the remote
- **Auto-reconnect** — a dropped session is respawned with exponential backoff (2s up to 60s, 8 tries); if the TV reports this computer unpaired, the stale cert is dropped and pairing restarts

## Requirements

- Omarchy with `omarchy-shell`
- Node.js on `PATH` — PiloTV shells out to a small Node CLI (`sidecar/index.js`) that speaks the Android TV Remote v2 protocol
- A TV or Android/Google TV device on the same network with **Settings → Remote control → Enable pairing** (naming varies by device) turned on

### What the sidecar pulls from npm

`sidecar/package.json` has two direct dependencies, installed with `npm install`
(not vendored into the repo):

| Package | What it's for |
|---|---|
| [`androidtv-remote`](https://www.npmjs.com/package/androidtv-remote) | Android TV Remote v2 protocol client — pairing handshake, TLS session, key/app-link sends |
| [`bonjour-service`](https://www.npmjs.com/package/bonjour-service) | mDNS/Bonjour client used for the Scan for TVs discovery |

Both pull in their own transitive dependencies (18 packages total under
`sidecar/node_modules` at time of writing); `npm ls` from `sidecar/` shows the
full tree. Nothing here needs a build step or native compilation — `npm
install` is the only setup command.

**`npm audit` currently reports 3 unpatched advisories (2 high, 1 critical),
no fix available**, in `node-forge` and `protobufjs` — both pulled in
transitively by `androidtv-remote`, which is unmaintained upstream. They're
in the TLS/protobuf plumbing of the pairing and session protocol, not
reachable from untrusted input over the network beyond what talking to your
own paired TV already implies. Worth knowing before you install; run `npm
audit` yourself in `sidecar/` to see current details, since advisory status
can change.

## Install

```bash
omarchy plugin add https://github.com/lewapf/omarchy-pilotv.git
omarchy plugin enable io.github.lewapf.pilotv
cd ~/.config/omarchy/plugins/io.github.lewapf.pilotv/sidecar && npm install
```

The `npm install` step is required once, after install or update — the sidecar's
dependencies aren't vendored into the git repo. The widget lands in the bar's
center section; move it with `omarchy bar move`.

## Update

```bash
omarchy plugin update io.github.lewapf.pilotv
cd ~/.config/omarchy/plugins/io.github.lewapf.pilotv/sidecar && npm install
```

## Remove

```bash
omarchy plugin disable io.github.lewapf.pilotv   # takes it off the bar
omarchy plugin remove io.github.lewapf.pilotv    # deletes the plugin checkout
```

Removal deletes `~/.config/omarchy/plugins/io.github.lewapf.pilotv/`. Paired TV
certs and the last-connected IP live outside the plugin checkout, under
`~/.config/pilotv/`, and survive a remove/reinstall.

## Using it

Click the bar icon to open the popup.

- **No TV paired yet** — enter an IP and hit Connect, or click Scan for TVs to
  discover one over mDNS
- **First connect to a given TV** — the TV shows a 6-digit pairing code; enter
  it in the popup to finish pairing (this re-negotiates every time, by design —
  a cached cert skips straight to a session)
- **Connected** — the full remote layout appears; the bar tooltip shows the
  connected IP

Keyboard, once connected:

| Key | Does |
|---|---|
| Arrows, Enter, Backspace | D-pad, OK, Back |
| Space | Play/pause |
| `+` / `-`, `m` | Volume, mute |
| `h`, `p`, `i` | Home, power, info |
| `/` or `t` | Jump to the "Type on TV" box |

In YouTube (and SmartTube) the search screen has its own keyboard that
ignores typed input, so there the box collects your query and **Enter** opens
the app's results for it (via a search deep link) instead of mirroring letters.

With SmartTube installed, both apps claim `https://youtube.com` links and the
TV shows an "Open with" chooser. Make the official app the default once (over
ADB, Android 11+):

```bash
adb shell pm set-app-link --user 0 com.google.android.youtube.tv always
```

The SmartTube button and SmartTube search use `youtube://` links, which only
SmartTube handles.

In the type box: typing mirrors to the TV, **Enter** submits on the TV (and
clears the box), **Backspace** on an empty box deletes on the TV, **Esc** or
**Up/Down** returns to remote shortcuts. When the TV opens its on-screen
keyboard, the box takes focus by itself.

## How it works

`Panel.qml` is presentation only. `Sidecar.qml` owns the connection state
machine and spawns `sidecar/index.js` as a child process for three commands:

| Command | What it does |
|---|---|
| `discover` | mDNS scan (`bonjour-service`) for `_androidtvremote2._tcp` advertisers, 4s window |
| `pair <ip>` | Runs the pairing handshake (`androidtv-remote`), prompts for the on-screen PIN over stdin, saves the resulting cert to `~/.config/pilotv/certs/<ip>.json` |
| `session <ip>` | Loads the cached cert, opens a long-lived remote session, and accepts `KEY <code>` / `APP <url>` / `TEXT <value>` / `SUBMIT` / `TEXT_RESET` lines on stdin; reports `VOLUME`, `CURRENT_APP`, `IME_FIELD`, `IME_SHOW` |

The two sides talk over plain stdin/stdout: one command or status marker per
line (`PIN_REQUESTED`, `SESSION_READY`, `UNPAIRED`, `ERROR <message>`, …). Quickshell's
`Process` element owns the child process lifecycle; `Sidecar.qml` respawns a
dropped session automatically while a connection is active.

The sidecar puts its own length-delimited framer in front of
`androidtv-remote`'s socket handler. The library only parses a read whose
first byte equals its remaining length, so a message over 127 bytes or two
messages in one TCP read would stall its buffer until the session timed out.
IME messages are decoded by the sidecar with a corrected schema and are not
passed to the library.

## Development

```bash
omarchy plugin validate "$HOME/.config/omarchy/plugins/io.github.lewapf.pilotv"
qmllint -I "$OMARCHY_PATH/shell" Panel.qml Sidecar.qml
```

## License

MIT — see [LICENSE](LICENSE).
