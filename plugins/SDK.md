# MacAmp Plug-in SDK

MacAmp plug-ins are macOS bundles with the `.macampplugin` extension. MacAmp never loads third-party code into its own
process. Executable plug-ins run as child processes, so a crash or hang never crashes the player.

For machine-readable definitions of every key, event, command, field, range, capability, error code, and limit, see
[contract.json](contract.json).

---

## 1. Package layout, signing, installation, and removal

```text
Example.macampplugin/
└── Contents/
    ├── Info.plist
    ├── MacOS/
    │   └── example-tool
    └── Resources/
```

- Executable names in `Info.plist` (`MacAmpPluginTool`, `MacAmpPluginRenderer`) are **filenames only** inside
  `Contents/MacOS/` — `/` is rejected.
- Tools must have the executable bit set (`chmod +x`), should be universal (`arm64` + `x86_64` via `lipo`), and should
  be ad-hoc signed:

  ```sh
  codesign --force --sign - "Example.macampplugin/Contents/MacOS/example-tool"
  codesign --force --deep --sign - "Example.macampplugin"
  ```

- **Distribution:** zip the bundle keeping its top-level `.macampplugin` folder:

  ```sh
  ditto -c -k --norsrc --noextattr --noacl --keepParent "Example.macampplugin" "Example-1.0.zip"
  ```

- **Installation & quarantine:** double-click or open a `.macampplugin` with MacAmp. MacAmp shows a confirmation dialog
  (including whether the plug-in declares network access or needs a newer MacAmp), copies the bundle into
  `~/Library/Application Support/MacAmp/Plug-ins/`, and recursively strips `com.apple.quarantine` after confirmation.
  Newly installed `general` plug-ins start **disabled**.
- **Removal:** quit MacAmp, delete the `.macampplugin` bundle from `~/Library/Application Support/MacAmp/Plug-ins/`,
  and launch MacAmp again.

---

## 2. Plug-in kinds and manifest (`Info.plist`)

Common `Info.plist` keys:

| Key | Type | Required | Description |
|---|---|---|---|
| `MacAmpPluginKind` | string | Yes | One of `general`, `dsp`, `converter`, `avs-presets`, `milkdrop-presets`, `skins` |
| `MacAmpPluginTitle` | string | No | Line shown in Preferences (Winamp style: `Name 1.0 [gen_name]`); defaults to bundle basename |
| `CFBundleIdentifier` | string | No | Reverse-DNS identifier used for settings, cache, windows, and logs; defaults to bundle basename |
| `CFBundleShortVersionString` | string | No | Version string shown in About |

Other standard bundle keys (`CFBundleName`, `CFBundleExecutable`, `CFBundlePackageType`) are allowed and ignored by
MacAmp. A `dsp` package is a General Purpose plug-in that may also change the sound (`audio.process`, section 4a): the
same keys, events and commands, listed under Preferences ▸ Plug-ins ▸ DSP/Effect instead (since 0.16).

### Resource-only packs (`avs-presets`, `milkdrop-presets`, `skins`)

These bundles do not execute code:

- `avs-presets`: folders/files with `.avs` under `Contents/Resources/` are copied into the user's AVS preset folder
  (existing files are preserved).
- `milkdrop-presets`: folders/files with `.milk` under `Contents/Resources/` are copied into the user's MilkDrop preset
  folder (existing files are preserved).
- `skins`: `.wsz` / `.msz` files under `Contents/Resources/` are copied into the user's Skins folder (same-named skins
  are replaced).

---

## 3. General Purpose plug-ins (`general`)

### Manifest keys

```xml
<key>CFBundleIdentifier</key><string>com.example.macamp.my-plugin</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>MacAmpPluginKind</key><string>general</string>
<key>MacAmpPluginTool</key><string>my-plugin</string>
<key>MacAmpPluginTitle</key><string>My Plug-in 1.0 [gen_myplugin]</string>
<key>MacAmpPluginAPI</key><integer>1</integer>
<key>MacAmpPluginNetwork</key><false/>
```

| Key | Type | Required | Rules |
|---|---|---|---|
| `MacAmpPluginTool` | string | Yes | Non-empty executable filename inside `Contents/MacOS/`; must not contain `/` |
| `MacAmpPluginAPI` | integer | Yes | `1` (values `< 1` or non-integers reject the bundle; higher values install as incompatible: `needs a newer MacAmp: API N`). The number changes only for an incompatible contract; new features arrive as capabilities |
| `MacAmpPluginNetwork` | boolean | No | Defaults to `false`; must be a strict boolean if present; shown during installation and in About |
| `MacAmpPluginRequires` | array of strings | No | Non-empty capability names required to run; non-array or empty strings reject the bundle; unknown/unsupported names mark the plug-in incompatible (`needs a newer MacAmp: …`) |
| `MacAmpPluginSettings` | array of dicts | No | Setting descriptors drawn in Configure (see **Settings and Configure**) |

### Process lifecycle

1. Installed `general` plug-ins start **disabled**; MacAmp never runs them until the user checks Enable in
   **Preferences ▸ Plug-ins ▸ General Purpose ▸ Configure**.
2. Incompatible plug-ins (missing `MacAmpPluginRequires` or `MacAmpPluginAPI` above host max) appear in Preferences
   with Enable disabled and status `needs a newer MacAmp: …`; MacAmp never launches them even if enabled in saved
   session state.
3. On startup (if enabled) or when enabled, MacAmp spawns `Contents/MacOS/<MacAmpPluginTool>` and immediately sends
   `hello`, then the current `track` (if any), `state`, `volume`, `options`, `balance` and `eq`.
4. When disabled or when MacAmp quits, MacAmp sends `{"event":"quit"}`, waits up to **1 second**, and calls `terminate`
   if the process is still alive.
5. On an unexpected exit (crash), MacAmp closes any declared windows and performs **one automatic restart**. A second
   crash stops the plug-in with status `stopped: crashed` until the user disables and re-enables it.
6. When disabled or permanently crashed, all windows declared by the plug-in close and their menu items disappear.

### Process environment

- The tool runs as the current user, **without a sandbox**, and inherits MacAmp's environment (`HOME`, `PATH`, locale).
  The working directory is not defined: always use absolute paths.
- macOS privacy prompts are shown **on MacAmp's behalf**: the first access to Desktop, Documents, Downloads, removable
  volumes and similar protected places asks the user "MacAmp would like to access …". Prefer `hello.cache` and paths
  the user configured in a setting; keep a fixed default path only when writing there is the plug-in's documented
  purpose (for example a "now playing" text file in `~/Music`), and make it a `text` setting so the user can change it.
- `codesign` printing "replacing existing signature" during a build is harmless: `swiftc` already ad-hoc signs its output.

### Transport (JSON Lines)

- **MacAmp → plug-in (`stdin`):** one UTF-8 JSON object per line terminated by `\n`.
- **Plug-in → MacAmp (`stdout`):** one UTF-8 JSON object per line terminated by `\n`, **flushed immediately**.
  Never write prose, banners, stack traces, or pretty-printed multi-line JSON to `stdout`.
- **Diagnostics (`stderr`):** written by MacAmp to the plug-in's log file (`~/Library/Logs/MacAmp/Plug-ins/<id>.log`).
- **Keep draining `stdin`:** always read `stdin` until `{"event":"quit"}` or EOF, even if you ignore most events;
  otherwise unread bytes back up in MacAmp's write queue.

---

## 4. Contract, capabilities, and `error` events

MacAmp's plug-in contract follows six rules:

1. **Additive only.** Within API 1, MacAmp only adds events, commands, fields, and capability names. Plug-ins must
   ignore unknown events and unknown fields; MacAmp ignores unknown fields in commands.
2. **Named capabilities.** Working features are advertised in `hello.supports`. Inspect `hello.supports` at runtime and
   fall back cleanly when a capability is absent.
3. **Declare hard requirements upfront.** Put mandatory capabilities in `MacAmpPluginRequires`. Missing requirements
   produce `needs a newer MacAmp: …` rather than runtime failures.
