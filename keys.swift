// The hot keys, with no window: the windowed Pixlift's window.swift minus the window (github.com/geragarazagh/pixlift).
// Each action's key is stored in the app's defaults as `<action>.key` / `<action>.mods` (virtual key code and Carbon
// modifiers, the windowed edition's keys, so a switch between editions keeps them); `pixlift-cli key` writes them and
// asks the running app to register them again (keysChanged, below).
//
// - Hot keys are Carbon RegisterEventHotKey: no Accessibility permission. Stored as virtual key codes, physical keys,
//   so they work in every keyboard layout.
// - macOS does not report a key held by another app: RegisterEventHotKey answers noErr, and both apps then act on one
//   press (measured on 27.2.1 with two processes). The author's own single-function apps (OCR, #HEX) are known: while
//   one runs with the same key, that action's key stays off and `pixlift-cli keys` names it. Keys of other apps can't
//   be seen. macOS acts on its own keys before an app hears them, so only what reaches the app is checked.

import AppKit
import Carbon.HIToolbox

struct Shortcut: Equatable {
    var key: Int    // virtual key code
    var mods: Int   // Carbon modifiers: cmdKey, optionKey, controlKey, shiftKey
}

/// The author's apps that each do one of this app's jobs, and the keys they use unless changed.
private let siblings: [(id: String, name: String, shortcut: Shortcut)] = [
    ("com.geragaraza.ocr", "OCR", Shortcut(key: kVK_ANSI_6, mods: cmdKey | optionKey)),
    ("com.geragaraza.hex", "#HEX", Shortcut(key: kVK_ANSI_0, mods: cmdKey | optionKey))]

/// The name of a running sibling app holding this key, if any.
func heldBySibling(_ s: Shortcut) -> String? {
    for app in siblings where !NSRunningApplication.runningApplications(withBundleIdentifier: app.id).isEmpty {
        let key = CFPreferencesCopyAppValue("key" as CFString, app.id as CFString) as? Int
        let mods = CFPreferencesCopyAppValue("mods" as CFString, app.id as CFString) as? Int
        let theirs = key.map { Shortcut(key: $0, mods: mods ?? 0) } ?? app.shortcut
        if theirs == s { return app.name }
    }
    return nil
}

let functionKeys: [Int: String] = [
    kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5", kVK_F6: "F6", kVK_F7: "F7",
    kVK_F8: "F8", kVK_F9: "F9", kVK_F10: "F10", kVK_F11: "F11", kVK_F12: "F12", kVK_F13: "F13", kVK_F14: "F14",
    kVK_F15: "F15", kVK_F16: "F16", kVK_F17: "F17", kVK_F18: "F18", kVK_F19: "F19", kVK_F20: "F20"]

let namedKeys: [Int: String] = [
    kVK_LeftArrow: "←", kVK_RightArrow: "→", kVK_UpArrow: "↑", kVK_DownArrow: "↓", kVK_Home: "↖", kVK_End: "↘",
    kVK_PageUp: "⇞", kVK_PageDown: "⇟", kVK_ForwardDelete: "⌦", kVK_Delete: "⌫", kVK_Return: "↩", kVK_Tab: "⇥", kVK_Space: "Space", kVK_Escape: "Esc"]

/// The character a key types with no modifier, or with Shift, in the current ASCII-capable layout ("" when none).
private func keyChar(_ key: Int, shift: Bool = false) -> String {
    guard let source = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
          let raw = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return "" }
    let data = unsafeBitCast(raw, to: CFData.self)
    let layout = unsafeBitCast(CFDataGetBytePtr(data), to: UnsafePointer<UCKeyboardLayout>.self)
    var dead: UInt32 = 0, count = 0
    var chars = [UniChar](repeating: 0, count: 4)
    UCKeyTranslate(layout, UInt16(key), UInt16(kUCKeyActionDisplay), shift ? UInt32(shiftKey >> 8) : 0, UInt32(LMGetKbdType()),
                   OptionBits(kUCKeyTranslateNoDeadKeysBit), &dead, 4, &count, &chars)
    return String(utf16CodeUnits: chars, count: count)
}

// The Latin character of a key, whatever layout is on: a shortcut reads ⌘K, not ⌘Л.
private func keyName(_ key: Int) -> String {
    if let name = functionKeys[key] ?? namedKeys[key] { return name }
    let c = keyChar(key)
    return c.isEmpty ? "?" : c.uppercased()
}

func title(_ s: Shortcut) -> String {
    (s.mods & controlKey != 0 ? "⌃" : "") + (s.mods & optionKey != 0 ? "⌥" : "")
        + (s.mods & shiftKey != 0 ? "⇧" : "") + (s.mods & cmdKey != 0 ? "⌘" : "") + keyName(s.key)
}

