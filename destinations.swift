// Where a capture goes (0.2): screenshots and recordings each have two settings, in the words of macOS's own Screenshot
// tool (screencaptureui's Options menu): «Save to» the Desktop, a folder picked with «Other Location…», or «None», and
// «Clipboard» on or off. One of the two always stays on for each kind, or the capture would go nowhere: this file
// refuses that pair whoever asks (`pixlift-cli save` / `clipboard` say so; the windowed edition greys the control).
//
// Defaults, measured 2026-11-14 on macOS 27.2 on a user that had never opened the Screenshot tool: its Options menu
// ticks Desktop for screenshots and for recordings, and a capture landed on the Desktop; no `location` key is written
// until a person picks another place. So a new person starts where macOS's own screenshots go, clipboard off:
// - The folder is taken from com.apple.screencapture once, at the first launch, so a person who sent macOS's screenshots
//   to a folder finds Pixlift's there too. macOS 27 keeps one place per kind (location-screenshot and
//   location-screenrecording, written together with target-screenshot and target-screenrecording; a missing location
//   there means the Desktop; 26.6 has neither key in screencapture or screencaptureui). macOS 13-26, and 27 before its
//   Screenshot tool was first opened, keep one `location` for both. A place that is not an existing folder means the
//   Desktop.
// - Screenshots set to Clipboard in macOS (target-screenshot or target = clipboard) start as clipboard on, not saved.
//   Recordings have no Clipboard target in macOS, so they always start saved.
// - After that the settings are Pixlift's own: a later change in macOS's tool does not move them.
// Upgrading from 0.1, which always saved to the Desktop and copied too, keeps exactly that (migrate()).
//
// The app is not sandboxed, so a folder is kept as a plain path: a security-scoped bookmark only matters inside the
// sandbox, and a path is what `defaults read` shows and `defaults write` can set.

import AppKit

enum Kind: String, CaseIterable { case shot, video }

enum Place: String { case desktop, folder, notSaved = "none" }   // "none": the stored value, as macOS's word

struct Destination: Equatable {
    var place: Place
    var folder: String? = nil   // the folder picked with Other Location…, remembered while the Desktop is chosen
    var clipboard: Bool
}

var desktop: URL { FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask)[0] }

func isFolder(_ path: String) -> Bool {
    var dir: ObjCBool = false
    return FileManager.default.fileExists(atPath: path, isDirectory: &dir) && dir.boolValue
}

final class Destinations {
    let d: UserDefaults
    init(_ d: UserDefaults = .standard) { self.d = d }

    private func key(_ k: Kind, _ name: String) -> String { "\(k.rawValue).\(name)" }

    /// macOS's own screenshot settings of this user, read once at the first launch.
    static func macOSPrefs() -> [String: Any] {
        let domain = "com.apple.screencapture" as CFString
        guard let keys = CFPreferencesCopyKeyList(domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) else { return [:] }
        return CFPreferencesCopyMultiple(keys, domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) as? [String: Any] ?? [:]
    }

    /// What macOS itself does with this kind of capture for this user (see the header).
    static func macOSDefault(_ k: Kind, _ prefs: [String: Any]) -> Destination {
        let name = k == .shot ? "screenshot" : "screenrecording"
        let split = prefs["target-\(name)"] != nil
        let target = (split ? prefs["target-\(name)"] : prefs["target"]) as? String
        if k == .shot && target == "clipboard" { return Destination(place: .notSaved, clipboard: true) }
        guard let raw = (split ? prefs["location-\(name)"] : prefs["location"]) as? String, !raw.isEmpty else {
            return Destination(place: .desktop, clipboard: false)
        }
        let path = URL(fileURLWithPath: (raw as NSString).expandingTildeInPath).standardizedFileURL.path
        if !isFolder(path) || path == desktop.standardizedFileURL.path { return Destination(place: .desktop, clipboard: false) }
        return Destination(place: .folder, folder: path, clipboard: false)
    }

    /// The first launch of 0.2 writes both kinds' settings once, so they never depend on a default again. Someone who ran
    /// 0.1 (it set `launched` on its first launch) keeps 0.1's behaviour: the Desktop and the clipboard, both. A new person
    /// gets macOS's own. Must run before the window sets `launched`.
    func migrate(macOS: @autoclosure () -> [String: Any]) {
        let upgrading = d.bool(forKey: "launched")
        for k in Kind.allCases where d.object(forKey: key(k, "saveTo")) == nil {
            write(k, upgrading ? Destination(place: .desktop, clipboard: true) : Self.macOSDefault(k, macOS()))
        }
    }

