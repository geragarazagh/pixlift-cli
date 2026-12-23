// Tests that need no click: run by ./test (compiles the app's sources with this file instead of main.swift).
// Never touches the general clipboard: every pasteboard here is a private named one.
import AppKit
import AVFoundation
import Carbon.HIToolbox

let args = CommandLine.arguments
nonisolated(unsafe) var failures = 0
// One defaults suite for every settings test, emptied before each use and deleted at the end: a suite per case left a
// plist per case and run in ~/Library/Preferences (removePersistentDomain empties a domain, its file stays).
let suite = "pixlift-tests-settings"
func freshDefaults() -> UserDefaults {
    let d = UserDefaults(suiteName: suite)!
    d.removePersistentDomain(forName: suite)
    return d
}
func dropDefaults() {
    UserDefaults().removePersistentDomain(forName: suite)
    CFPreferencesAppSynchronize(suite as CFString)
    let file = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0].appendingPathComponent("Preferences/\(suite).plist")
    try? FileManager.default.removeItem(at: file)
}
func check(_ ok: Bool, _ what: String) { print(ok ? "PASS" : "FAIL", what); if !ok { failures += 1 } }

switch args[1] {
case "names":
    let dir = URL(fileURLWithPath: args[2])
    var parts = DateComponents(); parts.year = 2026; parts.month = 11; parts.day = 14; parts.hour = 5; parts.minute = 47; parts.second = 12
    let date = Calendar.current.date(from: parts)!
    let a = freeName(in: dir, for: date, ext: "png")
    check(a.lastPathComponent == "2026-11-14 05-47-12.png", "name \(a.lastPathComponent)")
    FileManager.default.createFile(atPath: a.path, contents: Data())
    let b = freeName(in: dir, for: date, ext: "png")
    check(b.lastPathComponent == "2026-11-14 05-47-12 (2).png", "clash \(b.lastPathComponent)")
    FileManager.default.createFile(atPath: b.path, contents: Data())
    let c = freeName(in: dir, for: date, ext: "png")
    check(c.lastPathComponent == "2026-11-14 05-47-12 (3).png", "clash \(c.lastPathComponent)")
    let v = freeName(in: dir, for: date, ext: "mp4")
    check(v.lastPathComponent == "2026-11-14 05-47-12.mp4", "video beside png \(v.lastPathComponent)")
    // Another calendar or digits must not leak in.
    let old = NSTimeZone.default
    NSTimeZone.default = TimeZone(identifier: "Europe/Kyiv")!
    check(!nameFormat.string(from: Date()).contains(where: { !"0123456789- ".contains($0) }), "only digits, dashes, space")
    NSTimeZone.default = old

case "clipboard":
    // args: file.png
    let file = URL(fileURLWithPath: args[2])
    let pb = NSPasteboard(name: .init("pixlift-test-\(getpid())"))
    let clip = Clipboard(pb)
    let t0 = Date()
    clip.put(file, picture: true)
    print(String(format: "write %.1f ms", Date().timeIntervalSince(t0) * 1000))
    check(pb.pasteboardItems?.count == 1, "one item (\(pb.pasteboardItems?.count ?? 0))")
    print("types:", pb.types?.map(\.rawValue) ?? [])
    let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
    check(urls?.map(\.path) == [file.path], "file URL reads back as the file (\(urls?.map(\.path) ?? []))")
    check(pb.data(forType: .png) == (try? Data(contentsOf: file)), "PNG is the file's own bytes")
    let t1 = Date()
    let tiff = pb.data(forType: .tiff)
    print(String(format: "tiff on demand %.1f ms, %d bytes", Date().timeIntervalSince(t1) * 1000, tiff?.count ?? 0))
    let rep = tiff.flatMap { NSBitmapImageRep(data: $0) }
    let src = NSBitmapImageRep(data: try! Data(contentsOf: file))!
    check(rep?.pixelsWide == src.pixelsWide && rep?.pixelsHigh == src.pixelsHigh, "TIFF has the picture's pixels")
    check(rep?.colorSpace.localizedName == src.colorSpace.localizedName, "TIFF keeps the profile (\(rep?.colorSpace.localizedName ?? "-"))")
    let img = NSImage(pasteboard: pb)
    check(img != nil, "an image reader (NSImage) gets the picture")
    // The next capture replaces it.
    let movie = file.deletingLastPathComponent().appendingPathComponent("x.mp4")
    FileManager.default.createFile(atPath: movie.path, contents: Data())
    clip.put(movie, picture: false)
    let after = pb.readObjects(forClasses: [NSURL.self], options: nil) as? [URL]
    check(after?.map(\.path) == [movie.path] && pb.data(forType: .png) == nil && pb.pasteboardItems?.count == 1, "a video replaces the picture: one file URL, no image")
    // A screenshot that is not saved: the picture alone, no file URL.
    let bytes = try! Data(contentsOf: file)
    clip.put(picture: bytes)
    let none = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
    check(pb.pasteboardItems?.count == 1 && none.isEmpty && pb.data(forType: .png) == bytes, "picture only: one item, PNG, no file")
    check(NSBitmapImageRep(data: pb.data(forType: .tiff) ?? Data())?.pixelsWide == src.pixelsWide, "picture only: TIFF on demand")
    pb.releaseGlobally()

case "destinations":
    // args: a scratch folder. The settings logic of 0.2 on a private defaults suite, never the app's own.
    let dir = URL(fileURLWithPath: args[2])
    func fresh(_ name: String) -> UserDefaults { freshDefaults() }
    // The legacy folder sits in the home folder, so that `~` in macOS's value is really expanded (removed at the end).
    let shots = dir.appendingPathComponent("Shots"), legacy = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Caches/pixlift-test-\(getpid())")
    defer { try? FileManager.default.removeItem(at: legacy) }
    for f in [shots, legacy] { try! FileManager.default.createDirectory(at: f, withIntermediateDirectories: true) }

    // A new person, macOS never told anything: the Desktop, clipboard off, both kinds (macOS 27.2's own default, measured).
    var d = fresh("new"); var s = Destinations(d)
    s.migrate(macOS: [:])
    check(s.get(.shot) == Destination(place: .desktop, clipboard: false) && s.get(.video) == Destination(place: .desktop, clipboard: false),
          "new person: Desktop, clipboard off (\(s.get(.shot)), \(s.get(.video)))")
    check(s.folder(.shot)?.url == desktop && s.folder(.shot)?.missing == nil, "new person: saved to \(s.folder(.shot)?.url.path ?? "-")")
    check(d.string(forKey: "shot.saveTo") == "desktop" && d.object(forKey: "shot.clipboard") as? Bool == false, "the first launch writes the settings out")

    // Someone who ran 0.1: the Desktop and the clipboard, both, as 0.1 always did.
    d = fresh("upgrade"); d.set(true, forKey: "launched"); s = Destinations(d)
    s.migrate(macOS: ["location": shots.path, "target": "clipboard"])
    check(s.get(.shot) == Destination(place: .desktop, clipboard: true) && s.get(.video) == Destination(place: .desktop, clipboard: true),
          "0.1 user keeps Desktop + clipboard, whatever macOS says (\(s.get(.shot)), \(s.get(.video)))")
    // Migration runs once: a later choice stays.
    s.set(.shot, Destination(place: .notSaved, clipboard: true))
    s.migrate(macOS: [:])
    check(s.get(.shot).place == .notSaved, "migration does not run twice")

    // macOS 13-15 (and 27 before its Screenshot tool was opened): one `location` for both kinds, `~` expanded.
    d = fresh("legacy"); s = Destinations(d)
    let tilde = legacy.path.replacingOccurrences(of: NSHomeDirectory(), with: "~")
    check(tilde.hasPrefix("~/"), "legacy test value \(tilde)")
    s.migrate(macOS: ["location": tilde + "/"])
    check(s.get(.shot) == Destination(place: .folder, folder: legacy.path, clipboard: false) && s.get(.video).folder == legacy.path,
          "legacy location for both (\(s.get(.shot).folder ?? "-"))")

    // macOS 27: a place per kind; no location-screenrecording beside its target means the Desktop, even with a stale `location`.
    d = fresh("split"); s = Destinations(d)
    s.migrate(macOS: ["target-screenshot": "file", "target-screenrecording": "file", "location-screenshot": shots.path, "location": legacy.path])
    check(s.get(.shot).folder == shots.path && s.get(.shot).place == .folder, "27: screenshots to location-screenshot")
    check(s.get(.video).place == .desktop, "27: recordings without location-screenrecording go to the Desktop")

    // Screenshots set to Clipboard in macOS: clipboard on, not saved. Recordings have no such target.
    d = fresh("clip"); s = Destinations(d)
    s.migrate(macOS: ["target-screenshot": "clipboard", "target-screenrecording": "file"])
    check(s.get(.shot) == Destination(place: .notSaved, clipboard: true) && s.get(.video) == Destination(place: .desktop, clipboard: false),
          "macOS Clipboard: shots copied only, recordings saved")

    // A location that is not a folder, or is the Desktop itself: the Desktop.
    for loc in [dir.appendingPathComponent("gone").path, desktop.path + "/", "/etc/hosts"] {
        let x = Destinations(fresh("bad")); x.migrate(macOS: ["location": loc])
        check(x.get(.shot) == Destination(place: .desktop, clipboard: false), "location \(loc): the Desktop")
    }

    // Both off is refused, from either side.
    d = fresh("both"); s = Destinations(d); s.migrate(macOS: [:])
    check(!s.set(.shot, Destination(place: .notSaved, clipboard: false)) && s.get(.shot).place == .desktop, "None refused while the clipboard is off")
    check(s.set(.shot, Destination(place: .notSaved, clipboard: true)), "None allowed with the clipboard on")
    check(!s.set(.shot, Destination(place: .notSaved, clipboard: false)) && s.get(.shot).clipboard, "clipboard off refused while not saved")
    check(!s.set(.video, Destination(place: .folder, folder: nil, clipboard: true)), "a folder without a path refused")
    // A pair edited by hand into both off reads as copied.
    d.set("none", forKey: "video.saveTo"); d.set(false, forKey: "video.clipboard")
    check(s.get(.video) == Destination(place: .notSaved, clipboard: true), "hand-edited both off reads as clipboard on")

    // A picked folder that went away: the Desktop, and its path is reported.
    let tmpFolder = dir.appendingPathComponent("Unplugged")
    try! FileManager.default.createDirectory(at: tmpFolder, withIntermediateDirectories: true)
    s.set(.video, Destination(place: .folder, folder: tmpFolder.path, clipboard: false))
    check(s.folder(.video)?.url.path == tmpFolder.path && s.folder(.video)?.missing == nil, "picked folder used")
    try! FileManager.default.removeItem(at: tmpFolder)
    check(s.folder(.video)?.url == desktop && s.folder(.video)?.missing == tmpFolder.path, "missing folder: Desktop, reported")
    // Desktop chosen again: the picked folder is remembered for the menu.
    s.set(.video, Destination(place: .desktop, folder: shots.path, clipboard: false))
    check(s.get(.video).folder == shots.path && s.folder(.video)?.url == desktop, "Desktop chosen, picked folder remembered")
    dropDefaults()

case "sweep":
    // args: a scratch folder. Recordings kept only for the clipboard: deleted once off the clipboard and an hour old.
    let dir = URL(fileURLWithPath: args[2]).appendingPathComponent("Clipboard")
    let d = freshDefaults()
    let pb = NSPasteboard(name: .init("pixlift-test-sweep-\(getpid())"))
    let files = ClipboardFiles(folder: dir, defaults: d, pasteboard: pb)
    let clip = Clipboard(pb)
    func temp() -> URL { let u = URL(fileURLWithPath: args[2]).appendingPathComponent(UUID().uuidString + ".mp4"); FileManager.default.createFile(atPath: u.path, contents: Data([1])); return u }
    let date = Date()
    let a = try! files.keep(temp(), date: date, ext: "mp4")
    clip.put(a, picture: false); files.placed(a)
    check(a.deletingLastPathComponent().path == dir.path && a.lastPathComponent == nameFormat.string(from: date) + ".mp4", "kept under its own name in the clipboard folder (\(a.lastPathComponent))")
    files.sweep(now: date.addingTimeInterval(7200))
    check(FileManager.default.fileExists(atPath: a.path), "on the clipboard: kept, however old")
    let b = try! files.keep(temp(), date: date, ext: "mp4")
    clip.put(b, picture: false); files.placed(b)
    check(b.lastPathComponent.hasSuffix(" (2).mp4"), "a second one beside it: \(b.lastPathComponent)")
    files.sweep(now: date.addingTimeInterval(60))
    check(FileManager.default.fileExists(atPath: a.path), "off the clipboard but young: kept (a paste may still be reading it)")
    files.sweep(now: date.addingTimeInterval(7200))
    check(!FileManager.default.fileExists(atPath: a.path) && FileManager.default.fileExists(atPath: b.path), "off the clipboard and old: deleted; the one on it stays")
    pb.clearContents(); pb.setString("something else", forType: .string)
    files.sweep(now: date.addingTimeInterval(7200))
    check(FileManager.default.fileExists(atPath: b.path), "two hours old, only now off the clipboard: kept for the paste that may be reading it")
    files.sweep(now: date.addingTimeInterval(7200 + 3500))
    check(FileManager.default.fileExists(atPath: b.path), "off it for less than an hour: kept")
    files.sweep(now: date.addingTimeInterval(7200 + 3700))
    check(!FileManager.default.fileExists(atPath: b.path) && !FileManager.default.fileExists(atPath: dir.path), "clipboard moved on: deleted, the empty folder too")
    pb.releaseGlobally()
    dropDefaults()

case "leftovers":
    // Recovery takes only plain files of this user whose recording process is gone (security pass 2026-12-14). Files
    // named with this test's own pid or a live child's, so Pixlift running on this Mac leaves them alone.
    let tmp = FileManager.default.temporaryDirectory
    let sleeper = Process(); sleeper.executableURL = URL(fileURLWithPath: "/bin/sleep"); sleeper.arguments = ["30"]; try! sleeper.run()
    let live = tmp.appendingPathComponent("\(MovieFile.prefix)\(sleeper.processIdentifier)-\(UUID().uuidString).mov")
    let link = tmp.appendingPathComponent("\(MovieFile.prefix)\(getpid())-\(UUID().uuidString).mov")
    let mine = tmp.appendingPathComponent("\(MovieFile.prefix)\(getpid())-\(UUID().uuidString).mov")
    let target = URL(fileURLWithPath: args[2]).appendingPathComponent("private.mov")
    FileManager.default.createFile(atPath: target.path, contents: Data([1]))
    FileManager.default.createFile(atPath: live.path, contents: Data([1]))
    FileManager.default.createFile(atPath: mine.path, contents: Data([1]))
    try! FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
    let found = Set(MovieFile.leftovers().map(\.lastPathComponent))
    check(!found.contains(live.lastPathComponent), "a movie of a running Pixlift is not a leftover")
    check(!found.contains(link.lastPathComponent), "a link planted in the temporary folder is not a leftover")
    check(found.contains(mine.lastPathComponent), "a plain movie whose process is gone is a leftover")
    check(MovieFile.temporary().lastPathComponent.hasPrefix("\(MovieFile.prefix)\(getpid())-"), "a new movie is named with its process id")
    check(!MovieFile.temporary().path.hasPrefix(tmp.path), "and lies outside the temporary folder, which macOS empties when it starts")
    // The same id on a program started after the movie was made (the Mac was restarted): a leftover.
    check(!MovieFile.ownerAlive(live, touched: Date().addingTimeInterval(-3600)), "a movie older than the program that has its id now is a leftover")
    // Two copies recovering at once: one gets the movie.
    let taken = MovieFile.claim(mine)
    check(taken != nil && MovieFile.claim(mine) == nil && FileManager.default.fileExists(atPath: taken!.path), "only one copy can take a leftover")
    // Taken long after it was made, by a copy that began later: still that copy's (the rename counts, not the age).
    let old = tmp.appendingPathComponent("\(MovieFile.prefix)99999-\(UUID().uuidString).mov")
    FileManager.default.createFile(atPath: old.path, contents: Data([1]))
    try! FileManager.default.setAttributes([.creationDate: Date().addingTimeInterval(-3600)], ofItemAtPath: old.path)
    let mineNow = MovieFile.claim(old)!, asLive = MovieFile.folder.appendingPathComponent("\(MovieFile.prefix)\(sleeper.processIdentifier)-\(UUID().uuidString).mov")
    try! FileManager.default.moveItem(at: mineNow, to: asLive)
    check(MovieFile.ownerAlive(asLive) && MovieFile.created(asLive).timeIntervalSinceNow < -3000, "a leftover taken by a running copy is that copy's, and keeps its date")
    // Half a copy on another disk goes at the next launch; a person's own file of such a path does not.
    let away = URL(fileURLWithPath: args[2]).appendingPathComponent("away"); try! FileManager.default.createDirectory(at: away, withIntermediateDirectories: true)
    let d = freshDefaults(), half = away.appendingPathComponent(".pixlift-1-x.mp4"), own = away.appendingPathComponent("notes.mp4")
    for (u, stays) in [(half, false), (own, true)] {
        FileManager.default.createFile(atPath: u.path, contents: Data([1])); d.set(u.path, forKey: "halfCopy")
        MovieFile.removeHalfCopy(d)
        check(FileManager.default.fileExists(atPath: u.path) == stays, stays ? "another file is left alone" : "half a copy goes")
    }
    dropDefaults()
    check(MovieFile.oursByName(tmp.appendingPathComponent("ocr-\(UUID().uuidString).png")) && !MovieFile.oursByName(tmp.appendingPathComponent("ocr-page1.png")), "only pictures this app named are cleared away")
    sleeper.terminate(); sleeper.waitUntilExit()
    check(Set(MovieFile.leftovers().map(\.lastPathComponent)).contains(live.lastPathComponent), "its process gone, the movie is a leftover")
    for u in [live, link, mine, taken!, asLive] { try? FileManager.default.removeItem(at: u) }

case "socket":
    // A command written a moment after the connection is still answered (accept() passed O_NONBLOCK on, and a late
    // command read as EAGAIN went unanswered). This binary is not signed by a team, so start is taken here; the
    // refusal of an unsigned client is checked on the signed app in a test machine.
    let path = "/tmp/pxs-\(getpid()).sock"
    nonisolated(unsafe) var got: [String] = []
    let server = ControlServer(socketURL: URL(fileURLWithPath: path)) { got.append($0) }
    server.start(); usleep(300_000)
    func ask(_ cmd: String, delay: useconds_t) -> String {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        var addr = sockaddr_un(); addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutablePointer(to: &addr.sun_path) { $0.withMemoryRebound(to: CChar.self, capacity: 104) { _ = strcpy($0, path) } }
        _ = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
        usleep(delay)
        _ = cmd.withCString { write(fd, $0, strlen($0)) }
        var buf = [UInt8](repeating: 0, count: 32)
        var tv = timeval(tv_sec: 2, tv_usec: 0); setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        let n = read(fd, &buf, buf.count); close(fd)
        return n > 0 ? String(decoding: buf.prefix(n), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) : "(none)"
    }
    check(ask("state", delay: 0) == "idle", "state at once")
    check(ask("state", delay: 300_000) == "idle", "state written 0.3 s after the connection: answered")
    check(ask("stop", delay: 200_000) == "ok", "stop: answered")
    check(ask("start", delay: 0) == "ok" && ownTeam == nil, "start from the user's own process when Pixlift has no team")
    usleep(200_000)
    check(got == ["stop", "start"], "commands passed on: \(got)")
    server.stop()

case "fallback":
    // args: a scratch folder, a picture. A folder that refuses the file (made read-only: what permission denied, a full
    // disk or a read-only volume look like to moveItem) falls back to the Desktop, then to the clipboard; nothing is lost.
    MainActor.assumeIsolated {
        let root = URL(fileURLWithPath: args[2]).appendingPathComponent("fallback")
        let fm = FileManager.default
        let picture = try! Data(contentsOf: URL(fileURLWithPath: args[3]))
        func folder(_ name: String, writable: Bool) -> URL {
            let u = root.appendingPathComponent(name)
            try! fm.createDirectory(at: u, withIntermediateDirectories: true)
            try! fm.setAttributes([.posixPermissions: writable ? 0o755 : 0o555], ofItemAtPath: u.path)
            return u
        }
        let picked = folder("Picked", writable: true), locked = folder("Locked", writable: false)
        let desk = folder("Desktop", writable: true), lockedDesk = folder("LockedDesktop", writable: false)
        let pb = NSPasteboard(name: .init("pixlift-test-fallback-\(getpid())"))
        let clip = Clipboard(pb)
        let d = freshDefaults(); let s = Destinations(d)
        let files = ClipboardFiles(folder: root.appendingPathComponent("Clipboard"), unsaved: root.appendingPathComponent("Unsaved"), defaults: d, pasteboard: pb)
        func temp(_ ext: String) -> URL { let u = root.appendingPathComponent(UUID().uuidString + "." + ext); fm.createFile(atPath: u.path, contents: picture); return u }
        func marker() { pb.clearContents(); pb.setString("marker", forType: .string) }
        func contents(_ u: URL) -> [String] { ((try? fm.contentsOfDirectory(atPath: u.path)) ?? []).filter { !$0.hasPrefix(".") }.sorted() }
        func fileURL() -> String? { (pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL])?.first?.path }
        var date = Date()
        func run(_ kind: Kind, _ ext: String, _ dest: Destination, desk: URL) -> (Delivery?, URL) {
            s.set(kind, dest); marker(); date += 1
            let t = temp(ext)
            return ((try? deliverCapture(t, kind, date: date, ext: ext, settings: s, desk: desk, clipboard: clip, files: files)), t)
        }

        // A writable picked folder: saved there, nothing to say.
        var (r, t) = run(.shot, "png", Destination(place: .folder, folder: picked.path, clipboard: false), desk: desk)
        check(r?.problem == nil && r?.file?.deletingLastPathComponent().path == picked.path && pb.string(forType: .string) == "marker", "writable folder: saved there, clipboard untouched")

        // The picked folder refuses: the Desktop gets it, the alert names the folder, the clipboard stays as set (off).
        (r, t) = run(.shot, "png", Destination(place: .folder, folder: locked.path, clipboard: false), desk: desk)
        check(r?.file?.deletingLastPathComponent().path == desk.path && fm.fileExists(atPath: r!.file!.path) && !fm.fileExists(atPath: t.path),
              "unwritable folder: saved to the Desktop (\(r?.file?.lastPathComponent ?? "-"))")
        check(r?.problem?.title == String(format: L("Couldn’t save to “%@”."), "Locked") && r!.problem!.details.contains(locked.path) && r!.problem!.details.contains(L("Saved to the Desktop:")),
              "unwritable folder: alert «\(r?.problem?.title ?? "-")»")
        check(pb.string(forType: .string) == "marker" && contents(locked).isEmpty, "unwritable folder, clipboard off: clipboard untouched, nothing in the folder")
        // Same with the clipboard on: the Desktop file is copied.
        (r, t) = run(.video, "mp4", Destination(place: .folder, folder: locked.path, clipboard: true), desk: desk)
        check(r?.file?.deletingLastPathComponent().path == desk.path && fileURL() == r?.file?.path && r?.problem != nil, "unwritable folder, recording, clipboard on: Desktop file on the clipboard")

        // Folder and Desktop both refuse, clipboard off: a screenshot goes to the clipboard as the picture, and says so.
        let before = contents(lockedDesk)
        (r, t) = run(.shot, "png", Destination(place: .folder, folder: locked.path, clipboard: false), desk: lockedDesk)
        check(r != nil && r!.copied && pb.data(forType: .png) == picture && fileURL() == nil && !fm.fileExists(atPath: t.path) && contents(lockedDesk) == before,
              "folder and Desktop refuse, screenshot: the picture on the clipboard, temp removed")
        check(r?.problem?.title == L("The screenshot was not saved") && r!.problem!.details.contains(L("Not saved, but copied to the clipboard.")) && r!.problem!.details.contains(locked.path) && r!.problem!.details.contains(lockedDesk.path),
              "folder and Desktop refuse: alert names both and says it was copied")
        // A recording: kept in the clipboard folder and copied as that file.
        (r, t) = run(.video, "mp4", Destination(place: .folder, folder: locked.path, clipboard: false), desk: lockedDesk)
        check(r?.file?.deletingLastPathComponent().path == files.unsaved.path && fileURL() == r?.file?.path && r?.problem?.title == L("The recording was not saved") && r!.problem!.details.contains(r!.file!.path),
              "folder and Desktop refuse, recording: kept among the recordings, on the clipboard, the alert says where")
        marker(); files.sweep(now: Date().addingTimeInterval(9000)); files.sweep(now: Date().addingTimeInterval(18000))
        check(fm.fileExists(atPath: r!.file!.path), "and it is never swept")
        // The folder's disk went away while the recording was copied to it: the Desktop gets it.
        s.set(.video, Destination(place: .folder, folder: root.appendingPathComponent("Unplugged").path, clipboard: false)); marker(); date += 1
        let lost = temp("mp4")
        let l = try? deliverCapture(lost, .video, date: date, ext: "mp4", settings: s, desk: desk, clipboard: clip, files: files, refused: NSError(domain: "x", code: 1))
        check(l?.file?.deletingLastPathComponent().path == desk.path && l?.problem != nil && pb.string(forType: .string) == "marker", "disk gone during the copy: saved to the Desktop")
        // The Desktop itself chosen and refusing, clipboard on: copied as the picture, one failure named.
        (r, t) = run(.shot, "png", Destination(place: .desktop, clipboard: true), desk: lockedDesk)
        check(r?.copied == true && pb.data(forType: .png) == picture && r?.problem?.details.components(separatedBy: "\n").count == 2, "Desktop chosen and refusing: copied, alert")
        // A missing folder and a refusing Desktop: the clipboard, and both reasons.
        let gone = root.appendingPathComponent("Gone").path
        (r, t) = run(.shot, "png", Destination(place: .folder, folder: gone, clipboard: false), desk: lockedDesk)
        check(r?.copied == true && r!.problem!.details.contains(gone) && r!.problem!.details.contains(lockedDesk.path), "missing folder and refusing Desktop: copied, both named")
        // A missing folder with a working Desktop: the old alert.
        (r, t) = run(.shot, "png", Destination(place: .folder, folder: gone, clipboard: false), desk: desk)
        check(r?.file?.deletingLastPathComponent().path == desk.path && r?.problem?.title == String(format: L("The folder “%@” can’t be found."), "Gone"), "missing folder: Desktop, «can’t be found»")

        for u in [locked, lockedDesk] { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: u.path) }
        try? fm.removeItem(at: root)
        pb.releaseGlobally()
        dropDefaults()
    }