/// A shortcut as typed in a terminal: the symbols title() prints («⌥⌘7»), or words joined by + («opt+cmd+7»,
/// «ctrl+shift+F5», «cmd+space»). The key is a character of the current ASCII-capable layout, F1-F20 or a named key.
func parseShortcut(_ text: String) -> Shortcut? {
    var mods = 0
    var rest = ""
    for ch in text {
        switch ch {
        case "⌃": mods |= controlKey
        case "⌥": mods |= optionKey
        case "⇧": mods |= shiftKey
        case "⌘": mods |= cmdKey
        default: rest.append(ch)
        }
    }
    var parts = rest.split(separator: "+", omittingEmptySubsequences: false).map { String($0) }
    if rest.hasSuffix("++") || rest == "+" { parts = Array(parts.dropLast(2)) + ["+"] }   // the + key itself
    guard let last = parts.popLast(), !last.isEmpty else { return nil }
    let words: [String: Int] = ["cmd": cmdKey, "command": cmdKey, "opt": optionKey, "option": optionKey, "alt": optionKey,
                                "ctrl": controlKey, "control": controlKey, "shift": shiftKey]
    for p in parts {
        guard let m = words[p.lowercased()] else { return nil }
        mods |= m
    }
    let lower = last.lowercased()
    if let f = functionKeys.first(where: { $0.value.lowercased() == lower }) { return Shortcut(key: f.key, mods: mods) }
    let names: [String: Int] = ["left": kVK_LeftArrow, "right": kVK_RightArrow, "up": kVK_UpArrow, "down": kVK_DownArrow,
                                "home": kVK_Home, "end": kVK_End, "pageup": kVK_PageUp, "pagedown": kVK_PageDown,
                                "forwarddelete": kVK_ForwardDelete, "delete": kVK_Delete, "backspace": kVK_Delete,
                                "return": kVK_Return, "enter": kVK_Return, "tab": kVK_Tab, "space": kVK_Space,
                                "esc": kVK_Escape, "escape": kVK_Escape]
    if let k = names[lower] ?? namedKeys.first(where: { $0.value.lowercased() == lower })?.key { return Shortcut(key: k, mods: mods) }
    guard last.count == 1 else { return nil }
    // Without Shift, then with it (the digits of a French keyboard, «+» of a US one); never the keypad's key, which types
    // the same character and which a MacBook does not have.
    let keypad = [kVK_ANSI_Keypad0, kVK_ANSI_Keypad1, kVK_ANSI_Keypad2, kVK_ANSI_Keypad3, kVK_ANSI_Keypad4, kVK_ANSI_Keypad5, kVK_ANSI_Keypad6,
                  kVK_ANSI_Keypad7, kVK_ANSI_Keypad8, kVK_ANSI_Keypad9, kVK_ANSI_KeypadPlus, kVK_ANSI_KeypadMinus, kVK_ANSI_KeypadMultiply,
                  kVK_ANSI_KeypadDivide, kVK_ANSI_KeypadDecimal, kVK_ANSI_KeypadEquals, kVK_ANSI_KeypadEnter, kVK_ANSI_KeypadClear]
    for shift in [false, true] {
        for k in 0..<128 where keyChar(k, shift: shift).lowercased() == lower && functionKeys[k] == nil && namedKeys[k] == nil && !keypad.contains(k) {
            return Shortcut(key: k, mods: mods)
        }
    }
    return nil
}

// Keys macOS lists as its own. Most never reach the app; the ones that do are named as a conflict.
func takenByMacOS(_ s: Shortcut) -> Bool {
    var list: Unmanaged<CFArray>?
    guard CopySymbolicHotKeys(&list) == noErr, let all = list?.takeRetainedValue() as? [[String: Any]] else { return false }
    let mask = cmdKey | optionKey | controlKey | shiftKey
    return all.contains {
        ($0[kHISymbolicHotKeyEnabled] as? Bool) == true && ($0[kHISymbolicHotKeyCode] as? Int) == s.key
            && (($0[kHISymbolicHotKeyModifiers] as? Int) ?? -1) & mask == s.mods
    }
}

