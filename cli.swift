// The command line of Pixlift's CLI edition, the only way to set it: there is no window. Run as pixlift-cli (a symlink
// to Pixlift.app/Contents/MacOS/Pixlift) or as Pixlift with a command:
//
//   pixlift-cli ocr FILE...                       extracts text (or QR code) from image files to stdout
//   pixlift-cli screenshot [-o FILE] [--display N] captures a full-screen PNG (default display 1)
//   pixlift-cli color X Y                         prints the sRGB #RRGGBB hex at screen point (X, Y)
//   pixlift-cli status [--json]                   prints version, running state, destinations and permission status
//   pixlift-cli keys [--json]                     each action's hot key (the window's key rows)
//   pixlift-cli key ACTION SHORTCUT               sets one (the window's key button)
//   pixlift-cli save KIND desktop|none|FOLDER     where screenshots / recordings are saved (the window's «Save to»)
//   pixlift-cli clipboard KIND on|off             whether they are copied (the window's «Clipboard»)
//   pixlift-cli login [on|off]                    Open at Login (the window's switch)
//   pixlift-cli start | stop                      start it in the background / quit it (the window's Quit)
//   pixlift-cli update                            check for an update now and install it silently (Check for Updates…)
//   pixlift-cli --file FILE...                    backwards-compatible alias for `ocr`
//   pixlift-cli --version | --help
//
// ocr, screenshot, color, status and --file answer the same as the windowed Pixlift's pixlift-cli
// (github.com/geragarazagh/pixlift). The app itself is started with no command (double-click, `open`, the login agent)
// and just runs in the background.
// Every CLI command checks answersForItself() so another app cannot hijack Pixlift's TCC permissions via LaunchServices.

import AppKit
import AVFoundation
import Carbon.HIToolbox
import ServiceManagement

private let pixliftCliName = "pixlift-cli"

private let pixAppBundle: Bundle = {
    // executableURL, not argv[0]: run by name from PATH (the Homebrew symlink) argv[0] is the bare name, and the bundle
    // three levels above it is the current folder's, not the app's (measured 2026-11-23: version 0, settings unread).
    let real = (Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])).resolvingSymlinksInPath()
    let appURL = real.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    return Bundle(url: appURL) ?? .main
}()

// Run from inside the bundle the process is the app itself: a suite named after its own id is refused (nil, and a
// console line «will not work» on every run), and .standard is that domain already. Through a symlink Bundle.main has
// no id, so the suite is what reaches the app's settings.
private var pixDefaults: UserDefaults {
    guard let id = pixAppBundle.bundleIdentifier, id != Bundle.main.bundleIdentifier else { return .standard }
    return UserDefaults(suiteName: id) ?? .standard
}

private func pixFail(_ s: String) -> Never {
    FileHandle.standardError.write(Data((s + "\n").utf8))
    exit(1)
}

private func pixJSON(_ obj: Any) -> Never {
    guard let data = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
          let text = String(data: data, encoding: .utf8) else { pixFail("Could not encode JSON.") }
    print(text)
    exit(0)
}

private var pixID: String { pixAppBundle.bundleIdentifier ?? "com.geragaraza.pixlift" }

private func pixOthers() -> [NSRunningApplication] {
    NSRunningApplication.runningApplications(withBundleIdentifier: pixID).filter { $0.processIdentifier != getpid() }
}

private func pixRunning() -> Bool { !pixOthers().isEmpty }

// `open -g`: started by LaunchServices like a double-click, so it is a normal app process, not a child of this one.
private func pixOpen() {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    p.arguments = ["-g", pixAppBundle.bundlePath, "--args", "--background"]
    try? p.run()
    p.waitUntilExit()
}

// Open at Login is a launchd agent (Contents/Library/LaunchAgents/<id>.login.plist in the bundle) that runs this binary
// with --background and KeepAlive {Crashed = true}, Apple's standard way to keep a background app alive: launchd starts it
// again within seconds after a crash (SIGSEGV, SIGBUS, SIGILL, SIGABRT, SIGTRAP), and only then; a clean quit (`stop`,
// Sparkle's install), a Force Quit (SIGKILL) and a logout's SIGTERM leave it down (measured on HoldQ 2026-12-09).
// launchd watches only what it started itself, so while the job is registered
// the running copy must be the job's own:
// - a copy started any other way (`open`, a double-click, Sparkle's relaunch after an update) exits and has launchd start
//   the job once it is gone; `launchctl kickstart` without -k does nothing when the job already runs, so there is one copy
//   either way. Not while it still runs: a job copy started beside a LaunchServices copy never gets Apple events
//   (measured 2026-12-09: terminate() false, a quit event -600, so `stop` and `login off` could not quit it);
// - the job's copy quits any other copy still running (an unwatched one started before `login on`).
private var pixJobLabel: String { "\(pixID).login" }
private var pixIsJob: Bool { ProcessInfo.processInfo.environment["XPC_SERVICE_NAME"] == pixJobLabel }