4. **Refusals always reply with `error`.** Malformed JSON, unknown commands, unsupported features, invalid arguments,
   missing targets, and limit violations return an `error` event (exceeding the 20 lines/sec command rate limit is
   dropped silently). Any command may include an optional `req` field (string up to **64 characters** or an integer),
   which MacAmp echoes in `error`. An invalid `req` is ignored and omitted from `error` without rejecting an otherwise
   valid command.
5. **Nothing from a plug-in can crash MacAmp.** All input is strictly validated (strict booleans, exact integers,
   bounded line sizes and collections).
6. **Zero idle CPU.** MacAmp runs no polling timers; plug-ins must block on `readLine()` when idle and only schedule
   work while needed (e.g. while a window is shown or a deadline is armed).

### Stable capabilities (`hello.supports`)

| Capability | Provides |
|---|---|
| `player` | `hello`, `track`, `state`, `seek`, `volume`, `settings`, `quit` events; `play`, `pause`, `stop`, `next`, `previous`, `seek`, `fadeout`, `stop_after_current`, `volume`, `enqueue`, `status`, `get` commands |
| `settings` | `MacAmpPluginSettings` (`checkbox`, `text`, `choice`) and `setting` command |
| `settings.number` | Integer `number` setting (`min`, `max`, `default`) |
| `settings.qr` | Read-only `qr` setting: a value the plug-in sets, shown as selectable text and a QR code (since 0.14) |
| `cache` | `hello.cache` per-plug-in cache directory |
| `track.file` | Local `file` path on `track` events |
| `errors` | `error` event and optional `req` correlation field |
| `window` | `window`, `window_show`, `window_hide` commands; `window_shown`, `window_hidden` events |
| `window.lines` | `window` with `content: "lines"`, `window_lines`, `window_select`, `window_style`, `window_click` |
| `notify` | `notify` command: a macOS notification shown by MacAmp (since 0.14) |
| `track.gain` | `prepare` event and `gain` command: a plug-in sets each local file's level before it plays (since 0.14) |
| `playlist.read` | `playlist` event: the whole playlist, for plug-ins that require it (since 0.14) |
| `player.options` | `options` (shuffle, repeat) and `balance` events and commands (since 0.14) |
| `player.eq` | `eq` event and command: the EQ and its Auto on or off, its Presets menu (since 0.14) |
| `skin.colors` | `skin` event: semantic hex colour palette of the active skin (since 0.15) |
| `audio.process` | `dsp` plug-ins only: `audio_subscribe` / `audio_unsubscribe` commands, `audio_ready` / `audio_flush` events — the plug-in changes the sound MacAmp plays (since 0.16) |
| `window.skin` | Its own skinned window from `Contents/Resources/skin.json`, its controls bound to the plug-in's settings; `skin_text` fills its text fields (section 4b, since 0.16) |
| `audio.source` | `enqueue` of the plug-in's own `plugin://` entries and `source_play` / `source_stop` events: the plug-in makes the sound of an entry and MacAmp plays it like a file (section 4c, since 0.18) |
| `window.controls` | `window_controls` and `window_set` commands, `window_control` event: buttons, text fields, checks and labels in bars above and below a lines window (section 6, since 0.18) |

### Reserved names (`planned` — returns `unsupported` today)

These capability, command, and content names are reserved for future MacAmp versions. Sending them returns `error`
with `code: "unsupported"` (never `unknown_command`):

- **Capabilities:** `window.assets`, `window.surface`, `window.frame.none`, `window.resize`,
  `menu.items`, `audio.tap`, `audio.mix`, `vis.data`, `playlist.edit`,
  `hotkeys`.
- **Commands:** `window_assets`, `surface_present`, `menu`.
- **`audio_subscribe` streams:** `tap` and `mix` (`unsupported`; `process` is supported for `dsp` plug-ins).
- **`window.content` values:** `"controls"`, `"surface"` (`unsupported`; omitted or `"lines"` is supported; any other
  value returns `invalid`).

### `error` event

```json
{"event":"error","cmd":"window","req":"w1","code":"unsupported","message":"window content controls is not supported"}
```

- `cmd` is omitted when the line is not a JSON object or has no valid `cmd` string.
- `req` is included only when the command carried a valid `req` (string ≤ 64 characters or integer).
- Plug-ins that do not handle `error` simply ignore it, like any unknown event.

| Code | When returned |
|---|---|
| `unknown_command` | Command name does not exist in any status |
| `unsupported` | Reserved `planned` command or `window.content`, or capability disallowed for this kind |
| `invalid` | Malformed JSON, wrong field type, out-of-range value, bad URL, or invalid `window.id` / `window.content` |
| `not_found` | Unknown window ID or undeclared setting key |
| `limit` | Window count limit (`4`), line count limit (`2000`), or line byte limit (`1 MiB`) exceeded |
| `denied` | Action disallowed in the current state (reserved for runtime policy/permission refusals) |

### Events and commands at a glance

MacAmp tells plug-ins what happens and, at a few fixed points, asks them (events). Plug-ins tell MacAmp what to do
(commands). MacAmp makes no decision for a plug-in and does not know what a plug-in is for: it carries out commands and
applies answers. A new feature belongs in a plug-in; MacAmp gains at most a new general action.

Who gets what, and how often:

- Every running plug-in gets the player events (`track`, `state`, `seek`, `volume`, `options`, `balance`, `eq`,
  `settings`), each sent once, when
  that thing changes. There are no timers or periodic ticks: a plug-in that shows time (like Lyrics) computes it from
  the last `state`.
- A plug-in that does not need an event ignores it; most plug-ins answer nothing and only send commands when they
  decide to (Lyrics fills its window, Notifications sends `notify`).
- Questions go only to plug-ins that list their capability in `MacAmpPluginRequires` (today `prepare` for
  `track.gain`). Only for questions does MacAmp wait, and only for a bounded time. Large data goes the same way: the
  `playlist` event only to plug-ins that require `playlist.read`.
- Data that changes continuously (spectrum, audio) will come by subscription at a rate the plug-in asks for; the
  names are reserved (`vis.data`, `audio.tap`). The sound itself goes to a `dsp` plug-in through shared memory, not
  through events (`audio.process`, section 4a), and comes from a plug-in the same way (`audio.source`, section 4c).

**Events (MacAmp → plug-in)**

| Event | Sent when | MacAmp waits for |
|---|---|---|
| `hello` | The process starts (always first) | — |
| `track` | The current track changes, or a radio station reports a new song | — |
| `state` | Playback becomes `playing`, `paused` or `stopped` | — |
| `seek` | The user seeks | — |
| `volume` | The volume changes | — |
| `options`, `balance` | Shuffle or repeat, or the balance, changes | — |
| `eq` | The EQ or Auto is turned on or off, a slider moves, a preset is applied or saved | — |
| `settings` | A setting or `offline` changes | — |
| `playlist` | At start, on `get`, and once changes to the playlist settle; only to plug-ins that require `playlist.read` | — |
| `prepare` | Before a local file loads, and early for the file expected next; only to plug-ins that require `track.gain` | `gain` for that file, up to 0.3 s (nothing for the early one) |
| `window_shown`, `window_hidden` | A plug-in window opens or closes | — |
| `window_click` | The user clicks a line in a plug-in window | — |
| `window_control` | The user presses a button in a plug-in window, presses Return in its text field or ticks its check | — |
| `audio_ready` | A `dsp` plug-in's ring is ready (after `audio_subscribe`, and again with a new ring when the format changes) | — |
| `audio_flush` | The user seeked: what the plug-in's filters remember belongs to the old position | — |
| `source_play` | One of the plug-in's own `plugin://` entries starts playing, or the user seeked in it: a new ring to write its sound into | — |
| `source_stop` | MacAmp has stopped reading that ring | — |
| `error` | MacAmp refused a command | — |
| `quit` | The plug-in is about to stop | exit, up to 1 s |