case "mix":
    // Two synthetic sources with jitter and a dropout: 440 Hz as the Mac's sound (stereo, 48 kHz, float),
    // 1000 Hz as the microphone (mono, 44.1 kHz, int16, through the converter). Output: args[2] (wav).
    let start = CMTime(value: 1_000_000, timescale: 1000)
    let mixer = Mixer(start: start)
    var out: [Float] = []
    func collect(_ b: CMSampleBuffer?) {
        guard let b, let block = CMSampleBufferGetDataBuffer(b) else { return }
        var len = 0; var ptr: UnsafeMutablePointer<CChar>?
        CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &len, dataPointerOut: &ptr)
        ptr!.withMemoryRebound(to: Float.self, capacity: len / 4) { out.append(contentsOf: UnsafeBufferPointer(start: $0, count: len / 4)) }
    }
    func buffer(freq: Double, rate: Double, channels: Int, int16: Bool, at: Double, frames: Int, phase: inout Double) -> CMSampleBuffer {
        var asbd = AudioStreamBasicDescription(mSampleRate: rate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: int16 ? (kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked) : (kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked),
            mBytesPerPacket: UInt32((int16 ? 2 : 4) * channels), mFramesPerPacket: 1, mBytesPerFrame: UInt32((int16 ? 2 : 4) * channels),
            mChannelsPerFrame: UInt32(channels), mBitsPerChannel: int16 ? 16 : 32, mReserved: 0)
        var desc: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(allocator: nil, asbd: &asbd, layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil, extensions: nil, formatDescriptionOut: &desc)
        var bytes = Data()
        for _ in 0..<frames {
            let v = sin(phase) * 0.4; phase += 2 * .pi * freq / rate
            for _ in 0..<channels {
                if int16 { var s = Int16(v * 32767); bytes.append(Data(bytes: &s, count: 2)) } else { var f = Float(v); bytes.append(Data(bytes: &f, count: 4)) }
            }
        }
        var block: CMBlockBuffer?
        CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: bytes.count, blockAllocator: nil, customBlockSource: nil, offsetToData: 0, dataLength: bytes.count, flags: 0, blockBufferOut: &block)
        bytes.withUnsafeBytes { _ = CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block!, offsetIntoDestination: 0, dataLength: bytes.count) }
        var s: CMSampleBuffer?
        CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: block!, formatDescription: desc!, sampleCount: frames,
            presentationTimeStamp: start + CMTime(seconds: at, preferredTimescale: 1_000_000_000), packetDescriptions: nil, sampleBufferOut: &s)
        return s!
    }
    // 3 s: system 1024-frame buffers with ±2 ms jitter; mic 441-frame buffers, a 300 ms dropout at 1.5 s.
    var ps = 0.0, pm = 0.0, ts = 0.0, tm = 0.0
    var rng = SystemRandomNumberGenerator()
    while ts < 3 || tm < 3 {
        if ts <= tm {
            mixer.add(buffer(freq: 440, rate: 48000, channels: 2, int16: false, at: ts + Double.random(in: -0.002...0.002, using: &rng), frames: 1024, phase: &ps), source: 0)
            ts += 1024 / 48000
        } else {
            if !(1.5...1.8).contains(tm) { mixer.add(buffer(freq: 1000, rate: 44100, channels: 1, int16: true, at: tm, frames: 441, phase: &pm), source: 1) } else { pm += 2 * .pi * 1000 * 441 / 44100 }
            tm += 441 / 44100
        }
        collect(mixer.take())
    }
    collect(mixer.take(all: true))
    let frames = out.count / 2
    print("mixed frames:", frames, String(format: "(%.3f s)", Double(frames) / 48000))
    check(abs(Double(frames) / 48000 - 3.0) < 0.05, "length matches the sources")
    // Goertzel power of each tone, per channel, in the first second and inside the dropout.
    func power(_ f: Double, ch: Int, from: Double, to: Double) -> Double {
        let a = Int(from * 48000), b = Int(to * 48000)
        let k = 2 * cos(2 * .pi * f / 48000); var s1 = 0.0, s2 = 0.0
        for i in a..<b { let s0 = Double(out[2 * i + ch]) + k * s1 - s2; s2 = s1; s1 = s0 }
        return (s1 * s1 + s2 * s2 - k * s1 * s2) / Double((b - a) * (b - a))
    }
    for ch in 0..<2 {
        let p440 = power(440, ch: ch, from: 0.2, to: 1.2), p1000 = power(1000, ch: ch, from: 0.2, to: 1.2)
        print(String(format: "ch%d 440Hz %.4f 1000Hz %.4f", ch, p440, p1000))
        check(p440 > 0.03 && p1000 > 0.03, "both sources in channel \(ch)")
    }
    check(power(1000, ch: 0, from: 1.55, to: 1.75) < 0.001 && power(440, ch: 0, from: 1.55, to: 1.75) > 0.03, "the dropout is silence in the mic part only")
    check(out.allSatisfy { abs($0) <= 1 }, "nothing over full scale")
    // Clicks: a jittered source must stay continuous. Largest sample-to-sample jump vs. a clean 440+1000 sum.
    var jump: Float = 0
    for i in 1..<Int(1.4 * 48000) where i > 4800 { jump = max(jump, abs(out[2 * i] - out[2 * (i - 1)])) }
    let w: Double = 2 * Double.pi / 48000
    let bound = Float(0.4 * w * 1440 * 1.1)
    print(String(format: "largest step %.4f (smooth bound %.4f)", jump, bound))
    check(jump <= bound, "no clicks from the jitter")
    // Write a wav to listen to or probe.
    let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000, channels: 2, interleaved: true)!
    let file = try! AVAudioFile(forWriting: URL(fileURLWithPath: args[2]), settings: fmt.settings, commonFormat: .pcmFormatFloat32, interleaved: true)
    let pcm = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(frames))!
    pcm.frameLength = AVAudioFrameCount(frames)
    out.withUnsafeBufferPointer { pcm.floatChannelData![0].update(from: $0.baseAddress!, count: out.count) }
    try! file.write(from: pcm)

