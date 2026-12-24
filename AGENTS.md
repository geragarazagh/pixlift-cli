# AGENTS.md — Pixlift (CLI edition)

Pixlift with no window: screenshots, screen recording, OCR and colour from the screen on hot keys, plain Swift (AppKit, ScreenCaptureKit, Vision, AVFoundation); every setting is a `pixlift-cli` command and Sparkle updates install silently. The windowed Pixlift is a separate repo (geragarazagh/pixlift); this one is a copy of its source (0.5 + `bdb3dad`) with the window cut out: `window.swift` gone, its hot-key half kept as `keys.swift`, `destinations.swift` without its view. A fix in the function code (app, capture, record, ocr, destinations, control) goes into both repos. No Xcode project; `./build` compiles directly with `swiftc`.

## Architecture

- `main.swift` — entry point, `answersForItself()` guard, calls `runPixliftCLI`.
- `cli.swift` — `pixlift-cli`: the windowed edition's `ocr`, `screenshot`, `color`, `status`, `--file` (same output), plus what the window set: `keys`, `key`, `save`, `clipboard`, `login`, `start`, `stop`, `update`; Open at Login as a launchd job running the app with `KeepAlive {Crashed}` (restarted after a crash, not after a clean quit) and `joinLoginJob()`, which keeps the running copy the job's own (any other launch kickstarts the job and exits; `login on`/`off` quit the running copy cleanly first, since unregistering kills the job's copy by signal).
- `keys.swift` — Carbon hot keys per action (`<action>.key` / `.mods` in defaults), shortcut parsing and checks (needs ⌘/⌥/⌃, duplicates, macOS's own keys, OCR/#HEX siblings); reloads on the `com.geragaraza.pixlift.cli.keys` distributed notification; `report()` gives a fault macOS's alert sound and keeps it a week for `status`.
- `order.swift` — `RecordingOrder`: which recording ⌘Esc cancels when STT records too (the one started last); start time and cancel key on the `com.geragaraza.recording.changed` distributed notification. The same file is STT's `mac/order.swift`, in both repos of each: change all four.
- `app.swift` — `App` delegate, hot-key actions, permissions (macOS's own prompt once, then `report()`), recording state machine. No alert anywhere.
- `capture.swift` — `/usr/sbin/screencapture` wrapper, names `yyyy-MM-dd HH-mm-ss`, clipboard provider.
- `destinations.swift` — per-kind (`shot`, `video`) save/clipboard settings, the both-off refusal, one-time `com.apple.screencapture` migration.
- `record.swift` — ScreenCaptureKit H.264 recorder (at most 4096 x 2304, as macOS's own) + system audio & mic mixed into one AAC track; written as a QuickTime movie with a fragment every 10 s and remuxed (passthrough) to MP4 when finished (`MovieFile`), so a crash loses at most the last 10 s (some 15 of a screen that stands still): the next launch delivers the leftover movie (`App.recoverRecordings`).
- `ocr.swift` — Vision text recognition + QR fallback. On macOS 26+ the document reader (`RecognizeDocumentsRequest`) gives only geometry: a table comes out one row per line, cells joined by tabs; one-line label/value pairs side by side are one line joined by a tab; the characters and every other line stay the line reader's (section «tables and columns»).
- `control.swift` — local Unix socket `~/Library/Application Support/Pixlift/control.sock` (`state`, `access`, `toggle`, `start`, `stop`; `access` is what macOS allows Pixlift itself; `start` and `toggle` only from a program signed by the same team as the app, so no process borrows its Screen Recording and Microphone grants) and the `com.geragaraza.pixlift.recordingStateChanged` broadcast.
- `updates.swift` — Sparkle 2.10.1 with a user driver that shows nothing; installs at once through `updater(_:willInstallUpdateOnQuit:immediateInstallationBlock:)`; `pixlift-cli update` asks the running app over a distributed notification (with an id; requests without one are ignored, replies carry it) and prints its replies. Every install, daily or asked, waits for Pixlift to be idle: a recording to end and be saved, a crosshair, a text being read (an install quits the app); the asked one replies «waiting» and the command returns.

## Build & Test

- `./build` — ad-hoc signed `Pixlift.app` (`-target arm64-apple-macos13.0`, LSUIElement). Command Line Tools alone are enough (`iconutil` fallback); full Xcode for `Assets.car` (required when `SIGN_ID` is set). `VERSION=… FEED=… ./build` only for a local update test.
- `./test docs/icon.png` — off-screen, after `./build` (which fetches Sparkle): what guards pictures and recordings (names, sweep, leftovers, fallback) and the faults that happened (socket, formats, gate, audio mix).
- `$TMPDIR/pixlift-tests recorder` — records the screen for eight seconds and compares the length of picture and sound; not in `./test`: only in a test machine, with Screen Recording allowed.
- Release: `~/.local/share/signing/release .` (Developer ID, notarised DMG, `appcast.xml` for `releases/latest/download/appcast.xml` of this repo).
- A recording is written in `~/Library/Application Support/Pixlift/Recordings` (macOS empties the temporary folder when it starts); one that no folder takes ends in `~/Movies`.

## Invariants

- **No window, ever**: no NSWindow, NSPanel or NSAlert of the app's own; what the function shows stays (macOS's crosshair and window picker from `screencapture`, the colour loupe, macOS's recording indicator). With no command it just runs in the background; unknown `--flags` exit 1.
- **Same bundle id as the windowed Pixlift** (`com.geragaraza.pixlift`): settings, keys and the Screen Recording grant carry over; the two are alternatives (cask `conflicts_with`), never installed together.
- **Settings never written for Sparkle**: automatic updates come from Info.plist only, so the windowed edition, sharing the defaults domain, stays asking.
- **Security**: CLI modes check `answersForItself()` so another app cannot borrow Pixlift's Screen Recording or folder permissions via `open -n -a Pixlift --args …`.
- **Signing**: an ad-hoc build drops the Screen Recording grant (its requirement becomes a cdhash); builds for real use need `SIGN_ID` (team 4PWXU4KC48).
- **Not in /Applications**: installed where Spotlight does not index apps (Homebrew's Caskroom, `~/.local`), shown in Login Items by its name and icon.