**Commands (plug-in → MacAmp)**

| Command | What MacAmp does |
|---|---|
| `play`, `pause`, `stop`, `next`, `previous`, `fadeout` | The same as the main window buttons (`fadeout` = Stop with fadeout); `play` with `index` plays that playlist entry |
| `seek` | Moves playback to `seconds` |
| `stop_after_current` | Turns Stop after current on or off |
| `volume` | Sets the volume slider |
| `options`, `balance` | Turns shuffle / repeat on or off, sets the balance slider |
| `eq` | Turns the EQ or Auto on or off, applies a preset |
| `enqueue` | Adds a file, a stream or one of the plug-in's own `plugin://` entries to the end of the playlist |
| `status` | Shows a short text in the main window's song title |
| `get` | Sends `track`, `state`, `volume`, `options`, `balance` and `eq` again (and `playlist` to its readers) |
| `setting` | Saves one of the plug-in's own settings |
| `notify` | Shows a macOS notification (one per plug-in) |
| `gain` | Sets a file's level in dB; the answers of all plug-ins add up |
| `window`, `window_show`, `window_hide` | Declares, opens and closes a skinned window |
| `window_lines`, `window_select`, `window_style` | Fills a window with lines, highlights one, sets its font |
| `window_controls`, `window_set` | Puts buttons, text fields, checks and labels around a window's lines, changes one of them |
| `audio_subscribe`, `audio_unsubscribe` | A `dsp` plug-in takes the sound MacAmp plays, or gives it back |

### Fallback pattern

```text
if "window.controls" in hello.supports:
    put a search field and its button in the window (window_controls)
else:
    take the search text from a MacAmpPluginSettings text setting
```

---

## 4a. DSP/Effect plug-ins (`dsp`, `audio.process`)

A DSP/Effect plug-in changes the sound, like Winamp's `dsp_*.dll` (Enhancer, DFX). It is a General Purpose plug-in
with `MacAmpPluginKind` `dsp` and `audio.process` in `MacAmpPluginRequires`. The user picks it in Preferences ▸
Plug-ins ▸ DSP/Effect; one DSP/Effect plug-in (or MacAmp's own effects) is active at a time, and choosing it is what
starts it. Its settings appear in Configure as usual.

The sound goes through a **ring** in shared memory, never through stdin/stdout. MacAmp's audio thread never waits for
the plug-in: a block it hasn't processed in time plays unchanged, so a slow, stuck or crashed plug-in can't stop the
sound.

```json
{"cmd":"audio_subscribe","stream":"process"}
{"event":"audio_ready","stream":"process","path":"…/audio-1.ring","rate":44100,"channels":2,"format":"f32","frames":65536,"latency":4410}
{"event":"audio_flush","stream":"process"}
{"cmd":"audio_unsubscribe","stream":"process"}
```

- Send `audio_subscribe` after `hello`. MacAmp answers `audio_ready` when the sound starts, and again with a **new
  file** when the output format changes: map the new one, let go of the old. The file lives in `hello.cache`.
- `audio_flush`: the user seeked. Clear your filters' memory if it matters; nothing else to do.
- `audio_unsubscribe` gives the sound back. Quitting, crashing or being switched off does the same.
- Another `stream` (`tap`, `mix`) returns `unsupported` for now; a `general` plug-in gets `unsupported` for both commands.

**The ring file** (`mmap` it read-write, `MAP_SHARED`). Little-endian; offsets in bytes:

| Offset | Type | Field |
|---|---|---|
| 0 | UInt32 | magic `0x5244414D` (`MADR`) |
| 4 | UInt32 | version, `1` |
| 8 | UInt32 | sample rate, Hz |
| 12 | UInt32 | channels (1–8) |
| 16 | UInt32 | `frames`: frames in each half, a power of two |
| 20 | UInt32 | `latency`: frames between MacAmp writing a block and playing it (0.1 s) |
| 64 | UInt64 | `written`: frames MacAmp has written so far (only MacAmp writes it) |
| 128 | UInt64 | `processed`: frames the plug-in has finished (only the plug-in writes it) |
| 4096 | Float32 × frames × channels | `in`: what MacAmp plays, interleaved |
| 4096 + frames × channels × 4 | Float32 × frames × channels | `out`: what the plug-in gives back, same layout |

Frame number `n` (counting from 0 since the ring was made) is at index `n % frames` in both halves. The loop:

1. Read `written` (then a memory barrier); if it's more than `processed`, the frames `processed ..< written` are new.
2. For each new frame read `in`, write the changed frame to `out` at the same index. Don't change the number of frames:
   no tempo or pitch-by-resampling effects in version 1.
3. Memory barrier, then store `processed = written`.
4. Nothing new: sleep ~2 ms and look again. Only while `state` is `playing`; otherwise block on stdin as any plug-in.

You have `latency` frames of time: MacAmp plays frame `n` once it has written frame `n + latency`, from `out` if
`processed` has passed it, else from `in`. If you fall more than a whole ring behind (the Mac slept), skip ahead.
The ring's `out` half only ever holds what you wrote, so keep the order: samples first, `processed` after.

The [Enhancer](dsp_enhancer/) example does all of this in Swift (`Ring`, `pass`) and checks itself on a ring it makes
(`--selftest`).

## 4b. A skinned window of its own (`window.skin`)

Like DFX or MP3 Remix in Winamp, a plug-in can bring a window with its own drawing, the same under every player skin.
Put `skin.json`, `skin.png` and, for Retina screens, `skin@2x.png` (exactly twice the size) and/or `skin@4x.png`
(exactly four times, sharp at Double Size) in `Contents/Resources`; MacAmp draws the sharpest one there is.
MacAmp draws the window and handles the mouse; every control is one of the plug-in's settings, so the plug-in hears
a moved slider as an ordinary `settings` event. There is nothing to send. While the plug-in runs, the window is listed
with the plug-in's windows in the main menu, where the user opens and closes it (turning the plug-in on doesn't open
it). A General Purpose plug-in's **Configure** stays its settings dialog (Enable, settings, Show Log); a DSP/Effect
plug-in's opens the window, as Winamp's did. The window docks like MacAmp's own, follows Double Size and remembers
whether it was open; it closes when the plug-in is turned off.

Coordinates are 1x points from the top left; sprites are `[x, y]` (or `[x, y, width, height]`) in `skin.png`.

```json
{
  "version": 1, "image": "skin.png", "size": [275, 116], "background": [0, 0], "title": "MacAmp Enhancer",
  "titleInactive": [0, 142, 275, 14],
  "controls": [
    {"type": "slider", "setting": "bass", "rect": [88, 22, 120, 11], "thumb": [0, 116, 7, 11],
     "thumbPressed": [7, 116], "fill": [14, 116]},
    {"type": "toggle", "setting": "power", "rect": [229, 21, 26, 26], "on": [134, 116], "pressed": [160, 116]},
    {"type": "choice", "setting": "output", "value": "Headphones", "rect": [216, 94, 52, 12], "on": [186, 128]},
    {"type": "close", "rect": [264, 3, 9, 9], "pressed": [238, 116]},
    {"type": "text", "id": "left", "rect": [12, 20, 150, 16], "color": "#ffb000", "size": 13, "bold": true,
     "align": "center", "text": "OFF"}
  ]
}
```

| Control | Setting | Sprites |
|---|---|---|
| `slider` | `number` (its `min`...`max`) | `thumb` (required, with its size), `thumbPressed`, `fill`: the lit track, the size of `rect`, shown from the low end up to the thumb. Vertical when `rect` is taller than wide (0 at the bottom). The wheel steps it. |
| `toggle` | `checkbox` | `on` (required, the size of `rect`), `pressed` |
| `choice` | `choice`, with the `value` it picks | `on`, `pressed` |
| `close` | none | `pressed`; hides the window |
| `text` | none | none: lettering the plug-in fills with `skin_text` (below). `id` (1–32 letters, digits, `_`, `-`, unique), `color` `#rrggbb`, `size` 4–40 points, `align` `left` / `center` / `right`, `bold`, `text` shown until the plug-in sends its own. One line, vertically centred, cut with "…" when too long. |