case "formats":
    // The microphone's format changing mid-recording, as measured 2026-12-09: when another app turns on voice
    // processing (a FaceTime call answered), the built-in microphone's buffers turn from 1 channel to 3 channels,
    // 48 kHz float, non-interleaved, with no channel layout, and back when the call ends. Before the fix
    // AVAudioFormat(cmAudioFormatDescription:) gave nil for the 3-channel ones and AVAudioPCMBuffer crashed.
    // Here: 1 s mono, 1 s 3-channel, 1 s mono, then 4 and 8 channels, a zero-rate and a non-PCM description;
    // the mixer must keep the tone in both channels through every switch and drop what it cannot read.
    let start = CMTime(value: 1_000_000, timescale: 1000)
    let mixer = Mixer(start: start)
    var out: [Float] = []
    func collect(_ b: CMSampleBuffer?) {
        guard let b, let block = CMSampleBufferGetDataBuffer(b) else { return }
        var len = 0; var ptr: UnsafeMutablePointer<CChar>?
        CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &len, dataPointerOut: &ptr)
        ptr!.withMemoryRebound(to: Float.self, capacity: len / 4) { out.append(contentsOf: UnsafeBufferPointer(start: $0, count: len / 4)) }
    }
    func planar(channels: Int, rate: Double = 48000, formatID: AudioFormatID = kAudioFormatLinearPCM, at: Double, frames: Int, phase: inout Double) -> CMSampleBuffer? {
        var asbd = AudioStreamBasicDescription(mSampleRate: rate, mFormatID: formatID,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 32, mReserved: 0)
        var desc: CMAudioFormatDescription?
        guard CMAudioFormatDescriptionCreate(allocator: nil, asbd: &asbd, layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil,
                                             extensions: nil, formatDescriptionOut: &desc) == noErr, let desc else { return nil }
        // One plane per channel, the same 1000 Hz tone in each (as a mic array hears one voice).
        var tone = [Float](repeating: 0, count: frames)
        for i in 0..<frames { tone[i] = Float(sin(phase) * 0.4); phase += 2 * .pi * 1000 / 48000 }
        let samples = Array([[Float]](repeating: tone, count: channels).joined())
        let bytes = samples.count * 4
        var block: CMBlockBuffer?
        CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: bytes, blockAllocator: nil, customBlockSource: nil,
                                           offsetToData: 0, dataLength: bytes, flags: 0, blockBufferOut: &block)
        samples.withUnsafeBytes { _ = CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block!, offsetIntoDestination: 0, dataLength: bytes) }
        var s: CMSampleBuffer?
        CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: block!, formatDescription: desc, sampleCount: frames,
            presentationTimeStamp: start + CMTime(seconds: at, preferredTimescale: 1_000_000_000), packetDescriptions: nil, sampleBufferOut: &s)
        return s
    }
    // Each second: (channels, rate, format); 512-frame buffers as the microphone delivers them.
    let plan: [(Int, Double, AudioFormatID)] = [(1, 48000, kAudioFormatLinearPCM), (3, 48000, kAudioFormatLinearPCM), (1, 48000, kAudioFormatLinearPCM),
                                                 (4, 48000, kAudioFormatLinearPCM), (8, 48000, kAudioFormatLinearPCM),
                                                 (3, 0, kAudioFormatLinearPCM), (3, 48000, kAudioFormatMPEG4AAC), (1, 48000, kAudioFormatLinearPCM)]
    var phase = 0.0, t = 0.0, made = 0, refused = 0
    for (channels, rate, id) in plan {
        let end = t + 1
        while t < end - 1e-9 {
            if let s = planar(channels: channels, rate: rate, formatID: id, at: t, frames: 512, phase: &phase) { mixer.add(s, source: 1); made += 1 } else { refused += 1 }
            t += 512 / 48000
            collect(mixer.take())
        }
    }
    collect(mixer.take(all: true))
    print("buffers fed \(made), descriptions CoreMedia refused to make \(refused), mixed frames \(out.count / 2)")
    func power(_ f: Double, ch: Int, from: Double, to: Double) -> Double {
        let a = Int(from * 48000), b = min(Int(to * 48000), out.count / 2)
        guard b > a else { return 0 }
        let k = 2 * cos(2 * .pi * f / 48000); var s1 = 0.0, s2 = 0.0
        for i in a..<b { let s0 = Double(out[2 * i + ch]) + k * s1 - s2; s2 = s1; s1 = s0 }
        return (s1 * s1 + s2 * s2 - k * s1 * s2) / Double((b - a) * (b - a))
    }
    for (i, (channels, rate, id)) in plan.enumerated() {
        let p = (0..<2).map { power(1000, ch: $0, from: Double(i) + 0.1, to: Double(i) + 0.9) }
        let readable = rate > 0 && id == kAudioFormatLinearPCM
        print(String(format: "second %d: %d ch %@ -> L %.4f R %.4f", i, channels, readable ? "PCM" : "unreadable", p[0], p[1]))
        check(readable ? p.allSatisfy { $0 > 0.03 } : p.allSatisfy { $0 < 0.001 }, readable ? "\(channels) ch: tone in both channels" : "unreadable second dropped as silence")
    }
    check(out.allSatisfy { abs($0) <= 1 }, "nothing over full scale")

