// Text from the screen (⌥⌘6): Apple's own selection crosshair, then Vision. Taken unchanged from OCR.app
// (geragarazagh/ocr, main.swift, recognition 2026-11-06), where every choice below is measured and explained;
// a fix there is copied here, and the other way round.
//
// Why it is built this way (macOS 27.0.1, measured):
// - The legacy VNRecognizeTextRequest path stalls and fails on macOS 27 (TRex #92,
//   macshot #439); the Swift RecognizeTextRequest API exists only from macOS 15. So: Swift API
//   from 15, legacy on 13 and 14. Below 13 Vision has no Cyrillic and no language detection.
// - No list of languages anywhere: Vision's automatic detection picks the language line by line,
//   and with it on the language list changes nothing (every language, 4 looks, measured). What
//   Apple adds to Vision works here without a new build.
// - Detection takes one language per line, so a word in another script inside a Latin or Cyrillic
//   line comes out as confident nonsense ("The word low means hello"). Vision's other models
//   point at such words, and Vision's detection on the word alone has the last word.
// - Vision compiles its model per program into ~/Library/Caches/<id>/com.apple.e5rt.e5bundlecache.
//   The first request after that takes ~33 s, and a bad compile can make every later
//   request silently drop whole lines. So the model is warmed and checked at launch on a
//   known card; on failure the cache is removed and compiled again.
// - .fast recognition has no Cyrillic ("CKa4aki yepe3"), so there is no .fast fallback.
// - usesLanguageCorrection must stay on: off, Russian turns into noise.
// - 1.5x upscaling gave the fewest errors (code braces, small text); a 1x pass runs too
//   and wins only if it found clearly more, as insurance against dropped lines; lines that only the
//   other pass saw are added to the winner's.

import AppKit
import Carbon.HIToolbox
import CoreImage
import Vision

// MARK: recognition

/// A line as Vision read it, whichever API did. Boxes are normalized, origin at the bottom left.
struct Line: @unchecked Sendable {   // boxOf reads Vision's finished answer
    var text: String
    var box: CGRect
    var boxOf: (Range<String.Index>) -> CGRect?
    /// Vision's own word for it: 0.3 is what it says of an icon read as letters.
    var sure = true
}

func alnum(_ lines: [Line]) -> Int {
    lines.map(\.text).joined().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }.count
}

// No cached intermediates, and the caches cleared after each press (Engine.text): a 12 000 px picture upscaled 1.5 x left
// Core Image's buffers behind, and the app sat at 750 MB-1.5 GB after a burst of captures (OCR.app, stress matrix 2026-11-27).
let ciContext = CIContext(options: [.cacheIntermediates: false])

func upscaled(_ image: CGImage, _ scale: CGFloat) -> CGImage {
    let f = CIFilter(name: "CILanczosScaleTransform")!
    f.setValue(CIImage(cgImage: image), forKey: kCIInputImageKey)
    f.setValue(scale, forKey: kCIInputScaleKey)
    let out = f.outputImage!
    return ciContext.createCGImage(out, from: out.extent.integral) ?? image
}

/// The legacy API gets one queue of its own, for the reason below. A request that never comes back would hold it, and with
/// it every request after, until the app is started again: after two minutes (the first one compiles Vision's model, half a
/// minute on a slow Mac) its caller gets an error, the next one a new queue, and only the stuck thread stays behind.
final class VisionQueue: @unchecked Sendable {   // everything below is read and written under `lock`
    static let shared = VisionQueue()
    private let lock = NSLock()
    private let limit: Double
    private var queue = DispatchQueue(label: "vision")
    private var waiting: [(id: Int, run: () -> Void, fail: (Error) -> Void)] = []
    private var current: Int?
    private var last = 0
    init(limit: Double = 120) { self.limit = limit }

    func run<T>(_ work: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { c in
            lock.lock()
            last += 1
            let id = last
            waiting.append((id, { let r = Result { try work() }; if self.ended(id) { c.resume(with: r) } }, { c.resume(throwing: $0) }))
            lock.unlock()
            next()
        }
    }

    private func next() {
        lock.lock(); defer { lock.unlock() }
        guard current == nil, !waiting.isEmpty else { return }
        let job = waiting.removeFirst()
        current = job.id
        queue.async(execute: job.run)
        // Only the id and the failure wait here: the whole job held its picture for the two minutes, 180 MB a screen.
        let id = job.id, fail = job.fail
        DispatchQueue.global().asyncAfter(deadline: .now() + limit) {
            guard self.ended(id, stuck: true) else { return }
            fail(NSError(domain: "Vision", code: 1, userInfo: [NSLocalizedDescriptionKey: "Vision did not answer"]))
        }
    }

    /// True for whoever comes first, the request's answer or its time limit; the next request then starts.
    private func ended(_ id: Int, stuck: Bool = false) -> Bool {
        lock.lock()
        let first = current == id
        if first {
            current = nil
            if stuck { queue = DispatchQueue(label: "vision") }
        }
        lock.unlock()
        if first { next() }
        return first
    }
}

func onVisionQueue<T>(_ work: @escaping () throws -> T) async throws -> T { try await VisionQueue.shared.run(work) }

/// Vision blocks the thread it runs on. Enough requests at once use up Swift's thread pool, which is as
/// wide as the Mac has cores, and then all of them hang for good: measured on 4 cores on macOS 13 and
/// 15, never seen on 12. So never more than two at a time, on any Mac.
actor Gate {
    // A slow request keeps its slot until it is given up (throughGate), so when nothing has moved for 15 s the first one
    // waiting enters however full it looks: one, and the next only after another 15 s with nothing moving, or when that
    // one leaves. (Each waiting request had 15 s of its own:
    // the dozen tiles of a large picture, queued together, all went in together, the very crowd the gate is against.)
    private let patience: Double
    private var free = 2
    private var waiting: [(id: Int, go: CheckedContinuation<Void, Never>)] = []
    private var last = 0
    private var moved = DispatchTime.now()
    init(patience: Double = 15) { self.patience = patience }
    func enter() async {
        if free > 0 { free -= 1; moved = .now(); return }
        last += 1
        let id = last
        await withCheckedContinuation { c in
            waiting.append((id, c))
            Task { await self.watch(id) }
        }
    }
    // One let in past a full gate takes a slot too, so `free` goes below 0; whoever leaves hands its slot on, and with
    // nobody waiting gives it back, so the gate is two wide again once the line is empty.
    func leave() {
        moved = .now()
        if waiting.isEmpty { free += 1 } else { waiting.removeFirst().go.resume() }
    }
    private func watch(_ id: Int) async {
        while waiting.contains(where: { $0.id == id }) {
            let left = patience - Double(DispatchTime.now().uptimeNanoseconds - moved.uptimeNanoseconds) / 1e9
            if left <= 0 {
                free -= 1; moved = .now()
                waiting.removeFirst().go.resume()
            } else {
                try? await Task.sleep(nanoseconds: UInt64(left * 1e9) + 1_000_000)
            }
        }
    }
}
let gate = Gate()

struct VisionStalled: Error {}

/// Seconds a request may take. Long while models compile at launch (30 s and more each), short after.
/// Vision has stalled for good once in about 3 000 requests here, with nothing running: without a
/// limit the app then ignores its hot key until restarted. A stalled request is abandoned.
nonisolated(unsafe) var visionLimit: UInt64 = 300

/// One Vision request through the gate, given up after visionLimit seconds; the time runs from its turn, not from its
/// place in the line, or the last tiles of a large picture ran out of time before they began and their text was missing
/// without a word. One given up gives its slot back then: Vision stalls for good now and then, and two such requests left
/// every later one waiting its 15 s until the app was started again.
func throughGate<T: Sendable>(_ work: @escaping @Sendable () async throws -> T) async throws -> T {
    await gate.enter()
    let limit = visionLimit
    return try await withCheckedThrowingContinuation { (c: CheckedContinuation<T, Error>) in
        let once = Once()
        Task.detached {
            let r: Result<T, Error>
            do { r = .success(try await work()) } catch { r = .failure(error) }
            if once.first() { await gate.leave(); c.resume(with: r) }
        }
        Task.detached {
            try? await Task.sleep(nanoseconds: limit * 1_000_000_000)
            if once.first() { await gate.leave(); c.resume(throwing: VisionStalled()) }
        }
    }
}