// Asks launchd to start the login job; false when the job is not loaded (Open at Login off, waiting for approval, or
// launchd refused it), and the caller then runs or starts an unwatched copy, as with Open at Login off.
private func pixKickstart() -> Bool { pixLaunchctl(["kickstart", "gui/\(getuid())/\(pixJobLabel)"]) }

private func pixLaunchctl(_ args: [String]) -> Bool {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
    p.arguments = args
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { return false }
    p.waitUntilExit()
    return p.terminationStatus == 0
}

// The same, for a copy that is not the job's: a small shell waits for this process to end, then kickstarts the job, so
// the two copies never overlap (see above). False when the job is not loaded.
private func pixKickstartAfterExit() -> Bool {
    let target = "gui/\(getuid())/\(pixJobLabel)"
    guard pixLaunchctl(["print", target]) else { return false }
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/sh")
    p.arguments = ["-c", "while /bin/kill -0 \"$1\" 2>/dev/null; do /bin/sleep 0.1; done; exec /bin/launchctl kickstart \"$2\"",
                   "sh", String(getpid()), target]
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { return false }
    return true
}

// Called when the binary runs as the app (no command): settles which copy runs, as above.
/// True: this copy is the login job's own.
@MainActor func joinLoginJob() -> Bool {
    if pixIsJob {
        let others = pixOthers()
        others.forEach { $0.terminate() }
        // One that is saving a recording answers, and is waited for; one that hangs is ended.
        if !pixWait(30, { others.allSatisfy(\.isTerminated) }), RecordingIPC.state() == nil || !pixWait(600, { others.allSatisfy(\.isTerminated) }) {
            others.forEach { $0.forceTerminate() }
        }
        return true
    }
    if pixLogin.status == .enabled, pixKickstartAfterExit() { exit(0) }
    return false
}

/// Quits the running copies and waits. A recording is finished and saved first, which on a slow disk took longer than the
/// 30 seconds waited here: the command failed, Pixlift quit a moment later all the same, and nobody started it again.
@MainActor private func pixQuit() -> Bool {
    pixOthers().forEach { $0.terminate() }
    if pixWait(30, { !pixRunning() }) { return true }
    guard RecordingIPC.state() != nil else { return false }   // it does not answer: it hangs
    FileHandle.standardError.write(Data("Pixlift is finishing what it was doing (a recording takes a while to save); waiting for it.\n".utf8))
    return pixWait(600, { !pixRunning() })
}

// Runs the main run loop until `done` or the time is up; true when done.
@MainActor private func pixWait(_ seconds: Double, _ done: () -> Bool) -> Bool {
    let end = Date().addingTimeInterval(seconds)
    while Date() < end {
        if done() { return true }
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
    }
    return done()
}

private var pixLogin: SMAppService { SMAppService.agent(plistName: "\(pixID).login.plist") }


private func runOCRFiles(_ paths: [String]) -> Never {
    guard !paths.isEmpty else { pixFail("No file given.") }
    let sem = DispatchSemaphore(value: 0)
    var failed = false
    Task.detached {
        for (i, path) in paths.enumerated() {
            guard let images = pages(of: URL(fileURLWithPath: path)) else {
                FileHandle.standardError.write(Data("unreadable: \(path)\n".utf8))
                failed = true
                continue
            }
            if paths.count > 1 { print((i > 0 ? "\n" : "") + "==> \(path) <==") }
            for image in images {
                do { print(try await textFor(image)) } catch {
                    FileHandle.standardError.write(Data("error (\(path)): \(error)\n".utf8))
                    failed = true
                }
                ciContext.clearCaches()   // a batch would keep every picture's
            }
        }
        sem.signal()
    }
    sem.wait()
    exit(failed ? 1 : 0)
}