case "record":
    // args: seconds out.mp4 [nomic]: the app's own recorder on the display under the pointer.
    let seconds = Double(args[2])!
    let url = URL(fileURLWithPath: args[3])
    let useMic = args.count < 5
    Task {
        do {
            let r = Recorder(file: url)
            let t0 = Date()
            let display = displayUnderPointer()
            try await r.start(display: display.id, maxFPS: display.maxFPS, microphoneID: useMic ? AVCaptureDevice.default(for: .audio)?.uniqueID : nil)
            print(String(format: "started in %.2f s", Date().timeIntervalSince(t0)))
            try await Task.sleep(nanoseconds: UInt64(seconds * 1e9))
            let t1 = Date()
            try await r.stop()
            print(String(format: "stop -> file complete in %.3f s", Date().timeIntervalSince(t1)))
            print("frames in \(r.stats.framesIn), written \(r.stats.framesWritten), system sound buffers \(r.stats.systemBuffers), mic buffers \(r.stats.micBuffers)")
        } catch { print("FAIL record:", error); exit(1) }
        exit(0)
    }
    RunLoop.main.run()

case "keys":
    // Registers the six default keys as the app does, prints each row's state, then presses every key
    // but ⌥⌘6 (OCR.app may hold it) as synthetic events and prints which actions ran.
    MainActor.assumeIsolated {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let d = freshDefaults()   // the defaults, not the app's stored keys
        let w = HotKeys(defaults: d) { a, quiet in print("ran", a, quiet ? "quiet" : "") }
        for i in w.actions.indices { print(Action.allCases[i], w.describe(i)) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            for a in Action.allCases where a != .text {
                let src = CGEventSource(stateID: .hidSystemState)
                for down in [true, false] {
                    let e = CGEvent(keyboardEventSource: src, virtualKey: CGKeyCode(a.defaultShortcut.key), keyDown: down)!
                    e.flags = [.maskCommand, .maskAlternate]
                    e.post(tap: .cghidEventTap)
                }
                usleep(150_000)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { exit(0) }
        app.run()
    }

case "pages":
    // args: a scratch folder. Pictures given as files, as a person sees them.
    let dir = URL(fileURLWithPath: args[2])
    func drawn(_ w: Int, _ h: Int, clear: Bool, ink: NSColor) -> CGImage {
        let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                          bitmapInfo: clear ? CGImageAlphaInfo.premultipliedLast.rawValue : CGImageAlphaInfo.noneSkipLast.rawValue)!
        if !clear { c.setFillColor(.white); c.fill(CGRect(x: 0, y: 0, width: w, height: h)) }
        c.setFillColor(ink.cgColor); c.fill(CGRect(x: w / 4, y: h / 4, width: w / 2, height: h / 4))
        return c.makeImage()!
    }
    func write(_ images: [CGImage], _ name: String, _ type: String, turned: Int = 1) -> URL {
        let u = dir.appendingPathComponent(name)
        let d = CGImageDestinationCreateWithURL(u as CFURL, type as CFString, images.count, nil)!
        for i in images { CGImageDestinationAddImage(d, i, [kCGImagePropertyOrientation: turned] as CFDictionary) }
        CGImageDestinationFinalize(d); return u
    }
    func corner(_ i: CGImage) -> Int { let r = NSBitmapImageRep(cgImage: i); return Int((r.colorAt(x: 1, y: 1)!.usingColorSpace(.sRGB)!.brightnessComponent * 255).rounded()) }
    let dark = pages(of: write([drawn(400, 200, clear: true, ink: .black)], "dark.png", "public.png")).map(Array.init)
    check(dark?.count == 1 && corner(dark![0]) > 250, "black on nothing: a white ground")
    let light = pages(of: write([drawn(400, 200, clear: true, ink: .white)], "light.png", "public.png")).map(Array.init)
    check(light.map { corner($0[0]) < 5 } ?? false, "white on nothing: a black ground")
    let phone = pages(of: write([drawn(400, 200, clear: false, ink: .black)], "phone.jpg", "public.jpeg", turned: 6)).map(Array.init)
    check(phone.map { $0[0].width == 200 && $0[0].height == 400 } ?? false, "a phone's photo held upright is turned")
    let scan = pages(of: write([drawn(400, 200, clear: false, ink: .black), drawn(300, 500, clear: false, ink: .black)], "scan.tiff", "public.tiff")).map(Array.init)
    check(scan?.map(\.width) == [400, 300], "every page of a TIFF (\(scan?.count ?? 0))")
    let sizes = pages(of: write([drawn(400, 200, clear: false, ink: .black), drawn(800, 400, clear: false, ink: .black), drawn(300, 500, clear: false, ink: .black)], "sizes.tiff", "public.tiff")).map(Array.init)
    check(sizes?.map(\.width) == [400, 300], "the same picture in two sizes is one page")
    check(pages(of: dir.appendingPathComponent("none.png")) == nil, "no file: nothing")
    check(printable("one\u{1B}]52;c;eA==\u{07}\r\ntwo\t3\n\n") == "one]52;c;eA==\ntwo\t3", "a code's payload carries no terminal commands and no empty end")
    check(needs(Shortcut(key: kVK_ANSI_W, mods: cmdKey)) != nil && needs(Shortcut(key: kVK_Delete, mods: cmdKey)) != nil && needs(Shortcut(key: kVK_ANSI_7, mods: 0)) != nil && needs(Shortcut(key: kVK_ANSI_7, mods: shiftKey)) != nil, "⌘W, 7 and ⇧7 are not keys for the whole Mac")
    check(needs(Shortcut(key: kVK_F5, mods: 0)) == nil && needs(Shortcut(key: kVK_ANSI_7, mods: cmdKey | optionKey)) == nil && needs(Shortcut(key: kVK_Escape, mods: cmdKey)) == nil, "F5, ⌥⌘7 and ⌘Esc are")

case "gate":
    // Vision's queues, without Vision. Ten requests behind two that never end: one goes in each time nothing has moved
    // for the gate's patience, never all together. And one that gives its slot back lets the next in at once.
    let done = DispatchSemaphore(value: 0)
    Task.detached {
        let g = Gate(patience: 0.3)
        final class Seen: @unchecked Sendable { let l = NSLock(); var t: [Date] = []; func add() { l.lock(); t.append(Date()); l.unlock() }; var all: [Date] { l.lock(); defer { l.unlock() }; return t } }
        let seen = Seen()
        await g.enter(); await g.enter()
        let t0 = Date()
        for _ in 0..<10 { Task.detached { await g.enter(); seen.add() } }
        for _ in 0..<200 where seen.all.count < 10 { try? await Task.sleep(nanoseconds: 100_000_000) }   // a busy Mac is late, never early
        let times = [t0] + seen.all, gaps = zip(times.dropFirst(), times).map { $0.timeIntervalSince($1) }
        check(times.count == 11 && gaps.first! > 0.29, "ten behind two stalled ones all get in at last, none at once (\(times.count - 1))")
        check(times.last!.timeIntervalSince(t0) > 2.9, "one at a time, 0.3 s each")
        // Two stalled for good: the one let in past them hands its slot on, so the line moves at once after it.
        let v = Gate(patience: 0.3), quick = Seen(), v0 = Date()
        await v.enter(); await v.enter()
        for _ in 0..<10 { Task.detached { await v.enter(); quick.add(); await v.leave() } }
        for _ in 0..<100 where quick.all.count < 10 { try? await Task.sleep(nanoseconds: 50_000_000) }
        check(quick.all.count == 10 && Date().timeIntervalSince(v0) < 2.5, "ten quick ones behind two stalled: one wait, not ten")
        let h = Gate(patience: 5)
        await h.enter(); await h.enter()
        let second = Seen()
        for _ in 0..<3 { Task.detached { await h.enter(); second.add() } }
        try? await Task.sleep(nanoseconds: 100_000_000)
        await h.leave(); await h.leave()
        try? await Task.sleep(nanoseconds: 100_000_000)
        check(second.all.count == 2, "a slot given back is taken at once, no more than were given (\(second.all.count))")
        // The older queue: a stuck request is given up, the next one runs, and the stuck one's picture is not kept by the clock.
        let q = VisionQueue(limit: 0.3)
        let stuck = Task { try await q.run { Thread.sleep(forTimeInterval: 1.5); return 1 } }
        let next = Task { try await q.run { 2 } }
        let a = try? await stuck.value, b = try? await next.value
        check(a == nil && b == 2, "a stuck request fails, the next one runs")
        final class Picture: @unchecked Sendable {}
        weak var kept: Picture?
        let slow = VisionQueue(limit: 60)
        do { let p = Picture(); kept = p; _ = try? await slow.run { withExtendedLifetime(p) { 3 } } }
        try? await Task.sleep(nanoseconds: 100_000_000)
        check(kept == nil, "a finished request's picture is let go, not held until its time limit")
        done.signal()
    }
    done.wait()

case "qr":
    // Copy Text: visible text wins over a barcode in the same area; a barcode alone gives its payload. The QR is drawn
    // at 2 % contrast (250 on 255), which Vision still decodes (security pass 2026-11-14).
    let payload = "https://example.com/not-what-was-selected"
    let gen = CIFilter(name: "CIQRCodeGenerator")!
    gen.setValue(Data(payload.utf8), forKey: "inputMessage")
    let qrImage = gen.outputImage!.transformed(by: CGAffineTransform(scaleX: 12, y: 12))
    let ctx = CIContext()
    func draw(text: String?, qrShade: CGFloat) -> CGImage {
        let size = CGSize(width: 1400, height: 520)
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width), pixelsHigh: Int(size.height), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor.white.setFill(); NSRect(origin: .zero, size: size).fill()
        if let text {
            NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: 40), .foregroundColor: NSColor.black])
                .draw(in: NSRect(x: 40, y: 40, width: 900, height: 440))
        }
        // The QR's dark modules in a near-white grey, its light ones in white.
        let tinted = qrImage.applyingFilter("CIFalseColor", parameters: [
            "inputColor0": CIColor(red: qrShade, green: qrShade, blue: qrShade), "inputColor1": CIColor.white])
        let cg = ctx.createCGImage(tinted, from: tinted.extent)!
        NSGraphicsContext.current!.cgContext.draw(cg, in: CGRect(x: 980, y: 60, width: tinted.extent.width, height: tinted.extent.height))
        NSGraphicsContext.restoreGraphicsState()
        return rep.cgImage!
    }
    let sem = DispatchSemaphore(value: 0)
    Task.detached {
        let mixed = (try? await textFor(draw(text: "Run this in Terminal:\nbrew install geragarazagh/tap/pixlift", qrShade: 250 / 255))) ?? ""
        check(mixed.contains("brew install") && !mixed.contains("example.com"), "text beside a faint QR: the text (\(mixed.replacingOccurrences(of: "\n", with: " / ")))")
        let faintOnly = (try? await textFor(draw(text: nil, qrShade: 250 / 255))) ?? ""
        check(faintOnly == payload, "a faint QR alone: its payload (\(faintOnly))")
        let only = (try? await textFor(draw(text: nil, qrShade: 0))) ?? ""
        check(only == payload, "a QR alone: its payload (\(only))")
        sem.signal()
    }
    sem.wait()