final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func first() -> Bool { lock.lock(); defer { lock.unlock() }; defer { done = true }; return !done }
}

/// `language` nil: Vision detects it, line by line. Otherwise that language's model reads everything.
func read(_ image: CGImage, language: String? = nil) async throws -> [Line] {
    if #available(macOS 15, *) { return try await throughGate { try await readNow(image, language: language) } }
    return try await onVisionQueue {   // a limit of its own (VisionQueue)
        let r = VNRecognizeTextRequest()
        r.recognitionLevel = .accurate
        r.usesLanguageCorrection = true
        r.minimumTextHeight = 0
        r.automaticallyDetectsLanguage = language == nil
        if let language { r.recognitionLanguages = [language] }
        try VNImageRequestHandler(cgImage: image).perform([r])
        return (r.results ?? []).compactMap { o in
            guard let t = o.topCandidates(1).first else { return nil }
            return Line(text: t.string, box: o.boundingBox, boxOf: { (try? t.boundingBox(for: $0))?.boundingBox }, sure: t.confidence >= 0.5)
        }
    }
}

@available(macOS 15, *)
func readNow(_ image: CGImage, language: String?) async throws -> [Line] {
    var r = RecognizeTextRequest()
    r.recognitionLevel = .accurate
    r.usesLanguageCorrection = true
    r.minimumTextHeightFraction = 0
    r.automaticallyDetectsLanguage = language == nil
    if let language { r.recognitionLanguages = [Locale.Language(identifier: language)] }
    return try await r.perform(on: image).compactMap { o in
        guard let t = o.topCandidates(1).first else { return nil }
        return Line(text: t.string, box: o.boundingBox.cgRect, boxOf: { t.boundingBox(for: $0)?.boundingBox.cgRect }, sure: t.confidence >= 0.5)
    }
}

func visionLanguages() -> [String] {
    if #available(macOS 15, *) {
        var r = RecognizeTextRequest()
        r.recognitionLevel = .accurate
        return r.supportedRecognitionLanguages.map(\.maximalIdentifier)
    }
    let r = VNRecognizeTextRequest()
    r.recognitionLevel = .accurate
    return ((try? r.supportedRecognitionLanguages()) ?? []).map { Locale.Language(identifier: $0).maximalIdentifier }
}

/// One language per model outside the Latin + Cyrillic one, which detection reads anyway. Models go
/// by script, so a script Apple adds gets its pass by itself. Chinese, Cantonese and Japanese share one.
let otherModels: [String] = {
    var seen: Set<String> = ["Latn", "Cyrl"]
    return visionLanguages().filter { id in
        let parts = id.split(separator: "-").map(String.init)
        guard parts.count > 1 else { return false }
        return seen.insert(["Hans", "Hant", "Jpan", "Hani"].contains(parts[1]) ? "Han" : parts[1]).inserted
    }
}()

/// Letters from outside the Latin, Greek and Cyrillic blocks (the Latin + Cyrillic model's own).
func isForeign(_ c: Character) -> Bool {
    c.isLetter && !c.unicodeScalars.allSatisfy { $0.value < 0x530 || (0x1E00...0x1FFF).contains($0.value) }
}

/// Runs of foreign letters in a line, with the brackets around them; spaces inside a run stay in it.
func foreignRuns(_ text: String) -> [Range<String.Index>] {
    let open = "([{«（「", close = ")]}»）」"
    var runs: [Range<String.Index>] = []
    var start: String.Index?, end = text.startIndex
    func flush() {
        guard var s = start else { return }
        if s > text.startIndex, open.contains(text[text.index(before: s)]) { s = text.index(before: s) }
        if end < text.endIndex, close.contains(text[end]) { end = text.index(after: end) }
        runs.append(s..<end); start = nil
    }
    for i in text.indices {
        if isForeign(text[i]) {
            if start == nil { start = i }
            end = text.index(after: i)
        } else if !text[i].isWhitespace {
            flush()
        }
    }
    flush()
    return runs
}

/// Does a reading fill the box it came from? Characters of every script Vision has are at least a
/// third of the line's height wide. A few letters over a long stretch are noise: detection does
/// see kana in a crop of plain English now and then, and this is what stops it (600 pictures).
func fits(_ word: String, _ box: CGRect, in image: CGImage) -> Bool {
    let width = box.width * CGFloat(image.width), height = box.height * CGFloat(image.height)
    return CGFloat(word.filter { !$0.isWhitespace }.count) * height * 1.5 >= width
}

func crop(_ image: CGImage, _ box: CGRect) -> CGImage? {
    let w = CGFloat(image.width), h = CGFloat(image.height)
    // Room above and below for detection; little sideways, or neighbours' letters get in.
    let padY = box.height * h * 0.35, padX = box.height * h * 0.12
    let r = CGRect(x: box.minX * w - padX, y: (1 - box.maxY) * h - padY, width: box.width * w + padX * 2, height: box.height * h + padY * 2)
    guard let piece = image.cropping(to: r.integral.intersection(CGRect(x: 0, y: 0, width: w, height: h))) else { return nil }
    // Two small characters alone are too few pixels for detection to be sure of the script.
    return piece.height < 120 ? upscaled(piece, 120 / CGFloat(piece.height)) : piece
}

/// Puts words of another script back into lines Vision read as Latin or Cyrillic throughout.
/// The other models see such words in a Latin line, and every model reads Latin, so two independent
/// reads must agree: the model's and detection's on the word alone. No model but the main one reads
/// Cyrillic, so in a Cyrillic line the suspects are its words without Cyrillic letters, and
/// detection on the word alone decides by itself.
func restoreForeign(_ lines: [Line], in image: CGImage) async throws -> [String] {
    // All at once for speed, then in Vision's order so the same picture always gives the same text.
    // A model that fails here costs only its own second look; the capture stands.
    let reads = await withTaskGroup(of: (Int, [Line]).self) { group in
        for (i, model) in otherModels.enumerated() { group.addTask { (i, (try? await read(image, language: model)) ?? []) } }
        return await group.reduce(into: [(Int, [Line])]()) { $0.append($1) }.sorted { $0.0 < $1.0 }.map(\.1)
    }
    var fixes: [Int: [Fix]] = [:]
    for found in reads.flatMap({ $0 }) {
        for run in foreignRuns(found.text) {
            guard let box = found.boxOf(run), box.width > 0, box.height > 0,
                  let n = lines.indices.first(where: {
                      !lines[$0].text.contains(where: isForeign)
                          && lines[$0].box.intersection(box).height > box.height / 2 }),
                  // A model that doesn't know the script sees pieces of the word: the widest reading stays.
                  fixes[n, default: []].allSatisfy({ !$0.box.intersects(box) || $0.box.width < box.width }) else { continue }
            let word = String(found.text[run]).replacingOccurrences(of: "（", with: "(").replacingOccurrences(of: "）", with: ")")
            guard fits(word, box, in: image), let piece = crop(image, box), let alone = try? await read(piece).first?.text,
                  word.filter({ $0.isLetter && alone.contains($0) }).count * 2 >= word.filter(\.isLetter).count else { continue }
            fixes[n, default: []].removeAll { $0.box.intersects(box) }
            fixes[n, default: []].append(Fix(box: box, word: word, seen: Set(found.text.split(separator: " ").map(String.init))))
        }
    }
    let alones = await withTaskGroup(of: (Int, CGRect, String?).self) { group in
        for (n, line) in lines.enumerated() where line.text.contains(where: isCyr) && !line.text.contains(where: isForeign) {
            for box in suspects(line) where fixes[n, default: []].allSatisfy({ !$0.box.intersects(box) }) {
                group.addTask { (n, box, (try? await crop(image, box).asyncMap { try await read($0).first?.text }) ?? nil) }
            }
        }
        return await group.reduce(into: [(Int, CGRect, String?)]()) { $0.append($1) }.sorted { ($0.0, $0.1.minX) < ($1.0, $1.1.minX) }
    }
    for case let (n, box, alone?) in alones where alone.contains(where: isForeign) && !alone.contains(where: { $0.isLetter && !isForeign($0) }) && fits(alone, box, in: image) {
        // Alone it has no second model to agree with, so it must read the same at another size.
        guard let piece = crop(image, box), let again = try? await read(upscaled(piece, 1.5)).first?.text,
              alone.filter({ $0.isLetter && again.contains($0) }).count * 2 >= alone.filter(\.isLetter).count else { continue }
        fixes[n, default: []].append(Fix(box: box, word: alone.trimmingCharacters(in: CharacterSet.letters.union(CharacterSet(charactersIn: "()[]{}«»")).inverted), seen: []))
    }
    var texts = lines.map(\.text)
    for (n, f) in fixes { texts[n] = withWords(f, in: lines[n], aspect: CGFloat(image.width) / CGFloat(image.height)) }
    return texts
}