`{"cmd":"skin_text","id":"left","text":"23 MIN"}` sets a text control (up to 200 characters; an empty string clears
it); MacAmp redraws only the window, not the player's marquee as `status` does, so send it as often as the text
changes (a countdown once a minute). An unknown `id`, or no skinned window, answers `not_found`. The text is not saved:
send it again after `hello`.

The background is `size` at `background`; draw controls in their off state there. Anywhere that isn't a control moves
the window. `titleInactive` (optional, `[x, y, width, height]`) is the title bar unlit: MacAmp draws it at the window's
top left over the background while the window isn't focused, as it dims the player's title bars (Preferences ▸ Display
▸ "Dim titlebars when inactive"); keep the close key's place the same in both. `size` is 16...1000 points a side, at most 100 controls, each inside the window and every sprite inside
the image. A skin that breaks a rule is refused as a whole: the plug-in works without its window, the reason goes to
its log, and `tools/plugin-check` reports it. A DSP/Effect plug-in should cover every setting
you want changeable (the check warns about the rest); a General Purpose one keeps them all in Configure too. `window_shown` / `window_hidden` arrive with `"window": "@skin"`. VoiceOver reads the controls by their
settings' titles.

Enhancer's and Sleep Timer's skins are drawn in FigCraft: each `skin/build_skin_in_figcraft.py` writes the sheet,
`skin.json` and the editable `.figcraft`, with the shared pieces (chassis, keys, wells, the FigCraft steps) in
`tools/figcraft_skin.py`. Its title bar (pin stripes, nameplate, title keys, `titleInactive`) is the same code the
MacAmp Graphite player skin draws its own title bars with, so the plug-in windows match it. Sleep Timer (`gen_sleep`) is the small example with `text` and `skin_text`.

## 4c. Sound from a plug-in (`audio.source`)

A plug-in that gets music from somewhere MacAmp can't read (a service, a device, a synthesizer) adds it to the playlist
as its own entries and makes their sound when they play. MacAmp plays it like a file: the time and length show, seeking
works, and the sound goes through the EQ, the DSP/Effect plug-in, the visualizers and the output like any other.

```json
{"cmd":"enqueue","url":"plugin://com.example.macamp.synth/patch%2012","title":"Patch 12","artist":"Synth","duration":180}
{"event":"source_play","url":"plugin://com.example.macamp.synth/patch%2012","position":42.5,"path":"…/source-….ring","rate":48000,"channels":2,"format":"f32","frames":131072,"paused":false}
{"event":"source_stop","url":"plugin://com.example.macamp.synth/patch%2012","path":"…/source-….ring"}
```

- The entry: `plugin://`, the plug-in's own `CFBundleIdentifier` as the host, then any item name of yours
  (percent-encoded). `duration` is the track's length; MacAmp plays that much and no more.
- `source_play`: the entry starts at `position` seconds (not `0` after a seek or a resumed session). Map the ring at
  `path` (in `hello.cache`) and write the sound from there, at `rate` and with `channels`, even if your source has
  another format: convert it (AVAudioConverter). A new `source_play` replaces the one before it: stop writing the old
  ring. `paused` is `true` when MacAmp isn't playing (a seek while paused, a resumed session): get ready at `position`;
  a live source writes nothing until a `state` event with `playing`, one that can wait may fill the ring.
- `source_stop`: MacAmp has what it needs from the ring at `path` and deletes it; stop writing it. It comes when the
  track ends, is stopped or changes, and before the `source_play` of a seek. Ignore one whose `path` you have already
  left.
- Pause: MacAmp stops reading, the ring fills up and you wait. A live source that can't wait pauses itself on the
  `state` event (`paused`) and goes on with `playing`.
