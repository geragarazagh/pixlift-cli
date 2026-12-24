// Copy Text gives a paragraph as one line, as it was written, not cut where the window happened to wrap it. Vision reads
// lines as they stand on the screen; pasted into a message or a note, each kept its break. The rule is the one that made
// the break: a line was wrapped when the next line's first word had no room left at its end. A line that ends sooner was
// ended by its author (a list, an address, a poem, a menu) and stays a line.
//
// When unsure, the break stays, as before: joining two commands or two list items does more harm than a break left in.
// - Only prose is joined (prose() in ocr.swift: four words or more, mostly letters), in lines of one block: one size, one
//   left edge, even spacing, and one paragraph where the document reader (macOS 26) tells them apart.
// - Two lines alone say little about the width of their block, so the first join of a block needs a next line that starts
//   with a small letter (or a comma at the break) and a line before it that does not end a sentence. Once a block has one, its other full lines are
//   joined too, a capital letter or a full stop at the break or not.
// - Text in a fixed-width font (a terminal, code) is never joined: there a line is a line. Told by the letters: in such a
//   font a line is as wide as its number of characters, in any other as the letters it holds.
// - Scripts without small letters (Chinese, Japanese, Arabic, Hebrew and the like) are left as they were read.
//
// Foundation only: it can be tested with no picture and no Vision (tests/main.swift, «rules»).

import Foundation

/// A line of the result. `box` nil: a table's row or a row of label and value, never joined to another.
struct TextRow {
    var text: String
    var box: CGRect?             // normalized, origin at the bottom left, as Line's
    var firstWord: CGFloat = 0   // width of its first word, in the same units
    var paragraph: Int?          // the document reader's paragraph, when there is one
}

/// The rows with the lines of each wrapped paragraph joined. `aspect`: the picture's width over its height.
func unwrapped(_ rows: [TextRow], aspect: CGFloat) -> [String] {
    var out: [String] = []
    for block in blocks(rows, aspect: aspect) {
        let joins = wraps(block, aspect: aspect)
        for (i, row) in block.enumerated() {
            if i > 0, joins[i - 1], let last = out.popLast() { out.append(joined(last, row.text)) } else { out.append(row.text) }
        }
    }
    return out
}

/// Rows in runs that could be one text: each under the one before, of its size, near its left edge, evenly spaced.
func blocks(_ rows: [TextRow], aspect: CGFloat) -> [[TextRow]] {
    var out: [[TextRow]] = []
    var step: CGFloat = 0   // the smallest distance between two lines of the current block
    for row in rows {
        guard let last = out.last?.last, let a = last.box, let b = row.box,
              last.paragraph == nil || row.paragraph == nil || last.paragraph == row.paragraph,
              min(a.height, b.height) >= max(a.height, b.height) * 0.65,
              abs(a.minX - b.minX) * aspect <= max(a.height, b.height) * 3 else { out.append([row]); continue }
        let down = a.midY - b.midY, h = max(a.height, b.height)
        guard down > h * 0.6, down < h * 2.2 else { out.append([row]); continue }
        if out[out.count - 1].count == 1 {
            out[out.count - 1].append(row); step = down
        } else if down > step * 1.35 {
            out.append([row])   // a wider gap: the next paragraph
        } else if down * 1.35 < step {
            // The gap before was the wider one: the line before belongs with this one.
            out[out.count - 1].removeLast(); out.append([last, row]); step = down
        } else {
            out[out.count - 1].append(row); step = min(step, down)
        }
    }
    return out
}