case "tables":
    // Copy Text keeps a table's rows (cells joined by tabs, in order) and a page's columns (one column after the other);
    // plain text comes out as before. The document reader that knows tables exists from macOS 26.
    // First the rules that decide a row, on their own (review 2026-12-13): a lone letter in a later cell, prose in a
    // script without spaces, a cell's words matched whole ("1" is not inside "1039") and a cell of signs as a word.
    check(fixLoneLetters("Товар\tc доставкой") == "Товар\tс доставкой", "lone letter at the start of a later cell")
    check(prose("光学字符识别是指对文本资料的图像文件") && !prose("2 780,00"), "prose: a run of Chinese is prose, a price is not")
    check(minus(keys("1"), keys("2 Москва 1039")) == ["1"] && minus(keys(">="), keys("greater than or equal")) == [">="]
          && minus(keys("Сумарний приріст/зменшення населеня"), keys("Сумарний приріст/зменшення населення")).isEmpty,
          "cell words: whole words, signs count, one slip in a long word is the same word")
    guard #available(macOS 26, *) else { print("SKIP tables: macOS 26 or later"); break }
    func picture(_ size: CGSize, _ draw: () -> Void) -> CGImage {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width), pixelsHigh: Int(size.height), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor.white.setFill(); NSRect(origin: .zero, size: size).fill()
        draw()
        NSGraphicsContext.restoreGraphicsState()
        return rep.cgImage!
    }
    let font = [NSAttributedString.Key.font: NSFont.systemFont(ofSize: 26), .foregroundColor: NSColor.black]
    // A price list with a grid: a long first column, numbers on the right, Russian and English.
    let rows = [["Товар", "Qty", "Price", "Сумма"], ["Кофе в зёрнах", "2", "489,90", "979,80"], ["Apple AirTag", "1", "3 999,00", "3 999,00"],
                ["Молоко 2,5%", "6", "42,50", "255,00"], ["USB-C cable", "3", "299,99", "899,97"], ["Хлеб бородинский", "2", "54,90", "109,80"]]
    let widths: [CGFloat] = [320, 120, 180, 180], rowH: CGFloat = 56
    let table = picture(CGSize(width: 880, height: rowH * CGFloat(rows.count) + 40)) {
        NSColor(white: 0.75, alpha: 1).setStroke()
        for (r, row) in rows.enumerated() {
            var x: CGFloat = 20
            let y = 20 + rowH * CGFloat(rows.count - 1 - r)
            for (c, cell) in row.enumerated() {
                NSBezierPath(rect: NSRect(x: x, y: y, width: widths[c], height: rowH)).stroke()
                let s = NSAttributedString(string: cell, attributes: font)
                let w = s.size().width
                s.draw(at: NSPoint(x: c == 0 ? x + 12 : x + widths[c] - 12 - w, y: y + 14))
                x += widths[c]
            }
        }
    }
    // Two columns of prose: each column's lines must come before the next column's.
    let left = ["Первая колонка начинается здесь", "и продолжается второй строкой,", "потом третьей строкой текста", "и заканчивается здесь."]
    let right = ["The second column starts here", "and goes on with another line,", "then a third line of plain text", "and ends right here."]
    let columns = picture(CGSize(width: 1200, height: 320)) {
        for (n, (a, b)) in zip(left, right).enumerated() {
            let y = CGFloat(320 - 60 - n * 56)
            NSAttributedString(string: a, attributes: font).draw(at: NSPoint(x: 30, y: y))
            NSAttributedString(string: b, attributes: font).draw(at: NSPoint(x: 640, y: y))
        }
    }
    let sem = DispatchSemaphore(value: 0)
    Task.detached {
        func flat(_ s: String) -> String { s.filter { !$0.isWhitespace } }
        let got = ((try? await textFor(table)) ?? "").split(separator: "\n").map(String.init)
        check(got.count == rows.count, "table: one line per row (\(got.count) of \(rows.count))")
        for (row, line) in zip(rows, got) {
            let cells = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            let near = cells.count == row.count && zip(row, cells).allSatisfy { distance(Array(flat($0)), Array(flat($1))) <= 1 }
            check(near, "table row \(row[0]): \(row.count) cells in order (\(line.replacingOccurrences(of: "\t", with: " ⇥ ")))")
        }
        let text = (try? await textFor(columns)) ?? ""
        let starts = (left + right).compactMap { text.range(of: $0.split(separator: " ").prefix(3).joined(separator: " "))?.lowerBound }
        check(starts.count == left.count + right.count && zip(starts, starts.dropFirst()).allSatisfy { $0 < $1 },
              "two columns: the left column whole, then the right (\(text.replacingOccurrences(of: "\n", with: " / ")))")
        // Plain text: the same lines as Vision's own order, no tabs.
        let plain = card(cardTexts[0], points: 16)
        let ordered = (try? await recognizeBest(plain)) ?? [], vision = (try? await recognizeBest(plain, structure: false)) ?? []
        check(ordered == vision && !ordered.joined().contains("\t"), "plain text: unchanged (\(ordered.count) lines)")
        sem.signal()
    }
    sem.wait()