/// Boxes of the stretches of a Cyrillic line whose words have no Cyrillic letters.
func suspects(_ line: Line) -> [CGRect] {
    var out: [CGRect] = []
    var open = false
    for w in words(of: line) {
        if w.text.contains(where: isCyr) { open = false; continue }
        guard let b = w.box else { continue }
        if open, let last = out.popLast() { out.append(last.union(b)) } else { out.append(b) }
        open = true
    }
    return out
}

func words(of line: Line) -> [(text: String, box: CGRect?)] {
    var out: [(text: String, box: CGRect?)] = []
    var i = line.text.startIndex
    while i < line.text.endIndex {
        guard !line.text[i].isWhitespace else { i = line.text.index(after: i); continue }
        let from = i
        while i < line.text.endIndex, !line.text[i].isWhitespace { i = line.text.index(after: i) }
        out.append((String(line.text[from..<i]), line.boxOf(from..<i)))
    }
    return out
}

extension Optional {
    func asyncMap<T>(_ f: (Wrapped) async throws -> T) async rethrows -> T? {
        if let v = self { return try await f(v) }
        return nil
    }
}

struct Fix { var box: CGRect; var word: String; var seen: Set<String> }

/// A word under the box was a misreading of what the box holds and gives way, unless the other
/// model read that same word too: then it is real and the box was only too wide. Punctuation
/// after the misread word is real as well.
func withWords(_ fixes: [Fix], in line: Line, aspect: CGFloat) -> String {
    let all = words(of: line)
    var list = all.map { (text: $0.text, midX: $0.box?.midX ?? -1) }
    for f in fixes.sorted(by: { $0.box.minX > $1.box.minX }) {
        let under = list.indices.filter { f.box.minX...f.box.maxX ~= list[$0].midX && !f.seen.contains(list[$0].text) }
        // With nothing under it, a word Vision dropped needs a gap of at least a character's width between
        // two words: the other models also see things in plain spaces and past line ends (Thai in Russian).
        if under.isEmpty {
            guard let left = all.compactMap(\.box).filter({ $0.midX < f.box.midX }).map(\.maxX).max(),
                  let right = all.compactMap(\.box).filter({ $0.midX > f.box.midX }).map(\.minX).min(),
                  (right - left) * aspect > line.box.height * 1.3 else { continue }
        }
        let at = under.first ?? list.firstIndex { $0.midX > f.box.midX } ?? list.count
        var word = f.word
        if let last = under.last, let c = list[last].text.last, ",.:;!?".contains(c), word.last != c { word.append(c) }
        for u in under.reversed() { list.remove(at: u) }
        list.insert((word, f.box.midX), at: at)
    }
    return list.map(\.text).joined(separator: " ")
}

// MARK: big pictures

/// Vision shrinks a big picture before it looks: small text on a full screen loses lines and first
/// letters ("щё вчера", measured). Tiles are read at full size; a tile's line that the whole
/// picture missed is added, one it cut short loses to the longer reading. Vision's order stays.
func withTiles(_ lines: [Line], of image: CGImage) async throws -> [Line] {
    let w = image.width, h = image.height, tileW = 2000, tileH = 1300
    guard w > tileW || h > tileH else { return lines }
    var tiles: [CGRect] = []
    for y in stride(from: 0, to: max(h - tileH / 4, 1), by: tileH * 3 / 4) {
        for x in stride(from: 0, to: max(w - tileW / 4, 1), by: tileW * 3 / 4) {
            tiles.append(CGRect(x: x, y: y, width: min(tileW, w - x), height: min(tileH, h - y)))
        }
    }
    let found = try await withThrowingTaskGroup(of: (Int, [Line]).self) { group in
        for (i, t) in tiles.enumerated() {
            group.addTask {
                guard let c = image.cropping(to: t) else { return (i, []) }
                let map = { (b: CGRect) in CGRect(x: (t.minX + b.minX * t.width) / CGFloat(w), y: 1 - (t.minY + (1 - b.minY) * t.height) / CGFloat(h),
                                                  width: b.width * t.width / CGFloat(w), height: b.height * t.height / CGFloat(h)) }
                let inTile = (try? await read(upscaled(c, 1.5))) ?? []
                return (i, inTile.map { l in Line(text: l.text, box: map(l.box), boxOf: { l.boxOf($0).map(map) }, sure: l.sure) })
            }
        }
        return try await group.reduce(into: [(Int, [Line])]()) { $0.append($1) }.sorted { $0.0 < $1.0 }.flatMap(\.1)
    }
    return adding(found, to: lines, longerWins: true)
}

/// The lines of another reading of the same picture that this one missed, each in its place.
func adding(_ found: [Line], to lines: [Line], longerWins: Bool) -> [Line] {
    func same(_ a: CGRect, _ b: CGRect) -> Bool {
        let i = a.intersection(b)
        return !i.isNull && i.width * i.height > 0.5 * min(a.width * a.height, b.width * b.height)
    }
    var out = lines
    // Not an icon taken for a Chinese or Arabic letter: in a text without such letters one of them switches the columns off.
    func foreign(_ l: Line) -> Bool { l.text.contains(where: isForeign) }
    let others = lines.contains { $0.sure && foreign($0) }
    for l in found.sorted(by: { $0.text.count > $1.text.count }) where l.sure || others || !foreign(l) {
        if let n = out.firstIndex(where: { same($0.box, l.box) }) {
            if longerWins, l.sure || !out[n].sure, l.text.count > out[n].text.count { out[n] = l }
        } else {
            // A new line goes under the nearest line above it in its column.
            let above = out.lastIndex { $0.box.midY > l.box.midY && $0.box.minX < l.box.maxX && l.box.minX < $0.box.maxX }
            // With none above, over the nearest below: the first number of a column of them stood before the whole text.
            let below = out.firstIndex { $0.box.midY < l.box.midY && $0.box.minX < l.box.maxX && l.box.minX < $0.box.maxX }
            var at = above.map { $0 + 1 } ?? below ?? out.firstIndex { $0.box.midY < l.box.midY } ?? out.count
            func beside(_ n: Int, _ o: CGRect) -> Bool { abs(out[n].box.midY - o.midY) < min(out[n].box.height, o.height) / 2 }
            if let below, below > 0, !beside(below - 1, out[below].box), !beside(below - 1, l.box) {
                at = max(at, below)   // read column by column: right over the next line of its own, not under the heading of both
            } else {
                // Read row by row (a contents page), a line goes among its own row: behind the whole row above it, before the whole row below.
                if let above { while at < out.count, beside(at, out[above].box), out[at].box.minX >= out[above].box.maxX { at += 1 } }
                else if let below { while at > 0, beside(at - 1, out[below].box), out[at - 1].box.maxX <= out[below].box.minX { at -= 1 } }
                while at < out.count, beside(at, l.box), out[at].box.maxX <= l.box.minX { at += 1 }
                while at > 0, beside(at - 1, l.box), out[at - 1].box.minX >= l.box.maxX { at -= 1 }
            }
            out.insert(l, at: at)
        }
    }
    return out
}

/// Vision can fail once while it compiles a model ("Unable to compile network", macOS 15); once more is enough.
func readRetrying(_ image: CGImage) async throws -> [Line] {
    do { return try await read(image) } catch { return try await read(image) }
}