/// For each line but the last: the break after it was made by wrapping.
func wraps(_ block: [TextRow], aspect: CGFloat) -> [Bool] {
    guard block.count > 1, let right = block.compactMap({ $0.box?.maxX }).max(), !fixedWidth(block, aspect: aspect) else {
        return Array(repeating: false, count: max(block.count - 1, 0))
    }
    let pairs = Array(zip(block, block.dropFirst()))
    // The room left at a line's end after the next word and the space before it (a quarter of the line's height), in
    // heights of the line. None left: the line is full. Vision's boxes are a tenth of a height off, hence 0.15.
    let room = pairs.map { a, b in
        a.box.map { ((right - $0.maxX) - b.firstWord) * aspect / $0.height - 0.25 } ?? 9
    }
    let full = room.map { $0 < 0.15 }
    let sure = pairs.indices.map { i in
        full[i] && prose(pairs[i].0.text) && !endsSentence(pairs[i].0.text)
            && (startsSmall(pairs[i].1.text) || pairs[i].0.text.hasSuffix(",") && startsText(pairs[i].1.text))
    }
    guard sure.contains(true) else { return sure }
    // A line that ended early with a small letter after it: an author who starts lines so (a list, a poem), and then the
    // full lines are chance. A brace at an end, or semicolons at half of them: code in a text font.
    let ownBreaks = pairs.indices.contains { room[$0] > 0.4 && startsSmall(pairs[$0].1.text) }
    let code = block.contains { "{}".contains($0.text.last ?? " ") } || block.filter { $0.text.hasSuffix(";") }.count * 2 >= block.count
    if ownBreaks || code { return pairs.map { _ in false } }
    return pairs.indices.map { i in
        let (a, b) = pairs[i]
        guard let p = a.box, let q = b.box else { return false }
        return sure[i] || full[i] && startsText(b.text) && abs(p.minX - q.minX) * aspect <= p.height * 0.6
    }
}

/// The two halves of a wrapped line. A hyphen at the break goes with it («exam-» «ple»), except where the word is written
/// with one: after a short first half («из-» «за», «re-» «use»), before a Russian particle («кто-» «нибудь»), or where the
/// halves are words and the whole is none («well-» «known»; ocr.swift, `isWord`).
func joined(_ a: String, _ b: String) -> String {
    guard a.hasSuffix("-") || a.hasSuffix("\u{2010}"), a.dropLast().last?.isLetter == true, startsSmall(b) else { return a + " " + b }
    let first = a.dropLast().reversed().prefix { $0.isLetter }.count
    let second = b.prefix { $0.isLetter }
    if first <= 3 || ["то", "либо", "нибудь", "таки"].contains(String(second)) { return a + b }
    let half = String(a.dropLast().reversed().prefix { $0.isLetter }.reversed())
    if let isWord, !isWord(half + second), isWord(half), isWord(String(second)) { return a + b }
    return a.dropLast() + b
}

/// macOS's spelling dictionaries, set by the app (ocr.swift); none in a test of the rule alone.
nonisolated(unsafe) var isWord: ((String) -> Bool)?

private let opening = "«“„\"'‘(["

func startsSmall(_ s: String) -> Bool {
    let rest = s.drop { opening.contains($0) }
    // «note: …» and «key: value» start a line of their own.
    return rest.first?.isLowercase == true && s.prefix { !$0.isWhitespace }.last != ":"
}

/// Not a list's item: no bullet, dash or number in front.
func startsText(_ s: String) -> Bool {
    s.range(of: "^([0-9]{1,3}[.)]|[^\\p{L}\\p{N}]+)(\\s|$)", options: .regularExpression) == nil
}

func endsSentence(_ s: String) -> Bool {
    guard let c = s.last(where: { !"»”“\"'’)]".contains($0) }) else { return false }
    return ".!?:;…".contains(c)
}

/// Whether the block is set in a fixed-width font: its lines' widths follow the number of characters better than the letters.
func fixedWidth(_ block: [TextRow], aspect: CGFloat) -> Bool {
    let lines = block.filter { $0.text.count >= 8 && $0.box != nil }
    guard lines.count > 1 else { return false }
    // How far apart the lines' widths per unit lie, as a ratio less one.
    func spread(_ units: (String) -> CGFloat) -> CGFloat {
        let each = lines.map { $0.box!.width / units($0.text) }
        return each.max()! / each.min()! - 1
    }
    let fixed = spread { CGFloat($0.count) }
    return fixed < 0.025 && fixed * 1.5 < spread { $0.reduce(0) { $0 + letterWidth($1) } }
}

/// A character's usual width in a text font, as a part of its size: enough to tell «ill» from «mom».
func letterWidth(_ c: Character) -> CGFloat {
    if "iljI.,:;'’|!ії ".contains(c) { return 0.27 }
    if "ftr()[]-\"/\\1г".contains(c) { return 0.38 }
    if "mwMW—…@%шщюжыфмШЩЮЖЫФМ".contains(c) { return 0.86 }
    if c.isUppercase { return 0.68 }
    return "kszvxyceуксзхтчэ".contains(c) ? 0.55 : 0.6
}