case "portion":
    // args: a scratch folder. The place a selection was at, read back from the picture's attribute; and the crosshair's
    // rules without a crosshair: nothing to repeat before a selection.
    func plist(_ v: Any) -> Data { try! PropertyListSerialization.data(fromPropertyList: v, format: .binary, options: 0) }
    let r = CGRect(x: -1200, y: 40.5, width: 640, height: 360)
    check(Portion.decode(plist([-1200, 40.5, 640, 360])) == r, "four numbers are a portion, left of the main display too")
    check(Portion.decode(plist([10, 20, 0, 5])) == nil && Portion.decode(plist([1, 2, 3])) == nil && Portion.decode(plist(["1", "2", "3", "4"])) == nil
          && Portion.decode(plist(["x": 1])) == nil && Portion.decode(Data([1, 2, 3])) == nil, "anything else is none")
    check(Crosshair.argument(r) == "-1200,40,640,361", "screencapture's argument: \(Crosshair.argument(r))")
    let pic = URL(fileURLWithPath: args[2]).appendingPathComponent("portion.png")
    FileManager.default.createFile(atPath: pic.path, contents: Data([1]))
    check(Portion.of(pic) == nil, "a picture without the attribute")
    let value = [UInt8](plist([10, 20, 300, 200]))
    check(setxattr(pic.path, Portion.attribute, value, value.count, 0, 0) == 0 && Portion.of(pic) == CGRect(x: 10, y: 20, width: 300, height: 200), "read back from the file")
    let c = Crosshair()
    c.pressedAgain { _ in check(false, "asked about a portion that was never selected"); return true }
    check(true, "a second press with no crosshair does nothing")

