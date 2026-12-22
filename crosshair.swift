// The same portion again: the key of Capture Selected Portion or Copy Text, pressed a second time while its crosshair is
// up, takes the portion selected last instead of waiting for a new one. For whatever has to be taken twice: a chart that
// moved, a page before and after, a line of subtitles, a crop that was right the first time. One portion is remembered,
// whichever of the two keys selected it, so a portion just taken as a picture can be copied as text. It is kept in
// memory only and forgotten when Pixlift quits.
//
// The crosshair is another program's (screencapture), so the second press ends that program and runs it once more with
// the portion given (-R). Until something has been selected, or when the portion's display is gone, a second press does
// nothing, as before.

import Foundation

final class Crosshair: @unchecked Sendable {   // everything below is read and written under `lock`
    private let lock = NSLock()
    private var running: Process?    // screencapture with its crosshair up
    private var again: CGRect?       // the second press came: the portion to take
    private var last: CGRect?

    /// The key was pressed while its crosshair is up. `onScreen` says whether a portion still lies on a display.
    func pressedAgain(onScreen: (CGRect) -> Bool) {
        lock.lock()
        defer { lock.unlock() }
        guard let running, again == nil, let last, onScreen(last) else { return }
        again = last
        running.terminate()
    }

    /// Runs screencapture's crosshair with these arguments, or takes the last portion if the second press comes. True
    /// when the picture is in the file (Esc: false).
    func select(_ args: [String], to file: URL) async -> Bool {
        let taken = await screencapture(args, to: file) { p in self.set(running: p) }
        guard let portion = finished(taken ? Portion.of(file) : nil) else { return taken }
        // A selection finished in the same moment gives way: the second press was the later word.
        try? FileManager.default.removeItem(at: file)
        return await screencapture(["-x", "-R", Crosshair.argument(portion)], to: file)
    }

    private func set(running p: Process) {
        lock.lock()
        running = p
        lock.unlock()
    }

    /// The crosshair is gone. The portion asked for again, or nil after remembering the one selected.
    private func finished(_ selected: CGRect?) -> CGRect? {
        lock.lock()
        defer { lock.unlock() }
        let asked = again
        running = nil
        again = nil
        if asked == nil, let selected { last = selected }
        return asked
    }

    /// screencapture's -R: whole points, the portion's every pixel inside.
    static func argument(_ r: CGRect) -> String {
        let w = r.integral
        return [w.minX, w.minY, w.width, w.height].map { String(Int($0)) }.joined(separator: ",")
    }
}
