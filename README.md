<picture><source media="(prefers-color-scheme: dark)" srcset="docs/icon-github-dark.png"><img src="docs/icon-github.png" width="128" alt="Pixlift icon"></picture>

# Pixlift CLI

Screen capture for Mac without a window, set from the command line by a person or an agent: screenshots and recordings, saved or copied; text and color, copied.

Apple silicon.

## Install

```sh
brew install geragarazagh/tap/pixlift-cli
pixlift-cli start
pixlift-cli login on
```

Or download [`Pixlift.dmg`](https://github.com/geragarazagh/pixlift-cli/releases/latest/download/Pixlift.dmg); the command is then `/Applications/Pixlift.app/Contents/MacOS/Pixlift`.

## Commands

```text
Usage: pixlift-cli ocr FILE...                          extracts text (or QR code) from image files
       pixlift-cli screenshot [-o FILE] [--display N]   saves a full-screen PNG and prints its path
       pixlift-cli color X Y                            prints sRGB #RRGGBB at screen point (X, Y): points, not pixels
       pixlift-cli status [--json]                      prints version, running state, destinations and a week's faults
       pixlift-cli keys [--json]                        prints each action's hot key; a recording key with ⇧: no microphone
       pixlift-cli key ACTION SHORTCUT                  sets one: area, window, screen, record, record-portion, text, colour,
                                                              cancel-recording (on only while recording); ⌥⌘7 or opt+cmd+7
       pixlift-cli save screenshots|recordings desktop|none|FOLDER   where captures are saved
       pixlift-cli clipboard screenshots|recordings on|off           whether captures are copied
       pixlift-cli login [on|off]                       Open at Login
       pixlift-cli start | stop                         starts Pixlift in the background / quits it
       pixlift-cli update                               checks for an update now and installs it silently
       pixlift-cli --version | --help
```

The same app with its window: [Pixlift](https://github.com/geragarazagh/pixlift).