private func runScreenshot(_ args: [String], usage: String) -> Never {
    var outPath: String? = nil, display = 1
    var i = 0
    while i < args.count {
        switch args[i] {
        case "-o", "--output":
            guard i + 1 < args.count else { pixFail(usage) }
            outPath = args[i + 1]; i += 2
        case "--display", "-D":
            guard i + 1 < args.count, let d = Int(args[i + 1]), d >= 1 else { pixFail(usage) }
            display = d; i += 2
        default: pixFail(usage)
        }
    }
    guard CGPreflightScreenCaptureAccess() else {
        pixFail("No Screen Recording permission for the terminal running \(pixliftCliName).")
    }
    if let e = outPath.map({ URL(fileURLWithPath: $0).pathExtension.lowercased() }), e != "png", !e.isEmpty { pixFail("The screenshot is a PNG: give a name ending in .png.") }
    if let outPath, FileManager.default.fileExists(atPath: outPath) { pixFail("File already exists: \(URL(fileURLWithPath: outPath).path)") }
    let temp = FileManager.default.temporaryDirectory.appendingPathComponent("pixlift-cli-\(UUID().uuidString).png")
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
    p.arguments = ["-x", "-D", String(display), temp.path]
    do { try p.run(); p.waitUntilExit() } catch { pixFail("screencapture failed: \(error)") }
    guard p.terminationStatus == 0, FileManager.default.fileExists(atPath: temp.path) else {
        try? FileManager.default.removeItem(at: temp)
        pixFail("Screenshot failed (check display number and Screen Recording permission).")
    }
    if let outPath {
        let dest = URL(fileURLWithPath: outPath)
        do { try FileManager.default.moveItem(at: temp, to: dest) } catch {
            try? FileManager.default.removeItem(at: temp)
            pixFail("Could not save screenshot to \(dest.path): \(error.localizedDescription)")
        }
        print(dest.path)
        exit(0)
    }
    // The folder set for screenshots; the Desktop, with a word, when it is gone or refuses, as the app itself does.
    let place = Destinations(pixDefaults).folder(.shot) ?? (desktop, nil), date = Date()
    var why = place.missing.map { "\($0): not found" }
    for folder in why == nil && place.url != desktop ? [place.url, desktop] : [desktop] {
        do {
            let saved = try deliver(temp, to: folder, date: date, ext: "png")
            if let why { FileHandle.standardError.write(Data("\(why); saved to the Desktop\n".utf8)) }
            print(saved.path)
            exit(0)
        } catch { why = [why, "\(folder.path): \(error.localizedDescription)"].compactMap { $0 }.joined(separator: "\n") }
    }
    try? FileManager.default.removeItem(at: temp)
    pixFail("Could not save the screenshot.\n\(why ?? "")")
}

@MainActor private func runColor(_ args: [String], usage: String) -> Never {
    // Finite and in Int's range: Int(x) below traps on «nan», «inf» or «1e300», which Double() accepts.
    guard args.count == 2, let x = Double(args[0]), let y = Double(args[1]), abs(x) < 1e9, abs(y) < 1e9 else { pixFail(usage) }
    guard CGPreflightScreenCaptureAccess() else {
        pixFail("No Screen Recording permission for the terminal running \(pixliftCliName).")
    }
    let temp = FileManager.default.temporaryDirectory.appendingPathComponent("pixlift-color-\(UUID().uuidString).png")
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
    // Down, not towards zero: left of and above the main display the coordinates are negative.
    p.arguments = ["-x", "-R", "\(Int(x.rounded(.down))),\(Int(y.rounded(.down))),1,1", temp.path]
    do { try p.run(); p.waitUntilExit() } catch { pixFail("screencapture failed: \(error)") }
    // Read, then removed at once: every way out below is exit(), which skips a defer (a defer here left one PNG of the
    // screen in TMPDIR per call, 2026-11-23).
    let data = try? Data(contentsOf: temp)
    try? FileManager.default.removeItem(at: temp)
    guard p.terminationStatus == 0,
          let data,
          let rep = NSBitmapImageRep(data: data),
          let color = rep.colorAt(x: rep.pixelsWide / 2, y: rep.pixelsHigh / 2),
          let hex = App.hex(color) else {
        pixFail("Could not read pixel at (\(x), \(y)).")
    }
    print(hex)
    exit(0)
}

