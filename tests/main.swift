// Tests that need no click: run by ./test (compiles the app's sources with this file instead of main.swift).
// Never touches the general clipboard: every pasteboard here is a private named one. Only what guards a person's pictures and
// recordings or pins a fault that really happened.
import AppKit
import AVFoundation
import Carbon.HIToolbox

let args = CommandLine.arguments
nonisolated(unsafe) var failures = 0
// One defaults suite for every settings test, emptied before each use and deleted at the end: a suite per case left a
// plist per case and run in ~/Library/Preferences (removePersistentDomain empties a domain, its file stays).
let suite = "pixlift-tests-settings-\(getpid())"   // its own: groups run side by side read each other's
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

case "sweep":
    // args: a scratch folder. Recordings kept only for the clipboard: deleted once off the clipboard and an hour old.
    let dir = URL(fileURLWithPath: args[2]).appendingPathComponent("Clipboard")
    let d = freshDefaults()
    let pb = NSPasteboard(name: .init("pixlift-test-sweep-\(getpid())"))
    let files = ClipboardFiles(folder: dir, defaults: d, pasteboard: pb)
    files.discard = { try FileManager.default.removeItem(at: $0) }   // not into the person's Trash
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
        files.discard = { try fm.removeItem(at: $0) }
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

case "rules":
    // The faults of 2026-12-23 and 24 that need neither a screen nor a microphone.
    _ = spelling
    let halves = [("well-", "known fact", "well-known fact"), ("exam-", "ple of it", "example of it"), ("user-", "friendly", "user-friendly"),
                  ("бизнес-", "план готов", "бизнес-план готов"), ("север-", "ный ветер", "северный ветер"), ("из-", "за него", "из-за него")]
    for (a, b, want) in halves { let got = joined(a, b); check(got == want, "a hyphen at the break: \(got)") }
    // A microphone switched off gives buffers of nothing; one behind a noise gate is quiet between sentences, and before them.
    var dead = SilenceWatch(), said = 0
    for i in 0..<600 where dead.take(0, at: Double(i) / 10) { said += 1 }
    check(said == 1 && dead.silent, "a silent microphone is told once (\(said))")
    var gated = SilenceWatch(), wrong = 0
    for i in 0..<1800 where gated.take(i > 200 && i % 200 < 5 ? 0.2 : 0, at: Double(i) / 10) { wrong += 1 }
    check(wrong == 0 && !gated.silent, "a noise gate is no silence")
    check(gated.take(nil, at: 192) && !gated.take(nil, at: 193), "buffers that stop coming are told")
    var muted = SilenceWatch(), late3 = -1
    for i in 0..<4000 where muted.take(i < 100 ? 0.2 : 0, at: Double(i) / 10) { late3 = i }
    check(late3 == 1899, "muted in the middle: told after three minutes (\(late3))")
    // A call to macOS that never comes back is given up.
    let sem = DispatchSemaphore(value: 0), t0 = Date()
    nonisolated(unsafe) var gaveUp = false, late = 0
    Task.detached {
        do { _ = try await limited(0.3, "x", { try await Task.sleep(nanoseconds: 900_000_000); return 7 }, late: { late = $0 }) } catch { gaveUp = true }
        sem.signal()
    }
    sem.wait()
    check(gaveUp && Date().timeIntervalSince(t0) < 0.8, "a call that does not come back is given up"); usleep(900_000)
    check(late == 7, "and what comes after all is handed over")
    // A movie nothing plays in: the small go, a large one is not thrown away for good (here: only told apart).
    let junk = FileManager.default.temporaryDirectory.appendingPathComponent("rules-\(getpid()).mov")
    FileManager.default.createFile(atPath: junk.path, contents: Data(count: 1000))
    check(MovieFile.dropUnreadable(junk) == nil && !FileManager.default.fileExists(atPath: junk.path), "a movie of nothing goes")
    FileManager.default.createFile(atPath: junk.path, contents: Data(count: 2000))
    check(MovieFile.dropUnreadable(junk, limit: 1000, trash: { _ in throw CocoaError(.fileWriteNoPermission) })?.contains(junk.path) == true && FileManager.default.fileExists(atPath: junk.path), "a large one no Trash takes stays, and is told")
    try? FileManager.default.removeItem(at: junk)
    let fd = freshDefaults(), now = Date()
    Faults.add("old", "x", to: fd, now: now.addingTimeInterval(-8 * 86400)); for i in 0..<25 { Faults.add("n\(i)", "x", to: fd, now: now) }
    check(Faults.list(fd).count == 20 && Faults.list(fd).last?["title"] as? String == "n24", "a week of faults, twenty at most")
    Faults.add("lost", "where it lies", to: fd, now: now); for _ in 0..<30 { Faults.add("key", "refused", to: fd, now: now) }
    check(Faults.list(fd).contains { $0["title"] as? String == "lost" } && Faults.list(fd).last?["title"] as? String == "key", "the same fault again pushes no other out")
    Faults.add("key", "refused", to: fd, now: now.addingTimeInterval(-3 * 86400)); Faults.add("key", "refused", to: fd, now: now)
    check(Faults.list(fd).filter { $0["title"] as? String == "key" }.count == 2, "but another day's stays")
    dropDefaults()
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

case "recorder":
    // Records the screen for eight seconds: only in a test machine with Screen Recording allowed (not in ./test). A screen that
    // stands still has as much picture as sound, in the movie and in the MP4 made of it.
    let mov = MovieFile.temporary(), ended = DispatchSemaphore(value: 0)
    Task.detached {
        func lengths(_ u: URL) async -> (Double, Double) {
            let a = AVURLAsset(url: u)
            func end(_ t: AVMediaType) async -> Double { ((try? await a.loadTracks(withMediaType: t).first?.load(.timeRange))?.end.seconds) ?? 0 }
            return (await end(.video), await end(.audio))
        }
        do {
            let r = Recorder(file: mov), t0 = Date()
            _ = try await r.start(display: CGMainDisplayID())
            try await Task.sleep(nanoseconds: 8_000_000_000)
            try await r.stop()
            let ran = Date().timeIntervalSince(t0), (v, a) = await lengths(mov)
            check(v > 7 && a > 7 && v <= ran && abs(v - a) < 0.5, String(format: "picture %.2f s, sound %.2f s of %.2f", v, a, ran))
            let mp4 = try await MovieFile.mp4(from: mov), (v2, a2) = await lengths(mp4)
            check(abs(v2 - v) < 0.1 && abs(a2 - a) < 0.1, String(format: "the MP4: picture %.2f s, sound %.2f s", v2, a2))
            try? FileManager.default.removeItem(at: mp4)
        } catch { check(false, "\(error)") }
        try? FileManager.default.removeItem(at: mov)
        ended.signal()
    }
    while ended.wait(timeout: .now()) == .timedOut { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05)) }

default:
    print("unknown test"); exit(2)
}
exit(failures == 0 ? 0 : 1)