/// The text, one line per line read; a wrapped paragraph is one line (paragraphs.swift), and so is a table's row, its
/// cells joined by tabs (see «tables and columns»). `structure` false keeps Vision's own lines and their order (the
/// self-test, which checks the reading alone).
func recognizeBest(_ image: CGImage, structure: Bool = true) async throws -> [String] {
    let big = upscaled(image, 1.5)
    async let bigLines = readRetrying(big)
    async let plainLines = readRetrying(image)
    async let found = structure ? await layout(of: image) : nil
    let (a, b) = try await (bigLines, plainLines)
    let doc = await found, aspect = CGFloat(image.width) / CGFloat(image.height)
    if structure { _ = spelling }
    func lines(_ rows: [TextRow]) -> [String] { structure ? unwrapped(rows, aspect: aspect) : rows.map(\.text) }
    // A short line («s = 0», the «3» of a contents page) is seen in one pass and not in the other: before, it was lost with
    // the pass that lost, and the text had a hole nobody was told of (OCR.app, 2026-12-24).
    if b.count > a.count && Double(alnum(b)) > Double(alnum(a)) * 1.15 {
        let pieces = split(adding(a, to: b, longerWins: false), by: doc, aspect: aspect)
        return lines(arrange(pieces.map(\.line), pieces.map(\.slot), pieces.map(\.line.text), by: doc, aspect: aspect))
    }
    let pieces = split(try await withTiles(adding(b, to: a, longerWins: false), of: image), by: doc, aspect: aspect)
    return lines(arrange(pieces.map(\.line), pieces.map(\.slot), try await restoreForeign(pieces.map(\.line), in: big), by: doc, aspect: aspect))
}

// MARK: tables and columns

// Vision's line reader gives the lines of a table as a pile of cells (a cell that wraps splits its row), and a label and
// its value a little apart ("Memory    36 GB", a receipt's item and price) as separate lines, often far apart. Vision's
// document reader (macOS 26) knows tables, their rows, columns and merged cells, and which text is a paragraph of
// its own, but reads characters worse (⌥⌘6 as "1266", "City[a]" as "Cityla]", empty cells where the line reader
// reads the text) and its reading order is worse outside tables (a receipt's prices after all its items); measured
// 2026-12-13 on 23 pictures, ~/.local/share/side-1213/pixtables. So only its geometry is used, on the lines read
// above: a table comes out row by row, cells joined by tabs, where its first line was; a row of one-line paragraphs
// side by side (label and value, item and price) is one line joined by tabs; everything else keeps Vision's order,
// which already reads columns of prose one after the other. With no document reading (macOS 13-15, a failure, a
// stall) the text is exactly as before.

/// The document's structure, geometry only. Boxes are normalized, origin at the bottom left, as Line's.
struct Layout: Sendable, Codable {
    struct Span: Sendable, Codable { var rows: ClosedRange<Int>; var columns: ClosedRange<Int>; var text: String }
    struct Table: Sendable, Codable {
        var box: CGRect
        var rows: [ClosedRange<CGFloat>?]      // y extent of each row's text, top row first
        var columns: [ClosedRange<CGFloat>?]   // x extent of each column's text
        var cells: [Span]
    }
    var tables: [Table]
    var paragraphs: [CGRect]                   // outside the tables
}

func layout(of image: CGImage) async -> Layout? {
    guard #available(macOS 26, *) else { return nil }
    return (try? await throughGate {
        var r = RecognizeDocumentsRequest()
        r.textRecognitionOptions.minimumTextHeightFraction = 0
        r.textRecognitionOptions.automaticallyDetectLanguage = true
        r.barcodeDetectionOptions.enabled = false
        return layout(from: try await r.perform(on: image).map(\.document))
    }) ?? nil
}

@available(macOS 26, *)
func layout(from docs: [DocumentObservation.Container]) -> Layout? {
    var out = Layout(tables: [], paragraphs: [])
    for doc in docs {
        for t in doc.tables {
            // A merged cell is listed once, in its first row.
            var seen = Set<[Int]>()
            let cells = t.rows.flatMap { $0 }.filter { seen.insert([$0.rowRange.lowerBound, $0.rowRange.upperBound, $0.columnRange.lowerBound, $0.columnRange.upperBound]).inserted }
            guard let nr = cells.map(\.rowRange.upperBound).max(), let nc = cells.map(\.columnRange.upperBound).max() else { continue }
            var rows = [ClosedRange<CGFloat>?](repeating: nil, count: nr + 1), cols = [ClosedRange<CGFloat>?](repeating: nil, count: nc + 1)
            func widen(_ r: ClosedRange<CGFloat>?, _ lo: CGFloat, _ hi: CGFloat) -> ClosedRange<CGFloat> { r.map { min($0.lowerBound, lo)...max($0.upperBound, hi) } ?? lo...hi }
            // Extents come from cells of one row or column, so a merged header does not stretch its neighbours.
            for cell in cells where !cell.content.text.transcript.isEmpty {
                let b = cell.content.text.boundingRegion.boundingBox.cgRect
                guard b.width > 0, b.height > 0 else { continue }
                if cell.rowRange.count == 1 { rows[cell.rowRange.lowerBound] = widen(rows[cell.rowRange.lowerBound], b.minY, b.maxY) }
                if cell.columnRange.count == 1 { cols[cell.columnRange.lowerBound] = widen(cols[cell.columnRange.lowerBound], b.minX, b.maxX) }
            }
            out.tables.append(.init(box: t.boundingRegion.boundingBox.cgRect, rows: rows, columns: cols,
                                    cells: cells.map { .init(rows: $0.rowRange, columns: $0.columnRange,
                                                             text: $0.content.text.transcript.replacingOccurrences(of: "\n", with: " ")) }))
        }
    }
    for doc in docs {
        for p in doc.paragraphs {
            let b = p.boundingRegion.boundingBox.cgRect
            if !out.tables.contains(where: { $0.box.contains(CGPoint(x: b.midX, y: b.midY)) }) { out.paragraphs.append(b) }
        }
    }
    return out.paragraphs.isEmpty && out.tables.isEmpty ? nil : out
}

/// Where a piece of a line goes: a table's cell, or the paragraph outside tables that holds it, or nowhere known.
enum Slot: Hashable { case cell(table: Int, row: Int, column: Int), paragraph(Int) }

func gap(_ v: CGFloat, _ r: ClosedRange<CGFloat>) -> CGFloat { v < r.lowerBound ? r.lowerBound - v : v > r.upperBound ? v - r.upperBound : 0 }

func slot(of box: CGRect, in doc: Layout) -> Slot? {
    let p = CGPoint(x: box.midX, y: box.midY)
    for (n, t) in doc.tables.enumerated() where t.box.contains(p) {
        func nearest(_ v: CGFloat, _ spans: [ClosedRange<CGFloat>?]) -> Int? {
            spans.enumerated().compactMap { n, s in s.map { (n, gap(v, $0)) } }.min { $0.1 < $1.1 }?.0
        }
        guard let row = nearest(p.y, t.rows), let column = nearest(p.x, t.columns) else { continue }
        // Text under a merged cell belongs to the cell.
        let cell = t.cells.first { $0.rows.contains(row) && $0.columns.contains(column) }
        return .cell(table: n, row: cell?.rows.lowerBound ?? row, column: cell?.columns.lowerBound ?? column)
    }
    return doc.paragraphs.indices.first { doc.paragraphs[$0].contains(p) }.map(Slot.paragraph)
}

func sameTable(_ a: Slot?, _ b: Slot?) -> Bool {
    if case .cell(let t, _, _)? = a, case .cell(t, _, _)? = b { return true }
    return false
}

