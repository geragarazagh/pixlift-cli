---
name: pixlift-cli
description: "Sets up and drives Pixlift's CLI edition (screenshots, screen recording, text and colour from the screen on hot keys, no window) via pixlift-cli: hot keys, where captures are saved and copied, Open at Login, start, stop, silent update, plus OCR on files, headless screenshots and pixel colours. Use when installing, configuring or checking pixlift-cli, or when a Pixlift with no window must be set from a terminal."
license: MIT
compatibility: "Apple silicon Mac with Pixlift's CLI edition installed (brew install geragarazagh/tap/pixlift-cli)."
---

# Pixlift (CLI edition)

Pixlift takes screenshots (area, window, whole screen), records the screen with system sound and microphone, copies text (OCR) and colour from the screen, one hot key each. The CLI edition has no window: every setting is a `pixlift-cli` command, and updates install themselves silently. The system shows it as «Pixlift» with its icon (Login Items, Activity Monitor). The windowed Pixlift (`brew install geragarazagh/tap/pixlift`) is the same app with a settings window; only one of the two is installed at a time.

## Locate the CLI

```sh
pixlift-cli --help
```

If it is missing, install with `brew install geragarazagh/tap/pixlift-cli`. If the windowed Pixlift is installed, `pixlift-cli` may be its smaller command line (no `keys`, `save`, `login`, `start`…): check `--help`.

## Set it up once

```sh
pixlift-cli start                                   # runs in the background, nothing on screen
pixlift-cli login on                                # Open at Login; «Pixlift» in System Settings > General > Login Items
pixlift-cli save screenshots ~/Pictures/Screenshots # or desktop, or none
pixlift-cli clipboard screenshots on                # copy each capture too
pixlift-cli keys                                    # the hot keys
```

The first capture asks for Screen Recording (macOS's own question), the first recording for the microphone. Pixlift shows no alerts: a fault (a refused permission, a failed save, a recording cut short, a microphone that gives no sound) is macOS's alert sound, and stands a week in `pixlift-cli status` (`faults` in JSON). With the microphone refused a recording carries the Mac's sound only. `pixlift-cli status --json` shows `pixliftScreenAccess` and `pixliftMicrophoneAccess`, what macOS allows Pixlift itself (null when it does not run); `terminalScreenAccess` and `microphoneAccess` are the terminal's own.

## Commands

- `pixlift-cli status [--json]`: version, whether it runs, whether a recording runs or is being saved, where screenshots and recordings go, the faults of the last week.
- `pixlift-cli keys [--json]`: each action's hot key: `area`, `window`, `screen`, `record`, `record-portion`, `text`, `colour`, `cancel-recording` (defaults ⌥⌘7, ⌥⌘8, ⌥⌘9, ⌥⌘0, ⌥⌘4, ⌥⌘6, ⌥⌘5, ⌘Esc; the last works only while recording); a key held by Pixlift's sibling apps OCR or #HEX is marked «Used by …», one of macOS's own «Conflicts with macOS». The two recording keys with ⇧ added record without the microphone. A cancelled recording is in the Trash.
- `pixlift-cli key ACTION SHORTCUT`: sets one, as `⌥⌘7` or `opt+cmd+7` (`ctrl`, `opt`/`alt`, `shift`, `cmd`; F1-F20, `space`, arrows by name). Refused: no ⌘/⌥/⌃ (except F-keys), ⌘ alone with a key other than Esc, a key another action has, macOS's own keys. The running app takes it at once.
- `pixlift-cli save screenshots|recordings desktop|none|FOLDER`: where captures are saved; FOLDER must exist and be writable. `none` needs the clipboard on; a recording kept only on the clipboard goes to the Trash an hour after it has left it.
- `pixlift-cli clipboard screenshots|recordings on|off`: whether captures are copied. `off` is refused while saving is `none`.
- `pixlift-cli login [on|off]`: Open at Login (refused while a recording runs). Run `login on` again after `brew upgrade --greedy`, which moves the app. If macOS asks for approval, the user turns Pixlift on in System Settings > General > Login Items & Extensions.
- `pixlift-cli start` / `stop`: start in the background / quit (a running recording is finished and saved first).
- `pixlift-cli update`: check for an update now (Pixlift must be running, else exit 1); a found one installs and Pixlift restarts by itself. While Pixlift is at work (a recording running or being saved, a crosshair, a text being read), it says the update is downloaded and returns at once; the install waits for that to end. It also checks daily on its own.
- `pixlift-cli ocr FILE...`: text (or a QR payload) from image files. Needs no permission. Several files: each result starts with `==> FILE <==`; an unreadable file goes to stderr and the exit code is 1. One line per line of text; on macOS 26 and later a table comes out one row per line with its cells separated by tabs (an empty cell inside a row keeps its tab; trailing empty cells and wholly empty columns are dropped), and a label and its value side by side (a receipt's item and price) are one line joined by a tab.
- `pixlift-cli screenshot [-o FILE] [--display N]`: a full-screen PNG; prints its path. Without `-o` it is saved where screenshots go, on the Desktop when they are set to `none`. Needs Screen Recording for the terminal.
- `pixlift-cli color X Y`: the sRGB `#RRGGBB` at a screen point, counted from the top left of the main display; on a Retina screen a coordinate read off a screenshot is in pixels, so halve it. Needs Screen Recording for the terminal.
- `pixlift-cli --version`, `--help`. Unknown flags exit 1.

## Customizing & rebuilding from source

Clone `https://github.com/geragarazagh/pixlift-cli`, read `AGENTS.md`, edit Swift files, run `./build` (Xcode Command Line Tools are enough for an ad-hoc build; an ad-hoc build loses the Screen Recording grant, sign with a Developer ID to keep it).