    func get(_ k: Kind) -> Destination {
        var place = Place(rawValue: d.string(forKey: key(k, "saveTo")) ?? "") ?? .desktop
        let folder = d.string(forKey: key(k, "folder"))
        if place == .folder && folder == nil { place = .desktop }
        var clipboard = d.bool(forKey: key(k, "clipboard"))
        if place == .notSaved && !clipboard { clipboard = true }   // a pair edited by hand: a capture is never lost
        return Destination(place: place, folder: folder, clipboard: clipboard)
    }

    /// False, and nothing changes, when the pair would neither save nor copy.
    @discardableResult func set(_ k: Kind, _ new: Destination) -> Bool {
        guard new.place != .notSaved || new.clipboard, new.place != .folder || new.folder != nil else { return false }
        write(k, new)
        return true
    }

    private func write(_ k: Kind, _ v: Destination) {
        d.set(v.place.rawValue, forKey: key(k, "saveTo"))
        if let f = v.folder { d.set(f, forKey: key(k, "folder")) } else { d.removeObject(forKey: key(k, "folder")) }
        d.set(v.clipboard, forKey: key(k, "clipboard"))
    }

    /// The folder a capture of this kind is saved to, nil when it is not saved. A picked folder that is gone (a disk
    /// unplugged, the folder deleted) gives the Desktop and its own path as `missing`, so the capture is kept and the
    /// person is told.
    func folder(_ k: Kind, desk: URL = desktop) -> (url: URL, missing: String?)? {
        let v = get(k)
        switch v.place {
        case .notSaved: return nil
        case .desktop: return (desk, nil)
        case .folder:
            guard let f = v.folder, isFolder(f) else { return (desk, v.folder) }
            return (URL(fileURLWithPath: f, isDirectory: true), nil)
        }
    }
}

// MARK: delivering a finished capture

/// What happened to a capture, and what the person must be told (nil when it went where the settings say).
struct Delivery {
    var file: URL?                                   // the saved file, or the clipboard-only recording
    var copied = false
    var problem: (title: String, details: String)?
}

/// Saves and copies a finished capture as its kind's settings say, and never loses it (coordinator's rule 2026-11-14):
/// a picked folder that is gone or refuses the file (no permission, disk full, read-only volume) gets the Desktop
/// instead; if the Desktop refuses it too, the capture goes to the clipboard, whatever the Clipboard switch says, and
/// the alert says where it went. A screenshot that is only copied goes as the picture and its file is deleted; a
/// recording that is only copied stays a file in the clipboard folder (ClipboardFiles). Throws only when even that fails.
/// `refused`: the picked folder's disk has already refused the file (MovieFile.bring), so it is not tried again. `copying`
/// false: something newer was copied while the file was on its way, and stays; the file is saved all the same.
func deliverCapture(_ temp: URL, _ kind: Kind, date: Date, ext: String, settings: Destinations, desk: URL = desktop,
                               clipboard: Clipboard, files: ClipboardFiles, refused: Error? = nil, copying: Bool = true) throws -> Delivery {
    var out = Delivery()
    let copy = settings.get(kind).clipboard && copying
    let notSaved = kind == .shot ? L("The screenshot was not saved") : L("The recording was not saved")
    var failures: [String] = []

    func toClipboardOnly() throws {
        if kind == .shot {
            clipboard.put(picture: try Data(contentsOf: temp))
            try? FileManager.default.removeItem(at: temp)
        } else {
            let file = try files.keep(temp, date: date, ext: ext, forGood: !failures.isEmpty)
            clipboard.put(file, picture: false)
            files.placed(file)
            out.file = file
        }
        out.copied = true
    }

    guard let (target, missing) = settings.folder(kind, desk: desk) else {
        try toClipboardOnly()
        return out
    }
    if let missing { failures.append("\(missing): \(L("not found"))") }
    var saved: URL?
    do {
        if let refused, missing == nil { throw refused }   // missing: the disk went away since, and `target` is the Desktop
        saved = try deliver(temp, to: target, date: date, ext: ext)
    } catch {
        failures.append("\(target.path): \(error.localizedDescription)")
        if target.standardizedFileURL.path != desk.standardizedFileURL.path {
            do { saved = try deliver(temp, to: desk, date: date, ext: ext) } catch {
                failures.append("\(desk.path): \(error.localizedDescription)")
            }
        }
    }
    let wanted = missing ?? (target.standardizedFileURL.path == desk.standardizedFileURL.path ? nil : target.path)
    let name = FileManager.default.displayName(atPath: wanted ?? desk.path)
    if let file = saved {
        out.file = file
        if copy { clipboard.put(file, picture: kind == .shot); out.copied = true }
        if !failures.isEmpty {
            let title = missing != nil ? String(format: L("The folder “%@” can’t be found."), name) : String(format: L("Couldn’t save to “%@”."), name)
            out.problem = (title, (failures + ["\(L("Saved to the Desktop:")) \(file.path)"]).joined(separator: "\n"))
        }
        return out
    }
    // Neither the folder nor the Desktop took it: the clipboard keeps it.
    try toClipboardOnly()
    out.problem = (notSaved, (failures + [L("Not saved, but copied to the clipboard.")] + (out.file.map { [$0.path] } ?? [])).joined(separator: "\n"))
    return out
}