- If the plug-in isn't running, the entry doesn't play ("Plug-in: … isn't running"). If no frames come for 10 seconds
  while MacAmp plays and has nothing left (60 seconds before a run's first frame), the track ends. A paused player
  never times out.
- MacAmp keeps the entry's `duration` from your `enqueue`; a bookmark or a typed address doesn't, so the copy you added
  is what plays. Crossfade doesn't overlap two of your entries: you make one sound at a time.

**The ring file** (`mmap` it read-write, `MAP_SHARED`). Open the file MacAmp made as it is, never create or truncate it
(Python: `open(path, "r+b")`, not `"w+b"`): MacAmp fails a run whose file got shorter. Little-endian; offsets in bytes:

| Offset | Type | Field |
|---|---|---|
| 0 | UInt32 | magic `0x5253414D` (`MASR`) |
| 4 | UInt32 | version, `1` |
| 8 | UInt32 | sample rate, Hz |
| 12 | UInt32 | channels (`2`) |
| 16 | UInt32 | `frames`: frames the ring holds, a power of two |
| 64 | UInt64 | `written`: frames the plug-in has written so far (only the plug-in writes it) |
| 128 | UInt64 | `read`: frames MacAmp has taken (only MacAmp writes it) |
| 192 | UInt64 | `ended`: not `0` once the plug-in has written its last frame (only the plug-in writes it) |
| 4096 | Float32 × frames × channels | the sound, interleaved |

Frame number `n` (counting from 0 at `position`) is at index `n % frames`. The loop:

1. Free room is `frames - (written - read)` (read `read` first, then a memory barrier). Never write more: MacAmp fails a
   run whose `written` gets ahead of `read` by more than `frames`.
2. Write the frames at their indexes, then a memory barrier, then store the new `written`.
3. No room: sleep a few milliseconds and look again.
4. The source ended before `duration`: memory barrier, then store `ended = 1`. MacAmp plays what is left and goes on.

MacAmp asks for about 0.4 s at a time and keeps up to ~9 s ahead of what is heard, so a source that is faster than real
time fills the ring and then waits, and a live one is heard about a second after it is written.

---

## 5. Events: MacAmp to plug-in

### `hello` (always first)

```json
{"event":"hello","api":1,"version":"0.14","offline":false,"cache":"/Users/example/Library/Caches/MacAmp/Plugins/com.example.macamp.my-plugin","settings":{"greeting":"Hello"},"supports":["player","settings","settings.number","cache","track.file","errors","window","window.lines","notify","track.gain","playlist.read","settings.qr","player.options","player.eq"]}
```

- `api` (int): echoes the plug-in's declared `MacAmpPluginAPI`.
- `version` (string): MacAmp version string.
- `offline` (bool): true when **Preferences ▸ Setup ▸ Internet disabled** is active; network plug-ins must not make
  network requests while `true`. It is about the Internet: a server that only answers devices on the local network
  (the Remote plug-in) keeps working.
- `settings` (object): current values for keys declared in `MacAmpPluginSettings`.
- `supports` (array of strings): stable capability names this MacAmp offers, in table order.
- `cache` (string): writable path `Caches/MacAmp/Plugins/<id>`. Create the directory when needed;
  MacAmp's **Clear cache** deletes files inside it.

### `track`

```json
{"event":"track","url":"/Music/Album/Song.mp3","file":"/Music/Album/Song.mp3","title":"Song","artist":"Artist","album":"Album","duration":245.2,"index":4,"stream":false}
```

- `url` (string): local path for files, or URL for streams / Subsonic tracks.
- `file` (string, optional): local filesystem path when a local copy exists (regular file or downloaded Subsonic cache
  file); omitted otherwise.
- `title` (string), `artist` (string), `album` (string, optional). Any of them may be empty: an untagged file has an
  empty `artist` and its file name as `title`; a radio stream has its playlist title (station name or URL) as
  `title` and usually an empty `artist`. Do not build "artist - title" without checking for empty parts.
- `duration` (number): track duration in seconds (`0` if unknown).
- `index` (int): 1-based playlist index.
- `stream` (bool): `true` for radio streams, `false` for local files, Subsonic tracks and plug-ins' `plugin://` entries.
- `bitrate` (int, kbps), `sampleRate` (int, Hz), `channels` (int, `1` mono, `2` stereo), since 0.14: the format of the
  loaded track, what the main window shows; present only while this track is the one loaded (a track selected while
  stopped before it ever played has none). A stream reports the kHz its server announced (`sampleRate` 44000 or 22000).

A radio stream sends `track` again, with the same `url` and `index`, whenever its station reports a new song title
(ICY / HLS metadata); `title` and `artist` then hold the song. MacAmp may also repeat an unchanged `track`, so compare
with the last one you handled before acting on it.

### `state`

```json
{"event":"state","state":"playing","position":12.5}
{"event":"state","state":"paused","position":38.0}
{"event":"state","state":"stopped","position":0}
```

Sent only when playback state changes. There are no periodic position ticks: compute elapsed time locally from a
monotonic clock while `state == "playing"`.

**Ordering.** `track` and `state` are independent notifications: when a new track starts they can arrive in either
order, and moving to the next track may pass through a short `stopped`. `track` alone does not mean playback started
(MacAmp also sends it for a track selected while stopped). Keep the last of each and derive what you show from both;
if a brief `stopped` matters (for example you clear a file on stop), apply it only when no `state: playing` follows
within a moment.

### `seek`, `volume`, `options`, `balance`, `eq`, `settings`, `quit`

```json
{"event":"seek","position":90.0}
{"event":"volume","value":55}
{"event":"options","shuffle":true,"repeat":false}
{"event":"balance","value":-20}
{"event":"settings","offline":true,"settings":{"timer":"30 minutes","action":"Pause"}}
{"event":"quit"}
```

- `seek`: `position` (number ≥ 0, seconds).
- `volume`: `value` (int `0`–`100`).
- `options` (capability `player.options`): `shuffle` and `repeat` (bool), both always present. Repeat is on or off,
  as in Winamp 2.95.
- `balance` (capability `player.options`): `value` (int `-100` left … `0` centre … `100` right).
- `eq` (capability `player.eq`): `on` (bool), `auto` (bool, the AUTO button: a preset by the track's genre), `presets` (array of the names in the equalizer's Presets menu:
  built-in, then saved ones, each once), and `preset` (string, the preset the sliders match now: a saved one first,
  then built-in, then `Flat`; absent when they match none), `preamp` and `bands` (the preamp and the 10 band sliders,
  60 Hz to 16 kHz, in dB from -12 to 12, tenths; to draw the curve). MacAmp keeps no chosen preset, as Winamp:
  `preset` names what the sliders show, however they got there. Sent only when a field changes: a slider drag sends
  one event per tenth of a dB, like `volume`.
- `settings`: sent whenever any declared setting or `offline` changes. It is always a **full snapshot**: every key
  declared in `MacAmpPluginSettings`, with the default for keys the user never changed (the same holds for
  `hello.settings`).
- `quit`: sent before stopping; exit promptly with code `0`.

### `playlist`

```json
{"event":"playlist","tracks":[{"url":"/Music/Album/01.flac","title":"Intro","artist":"Band","duration":61.5,"index":1,"stream":false,"file":"/Music/Album/01.flac"},
                              {"url":"http://radio.example/stream","title":"Radio","artist":"","duration":0,"index":2,"stream":true}]}
```

- Capability `playlist.read`; sent only to plug-ins that list it in `MacAmpPluginRequires` (a playlist can hold tens of
  thousands of entries).
- `tracks`: every entry in playlist order, with the fields of `track` (`index` counts from 1, so `track.index` points
  into it). Durations and titles fill in while MacAmp reads tags in the background, so the event comes again.
- Sent after `hello` / `track` / `state` / `volume`, in reply to `get`, and once changes settle: a burst of changes
  (adding a folder, tags being read) goes out as one event 0.5 s after its first change. It is always the whole list.

### `window_shown`, `window_hidden`, `window_click`

```json
{"event":"window_shown","window":"lyrics"}
{"event":"window_hidden","window":"lyrics"}
{"event":"window_click","window":"lyrics","line":1}
```

- `window_shown` / `window_hidden`: sent when the user opens/closes the window, hides/unhides (`⌘H`) or
  minimizes/restores MacAmp, or when a previously open window is restored on `window` declaration. Do window work only
  while shown.
- `window_click`: zero-based `line` index clicked by the user.

### `window_control`

```json
{"event":"window_control","window":"search","id":"go","values":{"q":"health","hd":true}}
```

- Sent when the user presses a button, presses Return in a text field or ticks a check (`window.controls`). `id` is that
  control's.
- `values` holds every text field's text and every check's state, by control id, so a plug-in never has to follow
  typing. Text fields report nothing while the user types.

---

## 6. Commands: plug-in to MacAmp

Every command may optionally include `"req"` (string ≤ 64 chars or integer) for `error` correlation.

### Transport & player commands

```json
{"cmd":"play"}
{"cmd":"play","index":4}
{"cmd":"pause"}
{"cmd":"stop"}
{"cmd":"next"}
{"cmd":"previous"}
{"cmd":"fadeout"}
{"cmd":"seek","seconds":90.0}
{"cmd":"stop_after_current","on":true}
{"cmd":"volume","value":40}
{"cmd":"options","shuffle":true}
{"cmd":"options","repeat":false}
{"cmd":"balance","value":0}
{"cmd":"enqueue","url":"file:///Music/Song.mp3"}
{"cmd":"enqueue","url":"https://example.test/live.mp3"}
{"cmd":"status","text":"Sleep timer: 30 min"}
{"cmd":"get"}
{"cmd":"setting","key":"timer","value":"Off"}
```

- `play`: without `index`, the Play button. With `index` (integer `>= 1`, the number from `track.index` or
  `playlist`, since 0.14), plays that playlist entry, as a double-click in the playlist does; no such entry returns
  `not_found`. MacAmp 0.13 ignores `index`, so a plug-in that needs it requires `player.options` (same version).
- `seek`: `seconds` finite number `>= 0`.
- `stop_after_current`: `on` strict boolean (same flag as `⌃V`).
- `volume`: `value` finite number `0`–`100`.
- `options` (capability `player.options`): `shuffle` and/or `repeat`, strict booleans; at least one. The main window
  buttons follow, and an `options` event comes back.
- `balance` (capability `player.options`): `value` finite number `-100`–`100`, rounded; a `balance` event comes back.
- `eq` (capability `player.eq`): `on` and/or `auto` (strict bools) and/or `preset` (a name from the `eq` event; a
  saved preset wins over a built-in one with the same name); at least one. The equalizer window follows as if clicked,
  and an `eq` event comes back when something changed. An unknown preset name answers `not_found`.
- `enqueue`: `url` string — only an existing, non-directory `file://` URL, an `http://` / `https://` URL, or
  (capability `audio.source`) `plugin://<the plug-in's CFBundleIdentifier>/<item>` with `duration` (seconds, more
  than 0) and optional `title` and `artist` strings (truncated to 200 characters; `title` defaults to the item).
- `status`: non-empty string shown temporarily in the main window marquee (truncated to 200 characters).
- `skin_text` (capability `window.skin`): `id` of a `text` control in the plug-in's `skin.json`, `text` string
  (truncated to 200 characters); `not_found` without such a control (section 4b).
- `get`: replies with current `track` (if any), `state`, `volume`, `options`, `balance` and `eq`, and `playlist` to plug-ins
  that require `playlist.read`.
- `setting`: updates one of the plug-in's own declared keys (`not_found` if undeclared, `invalid` if wrong type or out
  of range), saves it, refreshes an open Configure window, and returns a `settings` event.

### Notifications

```json
{"cmd":"notify","title":"Song","text":"Artist"}
```

- `notify` (capability `notify`): MacAmp shows a macOS notification under its own name and icon. `title` is a
  non-empty string, `text` an optional string; both are truncated to 200 characters.