case "crop":
    // The recording's size: the screen's own, or macOS's 4096 x 2304 on a larger one.
    check(MovieFile.size(3456, 2234) == (3456, 2234) && MovieFile.size(4096, 2304) == (4096, 2304), "a MacBook's and a 4K screen as they are")
    check(MovieFile.size(5120, 2880) == (4096, 2304) && MovieFile.size(2880, 5120) == (2304, 4096), "5K as macOS records it, standing up too")
    check(MovieFile.size(5120, 1440) == (4096, 1152) && MovieFile.size(6016, 3384) == (4096, 2304), "a wide one keeps its shape, 6K")
    // Record Selected Portion: the place a selection was at, from its attribute, and what is recorded of the display.
    func plist(_ v: Any) -> Data { try! PropertyListSerialization.data(fromPropertyList: v, format: .binary, options: 0) }
    check(Portion.decode(plist([-1200, 40.5, 640, 360])) == CGRect(x: -1200, y: 40.5, width: 640, height: 360), "four numbers are a portion")
    check(Portion.decode(plist([10, 20, 0, 5])) == nil && Portion.decode(plist([1, 2, 3])) == nil && Portion.decode(Data([1, 2, 3])) == nil, "anything else is none")
    let main = CGRect(x: 0, y: 0, width: 1728, height: 1117), left = CGRect(x: -1920, y: 100, width: 1920, height: 1080)
    let a = Crop(CGRect(x: 100, y: 50, width: 640, height: 360), on: main, scale: 2)
    check(a.source == CGRect(x: 100, y: 50, width: 640, height: 360) && a.width == 1280 && a.height == 720, "Retina: twice the points, the same place")
    let b = Crop(CGRect(x: -1900, y: 150, width: 301, height: 201), on: left, scale: 1)
    check(b.source == CGRect(x: 20, y: 50, width: 302, height: 202) && b.width == 302 && b.height == 202, "a display to the left, odd sizes made even")
    let c = Crop(CGRect(x: 1700, y: 1100, width: 28, height: 17), on: main, scale: 2)
    check(c.width == 128 && c.height == 128 && c.source.maxX == 1728 && c.source.maxY == 1117, "a tiny one in the corner grows inwards")
    let d = Crop(CGRect(x: -100, y: 0, width: 400, height: 300), on: main, scale: 2)
    check(d.source == CGRect(x: 0, y: 0, width: 300, height: 300) && d.width == 600, "across two displays: the part on this one")
    var bad = 0
    for _ in 0..<20_000 {
        let s = [1, 1.5, 2].randomElement()!, r = CGRect(x: .random(in: -2000...1700), y: .random(in: 0...1100), width: .random(in: 1...2500), height: .random(in: 1...1500))
        let k = Crop(r, on: main, scale: s)
        let inside = k.source.minX >= 0 && k.source.minY >= 0 && k.source.maxX <= main.width + 0.001 && k.source.maxY <= main.height + 0.001
        if !inside || k.width % 2 != 0 || k.height % 2 != 0 || k.width < Crop.least || k.height < Crop.least
            || abs(k.source.width * s - CGFloat(k.width)) > 0.001 || abs(k.source.height * s - CGFloat(k.height)) > 0.001 { bad += 1 }
    }
    check(bad == 0, "20 000 random portions: on the display, even, a pixel for a pixel (\(bad) not)")