// MARK: recordings that live only on the clipboard

// A recording set to Clipboard with «Save to: None» must still be a file: the clipboard carries a recording as its file
// URL, and the app it is pasted into reads that file, maybe later (a long upload, a clipboard manager's history). It
// lives in ~/Library/Caches/com.geragaraza.pixlift/Clipboard under the capture's own name, beside Vision's model, so
// it is in one removable place that `brew uninstall --zap` takes. Not $TMPDIR: macOS deletes what
// lies there unopened for three days, under a paste that may still come.
// Cleaning: a file goes an hour after it was first seen off the clipboard (the clipboard's change count moved on since
// Pixlift put it there). The hour covers a paste still being read when the clipboard moves on, so it runs from then and
// not from the recording's own time; the check runs at launch, after every capture and every hour. While it stays on the
// clipboard it stays on disk, quits and relaunches included (the count survives them; a restart empties the clipboard,
// and the count with it). It goes to the Trash, not for good: it is the only copy of the recording.
// A recording that was to be saved and that neither the folder nor the Desktop took is not one of these: it is the only
// copy of something the person wanted kept, so it goes to Movies, where macOS keeps movies and asks nobody for access, is
// never swept, and the alert says where.

final class ClipboardFiles {
    static let grace: TimeInterval = 3600
    let folder: URL
    let d: UserDefaults
    let pasteboard: NSPasteboard
    let unsaved: URL         // where a recording no place took stays for good
    private let key: String
    /// Tests delete instead: they are not to fill the person's Trash.
    var discard: (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }

    /// A test copy (`--pasteboard NAME`) has a folder and settings keys of its own: with the app's it compared the real
    /// recording against its own pasteboard's change count and deleted it from under the clipboard.
    init(folder: URL? = nil, unsaved: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Movies", isDirectory: true), defaults: UserDefaults = .standard, pasteboard: NSPasteboard) {
        let test = pasteboard.name != .general
        self.folder = folder ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(Bundle.main.bundleIdentifier ?? "com.geragaraza.pixlift").appendingPathComponent(test ? "Clipboard test" : "Clipboard")
        key = test ? "clipboardFile.test" : "clipboardFile"
        self.unsaved = unsaved
        d = defaults
        self.pasteboard = pasteboard
    }

    /// Moves a finished recording here under its own name; call `placed` once it is on the clipboard. `forGood`: it was
    /// to be saved and no place took it.
    func keep(_ temp: URL, date: Date, ext: String, forGood: Bool = false) throws -> URL {
        let folder = forGood ? unsaved : folder
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let dest = freeName(in: folder, for: date, ext: ext)
        try FileManager.default.moveItem(at: temp, to: dest)
        return dest
    }

    func placed(_ file: URL) {
        d.set(file.lastPathComponent, forKey: key)   // a name in this folder: paths may come back through /private
        d.set(pasteboard.changeCount, forKey: "\(key).count")
    }

    /// Into the Trash with what has been off the clipboard longer than the grace; the folder itself goes when empty.
    func sweep(now: Date = Date()) {
        let fm = FileManager.default
        let known = d.dictionary(forKey: "\(key).off") as? [String: Date] ?? [:]
        guard let files = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) else {
            if !known.isEmpty { d.removeObject(forKey: "\(key).off") }
            return
        }
        let onClipboard = d.integer(forKey: "\(key).count") == pasteboard.changeCount ? d.string(forKey: key) : nil
        var off: [String: Date] = [:]   // when each file was first seen off the clipboard
        for f in files where f.lastPathComponent != onClipboard {
            let since = min(known[f.lastPathComponent] ?? now, now)
            if now.timeIntervalSince(since) > Self.grace, (try? discard(f)) != nil { continue }
            off[f.lastPathComponent] = since
        }
        if off != known { d.set(off, forKey: "\(key).off") }
        if (try? fm.contentsOfDirectory(atPath: folder.path))?.isEmpty == true { try? fm.removeItem(at: folder) }
    }
}
