// What each key does, the permissions, and where every capture goes (the settings: destinations.swift).
// The CLI edition: no window and no alert; a fault the windowed edition showed in an alert goes to stderr (report(),
// keys.swift), and the person reads the state with pixlift-cli status / keys.
// The app's name lives in one place: the build script (Info.plist); the code reads it from the bundle.

import AppKit
import AVFoundation
import Carbon.HIToolbox

let appName = Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "Pixlift"

enum Action: CaseIterable {
    case area, window, screen, record, cancelRecording, text, colour

    var label: String {
        switch self {
        case .area: return L("Capture Selected Portion")   // macOS's own words (screencaptureui), ru and uk too
        case .window: return L("Capture Selected Window")
        case .screen: return L("Capture Entire Screen")
        case .record: return L("Record Entire Screen")
        case .text: return L("Copy Text")
        case .colour: return L("Copy Color")
        case .cancelRecording: return L("Cancel Recording")
        }
    }

    /// ⌥⌘ with the digits his mouse already sends: 7 8 9 screenshots, 0 records, 6 text (OCR's key), 5 colour.
    /// Cancel is ⌘Esc, STT's cancel key too: it is registered only while a recording runs (HotKeys.recording), and
    /// with both recording the press goes to the one started last (order.swift), the next press to the other.
    var defaultShortcut: Shortcut {
        if self == .cancelRecording { return Shortcut(key: kVK_Escape, mods: cmdKey) }
        let keys: [Action: Int] = [.area: kVK_ANSI_7, .window: kVK_ANSI_8, .screen: kVK_ANSI_9, .record: kVK_ANSI_0, .text: kVK_ANSI_6, .colour: kVK_ANSI_5]
        return Shortcut(key: keys[self]!, mods: cmdKey | optionKey)
    }

    var id: String { self == .cancelRecording ? "cancel-recording" : "\(self)" }

    /// Keys that exist only while a recording runs: a held ⌘Esc would otherwise be taken from every other app.
    var onlyWhileRecording: Bool { self == .cancelRecording }
}

@MainActor final class App: NSObject, NSApplicationDelegate {
    let clipboard: Clipboard
    let destinations = Destinations()
    let clipboardFiles: ClipboardFiles
    var sweeper: Timer?
    let engine = Engine()
    let sampler = NSColorSampler()
    var samplerSession = 0
    var interactive = false        // a crosshair or window picker of screencapture is up
    private enum RecordingState {
        case idle
        case starting(generation: UInt64, task: Task<Void, Never>)
        case recording(recorder: Recorder, started: Date, generation: UInt64)
        case stopping(task: Task<Void, Never>)
    }

    private enum MicProbe: Sendable {
        case noDevice
        case authorized(String)
        case notDetermined(String)
        case denied
    }

    private var recordingState: RecordingState = .idle {
        didSet { publishRecordingState() }
    }
    private var lastBroadcastRecording = false
    private var controlServer: ControlServer?
    private let enableControlServer: Bool
    private var recordingGeneration: UInt64 = 0
    private var systemStoppedGeneration: UInt64 = 0
    private var cancelledGeneration: UInt64 = 0
    private var terminating = false
    var keys: HotKeys?

    private var isRecording: Bool {
        if case .recording = recordingState { return true }
        return false
    }

    private var isRecordingActive: Bool {
        switch recordingState {
        case .starting, .recording: return true
        case .idle, .stopping: return false
        }
    }

    init(pasteboard: NSPasteboard, enableControlServer: Bool = true) {
        clipboard = Clipboard(pasteboard)
        clipboardFiles = ClipboardFiles(pasteboard: pasteboard)
        self.enableControlServer = enableControlServer
    }

    private func publishRecordingState(force: Bool = false) {
        let active = isRecordingActive
        guard force || active != lastBroadcastRecording else { return }
        lastBroadcastRecording = active
        keys?.recording = active
        if !active { Updates.shared.recordingStopped() }
        controlServer?.setRecording(active)
        if enableControlServer {
            RecordingIPC.broadcast(recording: active)
        }
    }