@MainActor private func runStatus(_ args: [String], usage: String) -> Never {
    let json = args == ["--json"]
    guard args.isEmpty || json else { pixFail(usage) }
    let version = pixAppBundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    let running = pixRunning()
    let d = Destinations(pixDefaults)
    let shot = d.get(.shot), video = d.get(.video)
    let recording = running ? RecordingIPC.state() : false
    // Pixlift's own permissions, asked of it: they decide whether its keys work.
    let access = running ? RecordingIPC.access() : [:], saving = access["saving"] == true
    let faults = Faults.list(pixDefaults), stamp = ISO8601DateFormatter()
    // This terminal's own: they decide whether `screenshot` and `color` work here, and say nothing of Pixlift's.
    let screenAccess = CGPreflightScreenCaptureAccess()
    let micStatus = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
    func destDict(_ x: Destination) -> [String: Any] {
        var r: [String: Any] = ["saveTo": x.place.rawValue, "clipboard": x.clipboard]
        if let f = x.folder { r["folder"] = f }
        return r
    }
    if json {
        pixJSON([
            "version": version,
            "running": running,
            "recording": recording.map { $0 as Any } ?? NSNull(),
            "terminalScreenAccess": screenAccess,
            "screenAccess": screenAccess,   // its old name, kept for scripts that read it
            "microphoneAccess": micStatus,
            "pixliftScreenAccess": access["screen"].map { $0 as Any } ?? NSNull(),
            "pixliftMicrophoneAccess": access["microphone"].map { $0 as Any } ?? NSNull(),
            "savingRecording": saving,
            "faults": faults.map { ["date": ($0["date"] as? Date).map(stamp.string) ?? "", "title": $0["title"] ?? "", "details": $0["details"] ?? ""] },
            "screenshots": destDict(shot),
            "recordings": destDict(video),
        ])
    }
    print("version: \(version)")
    print("running: \(running ? "yes" : "no")")
    print("recording: \(saving ? "no, saving it" : recording.map { $0 ? "yes" : "no" } ?? "unknown")")
    // Not allowed: said; allowed, or an older Pixlift that cannot say: nothing.
    if access["screen"] == false { print("Pixlift is not allowed to record the screen: System Settings > Privacy & Security > Screen & System Audio Recording") }
    if access["microphone"] == false { print("Pixlift is not allowed to use the microphone: System Settings > Privacy & Security > Microphone") }
    print("screenshots: saveTo=\(shot.place.rawValue) clipboard=\(shot.clipboard ? "yes" : "no")\(shot.folder.map { " folder=\($0)" } ?? "")")
    print("recordings: saveTo=\(video.place.rawValue) clipboard=\(video.clipboard ? "yes" : "no")\(video.folder.map { " folder=\($0)" } ?? "")")
    for f in faults { print("\((f["date"] as? Date).map(nameFormat.string) ?? "") \(f["title"] ?? ""): \("\(f["details"] ?? "")".replacingOccurrences(of: "\n", with: "; "))") }
    exit(0)
}

// MARK: what the window set

/// The kind as the status lines name it.
private func pixKind(_ word: String, usage: String) -> Kind {
    switch word {
    case "screenshots", "screenshot", "shot": return .shot
    case "recordings", "recording", "video": return .video
    default: pixFail(usage)
    }
}

private func destLine(_ k: Kind, _ x: Destination) -> String {
    "\(k == .shot ? "screenshots" : "recordings"): saveTo=\(x.place.rawValue) clipboard=\(x.clipboard ? "yes" : "no")\(x.folder.map { " folder=\($0)" } ?? "")"
}

/// «Save to»: the Desktop, None, or a folder (the window's Other Location…; the Desktop picked there is the Desktop).
/// The folder picked before is kept while the Desktop or None is chosen, as the window's pop-up kept it.
private func runSave(_ args: [String], usage: String) -> Never {
    guard args.count == 2 else { pixFail(usage) }
    let k = pixKind(args[0], usage: usage)
    let settings = Destinations(pixDefaults)
    var v = settings.get(k)
    switch args[1] {
    case "desktop": v.place = .desktop
    case "none":
        guard v.clipboard else { pixFail("Save to None needs Clipboard on, or the capture would go nowhere: \(pixliftCliName) clipboard \(args[0]) on") }
        v.place = .notSaved
    default:
        let path = URL(fileURLWithPath: (args[1] as NSString).expandingTildeInPath).standardizedFileURL.resolvingSymlinksInPath().path
        guard isFolder(path) else { pixFail("Not a folder: \(path)") }
        guard FileManager.default.isWritableFile(atPath: path) else { pixFail("Can’t write to “\(path)”.") }
        if path == desktop.standardizedFileURL.resolvingSymlinksInPath().path { v.place = .desktop } else { v.place = .folder; v.folder = path }
    }
    guard settings.set(k, v) else { pixFail(usage) }
    pixDefaults.synchronize()   // written before this process is gone
    print(destLine(k, settings.get(k)))
    exit(0)
}