/// The key stored for an action, or its default; a stored key that is none (a hand-edited or damaged value) gives the
/// default too: registering it would trap at launch.
func storedShortcut(_ a: Action, _ d: UserDefaults) -> Shortcut {
    guard d.object(forKey: "\(a.id).key") != nil else { return a.defaultShortcut }
    let s = Shortcut(key: d.integer(forKey: "\(a.id).key"), mods: d.integer(forKey: "\(a.id).mods"))
    guard (0...0x7F).contains(s.key), s.mods >= 0, s.mods & ~(cmdKey | optionKey | controlKey | shiftKey) == 0 else { return a.defaultShortcut }
    return needs(s) == nil || s.mods == cmdKey ? s : a.defaultShortcut   // a ⌘ key set before those were refused stays the person's
}

/// Why this cannot be a key for the whole Mac, nil when it can. A plain letter or Shift + letter would stop typing that
/// letter everywhere (F-keys type nothing); ⌘ alone with any other key is every app's own (⌘C, ⌘⌫, ⌘↩, ⌘←). ⌘Esc is the
/// default of Cancel Recording.
func needs(_ s: Shortcut) -> String? {
    if functionKeys[s.key] != nil { return nil }
    if s.mods & (cmdKey | optionKey | controlKey) == 0 { return L("Needs ⌘, ⌥ or ⌃") }
    if s.mods == cmdKey && s.key != kVK_Escape { return L("Needs ⌥, ⌃ or ⇧ too") }
    return nil
}

/// Whether macOS takes this key as a hot key: registered for a moment and let go. Used by `pixlift-cli key` before it
/// stores a key, as the window tried a recorded key before keeping it.
func registrable(_ s: Shortcut) -> Bool {
    var ref: EventHotKeyRef?
    let id = EventHotKeyID(signature: OSType(0x4B45_5954), id: 99)   // 'KEYT'
    guard RegisterEventHotKey(UInt32(s.key), UInt32(s.mods), id, GetEventDispatcherTarget(), 0, &ref) == noErr else { return false }
    if let ref { UnregisterEventHotKey(ref) }
    return true
}

/// Posted by `pixlift-cli key` after it stores a key: the running app registers every key again.
let keysChanged = Notification.Name("com.geragaraza.pixlift.cli.keys")

// The interface is in English only (2026-11-15): L() returns its English key.
func L(_ s: String) -> String { NSLocalizedString(s, comment: "") }

// Carbon's handler is a C function and can capture nothing.
private var onHotKey: ((UInt32) -> Void)?

/// A fault the windowed edition showed in an alert. With no window it is macOS's alert sound, unless `sound` is false (nothing
/// the person did a moment ago), and stands a week in `pixlift-cli status`: until 2026-12-24 it went to stderr alone, which
/// nobody reads of an app started by launchd, and a recording that had not begun was found out about after the meeting.
func report(_ title: String, _ details: String, copy: Bool = true, sound: Bool = true) {   // `copy`: the windowed edition's button
    FileHandle.standardError.write(Data("\(title)\n\(details)\n".utf8))
    Faults.add(title, details)
    if sound { NSSound.beep() }
}

/// The faults of the last seven days, twenty at most, newest last.
enum Faults {
    static let key = "faults"   // nosemgrep (the name of a settings key, not a secret)
    static func add(_ title: String, _ details: String, to d: UserDefaults = .standard, now: Date = Date()) {
        // The same again on one day takes the place of the last one: a key refused at every start pushed out where a lost recording lies.
        let others = list(d, now: now).filter { f in
            f["title"] as? String != title || f["details"] as? String != details || !Calendar.current.isDate(f["date"] as? Date ?? .distantPast, inSameDayAs: now)
        }
        d.set(Array((others + [["date": now, "title": title, "details": details]]).suffix(20)), forKey: key)
    }
    static func list(_ d: UserDefaults, now: Date = Date()) -> [[String: Any]] {
        (d.array(forKey: key) as? [[String: Any]] ?? []).filter { ($0["date"] as? Date).map { now.timeIntervalSince($0) < 7 * 86400 } ?? false }
    }
}

@MainActor final class HotKeys {
    let actions: [Action]
    let run: (Action, Bool) -> Void   // the action, and whether its key came with ⇧ (Action.hasQuiet)
    let d: UserDefaults
    var shortcuts: [Shortcut] = []
    var hotKeys: [EventHotKeyRef?]
    private var quietKeys: [EventHotKeyRef] = []   // the keys with ⇧ added, their ids from quietID
    private static let quietID = 100
    var holder: [String?]          // a sibling app holding the action's key
    var failed: [Bool]             // the action's key was refused
    /// A recording runs: the keys that exist only then (Action.onlyWhileRecording) are registered, and let go after.
    var recording = false {
        didSet { if recording != oldValue { for i in actions.indices where actions[i].onlyWhileRecording { register(i) } } }
    }