- macOS asks the user once whether MacAmp may send notifications; if they decline, `notify` does nothing.
  Notifications appear only while MacAmp is not the active app. Each plug-in keeps one notification: a new one replaces
  it, and MacAmp removes it from Notification Center when the plug-in is disabled or stops, or when MacAmp quits
  (Stop and Pause leave it).
- Put `notify` in `MacAmpPluginRequires` if notifications are the plug-in's purpose: MacAmp 0.13 does not have it.

### Track gain

```json
{"event":"prepare","url":"/Music/Album/Song.flac"}
{"cmd":"gain","url":"/Music/Album/Song.flac","db":-7.25}
```

- `prepare` (capability `track.gain`): sent before a local file loads, only to plug-ins that list `track.gain` in
  `MacAmpPluginRequires`. `url` is the file's path: a CUE track's whole file, the original of a converted file, a
  Subsonic track's cached copy. Streams get no `prepare`.
- Answer every `prepare` with `gain` for the same `url`, `db` a number from -60 to 60; send `0` when you have nothing
  to say. MacAmp waits up to 0.3 s for all such plug-ins, so the track starts at its level, crossfades included. An
  answer that comes later still applies, as a step in volume, and the plug-in log notes the delay.
- When a track starts, MacAmp also sends `prepare` for the local file expected next (playlist order, or the shuffle
  order while it is known) and does not wait: a plug-in that needs seconds to get ready has the whole current track.
  Answer it like any `prepare`. When that file loads MacAmp asks again and waits as usual.
- A plug-in enabled while a local file plays gets `prepare` for that file right after `hello`; its answer applies to
  the playing track at once.
- `gain` may also come unasked for any of the last 8 files MacAmp asked about (for example after the user changes a
  setting, or once a slow answer is ready): the level of the playing track follows at once. Since the next file is asked
  about early, re-answer all recent files, not only the last one. `gain` for a file with no recent `prepare` returns
  `not_found`.
- MacAmp adds up the answers of all plug-ins: below 0 dB a track gets quieter, above it louder, up to +20 dB (a larger
  sum plays at +20). MacAmp does not know the file's peaks: a plug-in that raises a track keeps it from clipping (for
  example, no higher than its peak allows). The user's volume slider never moves. A plug-in that is disabled,
  uninstalled or stops for good no longer counts, and the playing track goes back to what the others said.

### Window commands

Skinned windows use MacAmp's `GEN.BMP` frame, magnetic docking, shared scale, Always On Top, Escape / `⌃F4` close, and
Dock minimize/restore. Position and visibility are persisted by `<plugin id>.<window id>`; newly declared windows start
closed. Each declared window automatically gets a checkable toggle item in the main **Window** menu and the Winamp
context menu (beside Album Art, ordered by plug-in title).

```json
{"cmd":"window","id":"lyrics","title":"Lyrics","height":290}
{"cmd":"window_lines","window":"lyrics","lines":["One more time","We're gonna celebrate"]}
{"cmd":"window_select","window":"lyrics","line":1}
{"cmd":"window_select","window":"lyrics","line":null}
{"cmd":"window_style","window":"lyrics","font":null,"size":10,"align":"left"}
{"cmd":"window_show","window":"lyrics"}
{"cmd":"window_hide","window":"lyrics"}
```

- `window`: declares or updates a window.
  - `id`: non-empty string, ≤ 64 characters, ASCII letters/digits/`_`/`-` only (`^[A-Za-z0-9_-]+$`; no dots).
  - `title`: non-empty string (truncated to 80 characters).
  - `height`: finite positive number, clamped to `116`–`1000` logical px and snapped to Winamp's 29 px vertical grid.
  - `content`: optional; omitted or `"lines"` is supported; `"controls"` / `"surface"` return `unsupported` (controls go
    around a lines window: `window_controls`); anything else returns `invalid`.
  - Sending `window` again with an existing `id` updates its title and height.
- `window_lines`: replaces the scrollable line list rendered in `PLEDIT.TXT` skin colors (`lines`: array of strings,
  at most **2,000** items — exceeding returns `limit`; each line truncated to **500** characters).
- `window_select`: highlights zero-based integer `line` (or clears selection with `null`) and scrolls it to center.
- `window_style`: updates `font` (name string or `null` = skin playlist font; unknown names fall back to skin font),
  `size` (integer `7`–`24`), and/or `align` (`"left"`, `"center"`, `"right"`).
- `window_show` / `window_hide`: opens or closes a declared window (`not_found` if unknown).

### Window controls (`window.controls`, since 0.18)

A lines window can have a bar of controls above its list, below it, or both, laid out like the Media Library's
"Search:" row and its buttons. Winamp 2.9 gave its plug-ins the same: `wa_dlg.h` skinned the buttons, edit boxes,
check boxes and static text of a plug-in's own dialog with the skin's `GENEX.BMP`. MacAmp draws them the same way, in
the skin's `GENEX.BMP` colours and button art.

```json
{"cmd":"window_controls","window":"search","controls":[
  {"id":"label","type":"label","text":"Search:"},
  {"id":"q","type":"edit","text":""},
  {"id":"go","type":"button","text":"Search","width":50},
  {"id":"hd","type":"check","text":"HD only","value":false,"bar":"bottom"}]}
{"cmd":"window_set","window":"search","id":"go","enabled":false}
{"cmd":"window_set","window":"search","id":"q","text":""}
```

- `window_controls`: replaces all of a window's controls (at most **16**; more returns `limit`). `[]` removes the bars.
  Each control:
  - `id`: unique in the window, ≤ 32 characters, `^[A-Za-z0-9_-]+$`.
  - `type`: `button`, `edit` (a one-line text field), `check` or `label`.
  - `text`: a button's, check's or label's caption, or an edit's content (truncated to 200 characters).
  - `value`: a check's state (default `false`); on any other type it returns `invalid`.
  - `enabled`: default `true`.
  - `width`: optional, integer `8`–`1000` skin pixels. Without one, an edit takes the room left in its bar and the
    others fit their text.
  - `bar`: `"top"` (default) or `"bottom"`.
  - Controls sit left to right in the order sent. Each bar is 21 px tall and comes out of the list's height.
- `window_set`: changes one control's `text`, `value` (checks only) and/or `enabled`. With none of them, or `value` on
  another type, it returns `invalid`; an unknown `id` returns `not_found`.
- Send `window_controls` once when you declare the window, then change single controls with `window_set`: sending
  `window_controls` again replaces what the user typed.
- Answers arrive as `window_control` events (section 5).

---

## 7. Limits

| Limit | Value | On overflow |
|---|---|---|
| Command rate | `20` lines / `1 s` per process | Excess lines dropped silently |
| `error` reply rate | `10` events / `1 s` per process | Excess `error` events suppressed (still logged) |
| Max input line size | `1,048,576` bytes (1 MiB) | `error` with code `limit` |
| Shutdown timeout after `quit` | `1 s` | Process terminated (`SIGTERM`) |
| `req` string length | `64` chars | `req` omitted; command still runs |
| `status` text length | `200` chars | Truncated |
| Windows per plug-in | `4` | `error` with code `limit` |
| Window `id` length | `64` chars (`^[A-Za-z0-9_-]+$`) | `error` with code `invalid` |
| Window `title` length | `80` chars | Truncated |
| Window `height` | `116`–`1000` logical px | Clamped & snapped to 29 px grid |
| `window_lines` count | `2,000` lines | `error` with code `limit` |
| `window_lines` item length | `500` chars | Truncated |
| `window_style` font `size` | `7`–`24` | `error` with code `invalid` |
| Controls per window (`window_controls`) | `16` | `error` with code `limit` |
| Control `id` length | `32` chars (`^[A-Za-z0-9_-]+$`) | `error` with code `invalid` |
| Control `text` length | `200` chars | Truncated |
| Plug-in log file size | `524,288` bytes (512 KiB) | Rotated to `<id>.log.1` |

---