/// «Clipboard» on or off; off is refused while «Save to» is None.
private func runClipboard(_ args: [String], usage: String) -> Never {
    guard args.count == 2, let on = ["on": true, "off": false][args[1]] else { pixFail(usage) }
    let k = pixKind(args[0], usage: usage)
    let settings = Destinations(pixDefaults)
    var v = settings.get(k)
    v.clipboard = on
    guard settings.set(k, v) else { pixFail("Clipboard can’t go off while Save to is None, or the capture would go nowhere: \(pixliftCliName) save \(args[0]) desktop") }
    pixDefaults.synchronize()
    print(destLine(k, settings.get(k)))
    exit(0)
}

private func pixAction(_ word: String) -> Action? {
    Action.allCases.first { $0.id == word } ?? (word == "color" ? .colour : nil)
}

/// Each action's key and its state, as the window's rows showed them.
@MainActor private func runKeys(_ args: [String], usage: String) -> Never {
    let json = args == ["--json"]
    guard args.isEmpty || json else { pixFail(usage) }
    var out: [String: Any] = [:]
    for a in Action.allCases {
        let s = storedShortcut(a, pixDefaults)
        let held = heldBySibling(s)
        let state = held.map { String(format: L("Used by %@"), $0) } ?? (!registrable(s) ? L("This shortcut can’t be used")
            : !a.onlyWhileRecording && takenByMacOS(s) ? L("Conflicts with macOS") : "")
        if json {
            var r: [String: Any] = ["shortcut": title(s), "keyCode": s.key, "modifiers": s.mods, "label": a.label]
            if !state.isEmpty { r["state"] = state }
            out[a.id] = r
        } else {
            print("\(a.id): \(title(s))\(state.isEmpty ? "" : " (\(state))")  \(a.label)")
        }
    }
    if json { pixJSON(out) }
    exit(0)
}

/// Sets one action's key with the checks the window made on a recorded key, stores it, and has the running app
/// register its keys again.
@MainActor private func runKey(_ args: [String], usage: String) -> Never {
    guard args.count == 2 else { pixFail(usage) }
    guard let a = pixAction(args[0]) else { pixFail("Unknown action “\(args[0])”: \(Action.allCases.map(\.id).joined(separator: ", ")).") }
    guard let new = parseShortcut(args[1]) else { pixFail("Unknown shortcut “\(args[1])”: write it as ⌥⌘7 or opt+cmd+7.") }
    if let why = needs(new) { pixFail("\(title(new)): \(why)") }
    if let other = Action.allCases.first(where: { $0 != a && storedShortcut($0, pixDefaults) == new }) {
        pixFail("\(title(new)): \(L("Already in use")) (\(other.id))")
    }
    if takenByMacOS(new) { pixFail("\(title(new)): \(L("Conflicts with macOS"))") }
    if !registrable(new) { pixFail("\(title(new)): \(L("This shortcut can’t be used"))") }
    let d = pixDefaults
    d.set(new.key, forKey: "\(a.id).key")   // nosemgrep (a shortcut key code in the app's own defaults, not a secret)
    d.set(new.mods, forKey: "\(a.id).mods")
    d.synchronize()
    DistributedNotificationCenter.default().postNotificationName(keysChanged, object: nil, userInfo: nil, deliverImmediately: true)
    let held = heldBySibling(new).map { " (\(String(format: L("Used by %@"), $0)))" } ?? ""
    print("\(a.id): \(title(new))\(held)")
    exit(0)
}