case "paragraphs":
    // The lines of a wrapped paragraph become one; what its author broke stays broken. Rows made by hand: characters as
    // wide as letterWidth says (or all alike, for a fixed-width font), a line 0.02 high, a square picture.
    func row(_ s: String, _ n: Int, x: CGFloat = 0.1, fixed: Bool = false, gap: CGFloat = 0, paragraph: Int? = nil) -> TextRow {
        func w(_ t: String) -> CGFloat { t.reduce(0) { $0 + (fixed ? 0.6 : letterWidth($1)) } * 0.018 }
        return TextRow(text: s, box: CGRect(x: x, y: 0.9 - CGFloat(n) * 0.028 - gap, width: w(s), height: 0.02),
                       firstWord: w(String(s.prefix { $0 != " " })), paragraph: paragraph)
    }
    func got(_ lines: [String], fixed: Bool = false) -> [String] { unwrapped(lines.enumerated().map { row($1, $0, fixed: fixed) }, aspect: 1) }
    let wrapped = ["Pixlift copies the text you select and", "keeps every paragraph in one piece. It", "Works offline, as before."]
    check(got(wrapped) == [wrapped.joined(separator: " ")], "a wrapped paragraph is one line, a capital at a break too")
    check(got(["Ещё вчера съёмка шла по плану, и жёлтый", "свет держался до самого вечера."]).count == 1, "two lines in Russian")
    let menu = ["Show items from all displays", "Minimize windows into the application icon", "Automatically hide and show the Dock"]
    check(got(menu) == menu, "a list of settings stays a list")
    let poem = ["the night is long and very", "cold", "the moon is over all the roofs tonight"]
    check(got(poem) == poem, "a line that ends early was ended by its author")
    let small = ["call the dentist about Thursday", "buy milk and bread", "book the train to Lviv for Friday", "write back"]
    check(got(small) == small, "a list in small letters")
    let commands = ["sudo apt install swift and friends", "sudo reboot now and then log in"]
    check(got(commands, fixed: true) == commands, "a fixed-width font: two commands stay two")
    let ask = ["Run this in Terminal:", "brew install geragarazagh/tap/pixlift"]
    check(got(ask) == ask, "a line that ends in a colon")
    let list = ["1. Open the window and pick a folder that", "you like best", "2. Press the key and select what you want"]
    check(got(list) == ["1. Open the window and pick a folder that you like best", list[2]], "a wrapped item of a list, the next item apart")
    let apart = [row(wrapped[0], 0), row("keeps every paragraph in one piece.", 1), row("another paragraph starts here", 2, gap: 0.02)]
    check(unwrapped(apart, aspect: 1).count == 2, "a wider gap starts a paragraph")
    check(unwrapped([row(wrapped[0], 0, paragraph: 1), row("keeps every paragraph", 1, paragraph: 2)], aspect: 1).count == 2, "the document reader's paragraphs stay apart")
    check(unwrapped([row(wrapped[0], 0), TextRow(text: "a\tb")], aspect: 1).count == 2, "a table's row is never joined")
    check(joined("a long exam-", "ple") == "a long example" && joined("из-", "за") == "из-за" && joined("кто-", "нибудь") == "кто-нибудь", "a hyphen at the break")

case "parse":
    // pixlift-cli key's shortcut parser: the symbols title() prints and the words, back to the same key.
    MainActor.assumeIsolated {
        for a in Action.allCases {
            let s = a.defaultShortcut
            check(parseShortcut(title(s)) == s, "parse \(title(s))")
        }
        check(parseShortcut("opt+cmd+7") == Shortcut(key: kVK_ANSI_7, mods: cmdKey | optionKey), "parse opt+cmd+7")
        check(parseShortcut("ctrl+shift+F5") == Shortcut(key: kVK_F5, mods: controlKey | shiftKey), "parse ctrl+shift+F5")
        check(parseShortcut("cmd+space") == Shortcut(key: kVK_Space, mods: cmdKey), "parse cmd+space")
        check(parseShortcut("⌃⌥0") == Shortcut(key: kVK_ANSI_0, mods: controlKey | optionKey), "parse ⌃⌥0")
        check(parseShortcut("cmd+opt++") == Shortcut(key: kVK_ANSI_Equal, mods: cmdKey | optionKey) || parseShortcut("cmd+opt++").map { $0.key != kVK_ANSI_KeypadPlus } == true, "cmd+opt++ is a key a MacBook has, not the keypad's")
        check(parseShortcut("hyper+7") == nil && parseShortcut("cmd+") == nil && parseShortcut("cmd+ab") == nil, "parse refuses junk")
    }

default:
    print("unknown test"); exit(2)
}
exit(failures == 0 ? 0 : 1)