## 8. Settings and Configure

`MacAmpPluginSettings` is an optional array of dicts in `Info.plist`. MacAmp draws them with Win32-style controls in
Configure and persists values automatically. Keys must be non-empty and unique.

| `type` | Value type | Required keys | Validation |
|---|---|---|---|
| `checkbox` | boolean | `key`, `title`, `type`, `default` | `default` is a strict boolean |
| `text` | string | `key`, `title`, `type`, `default` | `default` is a string |
| `choice` | string | `key`, `title`, `type`, `default`, `choices` | `choices` is a non-empty `[string]` containing `default` |
| `number` | integer | `key`, `title`, `type`, `min`, `max`, `default` | strict integers with `min <= default <= max` |
| `qr` | string | `key`, `title`, `type`, `default` | `default` is a string (usually empty); needs `settings.qr` |

Configure shows each setting as a label (`title`) and a control in one row, without a help text field: keep titles
short (about 30 characters) and explain details in your README. A `text` value may be saved empty; treat an empty value
as "use the default" when that makes sense.

A `qr` setting is for the user to read, not to edit: the plug-in fills it with `setting` (for example a link to open on
a phone), and Configure shows the value as text that can be selected and copied, with a QR code below when the value
is a link (contains `://`; other text, such as a message that the port is busy, shows alone). The value shows only
while the plug-in is enabled; send it at start and whenever it changes. Put `settings.qr` in `MacAmpPluginRequires`: MacAmp 0.13 does not know the type and refuses the
whole bundle.

```xml
<key>MacAmpPluginSettings</key>
<array>
  <dict>
    <key>key</key><string>enabled</string>
    <key>title</key><string>Enable notifications</string>
    <key>type</key><string>checkbox</string>
    <key>default</key><false/>
  </dict>
  <dict>
    <key>key</key><string>prefix</string>
    <key>title</key><string>Prefix</string>
    <key>type</key><string>text</string>
    <key>default</key><string>Now playing:</string>
  </dict>
  <dict>
    <key>key</key><string>action</string>
    <key>title</key><string>Action</string>
    <key>type</key><string>choice</string>
    <key>default</key><string>Stop</string>
    <key>choices</key>
    <array><string>Stop</string><string>Pause</string></array>
  </dict>
  <dict>
    <key>key</key><string>size</string>
    <key>title</key><string>Size</string>
    <key>type</key><string>number</string>
    <key>min</key><integer>7</integer>
    <key>max</key><integer>24</integer>
    <key>default</key><integer>10</integer>
  </dict>
</array>
```

---

## 9. Converter plug-ins (`converter`)

A `converter` plug-in adds audio or video formats that macOS AVFoundation cannot open natively. MacAmp runs the tool
per file and caches the converted output under `Caches/MacAmp/Converted/`.

### Manifest keys

| Key | Type | Required | Description |
|---|---|---|---|
| `MacAmpPluginKind` | string | Yes | `"converter"` |
| `MacAmpPluginTitle` | string | No | Line shown in **Preferences ▸ Plug-ins ▸ Input** |
| `MacAmpPluginRenderer` | string | No | Executable filename in `Contents/MacOS/` (no `/`). When omitted, both `Contents/MacOS/ffmpeg` and `Contents/MacOS/ffprobe` must exist and be executable |
| `MacAmpPluginAudioExtensions` | array of strings | No | Lowercase audio extensions without dot (e.g. `mod`, `xm`, `wma`) |
| `MacAmpPluginVideoExtensions` | array of strings | No | Lowercase video extensions without dot (e.g. `mkv`, `avi`) |
| `MacAmpPluginEncoders` | array of strings | No | Output extensions (e.g. `ogg`, `mp3`) supported by bundled `ffmpeg` for CD Ripping and Disk Writer |
| `MacAmpPluginTrackExtensions` | array of strings | No | Multi-song container extensions (e.g. `nsf`, `gbs`) whose `--info` reports `tracks=N` |

If `Contents/Resources/SOURCE.txt` is present, its first line is appended to the plug-in's About text.

### Mode A: Custom renderer (`MacAmpPluginRenderer`)

MacAmp invokes the renderer in two modes (with `stdin` attached to `/dev/null`):

1. **Metadata probe (`--info`, always first argument):**
   ```text
   <tool> --info [--track N] <input>
   ```
   - `--track N` (1-based) is passed only for a song inside a `MacAmpPluginTrackExtensions` container (`file#track=N`).
   - Print UTF-8 `key=value` lines to `stdout` and exit `0`:
     ```text
     duration=142.500
     title=Song Title
     artist=Composer Name
     tracks=4
     ```
   - `duration` (decimal seconds) is required for MacAmp to accept the info response; `title`, `artist`, and `tracks`
     (integer, defaults to `1`) are optional.
   - Return non-zero if the file cannot be inspected; MacAmp falls back to the filename and `0:00` until playback.

2. **Audio render to WAV:**
   ```text
   <tool> [--track N] <input> <output.wav>
   ```
   - Write a standard little-endian PCM WAV (e.g. 44.1 kHz, 16-bit, stereo) to `<output.wav>`. MacAmp passes a
     `.partial.wav` path and moves it into cache only after exit `0`.
   - Optionally print `progress=<0.0...1.0>` lines to `stdout` (flushed) while rendering; MacAmp displays conversion
     progress in the marquee.
   - On error, print a concise single-line reason to `stderr` and exit non-zero (MacAmp shows `stderr` to the user and
     deletes the partial file).
   - MacAmp sends `SIGTERM` if the user presses Stop or switches tracks; exit promptly without leaving temp files.

### Mode B: Bundled `ffmpeg` + `ffprobe`

When `MacAmpPluginRenderer` is omitted, `Contents/MacOS/ffmpeg` and `Contents/MacOS/ffprobe` are required (shared
libraries may sit in `Contents/Frameworks/` with `@executable_path/../Frameworks` install names):

- **Probe:** `ffprobe -v error -print_format json -show_streams -show_format <input>` — returns JSON with `streams`
  (`index`, `codec_type`, `codec_name`, `height`, `disposition.attached_pic`) and `format` (`duration`, `tags`).
- **Audio conversion:** `ffmpeg -nostdin -y -v error -i <input> -map 0:a:0 -vn -sn -c:a flac -map_metadata 0 -progress pipe:1 -nostats <output.partial.flac>`
- **Video conversion:** `ffmpeg -nostdin -y -v error -i <input> ... -progress pipe:1 -nostats <output.partial.mp4>` —
  copies `h264`/`hevc`/`vp9`/`av1` video (otherwise encodes with `h264_videotoolbox`), copies
  `aac`/`mp3`/`ac3`/`eac3`/`alac` audio (otherwise encodes `aac` 192k), converts text subtitles to `mov_text`, and
  reads `out_time_us=<microseconds>` from stdout for progress.
- **Encoders (`MacAmpPluginEncoders`):** when `"ogg"` or `"mp3"` is declared, CD Ripping and Disk Writer call `ffmpeg`
  with `-c:a libvorbis` or `-c:a libmp3lame` and `-b:a <kbps>k`, and tag output files using `-map 0 -c copy -metadata key=value`.

---

## 10. Debugging and testing without MacAmp

### Plug-in log file & Show Log

MacAmp writes lifecycle events (start, clean exit, crash/restart), `error` refusals, and everything your plug-in writes
to `stderr` into:

```text
~/Library/Logs/MacAmp/Plug-ins/<sanitized-bundle-id>.log
```

(`/` and `:` in `<id>` are replaced with `_`). When a write would exceed 512 KiB, the file rotates once to `<id>.log.1`.
In **Preferences ▸ Plug-ins ▸ General Purpose ▸ Configure**, click **Show Log** beside the Status line to open the
log in Console (disabled until a log file exists).

### Standalone validator (`tools/plugin-check`)

Use [tools/plugin-check](tools/plugin-check) (Python 3 standard library only) to validate any `.macampplugin` without
launching MacAmp:

```sh
# Standard package + session + behavior + idle CPU check (general plug-ins)
plugins/tools/plugin-check "My Plugin.macampplugin"

# Run with a custom verification script and offline mode
plugins/tools/plugin-check "My Plugin.macampplugin" --script self-check.jsonl

# Point side effects at a scratch path and test the online path (default is offline: true)
plugins/tools/plugin-check "My Plugin.macampplugin" --env MY_PLUGIN_OUTPUT=/tmp/out.txt --online

# Validate a converter plug-in (optionally probing a sample file with --info)
plugins/tools/plugin-check "My Converter.macampplugin" --file sample.mod
```

`plugin-check` validates:
1. Bundle layout, `Info.plist` types/rules against [contract.json](contract.json), `codesign --verify`, universal
   architectures (`lipo -archs`, WARN if single-arch), and `MacAmpPluginRequires`.
2. Standard session: sends `hello` (with `supports` and a temporary `cache`), `track`, `state`, `volume`, `settings`,
   `window_shown`/`window_hidden` (if any window is declared), an `error` event, an unknown future event, and `quit`;
   every stdout line is checked against `contract.json` (command name, field types, ranges, limits, `req`).
3. Behavior: exits ≤ 1 s after `quit` and after EOF on stdin, emits only JSON Lines on stdout, stays within 20
   lines/sec, and uses near-zero CPU during a 3-second idle window.
4. Network note: if `MacAmpPluginNetwork` is `true`, prints a `WARN` noting that network isolation cannot be enforced
   without a sandbox and must be verified manually with `offline: true`.

Exit code is `0` when there are no `FAIL` items and non-zero on any `FAIL`.

The checked tool is a real process with **real side effects**: it inherits your environment (including `HOME`) and
the standard session uses the default settings. If the plug-in writes files outside `hello.cache`, let an environment
variable override the path and pass it with `--env KEY=VALUE`. `--online` sends `offline: false` (the default is
`offline: true`, so the check makes no network requests). `template/build.sh` runs every `check*.jsonl` next to it as
a `--script`.

### Custom `--script` format (JSON Lines)

A `--script` file contains one JSON object per line. Each line is one of:

- **Event to send to the plug-in:** any object with `"event"` (e.g. `{"event":"track", ...}`). String values may use
  placeholders `${CACHE}` (temp cache dir), `${FIXTURES}` (directory passed via `--fixtures` or script directory), and
  `${WORK}` (temp scratch dir).
- **Wait for a matching command:** `{"expect": { ... }, "timeout": 3.0}` — reads commands from the plug-in until one
  matches every key/value in `expect` (exact equality; use `"$any": true` to require key presence or `"$ne": value` to
  skip intermediate messages such as `"Loading lyrics..."`). Optional `"forbid": true` fails if a matching command
  arrives within `timeout`.
- **Pause before next step:** `{"sleep": 1.2}` — sleeps `N` seconds while continuing to read and validate stdout.
- **Create a temporary fixture file:** `{"write_file": "${WORK}/song.lrc", "content": "[00:01.00]Line\n"}` — creates a
  file before sending subsequent events.
- **Check a file the plug-in writes:** `{"expect_file": "${WORK}/now-playing.txt", "content": "Artist - Song\n",
  "timeout": 3.0}` — waits until the file exists with exactly this `content` (or, with `"contains": "…"`, includes the
  text). Point the plug-in at a scratch path with `--env` (for example `--env MY_PLUGIN_OUTPUT=/tmp/my-plugin-check.txt`)
  and check that same path.

---

## 11. Examples

- **Starter template:** [template/](template/) — minimal Swift plug-in (`my_plugin.swift`, `build.sh`,
  `AGENTS.md`). Copy it anywhere and run `./build.sh`.
- **Sleep Timer:** [gen_sleep/](gen_sleep/) — settings (`choice`), single wall-clock deadline timer,
  `fadeout`/`stop`/`pause`, `stop_after_current`, zero idle CPU. Build with `plugins/gen_sleep/build.sh`.
- **Notifications:** [gen_notify/](gen_notify/) — `notify` on each new track or radio song, once per change, after a
  1-second settle (skipping through tracks notifies only the last), `MacAmpPluginRequires`, no settings.
  Build with `plugins/gen_notify/build.sh`.
- **ReplayGain:** [gen_replaygain/](gen_replaygain/) — `track.gain`: answers `prepare` from the file's ReplayGain tags
  (ID3 `TXXX`, Vorbis comments, iTunes freeform atoms) or, for a file without them, from an EBU R128 loudness
  measurement kept in `hello.cache` (files are never written). A measurement takes about a second, more than MacAmp
  waits: the plug-in answers at once from its cache or with a quick estimate, measures in the background (the asked
  file first, then the next files of the playlist, or of its folder when it isn't in the playlist) and sends a corrected
  `gain` only when the result differs by 0.5 dB or more. With `playlist.read` it knows the albums of files without tags
  (one folder, one album name): in Album mode their blocks are gated together, as rsgain does, and the album level
  replaces the track level once the whole album is measured. Quiet tracks are raised no further than their peak allows
  (the peak tag, or the measured sample peak; a quick estimate never raises). Two `choice` settings (Mode: Track /
  Album; Files without tags), re-answers recent files when they change.
  Build with `plugins/gen_replaygain/build.sh`.
- **Remote:** [gen_remote/](gen_remote/) — a web page on the local network that shows what plays and controls
  MacAmp (`player.options`, `player.eq`, `play` with `index`, `playlist.read`, `number` / `choice` / `text` / `qr`
  settings). A Network.framework HTTP server: `GET /` serves `remote.html` from `Contents/Resources`, `GET /events`
  streams MacAmp's events as Server-Sent Events (a snapshot on connect, then each change, no timers), `POST /command`
  checks a command against a list and its ranges and passes it on. Only private and link-local addresses, only with
  the access code (a `choice`: the same code, a new one on each start saved with `setting`, or none), View only mode, header/body/connection limits, a strict CSP
  from hashes of the inline script and style. No window: the link goes to a `qr` setting, so Configure shows it
  as selectable text with a QR code.
  Build with `plugins/gen_remote/build.sh`.
- **Enhancer:** [dsp_enhancer/](dsp_enhancer/) — a DSP/Effect plug-in (`dsp`, `audio.process`) with its own skinned
  window (`window.skin`): Fidelity (an exciter), Ambience (a small room), 3D Surround (mid / side), Dynamic Boost (a
  compressor), Hyperbass (a low shelf), Speakers / Headphones (crossfeed) and Power, a soft limiter last. Maps
  MacAmp's ring, processes `processed ..< written` while playing, sleeps otherwise. Build with
  `plugins/dsp_enhancer/build.sh`.
- **Lyrics:** [gen_lyrics/](gen_lyrics/) — skinned `Lyrics` window, `choice` + `number` style settings,
  `track.file` (tags + sidecar `.lrc`), LRCLIB network lookup honoring `offline`, `hello.cache`, LRC parser with
  `[offset:]`, single-deadline line timer, click-to-seek. Build with `plugins/gen_lyrics/build.sh`.

---

## 12. Restrictions

- Plug-in windows render ready-made scrollable line lists styled with the skin's playlist colors, with buttons, text
  fields, checks and labels around them (`window.controls`), or the plug-in's own skin (`window.skin`) with sliders,
  toggles and choices bound to its settings and text it sets. Drawing at run time and other controls are not stable yet
  (see reserved `planned` names above). Sound goes only to `dsp` plug-ins and comes only from a plug-in's own
  `plugin://` entries, only through rings.
- Never assume periodic position ticks; track elapsed time locally only while playing and visible.
- Never load libraries into MacAmp or write outside your `hello.cache` / explicitly configured user paths.
- Never send undeclared user data over the network; always honor `offline: true`.
- Never store secrets in `Info.plist`, settings, `stdout`, or `stderr`.
- Never write logs, prompts, or multi-line JSON to `stdout`.