/// Open at Login: no argument prints it, on / off sets it.
@MainActor private func runLogin(_ args: [String], usage: String) -> Never {
    guard args.count <= 1 else { pixFail(usage) }
    if let word = args.first {
        guard let on = ["on": true, "off": false][word] else { pixFail(usage) }
        let ran = pixRunning()
        // Either way Pixlift is quit and started again, which would end a recording nobody asked to end.
        if ran, on ? pixLogin.status != .enabled : [.enabled, .requiresApproval].contains(pixLogin.status), RecordingIPC.state() == true { pixFail("A recording is running: Open at Login can be changed once it has ended.") }
        do {
            if on {
                if pixLogin.status == .requiresApproval {
                    pixFail("Open at Login waits for approval: System Settings > General > Login Items & Extensions, turn Pixlift on.")
                }
                // The job starts its own copy at once (RunAtLoad). A copy already running is quit first (a recording is
                // finished and delivered, as on `stop`) so the two never overlap: after an overlap LaunchServices
                // answered every later `open` with error -600 (measured on HoldQ 2026-12-09). Already on: nothing is quit.
                if pixLogin.status != .enabled {
                    let wasRunning = pixRunning()
                    if wasRunning { guard pixQuit() else { pixFail("Pixlift did not quit; Open at Login left off.") } }
                    do { try pixLogin.register() } catch {
                        if wasRunning { pixOpen() }   // it was quit for this: not left off
                        throw error
                    }
                }
            } else if pixLogin.status == .enabled || pixLogin.status == .requiresApproval {   // .notFound: never on
                // Removing the job makes launchd kill the copy it runs at once, by signal, with no quit path (a running
                // recording would be cut; measured on HoldQ 2026-12-09). Open at Login off asks for no quit, so a running
                // copy is quit cleanly first, as `stop` does (a recording is finished and delivered), and started again
                // after, unwatched as any start with Open at Login off.
                let wasRunning = pixRunning()
                if wasRunning { guard pixQuit() else { pixFail("Pixlift did not quit; Open at Login left on.") } }
                defer { if wasRunning { pixOpen() } }
                try pixLogin.unregister()
            }
        } catch {
            pixFail("Open at Login could not be turned \(on ? "on" : "off"): \(error.localizedDescription)")
        }
        let now = pixLogin.status == .enabled
        if on && pixLogin.status == .requiresApproval {
            if ran && !pixRunning() { pixOpen() }
            pixFail("Open at Login waits for approval: System Settings > General > Login Items & Extensions, turn Pixlift on.")
        }
        guard now == on else { pixFail("Open at Login is still \(now ? "on" : "off").") }
    }
    print("openAtLogin: \(pixLogin.status == .enabled ? "yes" : "no")")
    exit(0)
}

// The running app owns its updater (one Sparkle per app, and the install replaces the bundle it runs from), so the
// check is asked of it; its replies are printed as they come. An installed update restarts Pixlift by itself. While a
// recording runs the app keeps the downloaded update until the recording stops and says so («waiting»); the command
// then ends at once instead of holding a terminal for the length of the recording.
@MainActor private func runUpdate() -> Never {
    guard pixRunning() else { pixFail("Pixlift is not running; start it first: \(pixliftCliName) start") }
    let before = pixAppBundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    let center = DistributedNotificationCenter.default()
    var finished = false, heard = false, failed = false, installing: String?
    let request = ["id": UUID().uuidString]
    let token = center.addObserver(forName: pixUpdateReply, object: nil, queue: .main) { n in
        guard n.userInfo?["id"] as? String == request["id"] else { return }   // another command's replies
        let text = n.userInfo?["message"] as? String ?? ""
        let state = n.userInfo?["state"] as? String ?? ""
        MainActor.assumeIsolated {
            print(text)
            heard = true
            if state == "installing" { installing = n.userInfo?["version"] as? String }
            if state == "error" { failed = true }
            if state != "progress" { finished = true }
        }
    }
    // Sent again every second until the first reply: an app just started may not listen yet (HoldQ CLI, measured
    // 2026-12-09: a request right after `start` was lost). The id makes the repeats one request for the app, and the app
    // answers only a request that carries one.
    var sent = Date.distantPast
    let answered = pixWait(180) {
        if !heard && Date().timeIntervalSince(sent) >= 1 {
            center.postNotificationName(pixUpdateRequest, object: nil, userInfo: request, deliverImmediately: true)
            sent = Date()
        }
        return finished
    }
    center.removeObserver(token)
    guard answered else { pixFail("No answer from Pixlift in 3 minutes.") }
    if failed { exit(1) }
    guard let installing else { exit(0) }
    // The bundle on disk carries the new version and a new process runs from it.
    let plist = pixAppBundle.bundleURL.appendingPathComponent("Contents/Info.plist")
    let updated = pixWait(120) {
        let v = (NSDictionary(contentsOf: plist)?["CFBundleShortVersionString"] as? String) ?? before
        return v != before && pixRunning()
    }
    guard updated else { pixFail("The update to \(installing) did not finish in 2 minutes.") }
    print("Updated to \(installing); running.")
    exit(0)
}