/// A run of prose rather than a cell's value: four words or more, at least half of them letters; in a script written
/// without spaces (Chinese, Japanese, Thai and the like) two letters count as a word. Two such pieces side by side are
/// two columns of text (a page in columns, which the document reader also takes for one-line paragraphs or a table),
/// never one row: they are not joined.
func prose(_ s: String) -> Bool {
    let chars = s.filter { !$0.isWhitespace }
    let unspaced = chars.filter { $0.unicodeScalars.contains { v in
        [0x0E00...0x0EFF, 0x1000...0x109F, 0x1780...0x17FF, 0x3040...0x30FF, 0x3400...0x4DBF, 0x4E00...0x9FFF].contains { $0.contains(v.value) } } }.count
    return s.split(separator: " ").count + unspaced / 2 >= 4 && Double(chars.filter(\.isLetter).count) >= Double(chars.count) * 0.5
}

/// Letters and digits only, lowercased: what two readings of the same text share.
func bare(_ s: String) -> String { String(s.lowercased().filter { $0.isLetter || $0.isNumber }) }

/// A text's words as the two readers can agree on them: each word bare, or as it is when it holds no letter or digit
/// ("<=", "—"), so a cell of signs counts as text.
func keys(_ s: String) -> [String] {
    s.split(whereSeparator: \.isWhitespace).map { w in bare(String(w)).isEmpty ? String(w) : bare(String(w)) }
}

/// Two readings of one word: the same, or one slip apart in a word of four characters or more ("1" is not "10").
func alike(_ a: String, _ b: String) -> Bool { a == b || (min(a.count, b.count) >= 4 && distance(Array(a), Array(b)) <= 1) }

/// The words left of `words` after one alike word is taken out for each of `known`.
func minus(_ words: [String], _ known: [String]) -> [String] {
    var left = words
    for k in known { if let i = left.firstIndex(where: { alike($0, k) }) { left.remove(at: i) } }
    return left
}

/// The text of the document reader's cell that a slot names (a slot holds a merged cell's first row and column).
func docText(_ s: Slot?, in doc: Layout) -> String {
    guard case .cell(let t, let r, let c)? = s else { return "" }
    return doc.tables[t].cells.first { $0.rows.lowerBound == r && $0.columns.lowerBound == c }?.text ?? ""
}

/// Lines cut where they cross a table's cells or paragraphs, each piece with its slot. In a table a line is cut where
/// its words go from one cell to another (Vision's word boxes in a line read across a cell gap spread over the gap, so
/// the gap itself cannot be measured there), unless a word lies across the border between the two columns. Outside tables a line is cut where its words leave one paragraph for another
/// across a real gap, half the line's height or more (a word space is about a quarter), so justified prose never
/// splits. `aspect` is the picture's width over its height.
func split(_ lines: [Line], by doc: Layout?, aspect: CGFloat) -> [(line: Line, slot: Slot?)] {
    guard let doc else { return lines.map { ($0, nil) } }
    return lines.flatMap { line -> [(line: Line, slot: Slot?)] in
        var groups: [(slot: Slot?, range: Range<String.Index>, right: CGFloat?)] = []
        var i = line.text.startIndex
        while i < line.text.endIndex {
            guard !line.text[i].isWhitespace else { i = line.text.index(after: i); continue }
            let from = i
            while i < line.text.endIndex, !line.text[i].isWhitespace { i = line.text.index(after: i) }
            // A word Vision gave no box stays with the word before it.
            let box = line.boxOf(from..<i), s = box.flatMap { slot(of: $0, in: doc) }
            if let last = groups.last, let box, let right = last.right, last.slot != s, s != nil,
               sameTable(last.slot, s) || (box.minX - right) * aspect >= line.box.height * 0.5 {
                groups.append((s, from..<i, box.maxX))
            } else if let last = groups.last {
                groups[groups.count - 1] = (last.slot ?? s, last.range.lowerBound..<i, box?.maxX ?? last.right)
            } else {
                groups.append((s, from..<i, box?.maxX))
            }
        }
        guard groups.count > 1 else { return [(line, groups.first?.slot ?? slot(of: line.box, in: doc))] }
        // Text that runs across a column border (a word with a quarter or more on each side) is one cell's text that
        // the document reader cut, as an address in a receipt's header or a header over several columns whose span the
        // document reader lost: it stays whole, in the cell where it starts. Every border between neighbouring columns
        // under the line is checked, not only where its pieces meet: a header's word can lie across a border inside its
        // own piece ("Население," in "Население, тыс. человек", wiki-ru-cities).
        if case .cell(let t, _, _)? = groups[0].slot, groups.allSatisfy({ sameTable($0.slot, groups[0].slot) }) {
            let columns = doc.tables[t].columns
            let borders = zip(columns, columns.dropFirst()).compactMap { a, b -> CGFloat? in
                guard let a, let b else { return nil }
                let x = (a.upperBound + b.lowerBound) / 2
                return line.box.minX < x && x < line.box.maxX ? x : nil
            }
            let across = words(of: line).compactMap(\.box).contains { w in
                borders.contains { w.minX + w.width / 4 <= $0 && $0 <= w.maxX - w.width / 4 }
            }
            if across { return [(line, groups[0].slot)] }
            // The same when the document reader read the whole line in the cell where it starts and nothing in the
            // cells it would be cut into: running text it took for a table (a terminal's command line).
            let own = keys(docText(groups[0].slot, in: doc)), all = keys(line.text)
            if !own.isEmpty, minus(all, own).count * 5 <= all.count,
               groups.dropFirst().allSatisfy({ keys(docText($0.slot, in: doc)).isEmpty }) {
                return [(line, groups[0].slot)]
            }
        }
        return groups.map { g in
            let text = String(line.text[g.range])
            // Ranges in the piece map back to the line by character offsets.
            func back(_ r: Range<String.Index>) -> Range<String.Index>? {
                let a = text.distance(from: text.startIndex, to: r.lowerBound), n = text.distance(from: r.lowerBound, to: r.upperBound)
                guard let lo = line.text.index(g.range.lowerBound, offsetBy: a, limitedBy: g.range.upperBound),
                      let hi = line.text.index(lo, offsetBy: n, limitedBy: g.range.upperBound) else { return nil }
                return lo..<hi
            }
            return (Line(text: text, box: line.boxOf(g.range) ?? line.box, boxOf: { back($0).flatMap(line.boxOf) }, sure: line.sure), g.slot)
        }
    }
}

/// The pieces' texts in Vision's order, except: a table comes out whole where its first piece was, row by row, the
/// pieces of one cell joined by spaces and the cells by tabs (an empty cell keeps its tab, so the columns stay in
/// place when the row is pasted into a spreadsheet); and one-line paragraphs side by side on one row are one line,
/// left to right, joined by tabs. Lines of prose (paragraphs of several lines) are never joined: two columns of an
/// article stay one after the other.
func arrange(_ pieces: [Line], _ slots: [Slot?], _ texts: [String], by doc: Layout?, aspect: CGFloat) -> [TextRow] {
    // A piece that is a line of its own, with what tells whether it was wrapped.
    func row(_ i: Int) -> TextRow {
        var paragraph: Int?
        if case .paragraph(let n)? = slots[i] { paragraph = n }
        return TextRow(text: texts[i], box: pieces[i].box, firstWord: words(of: pieces[i]).first?.box?.width ?? 0, paragraph: paragraph)
    }
    guard let doc else { return pieces.indices.map(row) }
    let alone = pieces.indices.map { i -> Bool in
        guard case .paragraph(let n)? = slots[i] else { return false }
        return doc.paragraphs[n].height < pieces[i].box.height * 1.6
    }
    func apart(_ a: CGRect, _ b: CGRect) -> Bool { a.maxX <= b.minX || b.maxX <= a.minX }
    func sameRow(_ a: CGRect, _ b: CGRect) -> Bool {
        let overlap = min(a.maxY, b.maxY) - max(a.minY, b.minY)
        return overlap >= min(a.height, b.height) * 0.5 && max(a.height, b.height) <= min(a.height, b.height) * 2 && apart(a, b)
    }
    var done = Set<Int>(), tables = Set<Int>(), out: [TextRow] = []
    for i in pieces.indices where !done.contains(i) {
        if case .cell(let t, _, _)? = slots[i] {
            guard tables.insert(t).inserted else { continue }
            out += rows(of: t, doc.tables[t], pieces, slots, texts, aspect: aspect).map { TextRow(text: $0) }
            for j in pieces.indices { if case .cell(t, _, _)? = slots[j] { done.insert(j) } }
            continue
        }
        var beside = [i]
        if alone[i] {
            beside += pieces.indices.filter { $0 != i && !done.contains($0) && alone[$0] && sameRow(pieces[i].box, pieces[$0].box) }
            if beside.filter({ prose(texts[$0]) }).count > 1 { beside = [i] }
        }
        beside.forEach { done.insert($0) }
        out.append(beside.count == 1 ? row(i)
            : TextRow(text: beside.sorted { pieces[$0].box.minX < pieces[$1].box.minX }.map { texts[$0] }.joined(separator: "\t")))
    }
    return out
}

