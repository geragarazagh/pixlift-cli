// Pixlift, the CLI edition: screenshots, screen recording, text and colour from the screen, one key each.
// The same function as the windowed Pixlift (github.com/geragarazagh/pixlift), with no window at all: everything the
// window set is a command of pixlift-cli (cli.swift; keys: keys.swift), and updates install themselves silently
// (updates.swift). Each capture is saved, copied, or both, as set for screenshots and for recordings. Apple parts only:
// screencapture and ScreenCaptureKit, AVFoundation, Vision, NSColorSampler, Carbon hot keys; Sparkle for updates. No
// logs; the only network call is Sparkle's daily update check.
//
// Test without touching the real clipboard (quit the app first, a hot key has one owner; from a terminal only):
//   Pixlift.app/Contents/MacOS/Pixlift --pasteboard test
// OCR on files, prints instead of copying (from a terminal only):
//   Pixlift.app/Contents/MacOS/Pixlift --file a.png b.png

import AppKit

// `-key value` on the command line would stand above the stored settings: `open -n -a Pixlift --args -shot.folder …` ran a
// second Pixlift, with this one's permissions, that saved every capture where another program chose.
UserDefaults.standard.removeVolatileDomain(forName: UserDefaults.argumentDomain)
UserDefaults.standard.setVolatileDomain([:], forName: UserDefaults.argumentDomain)

// True when macOS counts this process as its own responsible program, so its permissions are the app's own: launched as
// an app (`open -n -a Pixlift --args …`), as a launchd job, or with responsibility disclaimed. Run from Terminal, the
// responsible program is Terminal and its permissions apply. The lookup is libsystem's
// responsibility_get_pid_responsible_for_pid (in no header, present since macOS 10.14); without it, a parent of launchd
// counts as the same. STT's cli.swift, security pass 2026-11-10.
func answersForItself() -> Bool {
    typealias Lookup = @convention(c) (pid_t) -> pid_t
    let me = getpid()
    if let f = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid") {   // RTLD_DEFAULT
        let r = unsafeBitCast(f, to: Lookup.self)(me)
        if r > 0 { return r == me }
    }
    return getppid() == 1
}

let args = CommandLine.arguments
// CLI modes (cli.swift) run and exit; the GUI app continues below.
_ = MainActor.assumeIsolated { runPixliftCLI(args) }
// The command-line modes act only for a caller that answers for itself (security pass 2026-11-14): started by another
// program as an app, --file (cli.swift) would read pictures with Pixlift's own folder permissions (the Desktop's or a
// picked folder's, which saving screenshots there needs) and hand their text to that program, and --pasteboard would
// send every capture to a pasteboard of its choosing.
let commandLine = !answersForItself()
// The app proper (launched as an app or by launchd), not a test run from a terminal (--pasteboard): one watched copy.
let isJob = !commandLine && MainActor.assumeIsolated { joinLoginJob() }
let pasteboard = commandLine && args.count > 2 && args[1] == "--pasteboard" ? NSPasteboard(name: .init(args[2])) : .general

// One copy: with two every key acts twice, and the second takes the control socket from the first. (The login job has
// just ended any other: joinLoginJob.)
if !isJob, pasteboard == .general, let id = Bundle.main.bundleIdentifier,
   NSRunningApplication.runningApplications(withBundleIdentifier: id).contains(where: { a in
       !a.isTerminated && a.processIdentifier != getpid()
           && (a.launchDate ?? .distantPast, a.processIdentifier) < (NSRunningApplication.current.launchDate ?? .distantFuture, getpid())
   }) {
    FileHandle.standardError.write(Data("Pixlift is already running.\n".utf8))
    exit(1)
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = App(pasteboard: pasteboard, enableControlServer: pasteboard == .general)
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
}