    private func handleControlCommand(_ cmd: String) {
        switch cmd {
        case "toggle":
            toggleRecording()
        case "start":
            if case .idle = recordingState { toggleRecording() }
        case "stop":
            if case .recording = recordingState { toggleRecording() }
        default:
            break
        }
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        Updates.shared.recording = { [weak self] in self?.isRecordingActive ?? false }
        Updates.shared.start()   // the daily check, silent (updates.swift)
        RecordingOrder.shared.listen()   // which recording ⌘Esc cancels when STT records too
        destinations.migrate(macOS: Destinations.macOSPrefs())   // before `launched` is set: it tells 0.1 upgraders apart
        UserDefaults.standard.set(true, forKey: "launched")   // the windowed edition's first-launch flag, shared domain
        clipboardFiles.sweep()
        recoverRecordings()
        sweeper = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.clipboardFiles.sweep() }
        }
        keys = HotKeys { [weak self] a in self?.run(a) }
        if enableControlServer {
            let server = ControlServer { [weak self] cmd in
                Task { @MainActor in self?.handleControlCommand(cmd) }
            }
            controlServer = server
            server.start()
            publishRecordingState(force: true)
        }
        // Vision compiles its model per app on first use (~30 s): done at launch, as OCR.app does, so the
        // first ⌥⌘6 is quick. It reads only its own test card, no screen.
        Task {
            await engine.warmUp()
            if let f = await engine.failure { report("\(appName): \(L("OCR self-test"))", f) }
        }
    }

    // Opened again (double-click, `open`) while running: there is no window to show, so nothing happens.
    func applicationShouldHandleReopen(_ a: NSApplication, hasVisibleWindows: Bool) -> Bool { false }

    // Quit while recording: the file is finished and delivered first.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        switch recordingState {
        case .idle:
            return .terminateNow
        case .recording(let r, let started, _):
            terminating = true
            let task = beginStopping(r, started: started)
            Task { await task.value; NSApp.reply(toApplicationShouldTerminate: true) }
            return .terminateLater
        case .stopping(let task):
            terminating = true
            Task { await task.value; NSApp.reply(toApplicationShouldTerminate: true) }
            return .terminateLater
        case .starting(_, let startTask):
            terminating = true
            Task {
                await startTask.value
                if case .stopping(let stopTask) = self.recordingState {
                    await stopTask.value
                }
                NSApp.reply(toApplicationShouldTerminate: true)
            }
            return .terminateLater
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        if enableControlServer {
            RecordingIPC.broadcast(recording: false)
        }
        controlServer?.stop()
        controlServer = nil
    }

    func run(_ a: Action) {
        switch a {
        case .area: still(.area)
        case .window: still(.window)
        case .screen: still(.screen)
        case .record: toggleRecording()
        case .cancelRecording: cancelRecording()
        case .text: text()
        case .colour: colour()
        }
    }

    // MARK: permissions

    /// Screen Recording, asked the first time a key needs it: macOS's own question once; after that, for whoever
    /// declined or missed it, the way to the switch goes to stderr (the windowed edition's alert) and
    /// `pixlift-cli status` shows screenAccess.
    func screenAllowed() -> Bool {
        if CGPreflightScreenCaptureAccess() { return true }
        let d = UserDefaults.standard
        if !d.bool(forKey: "askedScreen") {
            d.set(true, forKey: "askedScreen")
            CGRequestScreenCaptureAccess()
            return false
        }
        report(String(format: L("%@ needs screen access"), appName), L("Privacy & Security > Screen & System Audio Recording"))
        return false
    }

    private nonisolated static func probeMicrophone() async -> MicProbe {
        await withCheckedContinuation { c in
            DispatchQueue.global(qos: .userInitiated).async {
                guard let device = AVCaptureDevice.default(for: .audio) else {
                    c.resume(returning: .noDevice)
                    return
                }
                let id = device.uniqueID
                switch AVCaptureDevice.authorizationStatus(for: .audio) {
                case .authorized: c.resume(returning: .authorized(id))
                case .notDetermined: c.resume(returning: .notDetermined(id))
                default: c.resume(returning: .denied)
                }
            }
        }
    }

    /// The microphone for a recording: macOS's question the first time; `.some(nil)` records the Mac's sound only.
    /// Refused earlier: the windowed edition asked in an alert; with no window the recording goes on without the
    /// microphone (that alert's middle button) and stderr says why. CoreMediaIO's device scan runs off the main thread.
    func microphone() async -> String?? {
        switch await Self.probeMicrophone() {
        case .noDevice: return .some(nil)   // a Mac without one
        case .authorized(let id): return .some(id)
        case .notDetermined(let id):
            let granted = await AVCaptureDevice.requestAccess(for: .audio)
            return .some(granted ? id : nil)
        case .denied:
            report(String(format: L("%@ needs microphone access"), appName), L("Privacy & Security > Microphone") + "; " + L("Record Without Microphone"))
            return .some(nil)
        }
    }

    // MARK: stills

    func still(_ kind: Still) {
        guard !(interactive && kind != .screen), screenAllowed() else { return }
        if kind != .screen { interactive = true }
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("pixlift-\(UUID().uuidString).png")
        Task {
            let taken = await screencapture(kind.arguments, to: temp)
            if kind != .screen { interactive = false }
            guard taken else { return }   // Esc
            do {
                try place(temp, .shot, date: Date(), ext: "png")
                if !isRecording { AudioServicesPlaySystemSound(shutter) }
            } catch {
                try? FileManager.default.removeItem(at: temp)
                report("\(appName): \(L("The screenshot was not saved"))", "\(error)")
            }
        }
    }

    /// Saves and copies a finished capture as its kind's settings say (deliverCapture in destinations.swift: a folder
    /// that is gone or refuses the file falls back to the Desktop, then to the clipboard) and says what went wrong.
    func place(_ temp: URL, _ kind: Kind, date: Date, ext: String, refused: Error? = nil) throws {
        let d = try deliverCapture(temp, kind, date: date, ext: ext, settings: destinations, clipboard: clipboard, files: clipboardFiles, refused: refused)
        clipboardFiles.sweep()
        if let p = d.problem { report("\(appName): \(p.title)", p.details) }
    }

    // MARK: recording

    func toggleRecording() {
        guard !terminating else { return }
        switch recordingState {
        case .idle:
            guard screenAllowed() else { return }
            recordingGeneration += 1
            let gen = recordingGeneration
            let task = Task { await self.startRecording(generation: gen) }
            recordingState = .starting(generation: gen, task: task)
        case .recording(let r, let started, _):
            beginStopping(r, started: started)
        case .starting, .stopping:
            return
        }
    }

    private func startRecording(generation: UInt64) async {
        guard let micID = await microphone() else {
            if case .starting(generation, _) = recordingState { recordingState = .idle }
            return
        }
        if terminating {
            if case .starting(generation, _) = recordingState { recordingState = .idle }
            return
        }
        let display = displayUnderPointer()
        let temp = MovieFile.temporary()
        let started = Date()
        let recorder = Recorder(file: temp) { [weak self] in
            Task { @MainActor in self?.handleSystemStop(generation: generation) }
        }
        do {
            let endedEarly = try await recorder.start(display: display.id, maxFPS: display.maxFPS, microphoneID: micID)
            if endedEarly || terminating || systemStoppedGeneration == generation || cancelledGeneration == generation {
                let stopTask = beginStopping(recorder, started: started, keep: cancelledGeneration != generation)
                await stopTask.value
            } else {
                recordingState = .recording(recorder: recorder, started: started, generation: generation)
            }
        } catch {
            try? FileManager.default.removeItem(at: temp)
            if case .starting(generation, _) = recordingState { recordingState = .idle }
            if !terminating {
                report("\(appName): \(L("The recording did not start"))", "\(error)")
            }
        }
    }

    /// Stops the running recording, whoever started it (the key, VatagaRec over the socket), and keeps nothing: no
    /// file, no clipboard, the temporary file deleted. While it is still starting, the start is let finish and then
    /// dropped the same way.
    func cancelRecording() {
        switch recordingState {
        case .recording(let r, let started, _):
            beginStopping(r, started: started, keep: false)
        case .starting(let gen, _):
            cancelledGeneration = gen
        case .idle, .stopping:
            return
        }
    }

    private func handleSystemStop(generation: UInt64) {
        switch recordingState {
        case .starting(let current, _) where current == generation:
            systemStoppedGeneration = generation
        case .recording(let r, let started, let current) where current == generation:
            beginStopping(r, started: started)
        default:
            break
        }
    }

    /// A recording cut short (Pixlift crashed or was killed) left its movie in the temporary folder, playable up to its
    /// last 10-second fragment (MovieFile). At the next launch, which after a crash is launchd's restart seconds later,
    /// it is delivered as MP4 under the time it started: to the recordings folder, or the Desktop when that folder is
    /// gone or recordings are not saved to one; never to the clipboard, which the person may be using by then. A movie
    /// with nothing readable in it (killed before its first fragment) is deleted.
    private func recoverRecordings() {
        let movies = MovieFile.leftovers()
        guard !movies.isEmpty else { return }
        Task {
            for mov in movies {
                let date = MovieFile.created(mov)
                var file = mov, ext = mov.pathExtension
                if ext == "mov", let mp4 = try? await MovieFile.mp4(from: mov) {
                    file = mp4; ext = "mp4"
                } else if !(await MovieFile.readable(mov)) {
                    try? FileManager.default.removeItem(at: mov)
                    continue
                }
                var folder = destinations.folder(.video)?.url ?? desktop, near: URL?
                do { near = try await MovieFile.bring(file, to: folder) } catch { folder = desktop }
                let saved = (try? deliver(near ?? file, to: folder, date: date, ext: ext)) ?? (try? deliver(file, to: desktop, date: date, ext: ext))
                if let near { try? FileManager.default.removeItem(at: saved == nil ? near : file) }
                let note = saved.map { "\(appName): a recording cut short was saved: \($0.path)\n" }
                    ?? "\(appName): a recording cut short could not be saved: \(file.path)\n"
                FileHandle.standardError.write(Data(note.utf8))
            }
        }
    }

    @discardableResult
    private func beginStopping(_ recorder: Recorder, started: Date, keep: Bool = true) -> Task<Void, Never> {
        let task = Task { await self.finishRecording(recorder, started: started, keep: keep) }
        recordingState = .stopping(task: task)
        return task
    }

    private func finishRecording(_ recorder: Recorder, started: Date, keep: Bool) async {
        defer { recordingState = .idle }
        do {
            guard keep else {
                try? await recorder.stop()   // finished before the delete, so no writer still holds the file
                try? FileManager.default.removeItem(at: recorder.file)
                return
            }
            // A recording that failed (a full disk, an encoder fault) is delivered up to its last fragment, and the fault
            // said after it.
            var cut: Error?
            do { try await recorder.stop() } catch {
                guard await MovieFile.readable(recorder.file) else { throw error }
                cut = error
            }
            // Delivered as MP4; a movie that will not convert is delivered as the movie itself rather than lost.
            let mp4 = try? await MovieFile.mp4(from: recorder.file)
            let file = mp4 ?? recorder.file
            var near: URL?, refused: Error?
            if let (folder, _) = destinations.folder(.video) {
                do { near = try await MovieFile.bring(file, to: folder) } catch { refused = error }
            }
            do {
                try place(near ?? file, .video, date: started, ext: file.pathExtension, refused: refused)
                if near != nil { try? FileManager.default.removeItem(at: file) }
            } catch {
                // No folder, no Desktop, no clipboard took it: it stays where it is, and the next launch tries again
                // (recoverRecordings).
                if let near { try? FileManager.default.removeItem(at: near) }
                if !terminating { report("\(appName): \(L("The recording was not saved"))", "\(error)\n\(file.path)") }
                return
            }
            if let cut, !terminating { report("\(appName): \(L("The recording was cut short"))", "\(cut)") }
        } catch {
            try? FileManager.default.removeItem(at: recorder.file)
            try? FileManager.default.removeItem(at: recorder.file.deletingPathExtension().appendingPathExtension("mp4"))
            if !terminating {
                report("\(appName): \(L("The recording was not saved"))", "\(error)")
            }
        }
    }

    // MARK: text and colour

    func text() {
        guard !interactive, screenAllowed() else { return }
        interactive = true
        Task {
            let result = await engine.run()
            interactive = false
            switch result {
            case .success(let text) where text.isEmpty: break
            case .success(let text):
                clipboard.pasteboard.clearContents()
                clipboard.pasteboard.setString(text, forType: .string)
            case .failure(let e):
                report("\(appName): \(L("OCR failed"))", "\(e)")
            }
        }
    }

    /// Apple's colour loupe, no permission. A click copies "#RRGGBB" in sRGB, as #HEX does (its notes: hex/main.swift).
    func colour() {
        samplerSession += 1
        let mine = samplerSession
        sampler.show { [weak self] color in
            DispatchQueue.main.async {
                guard let self, mine == self.samplerSession, let color, let hex = App.hex(color) else { return }
                self.clipboard.pasteboard.clearContents()
                self.clipboard.pasteboard.setString(hex, forType: .string)
            }
        }
    }

    static func hex(_ color: NSColor) -> String? {
        guard let c = color.usingColorSpace(.extendedSRGB) else { return nil }
        let v = [c.redComponent, c.greenComponent, c.blueComponent].map { max(0, min(255, Int(($0 * 255).rounded()))) }
        return String(format: "#%02X%02X%02X", v[0], v[1], v[2])
    }
}