/// One table's rows. Pieces that the document reader put in one cell merged over several columns but that Vision read
/// a column's gap apart (an item and its price, not two halves of a header) go to their own columns; so do pieces it put in one column that Vision
/// read apart at the same place in several rows (a receipt's quantity and price that it read as one cell, "2 780,00").
/// A piece in a cell the document reader found empty, whose words are those its cell on the left has and the line
/// reader there lacks, is the end of that cell's text (a terminal line that Vision broke in two). A cell the line reader
/// found nothing in takes the document reader's text, unless the row already holds those words outside the cells that
/// account for them (a quantity read together with a price); a word of signs ("<=") counts as a word.
func rows(of t: Int, _ table: Layout.Table, _ pieces: [Line], _ slots: [Slot?], _ texts: [String], aspect: CGFloat) -> [String] {
    // Two pieces on one row with a column's gap between them, p on the left. A gap counts from one and a half times the
    // taller piece's height: a word space is about a quarter of it, a flag before a name or a terminal's two aligning
    // spaces about one, a receipt's quantity and price two (measured 2026-12-13: wiki-ru-countries, terminal, receipt-ru).
    func wide(_ p: CGRect, _ q: CGRect) -> Bool {
        min(p.maxY, q.maxY) - max(p.minY, q.minY) >= min(p.height, q.height) * 0.5 && (q.minX - p.maxX) * aspect >= max(p.height, q.height) * 1.5
    }
    func column(_ x: CGFloat) -> Int? {
        table.columns.enumerated().compactMap { n, s in s.map { (n, gap(x, $0)) } }.min { $0.1 < $1.1 }?.0
    }
    func inCell(_ j: Int, _ row: Int, _ c: Int) -> Bool { if case .cell(t, row, c)? = slots[j] { return true }; return false }
    let single = Set(table.cells.filter { $0.columns.count == 1 }.map { [$0.rows.lowerBound, $0.columns.lowerBound] })
    // Where a column splits in two: the place shared by the most wide gaps between pieces of one row, in two rows or
    // more and in more rows than pieces lying across it.
    var cuts: [Int: CGFloat] = [:]
    for c in table.columns.indices where table.columns[c] != nil {
        var gaps: [(row: Int, span: ClosedRange<CGFloat>)] = []
        for row in table.rows.indices where single.contains([row, c]) {
            let mine = pieces.indices.filter { inCell($0, row, c) }.sorted { pieces[$0].box.minX < pieces[$1].box.minX }
            for (a, b) in zip(mine, mine.dropFirst()) {
                let p = pieces[a].box, q = pieces[b].box
                if wide(p, q) { gaps.append((row, p.maxX...q.minX)) }
            }
        }
        let best = gaps.map { g -> (x: CGFloat, rows: Int, span: ClosedRange<CGFloat>) in
            let x = (g.span.lowerBound + g.span.upperBound) / 2, with = gaps.filter { $0.span.contains(x) }
            let span = with.reduce(g.span) { max($0.lowerBound, $1.span.lowerBound)...min($0.upperBound, $1.span.upperBound) }   // all hold x
            return (x, Set(with.map(\.row)).count, span)
        }.max { $0.rows < $1.rows }
        guard let best, best.rows >= 2 else { continue }
        let cut = (best.span.lowerBound + best.span.upperBound) / 2
        let lying = Set(pieces.indices.compactMap { j -> Int? in
            guard case .cell(t, let row, c)? = slots[j], single.contains([row, c]), pieces[j].box.minX < cut, cut < pieces[j].box.maxX else { return nil }
            return row
        })
        if best.rows > lying.count { cuts[c] = cut }
    }
    // A column's place among the fields: after the halves of the columns cut before it, its right half one further.
    func field(_ c: Int, _ x: CGFloat) -> Int {
        c + cuts.keys.filter { $0 < c }.count + (cuts[c].map { x >= $0 ? 1 : 0 } ?? 0)
    }
    let width = table.columns.count + cuts.count
    var grid: [[String]] = []
    for row in table.rows.indices {
        var fields = [[String]](repeating: [], count: width)
        for (j, s) in slots.enumerated() {
            guard case .cell(t, row, var c)? = s else { continue }
            let merged = table.cells.first { $0.rows.lowerBound == row && $0.columns.lowerBound == c }.map { $0.columns.count > 1 } ?? false
            if merged, pieces.indices.contains(where: { k in k != j && slots[k] == s && (wide(pieces[k].box, pieces[j].box) || wide(pieces[j].box, pieces[k].box)) }),
               let own = column(pieces[j].box.midX) { c = own }
            fields[field(c, pieces[j].box.midX)].append(texts[j])
        }
        // The fields each of the document reader's cells in this row covers, and its words.
        let cells = table.cells.filter { $0.rows.lowerBound == row }.map { cell in
            (fields: field(cell.columns.lowerBound, -.infinity)...field(cell.columns.upperBound, .infinity), words: keys(cell.text), text: cell.text)
        }
        func owner(_ f: Int) -> (fields: ClosedRange<Int>, words: [String], text: String)? { cells.first { $0.fields.contains(f) } }
        for f in fields.indices where !fields[f].isEmpty && owner(f).map({ $0.words.isEmpty }) ?? false {
            guard let l = fields.indices.last(where: { $0 < f && !fields[$0].isEmpty }), let left = owner(l), !left.words.isEmpty else { continue }
            let mine = keys(fields[f].joined(separator: " "))
            if minus(mine, minus(left.words, keys(fields[l].joined(separator: " ")))).isEmpty { fields[l] += fields[f]; fields[f] = [] }
        }
        // Words the line reader read in this row beyond what the document reader's cell there accounts for.
        let loose = cells.flatMap { cell in minus(keys(cell.fields.flatMap { fields[$0] }.joined(separator: " ")), cell.words) }
            + fields.indices.filter { owner($0) == nil }.flatMap { keys(fields[$0].joined(separator: " ")) }
        for cell in cells where !cell.words.isEmpty && cell.fields.allSatisfy({ fields[$0].isEmpty }) {
            if minus(cell.words, loose).count * 2 > cell.words.count { fields[cell.fields.lowerBound] = [cell.text.trimmingCharacters(in: .whitespaces)] }
        }
        grid.append(fields.map { $0.joined(separator: " ") })
    }
    // A column empty in every row says nothing and is left out. With one column left, or with rows of nothing but prose
    // side by side in most rows, it is no table (plain text or a page in columns that the document reader took for
    // one): its lines come out as Vision read them, as before. A row with a value beside its prose (a method and what
    // it does) is a table's.
    let used = grid.first.map { $0.indices.filter { c in grid.contains { !$0[c].isEmpty } } } ?? []
    let filled = grid.map { $0.filter { !$0.isEmpty } }
    let rowsOfProse = filled.filter { $0.count > 1 && $0.allSatisfy(prose) }.count, rowsOfCells = filled.filter { $0.count > 1 }.count
    if used.count < 2 || rowsOfProse * 2 > rowsOfCells {
        return slots.indices.filter { if case .cell(t, _, _)? = slots[$0] { return true }; return false }.map { texts[$0] }
    }
    var out: [String] = []
    for fields in grid {
        let line = used.map { fields[$0] }.joined(separator: "\t").replacingOccurrences(of: "\t+$", with: "", options: .regularExpression)
        if !line.trimmingCharacters(in: .whitespaces).isEmpty { out.append(line) }
    }
    return out
}