    init(_ actions: [Action] = Action.allCases, defaults: UserDefaults = .standard, run: @escaping (Action, Bool) -> Void) {
        self.actions = actions
        self.run = run
        d = defaults
        hotKeys = Array(repeating: nil, count: actions.count)
        holder = Array(repeating: nil, count: actions.count)
        failed = Array(repeating: false, count: actions.count)

        onHotKey = { [weak self] n in
            guard let self, n >= 1 else { return }
            if Int(n) > Self.quietID { self.run(self.actions[Int(n) - Self.quietID - 1], true); return }
            guard Int(n) <= self.actions.count else { return }
            let i = Int(n) - 1
            // Cancel Recording: the press is another app's when that app's recording started later (order.swift).
            if self.actions[i].onlyWhileRecording && !RecordingOrder.shared.isLatest(key: self.shortcuts[i].key, mods: self.shortcuts[i].mods) { return }
            self.run(self.actions[i], false)
        }
        var specs = [EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))]
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var id = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                              MemoryLayout<EventHotKeyID>.size, nil, &id)
            DispatchQueue.main.async { onHotKey?(id.id) }
            return noErr
        }, 1, &specs, nil, nil)

        // A sibling that quits frees its key, one that starts takes it.
        for n in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(forName: n, object: nil, queue: .main) { [weak self] note in
                let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                guard siblings.contains(where: { $0.id == app?.bundleIdentifier }) else { return }
                MainActor.assumeIsolated { self?.registerAll() }
            }
        }
        DistributedNotificationCenter.default().addObserver(forName: keysChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.registerAll() }
        }
        registerAll()
    }

    /// An action's state in words, as the window's row showed it.
    func describe(_ i: Int) -> String {
        if let h = holder[i] { return String(format: L("Used by %@"), h) }
        if failed[i] { return L("This shortcut can’t be used") }
        if actions[i].onlyWhileRecording && !recording { return title(shortcuts[i]) }
        return hotKeys[i] == nil ? L("None") : title(shortcuts[i])
    }

    /// The keys with ⇧: only beside a key that works, and never one that another action has.
    private func registerQuiet() {
        for k in quietKeys { UnregisterEventHotKey(k) }
        quietKeys = []
        for i in actions.indices where actions[i].hasQuiet && hotKeys[i] != nil && shortcuts[i].mods & shiftKey == 0 {
            let s = Shortcut(key: shortcuts[i].key, mods: shortcuts[i].mods | shiftKey)
            guard !shortcuts.contains(s), heldBySibling(s) == nil, !takenByMacOS(s) else { continue }
            var ref: EventHotKeyRef?
            RegisterEventHotKey(UInt32(s.key), UInt32(s.mods), EventHotKeyID(signature: OSType(0x4B45_5931), id: UInt32(Self.quietID + i + 1)), GetApplicationEventTarget(), 0, &ref)
            if let ref { quietKeys.append(ref) }
        }
    }

    func register(_ i: Int) {
        defer { registerQuiet() }
        if let k = hotKeys[i] { UnregisterEventHotKey(k) }
        hotKeys[i] = nil
        guard recording || !actions[i].onlyWhileRecording else { failed[i] = false; holder[i] = nil; announceCancel(i); return }
        holder[i] = heldBySibling(shortcuts[i])
        guard holder[i] == nil else { failed[i] = false; announceCancel(i); return }
        var ref: EventHotKeyRef?
        let id = EventHotKeyID(signature: OSType(0x4B45_5931), id: UInt32(i + 1))
        failed[i] = RegisterEventHotKey(UInt32(shortcuts[i].key), UInt32(shortcuts[i].mods), id, GetApplicationEventTarget(), 0, &ref) != noErr
        hotKeys[i] = failed[i] ? nil : ref
        // No window to say it in: `pixlift-cli status` and `keys` show it.
        if failed[i] { report("\(appName): \(actions[i].id)", "\(title(shortcuts[i])): \(L("This shortcut can’t be used"))", sound: false) }
        announceCancel(i)
    }

    /// Tells the other recording apps (order.swift) which cancel key this recording listens to, or that none: the key
    /// is off, held by a sibling, refused, or the recording has ended.
    private func announceCancel(_ i: Int) {
        guard actions[i].onlyWhileRecording else { return }
        RecordingOrder.shared.set(cancelKey: hotKeys[i] == nil ? nil : (shortcuts[i].key, shortcuts[i].mods))
    }

    /// Reads every key from the settings again (a `pixlift-cli key` changed one) and registers them.
    func registerAll() {
        d.synchronize()
        shortcuts = actions.map { storedShortcut($0, d) }
        for i in actions.indices { register(i) }
    }
}