@MainActor func runPixliftCLI(_ rawArgs: [String]) -> Bool {
    let exe = pixAppBundle.object(forInfoDictionaryKey: "CFBundleExecutable") as? String ?? "Pixlift"
    let named = URL(fileURLWithPath: rawArgs[0]).lastPathComponent != exe
    let rest = Array(rawArgs.dropFirst())
    let usage = """
    Usage: \(pixliftCliName) ocr FILE...                          extracts text (or QR code) from image files
           \(pixliftCliName) screenshot [-o FILE] [--display N]   saves a full-screen PNG and prints its path
           \(pixliftCliName) color X Y                            prints sRGB #RRGGBB at screen point (X, Y): points, not pixels
           \(pixliftCliName) status [--json]                      prints version, running state, destinations and a week's faults
           \(pixliftCliName) keys [--json]                        prints each action's hot key; a recording key with ⇧: no microphone
           \(pixliftCliName) key ACTION SHORTCUT                  sets one: area, window, screen, record, record-portion, text, colour,
                                                                  cancel-recording (on only while recording); ⌥⌘7 or opt+cmd+7
           \(pixliftCliName) save screenshots|recordings desktop|none|FOLDER   where captures are saved
           \(pixliftCliName) clipboard screenshots|recordings on|off           whether captures are copied
           \(pixliftCliName) login [on|off]                       Open at Login
           \(pixliftCliName) start | stop                         starts Pixlift in the background / quits it
           \(pixliftCliName) update                               checks for an update now and installs it silently
           \(pixliftCliName) --version | --help
    """

    let guiFlags: Set<String> = ["--login", "--background", "--pasteboard"]
    guard let cmd = rest.first else {
        if named || isatty(STDIN_FILENO) != 0 { print(usage); exit(0) }   // the binary of a downloaded image, run in a terminal: no app starts there
        return false
    }

    switch cmd {
    case "--help", "-h":
        print(usage); exit(0)
    case "--version", "-V":
        let v = pixAppBundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
        let n = pixAppBundle.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "Pixlift"
        print("\(n) \(v)"); exit(0)
    case "--file", "ocr", "screenshot", "color", "status", "keys", "key", "save", "clipboard", "login", "start", "stop", "update":
        break
    default:
        // macOS passes the app only flags: a word is a mistyped command, through the app's full path too, where it started a
        // second Pixlift in the terminal.
        if named || !cmd.hasPrefix("-") || (cmd.hasPrefix("--") && !guiFlags.contains(cmd)) { pixFail(usage) }
        return false
    }

    if answersForItself() {
        pixFail("\(pixliftCliName) works only from a terminal or script.")
    }

    let tail = Array(rest.dropFirst())
    switch cmd {
    case "--file", "ocr": runOCRFiles(tail)
    case "screenshot": runScreenshot(tail, usage: usage)
    case "color": runColor(tail, usage: usage)
    case "status": runStatus(tail, usage: usage)
    case "keys": runKeys(tail, usage: usage)
    case "key": runKey(tail, usage: usage)
    case "save": runSave(tail, usage: usage)
    case "clipboard": runClipboard(tail, usage: usage)
    case "login": runLogin(tail, usage: usage)
    case "start":
        guard tail.isEmpty else { pixFail(usage) }
        if !pixRunning() && !(pixLogin.status == .enabled && pixKickstart()) { pixOpen() }
        guard pixWait(10, pixRunning) else { pixFail("Pixlift did not start.") }
        print("running: yes"); exit(0)
    case "stop":
        guard tail.isEmpty else { pixFail(usage) }
        // A running recording is finished and delivered first (App.applicationShouldTerminate), hence the longer wait.
        guard pixQuit() else { pixFail("Pixlift did not quit.") }
        print("running: no"); exit(0)
    case "update":
        guard tail.isEmpty else { pixFail(usage) }
        runUpdate()
    default: pixFail(usage)
    }
}