func barcodes(_ image: CGImage) async -> [String] {
    var payloads: [String] = []
    if #available(macOS 15, *) {
        payloads = (try? await throughGate { try await DetectBarcodesRequest().perform(on: image).compactMap { $0.payloadString } }) ?? []
    } else {
        payloads = (try? await onVisionQueue {
            let r = VNDetectBarcodesRequest()
            try VNImageRequestHandler(cgImage: image).perform([r])
            return (r.results ?? []).compactMap { $0.payloadStringValue }
        }) ?? []
    }
    var seen = Set<String>()
    return payloads.map(printable).filter { !$0.isEmpty && seen.insert($0).inserted }
}

/// A code's payload is somebody else's text that nobody has read: without control characters, which a terminal would obey
/// (`pixlift-cli ocr`), and with no empty end. Its line ends stay, one kind of them (a contact card, a calendar event).
func printable(_ payload: String) -> String {
    let lines = payload.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
    let kept = lines.unicodeScalars.filter { $0 == "\n" || $0 == "\t" || $0.properties.generalCategory != .control }
    return String(String.UnicodeScalarView(kept)).trimmingCharacters(in: .whitespacesAndNewlines)
}

// MARK: cleanup of Vision's typical slips

let latinToCyr: [Character: Character] = ["a": "а", "e": "е", "o": "о", "p": "р", "c": "с", "y": "у", "x": "х", "i": "і",
    "A": "А", "B": "В", "E": "Е", "K": "К", "M": "М", "H": "Н", "O": "О", "P": "Р", "C": "С", "T": "Т", "X": "Х", "I": "І"]
let cyrToLatin: [Character: Character] = Dictionary(latinToCyr.map { ($1, $0) }, uniquingKeysWith: { a, _ in a })

func isCyr(_ c: Character) -> Bool { c.unicodeScalars.allSatisfy { (0x400...0x4FF).contains($0.value) } }
func isLat(_ c: Character) -> Bool { c.isLetter && c.unicodeScalars.allSatisfy { $0.value < 0x250 } }

// A word mixing Latin and Cyrillic letters is an OCR slip: bring lookalikes to the word's main script.
func fixWord(_ w: Substring) -> String {
    let cyr = w.filter(isCyr).count, lat = w.filter(isLat).count
    guard cyr > 0, lat > 0 else { return String(w) }
    let map = cyr >= lat ? latinToCyr : cyrToLatin
    let fixed = String(w.map { map[$0] ?? $0 })
    return (fixed.filter(isCyr).count == 0 || fixed.filter(isLat).count == 0) ? fixed : String(w)
}

// A one-letter Latin word before a Cyrillic one is a Cyrillic word ("request y гілці"). Lowercase
// only: "Vitamin C для" keeps its Latin C. Only letters that are words in Russian or Ukrainian: «x равно 5» keeps its x.
// A table row's cells are taken one by one, so a cell's first word counts.
func fixLoneLetters(_ line: String) -> String {
    line.components(separatedBy: "\t").map { cell in
        var words = cell.components(separatedBy: " ")
        for i in words.indices.dropLast() where words[i].count == 1 && words[i + 1].first.map(isCyr) == true {
            if let c = words[i].first, "aocyi".contains(c), let cyr = latinToCyr[c] { words[i] = String(cyr) }
        }
        return words.joined(separator: " ")
    }.joined(separator: "\t")
}

func clean(_ line: String) -> String {
    var out = ""
    var start = line.startIndex
    for i in line.indices where !line[i].isLetter {
        out += fixWord(line[start..<i]); out.append(line[i]); start = line.index(after: i)
    }
    out += fixWord(line[start...])
    out = fixLoneLetters(out)
    if out.contains(where: isCyr) { out = out.replacingOccurrences(of: "Nº", with: "№").replacingOccurrences(of: "N°", with: "№") }
    // Spaces only: a table row may start with the tab of an empty first cell.
    return out.trimmingCharacters(in: CharacterSet(charactersIn: " "))
}

// Text the person can see wins: a barcode's payload is copied only when the area holds no text, so a faint QR code
// inside a selected passage can't swap what they meant to copy (security pass 2026-11-14: a QR at 2 % contrast
// decodes, and its payload used to replace the text).
func textFor(_ image: CGImage) async throws -> String {
    async let codes = barcodes(image)
    let text = try await recognizeBest(image).map(clean).joined(separator: "\n")
    let qr = await codes
    if qr.isEmpty || !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return text }
    return qr.joined(separator: "\n")
}

// MARK: pictures from files

/// The pictures in a file as a person sees them: every page of a TIFF (a scan, a fax), turned as the camera was held, and
/// with nothing see-through, which Vision takes for black; one at a time, since a long scan's do not fit in memory
/// together. Nil when the file is no picture; a page that cannot be read is passed over. (Half a file cannot be told from a
/// whole one: ImageIO calls both complete, measured 2026-12-22 on PNG, JPEG and HEIC.)
func pages(of file: URL) -> AnySequence<CGImage>? {
    guard let src = CGImageSourceCreateWithURL(file as CFURL, nil), CGImageSourceGetCount(src) > 0,
          CGImageSourceCreateImageAtIndex(src, 0, nil) != nil else { return nil }
    let count = CGImageSourceGetType(src) as String? == "public.tiff" ? CGImageSourceGetCount(src) : 1   // elsewhere the others are sizes or frames
    // A TIFF holds sizes too (a picture at 1x and 2x, smaller copies): the same shape in other pixels is the same page.
    let indices = (0..<count).filter { i in
        let p = CGImageSourceCopyPropertiesAtIndex(src, i, nil) as? [CFString: Any]
        guard let w = p?[kCGImagePropertyPixelWidth] as? CGFloat, let h = p?[kCGImagePropertyPixelHeight] as? CGFloat, w > 0, h > 0 else { return true }
        let first = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
        let fw = first?[kCGImagePropertyPixelWidth] as? CGFloat ?? 0, fh = first?[kCGImagePropertyPixelHeight] as? CGFloat ?? 1
        let copy = i > 0 && abs(w - fw) > 1 && abs(w / h - fw / fh) < 0.01 * w / h
        return !copy
    }
    return AnySequence(indices.lazy.compactMap { page(src, $0) })
}

private func page(_ src: CGImageSource, _ i: Int) -> CGImage? {
    guard let image = CGImageSourceCreateImageAtIndex(src, i, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) else { return nil }
    let about = CGImageSourceCopyPropertiesAtIndex(src, i, nil) as? [CFString: Any]
    let turned = (about?[kCGImagePropertyOrientation] as? NSNumber)?.int32Value ?? 1
    let clear = ![.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo)
    guard turned != 1 || clear else { return image }
    var picture = CIImage(cgImage: image).oriented(forExifOrientation: turned)
    if clear {
        // White under dark text, black under light: the ground its letters were drawn for.
        let ground: CIColor = isLight(image) ? .black : .white
        picture = picture.composited(over: CIImage(color: ground).cropped(to: picture.extent))
    }
    return ciContext.createCGImage(picture, from: picture.extent.integral) ?? image
}

/// Whether what is drawn on a see-through picture is light: the mean of its colour by how solid it is.
private func isLight(_ image: CGImage) -> Bool {
    var px = [UInt8](repeating: 0, count: 64 * 64 * 4)
    guard let c = CGContext(data: &px, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 256, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
    c.draw(image, in: CGRect(x: 0, y: 0, width: 64, height: 64))
    var light = 0.0, solid = 0.0
    for i in stride(from: 0, to: px.count, by: 4) {
        light += 0.3 * Double(px[i]) + 0.59 * Double(px[i + 1]) + 0.11 * Double(px[i + 2]); solid += Double(px[i + 3])
    }
    return solid > 0 && light / solid > 0.6
}

// MARK: self-test and cache repair

func card(_ text: String, points: CGFloat, canvas: CGSize? = nil) -> CGImage {
    let a = NSAttributedString(string: text, attributes: [.font: NSFont(name: "Helvetica Neue", size: points * 2) ?? NSFont.systemFont(ofSize: points * 2), .foregroundColor: NSColor.black])
    let s = a.boundingRect(with: NSSize(width: 6000, height: 6000), options: [.usesLineFragmentOrigin]).size
    let size = canvas ?? CGSize(width: s.width + 80, height: s.height + 60)
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width), pixelsHigh: Int(size.height), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    NSColor.white.setFill(); NSRect(origin: .zero, size: size).fill()
    a.draw(in: NSRect(x: 40, y: 30, width: s.width + 2, height: s.height + 2))
    NSGraphicsContext.restoreGraphicsState()
    return rep.cgImage!
}

/// Gives paragraphs.swift macOS's spelling dictionaries: English, Russian, Ukrainian and the person's own languages. One word at a
/// time, under a lock: Copy Text runs off the main thread, and on the command line the main thread waits for it.
let spelling: Void = {
    let checker = NSSpellChecker.shared, lock = NSLock()
    let own = (["en", "ru", "uk"] + Locale.preferredLanguages.map { String($0.prefix { $0 != "-" }) })
    let languages = Array(Set(own)).filter { l in checker.availableLanguages.contains { $0 == l || $0.hasPrefix(l + "_") } }
    let cyrillic = Set(["ru", "uk", "be", "bg", "sr", "mk"])
    // One that takes what is no word in its letters says nothing (macOS 27: Greek, Hebrew, Arabic, Korean, Hindi, Polish take
    // every Latin one): with it «well-known» was joined into «wellknown».
    let judges = languages.filter { l in checker.checkSpelling(of: cyrillic.contains(l) ? "щжфхцз" : "xqzvbnk", startingAt: 0, language: l, wrap: false, inSpellDocumentWithTag: 0, wordCount: nil).length > 0 }
    isWord = { word in
        lock.lock(); defer { lock.unlock() }
        // A dictionary lets through whatever is not in its letters: to the English one every Russian word is right.
        let own = word.unicodeScalars.contains { (0x0400...0x04FF).contains($0.value) }
        return judges.contains { cyrillic.contains($0) == own && checker.checkSpelling(of: word, startingAt: 0, language: $0, wrap: false, inSpellDocumentWithTag: 0, wordCount: nil).length == 0 }
    }
}()

func distance(_ a: [Character], _ b: [Character]) -> Int {
    if a.isEmpty || b.isEmpty { return max(a.count, b.count) }
    var p = Array(0...b.count)
    for i in 1...a.count {
        var c = [i]
        for j in 1...b.count { c.append(min(p[j] + 1, c[j - 1] + 1, p[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))) }
        p = c
    }
    return p[b.count]
}

// Lines for the self-test, one for each model; a model this system's Vision lacks is left out.
// Four to a card: macOS 27.3 leaves the Korean line out of eight scripts on one card at 13 pt, and reads it with three
// others. That is this Vision and no bad compile, but the app compiled the model three times and warned at every launch
// (2026-12-22; OCR.app's e30af96).
let cardTexts: [String] = {
    let scripts = Set(visionLanguages().compactMap { $0.split(separator: "-").dropFirst().first.map(String.init) })
    let others = [("Jpan", "今日は天気がとても良いので公園を散歩しました。"), ("Kore", "오늘 날씨가 정말 좋아서 공원을 산책했습니다."),
                  ("Thai", "วันนี้อากาศดีมาก เราจึงไปเดินเล่นในสวน"), ("Arab", "الطقس جميل جدا اليوم لذلك ذهبنا إلى الحديقة."),
                  ("Deva", "आज मौसम बहुत अच्छा है इसलिए हम घूमने गए।")]
    return (["Ещё вчера съёмка шла по плану, жёлтый свет.", "Їжак ґречно просив у бджоли ще трохи меду.",
             "The quick brown fox jumps over the lazy dog."] + others.filter { scripts.contains($0.0) }.map(\.1)).chunks(of: 4).map { $0.joined(separator: "\n") }
}()

extension Array {
    func chunks(of n: Int) -> [[Element]] { stride(from: 0, to: count, by: n).map { Array(self[$0..<Swift.min($0 + n, count)]) } }
}

// Returns nil when Vision reads the card right, else a description of what went wrong.
func selfTest() async -> String? {
    // Two ordinary sizes. A card of small text on a whole empty screen was tried too: Vision itself misreads
    // it on macOS 13 and 15 (measured), so it warned at every launch about nothing.
    let cases = [13.0, 20.0].flatMap { points in cardTexts.map { ($0, card($0, points: points)) } }
    for (n, (text, img)) in cases.enumerated() {
        let want = Array(text.replacingOccurrences(of: "\n", with: " "))
        let count = text.split(separator: "\n").count
        do {
            let got = try await recognizeBest(img, structure: false)
            let text = Array(got.joined(separator: " "))
            let errors = distance(want, text)
            if got.count != count || errors > want.count / 20 {
                return "card \(n + 1) (\(img.width)x\(img.height)): \(got.count) of \(count) lines, \(errors) wrong characters\n" + got.joined(separator: "\n")
            }
        } catch {
            return "card \(n + 1): \(error)"
        }
    }
    return nil
}

func modelCache() -> URL {
    let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
    return caches.appendingPathComponent(Bundle.main.bundleIdentifier ?? "OCR").appendingPathComponent("com.apple.e5rt.e5bundlecache")
}


// MARK: capture and engine (OCR.app's, with screencapture's path in one place)

func captureSelection(_ crosshair: Crosshair) async -> CGImage? {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("ocr-\(UUID().uuidString).png")
    defer { try? FileManager.default.removeItem(at: file) }
    guard await crosshair.select(["-i", "-x", "-o", "-r", "-J", "selection"], to: file) else { return nil }
    // Read the bytes and decode now: an image made from the URL decodes lazily, after the defer
    // has deleted the file, and Vision then gets a blank picture (no text, no error). 2026-10-22.
    guard let data = try? Data(contentsOf: file), // Esc: no file
          let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
    return CGImageSourceCreateImageAtIndex(src, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
}

actor Engine {
    var ready = false
    var failure: String?
    // One warm-up, however many ask: the actor is free at every await inside it, so a hot key pressed during the
    // launch's warm-up found ready false and ran a second self-test beside the first (the model cache it may remove
    // being compiled by the other), and the press waited for both. OCR.app's 942560c.
    private var warming: Task<Void, Never>?

    func warmUp() async {
        if warming == nil { warming = Task { await self.warmUpOnce() } }
        await warming?.value
    }

    private func warmUpOnce() async {
        // A macOS that reads the card its own way fails it with sound models too (27.3, 2026-12-22), and then every launch threw the
        // models away and compiled them three times, with Copy Text waiting. Rebuilt in vain once, not again on this macOS
        // for a week: a full disk fails it too, and a cache may break later.
        let system = ProcessInfo.processInfo.operatingSystemVersionString, key = "selfTestFailedOn"   // nosemgrep (the name of a settings key, not a secret)
        let failed = UserDefaults.standard.dictionary(forKey: key)
        let inVain = failed?["system"] as? String == system && (failed?["date"] as? Date).map { Date().timeIntervalSince($0) < 7 * 86400 } ?? false
        for attempt in 1...3 {
            if let problem = await selfTest() {
                if inVain { break }
                failure = "Self-test failed (attempt \(attempt) of 3), model cache rebuilt.\n\(problem)"
                try? FileManager.default.removeItem(at: modelCache())
            } else {
                failure = nil
                UserDefaults.standard.removeObject(forKey: key)
                break
            }
        }
        if failure != nil { UserDefaults.standard.set(["system": system, "date": Date()], forKey: key) }   // nosemgrep (the macOS build and a date in the app's own defaults, nothing private)
        // The document reader compiles its own model on first use (tables and columns); now, not on the first copy.
        // Before macOS 26 there is none, and no card is drawn for it.
        if #available(macOS 26, *) { _ = await layout(of: card(cardTexts[0], points: 13)) }
        ready = true
        visionLimit = 20
    }

    /// The text of a picture. A key pressed while the models are still being made ready waits here, with its picture taken.
    func text(of image: CGImage) async -> Result<String, Error> {
        if !ready { await warmUp() }
        defer { ciContext.clearCaches() }
        do { return .success(try await textFor(image)) }
        catch {
            do { return .success(try await textFor(image)) } catch { return .failure(error) }
        }
    }
}
