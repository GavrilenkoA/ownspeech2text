import AppKit
import Foundation

/// Learning from the user's corrections.
///
/// The user fixes a dictation (in History, in the quick panel, or right in the field after the text was pasted).
/// `Corrections.diff` aligns the inserted text with the corrected one and classifies every change:
///
///   misheard   "тритоне" → "Triton", "ранер" → "ранкер"      sounds alike: the speech model heard it wrong
///   spelling   "catboost" → "CatBoost", "аб тест" → "АБ-тест"  same letters, other case / spacing / hyphen
///   form       "маржа" → "маржу"                             another form of the same word (grammar, not a term)
///   wording    "сделал" → "реализовал"                       the user changed their mind
///   casing     "можно" → "Можно", "все" → "всё"               sentence capital or ё only
///
/// Misheard and spelling changes whose target is a term (other script, capitals, not a dictionary word) or whose
/// source is not a word at all become rules. A rule does three things on every later dictation:
///   1. its target goes to Whisper's initial prompt next to the Settings vocabulary (soft bias),
///   2. the source is replaced by the target in the transcript and in the final text (hard, with Russian endings),
///   3. its target goes to the cleanup prompt as `User's dictionary`, and the guard allows it.
/// A rule the user reverts is demoted to a hint (1 and 3 only). Every correction is also kept with its audio in
/// `corrections/` as data for fine-tuning and as true references for the accuracy bench.
public struct CorrectionRule: Codable, Identifiable, Hashable, Sendable {
    public var from: String        // as heard: "кат буст"
    public var to: String          // as meant: "CatBoost"
    public var count = 1           // times the user made this correction
    public var applied = 0         // times Murmur applied it
    public var created = Date()
    public var lastSeen = Date()
    public var replace = true      // false = hint only: biases the models, never rewrites the text
    public var source = "edit"     // edit (History / panel) | field (edited in place) | manual
    public var id: String { Corrections.key(from) }

    public init(from: String, to: String, replace: Bool = true, source: String = "edit") {
        self.from = from; self.to = to; self.replace = replace; self.source = source
    }
}

public struct CorrectionEdit: Codable, Hashable, Identifiable, Sendable {
    public enum Kind: String, Codable, Sendable { case misheard, spelling, form, wording, casing, insert, delete }
    public enum Action: String, Codable, Sendable { case replace, hint, none }
    public var from: String
    public var to: String
    public var kind: Kind
    public var similarity: Double
    public var action: Action      // what Murmur would do with it on its own; the UI may override
    public var id: String { from + "\u{1}" + to }

    public init(from: String, to: String, kind: Kind, similarity: Double, action: Action) {
        self.from = from; self.to = to; self.kind = kind; self.similarity = similarity; self.action = action
    }
}

/// One corrected dictation: a training / evaluation example.
public struct CorrectionEvent: Codable, Identifiable, Sendable {
    public var id: UUID            // the history item
    public var date = Date()
    public var source: String      // history | panel | field
    public var appName: String?
    public var bundleID: String?
    public var category: String?
    public var language: String?
    public var asrModel: String?
    public var llmModel: String?
    public var transcript: String  // speech model output
    public var text: String        // what was inserted
    public var corrected: String   // what the user made of it
    public var audioFile: String?  // in corrections/
    public var audioSeconds: Double = 0
    public var edits: [CorrectionEdit] = []

    public init(id: UUID, source: String, transcript: String, text: String, corrected: String) {
        self.id = id; self.source = source; self.transcript = transcript; self.text = text; self.corrected = corrected
    }

    public var audioURL: URL? { audioFile.map { Paths.corrections.appendingPathComponent($0) } }
}

/// "Is this an ordinary word of the language?" — the system spelling dictionary (ru for Cyrillic, en for Latin).
public struct Lexicon: @unchecked Sendable {
    let known: (String, String) -> Bool
    public init(_ known: @escaping (String, String) -> Bool) { self.known = known }

    public static let system: Lexicon = {
        let langs = Set(NSSpellChecker.shared.availableLanguages)
        return Lexicon { word, lang in
            guard langs.contains(lang) else { return false }
            let r = NSSpellChecker.shared.checkSpelling(of: word, startingAt: 0, language: lang, wrap: false,
                                                        inSpellDocumentWithTag: 0, wordCount: nil)
            return r.location == NSNotFound
        }
    }()
    /// Nothing is a known word: every sound-alike change is learned (tests, machines without a dictionary).
    public static let none = Lexicon { _, _ in false }
}

public enum Corrections {
    static let misheardSim = 0.6
    static let maxPhrase = 4
    static let maxPromptChars = 480        // Whisper keeps 224 prompt tokens; ~2 characters per token in Russian
    /// Russian case endings a term may take ("в тритоне", "ранкеров").
    static let endings = ["ами", "ями", "ого", "ему", "ому", "ах", "ях", "ам", "ям", "ом", "ем", "ой", "ей", "ов", "ев",
                          "ою", "ею", "ую", "юю", "ая", "яя", "ое", "ее", "ые", "ие", "ых", "их", "ым", "им",
                          "а", "я", "у", "ю", "е", "и", "ы", "о", "ь"]

    // ------------------------------------------------------------------ tokens
    struct Tok {
        let text: String
        let key: String
        let start: Int   // scalar offsets in the source
        let end: Int
    }

    static func fold(_ s: String) -> String { Py.casefold(s).replacingOccurrences(of: "ё", with: "е") }

    /// Words (`\w` runs joined by inner - ' ’), with their place in the text.
    static func tokens(_ s: String) -> (toks: [Tok], scalars: [Unicode.Scalar]) {
        let c = Py.scalars(s)
        var out: [Tok] = []
        var k = 0
        while k < c.count {
            if !Py.isWord(c[k]) { k += 1; continue }
            let start = k
            while k < c.count && Py.isWord(c[k]) { k += 1 }
            while k + 1 < c.count && (c[k] == "-" || c[k] == "'" || c[k] == "’") && Py.isWord(c[k + 1]) {
                k += 1
                while k < c.count && Py.isWord(c[k]) { k += 1 }
            }
            let t = Py.str(c[start..<k])
            out.append(Tok(text: t, key: fold(t), start: start, end: k))
        }
        return (out, c)
    }

    /// Rule identity: folded words, hyphens as spaces.
    public static func key(_ s: String) -> String {
        tokens(s.replacingOccurrences(of: "-", with: " ")).toks.map(\.key).joined(separator: " ")
    }

    static func letters(_ s: String) -> String {
        Py.str(fold(s).unicodeScalars.filter { Py.isWord($0) && $0 != "_" })
    }

    static func hasCyrillic(_ s: String) -> Bool { s.unicodeScalars.contains(where: Py.isCyrillic) }
    static func hasLatin(_ s: String) -> Bool { s.unicodeScalars.contains { ($0.value | 0x20) >= 97 && ($0.value | 0x20) <= 122 && $0.value < 128 } }
    static func isCyrillicWord(_ s: String) -> Bool { !s.isEmpty && s.unicodeScalars.allSatisfy(Py.isCyrillic) }

    // ------------------------------------------------------------------ alignment
    enum Op { case eq(Int, Int), sub(Int, Int), del(Int), ins(Int) }

    static func align(_ a: [String], _ b: [String]) -> [Op] {
        let n = a.count, m = b.count
        var d = [[Int32]](repeating: [Int32](repeating: 0, count: m + 1), count: n + 1)
        for i in 0...n { d[i][0] = Int32(i) }
        for j in 0...m { d[0][j] = Int32(j) }
        if n > 0 && m > 0 {
            for i in 1...n {
                for j in 1...m {
                    d[i][j] = min(d[i - 1][j] + 1, d[i][j - 1] + 1, d[i - 1][j - 1] + (a[i - 1] != b[j - 1] ? 1 : 0))
                }
            }
        }
        var ops: [Op] = []
        var i = n, j = m
        while i > 0 || j > 0 {
            if i > 0 && j > 0 && d[i][j] == d[i - 1][j - 1] + (a[i - 1] != b[j - 1] ? 1 : 0) {
                ops.append(a[i - 1] == b[j - 1] ? .eq(i - 1, j - 1) : .sub(i - 1, j - 1)); i -= 1; j -= 1
            } else if i > 0 && d[i][j] == d[i - 1][j] + 1 {
                ops.append(.del(i - 1)); i -= 1
            } else {
                ops.append(.ins(j - 1)); j -= 1
            }
        }
        return ops.reversed()
    }

    /// Word error rate parts, as tools/eval/report.py counts them (case, ё, hyphens and punctuation do not matter).
    public static func wordErrors(ref: String, hyp: String) -> (errors: Int, words: Int) {
        let r = tokens(ref.replacingOccurrences(of: "-", with: " ")).toks.map(\.key)
        let h = tokens(hyp.replacingOccurrences(of: "-", with: " ")).toks.map(\.key)
        var e = 0
        for op in align(r, h) { if case .eq = op { continue }; e += 1 }
        return (e, r.count)
    }

    // ------------------------------------------------------------------ diff
    struct Chunk { var a: Range<Int>; var b: Range<Int> }

    private struct Side {
        let toks: [Tok]
        let scalars: [Unicode.Scalar]

        func words(_ r: Range<Int>) -> [String] { toks[r].map(\.text) }

        /// The text from the first to the last word of `r`, with "C++", "#tag" kept whole.
        func surface(_ r: Range<Int>) -> String {
            guard !r.isEmpty else { return "" }
            var s = toks[r.lowerBound].start, e = toks[r.upperBound - 1].end
            while e < scalars.count && "+#".unicodeScalars.contains(scalars[e]) { e += 1 }
            while s > 0 && "@#".unicodeScalars.contains(scalars[s - 1]) { s -= 1 }
            return Py.str(scalars[s..<e])
        }

        /// Sentence punctuation or a line break between word j-1 and word j (or j is the first word).
        func sentenceStart(_ j: Int) -> Bool {
            guard j > 0 else { return true }
            return scalars[toks[j - 1].end..<toks[j].start].contains { ".!?…\n".unicodeScalars.contains($0) }
        }

        /// A capital that is not just the start of a sentence: "Triton", "CatBoost", "GPU".
        func capital(_ j: Int) -> Bool {
            let c = Py.scalars(toks[j].text)
            if c.dropFirst().contains(where: Py.isUpper) { return true }
            return (c.first.map(Py.isUpper) ?? false) && !sentenceStart(j)
        }
    }

    /// Changes between what was inserted and what the user made of it, classified.
    public static func diff(original: String, corrected: String, lexicon: Lexicon = .system) -> [CorrectionEdit] {
        let (at, asc) = tokens(original), (bt, bsc) = tokens(corrected)
        let A = Side(toks: at, scalars: asc), B = Side(toks: bt, scalars: bsc)
        var ops = align(at.map(\.key), bt.map(\.key))
        // Same word, another spelling of it (case, ё): a change too.
        ops = ops.map { op in
            if case .eq(let i, let j) = op, at[i].text != bt[j].text { return .sub(i, j) }
            return op
        }
        var twin = [Int: Int]()   // corrected word -> the identical original word
        for op in ops { if case .eq(let i, let j) = op { twin[j] = i } }

        var chunks: [Chunk] = []
        var i0 = 0, j0 = 0, i1 = 0, j1 = 0, open = false
        func close() {
            if open { chunks += segment(Chunk(a: i0..<i1, b: j0..<j1), A, B) }
            open = false
        }
        for op in ops {
            switch op {
            case .eq(let i, let j): close(); i0 = i + 1; j0 = j + 1; i1 = i0; j1 = j0
            case .sub(let i, let j): open = true; i1 = i + 1; j1 = j + 1
            case .del(let i): open = true; i1 = i + 1
            case .ins(let j): open = true; j1 = j + 1
            }
        }
        close()

        func classify(_ c: Chunk) -> CorrectionEdit { Self.classify(c, A, B, lexicon) }
        func termish(_ j: Int) -> Bool { hasLatin(bt[j].text) || (Py.scalars(bt[j].text).first.map(Py.isUpper) ?? false) }

        // Two neighbouring fixes that make one name are one rule when a part is an ordinary word: "фактор сервис" →
        // "Factor Service" must not teach "сервис" → "Service". A part that is no word ("галееву") is safe alone
        // and stays its own rule, so it also works in other phrases and forms.
        func ordinary(_ c: Chunk) -> Bool { A.words(c.a).contains { isKnown(Py.casefold($0), lexicon) } }
        var merged: [Chunk] = [], alone: [Chunk] = []
        for c in chunks {
            if let p = merged.last, p.a.upperBound == c.a.lowerBound, p.b.upperBound == c.b.lowerBound,
               !p.b.isEmpty, !c.b.isEmpty, classify(p).action == .replace, classify(c).action == .replace,
               ordinary(p) || ordinary(c),
               (p.b.lowerBound..<c.b.upperBound).allSatisfy(termish), !B.sentenceStart(c.b.lowerBound),
               p.a.count + c.a.count <= maxPhrase, p.b.count + c.b.count <= maxPhrase {
                let m = Chunk(a: p.a.lowerBound..<c.a.upperBound, b: p.b.lowerBound..<c.b.upperBound)
                if classify(m).action == .replace {
                    alone += [p, c].filter { !ordinary($0) }
                    merged[merged.count - 1] = m
                    continue
                }
            }
            merged.append(c)
        }
        // An ordinary word fixed inside a name ("Factor сервис" → "Factor Service") is learned with the name,
        // never alone: "сервис" must stay "сервис" elsewhere.
        chunks = merged.map { c in
            guard c.a.count == 1, c.b.count == 1, classify(c).action == .replace,
                  isKnown(at[c.a.lowerBound].text, lexicon) else { return c }
            let j = c.b.lowerBound
            if j > 0, let i = twin[j - 1], i == c.a.lowerBound - 1, !B.sentenceStart(j),
               hasLatin(bt[j - 1].text) || B.capital(j - 1) {
                return Chunk(a: i..<c.a.upperBound, b: (j - 1)..<c.b.upperBound)
            }
            if j + 1 < bt.count, let i = twin[j + 1], i == c.a.upperBound, !B.sentenceStart(j + 1),
               hasLatin(bt[j + 1].text) || B.capital(j + 1) {
                return Chunk(a: c.a.lowerBound..<(i + 1), b: j..<(j + 2))
            }
            return c
        }
        return (chunks + alone).map(classify).filter { $0.from != $0.to }
    }

    /// Split a changed run into phrase pairs that sound alike ("в тритоне сервер" → "на Triton серверы" is three
    /// changes, "кат буст" → "CatBoost" is one).
    private static func segment(_ h: Chunk, _ A: Side, _ B: Side) -> [Chunk] {
        let m = h.a.count, n = h.b.count
        guard m > 0, n > 0 else { return [h] }
        func score(_ a: Range<Int>, _ b: Range<Int>) -> Double {
            let ka = OutputGuard.phoneticKey(A.words(a).joined(separator: " "))
            let kb = OutputGuard.phoneticKey(B.words(b).joined(separator: " "))
            return OutputGuard.sim(ka, kb) * Double(ka.count + kb.count) / 2
        }
        var best = [[Double]](repeating: [Double](repeating: -.infinity, count: n + 1), count: m + 1)
        var back = [[(Int, Int)]](repeating: [(Int, Int)](repeating: (0, 0), count: n + 1), count: m + 1)
        best[0][0] = 0
        for i in 0...m {
            for j in 0...n where i + j > 0 {
                for x in 0...min(3, i) {
                    for y in 0...min(3, j) where x + y > 0 && best[i - x][j - y] > -.infinity {
                        let a = (h.a.lowerBound + i - x)..<(h.a.lowerBound + i), b = (h.b.lowerBound + j - y)..<(h.b.lowerBound + j)
                        // Equal scores: prefer more, smaller pairs (they are merged again below when they
                        // make one name) and a pair over a deletion plus an insertion.
                        let s = best[i - x][j - y] + (x > 0 && y > 0 ? score(a, b) + 0.001 : -0.001)
                        if s > best[i][j] { best[i][j] = s; back[i][j] = (x, y) }
                    }
                }
            }
        }
        var out: [Chunk] = []
        var i = m, j = n
        while i > 0 || j > 0 {
            let (x, y) = back[i][j]
            out.append(Chunk(a: (h.a.lowerBound + i - x)..<(h.a.lowerBound + i), b: (h.b.lowerBound + j - y)..<(h.b.lowerBound + j)))
            i -= x; j -= y
        }
        return out.reversed()
    }

    static func isKnown(_ word: String, _ lexicon: Lexicon) -> Bool {
        if hasCyrillic(word) { return lexicon.known(word, "ru") }
        if hasLatin(word) { return lexicon.known(word, "en") }
        return true   // numbers
    }

    private static func classify(_ c: Chunk, _ A: Side, _ B: Side, _ lexicon: Lexicon) -> CorrectionEdit {
        let from = A.words(c.a).joined(separator: " "), to = B.surface(c.b)
        func edit(_ k: CorrectionEdit.Kind, _ sim: Double = 0, _ act: CorrectionEdit.Action = .none) -> CorrectionEdit {
            CorrectionEdit(from: from, to: to, kind: k, similarity: sim, action: act)
        }
        if c.a.isEmpty { return edit(.insert) }
        if c.b.isEmpty { return edit(.delete) }
        let aw = A.words(c.a), bw = B.words(c.b)
        let capital = c.b.contains(where: B.capital)
        let la = letters(from), lb = letters(to)
        let acronym = lb.count >= 2 && bw.count == 1 && Py.scalars(bw[0]).allSatisfy { Py.isUpper($0) || Py.isDecimal($0) }
            && Py.scalars(bw[0]).filter(Py.isUpper).count >= 2
        let sized = aw.count <= maxPhrase && bw.count <= maxPhrase && (la.count >= 3 || (la.count == 2 && acronym)) && lb.count >= 2
        let scriptSwitch = hasCyrillic(from) && !hasCyrillic(to) && hasLatin(to)
        let mixed = bw.contains { w in w.unicodeScalars.contains(where: Py.isDecimal) && w.unicodeScalars.contains(where: Py.isLetter) }
        let unknownTo = bw.contains { !isKnown($0, lexicon) }
        let term = scriptSwitch || capital || mixed || unknownTo
        let fromKnown = aw.allSatisfy { isKnown(Py.casefold($0), lexicon) }

        if la == lb {
            // Same letters. Only the case or ё: a sentence capital / "все" → "всё" unless a real capital appears.
            if aw.count == bw.count && zip(aw, bw).allSatisfy({ Py.casefold($0) == Py.casefold($1) || fold($0) == fold($1) }) && !capital {
                return edit(.casing, 1)
            }
            return edit(.spelling, 1, sized && (term || !fromKnown) ? .replace : .none)
        }
        if aw.count == 1, bw.count == 1, hasCyrillic(aw[0]) == hasCyrillic(bw[0]) {
            let x = Py.scalars(fold(aw[0])), y = Py.scalars(fold(bw[0]))
            var p = 0
            while p < min(x.count, y.count) && x[p] == y[p] { p += 1 }
            let tails = [Py.str(x[p...]), Py.str(y[p...])]
            let form = hasCyrillic(aw[0]) ? p >= 4 && tails.allSatisfy { $0.count <= 3 }
                : p >= 3 && tails.contains("") && tails.contains { ["s", "es", "ed", "d", "ing", "'s"].contains($0) }
            if form { return edit(.form, Double(p) / Double(max(x.count, y.count))) }
        }
        let sim = OutputGuard.sim(OutputGuard.phoneticKey(from), OutputGuard.phoneticKey(to))
        if sim >= misheardSim {
            return edit(.misheard, sim, sized && (term || !fromKnown) ? .replace : .none)
        }
        // Heard as something else entirely, but the target is clearly a term: bias the models towards it.
        let strong = scriptSwitch || mixed || acronym || bw.contains { w in Py.scalars(w).dropFirst().contains(where: Py.isUpper) }
            || (capital && unknownTo)
        return edit(.wording, sim, strong && bw.count <= 3 && aw.count <= maxPhrase && lb.count >= 2 ? .hint : .none)
    }

    // ------------------------------------------------------------------ rules: learn
    public struct Learned: Sendable {
        public var added: [CorrectionRule] = []     // new or confirmed
        public var demoted: [CorrectionRule] = []   // the user reverted them: hint only from now on
    }

    /// Fold the chosen edits (action != .none) into `rules`. `appliedIDs`: rules Murmur applied to this very text,
    /// so a change of their output is a revert, not a new rule.
    public static func learn(_ edits: [CorrectionEdit], into rules: inout [CorrectionRule], source: String,
                             appliedIDs: [String] = [], now: Date = Date()) -> Learned {
        var out = Learned()
        for e in edits where e.action != .none && !e.from.isEmpty && !e.to.isEmpty {
            let kf = key(e.from), kt = key(e.to)
            guard !kf.isEmpty, e.from != e.to else { continue }
            // The user undid what a rule wrote here, or wrote the exact opposite of a rule: that rule cannot be trusted.
            if let i = rules.firstIndex(where: { r in
                let rt = key(r.to)
                let wrote = (" " + kf + " ").contains(" " + rt + " ") || (!kf.contains(" ") && isCyrillicWord(rt) && kf.hasPrefix(rt))
                return (appliedIDs.contains(r.id) && wrote) || (r.id == kt && rt == kf)
            }) {
                if rules[i].replace { rules[i].replace = false; out.demoted.append(rules[i]) }
                continue
            }
            let replace = e.action == .replace
            if let i = rules.firstIndex(where: { $0.id == kf }) {
                if key(rules[i].to) == kt { rules[i].count += 1 } else { rules[i].count = 1; rules[i].replace = replace }
                if source == "manual" { rules[i].replace = replace }
                rules[i].to = e.to
                rules[i].lastSeen = now
                out.added.append(rules[i])
            } else {
                var r = CorrectionRule(from: Py.casefold(e.from), to: e.to, replace: replace, source: source)
                r.created = now; r.lastSeen = now
                rules.append(r)
                out.added.append(r)
            }
        }
        return out
    }

    // ------------------------------------------------------------------ rules: apply
    private struct Compiled {
        let rule: CorrectionRule
        let re: NSRegularExpression
        let stem: String?        // Russian target: ending of the match is kept ("ранеров" → "ранкеров")
    }

    private static func compile(_ r: CorrectionRule) -> Compiled? {
        var parts = key(r.from).split(separator: " ").map(String.init)
        guard !parts.isEmpty, !r.to.isEmpty else { return nil }
        var tail = ""
        var stem: String?
        let last = parts[parts.count - 1]
        let alt = "(" + endings.joined(separator: "|") + ")?"
        func strip(_ w: String, _ e: String) -> String { String(w.dropLast(e.count)) }
        if isCyrillicWord(last), last.count >= 4 {
            let toKey = key(r.to)
            if !hasCyrillic(r.to) {
                // "тритоне" → Triton: any case form of the heard word, the Latin name is not inflected.
                if let e = endings.first(where: { last.hasSuffix($0) && last.count - $0.count >= 4 }) { parts[parts.count - 1] = strip(last, e) }
                tail = alt
            } else if parts.count == 1, isCyrillicWord(toKey), toKey.count >= 4 {
                // "ранер" → "ранкер": the same ending on both sides.
                // A shared ending is cut off both ("ранера" → "ранкера" = "ранер" → "ранкер"); it may also have
                // been part of the word ("Галеев"), so the match may carry two endings ("Галеева").
                let e = endings.first { last.hasSuffix($0) && toKey.hasSuffix($0) && last.count - $0.count >= 4 && toKey.count - $0.count >= 4 } ?? ""
                parts[0] = strip(last, e)
                stem = strip(r.to, e)
                let one = "(?:" + endings.joined(separator: "|") + ")?"
                tail = "(" + one + (e.isEmpty ? "" : one) + ")"
            }
        }
        let body = parts.map { NSRegularExpression.escapedPattern(for: $0).replacingOccurrences(of: "е", with: "[её]") }
            .joined(separator: "[\\s\\-–—]*")
        let pattern = "(?<![\\p{L}\\p{Nd}_])" + body + tail + "(?![\\p{L}\\p{Nd}_])"
        guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
        return Compiled(rule: r, re: re, stem: stem)
    }

    /// Replace what the rules say was misheard. Returns the text and the rules that changed it.
    public static func apply(_ rules: [CorrectionRule], to text: String) -> (text: String, applied: [CorrectionRule]) {
        guard !text.isEmpty else { return (text, []) }
        let order = rules.filter(\.replace).sorted {
            let a = key($0.from), b = key($1.from)
            let wa = a.split(separator: " ").count, wb = b.split(separator: " ").count
            return wa != wb ? wa > wb : a.count > b.count
        }
        var s = text
        var used: [CorrectionRule] = []
        for r in order {
            guard let c = compile(r) else { continue }
            let ns = s as NSString
            var out = "", pos = 0, hit = false
            for m in c.re.matches(in: s, range: NSRange(location: 0, length: ns.length)) {
                let found = ns.substring(with: m.range)
                var rep = r.to
                if let stem = c.stem {
                    let g = m.range(at: m.numberOfRanges - 1)
                    rep = stem + (g.location != NSNotFound ? ns.substring(with: g).lowercased() : "")
                }
                if let f = found.unicodeScalars.first, Py.isUpper(f), let t = rep.unicodeScalars.first, Py.isLower(t) { rep = Py.upperFirst(rep) }
                out += ns.substring(with: NSRange(location: pos, length: m.range.location - pos)) + rep
                pos = m.range.location + m.range.length
                if rep != found { hit = true }
            }
            if hit {
                s = out + ns.substring(from: pos)
                used.append(r)
            }
        }
        return (s, used)
    }

    // ------------------------------------------------------------------ rules: bias the models
    /// Learned targets, most confirmed and most recent first.
    public static func terms(_ rules: [CorrectionRule]) -> [String] {
        var seen = Set<String>()
        return rules.sorted { $0.count != $1.count ? $0.count > $1.count : $0.lastSeen > $1.lastSeen }
            .map(\.to).filter { seen.insert(Py.casefold($0)).inserted }
    }

    /// Whisper's initial prompt: the Settings vocabulary, then the learned terms while they fit.
    public static func whisperPrompt(vocabulary: String, rules: [CorrectionRule]) -> String {
        var out = vocabulary.trimmingCharacters(in: .whitespacesAndNewlines)
        for t in fresh(terms(rules), beside: CtxV2.User.entries(vocabulary)) {
            if out.count + t.count + 2 > maxPromptChars { break }
            out += (out.isEmpty ? "" : ", ") + t
        }
        return out
    }

    /// ctx v2 `user.dictionary` for the cleanup prompt and the guard (the renderer caps it).
    public static func dictionary(vocabulary: String, rules: [CorrectionRule]) -> [String] {
        let base = CtxV2.User.entries(vocabulary)
        return base + fresh(terms(rules), beside: base)
    }

    /// Terms that say something new next to `have`: not there already as a word or phrase ("Ready" beside
    /// "статус Ready"), nor as another form of a Russian word there ("нейроранкера" beside "Нейроранкер").
    static func fresh(_ terms: [String], beside have: [String]) -> [String] {
        var phrases = have.map { " " + key($0) + " " }
        var stems = Set(have.flatMap { key($0).split(separator: " ").map(String.init) }.filter(isCyrillicWord).map(stem))
        var out: [String] = []
        for t in terms {
            let k = key(t)
            if k.isEmpty || phrases.contains(where: { $0.contains(" " + k + " ") }) { continue }
            if !k.contains(" "), isCyrillicWord(k), stems.contains(stem(k)) { continue }
            out.append(t)
            phrases.append(" " + k + " ")
            if !k.contains(" "), isCyrillicWord(k) { stems.insert(stem(k)) }
        }
        return out
    }

    /// A Russian word without its case ending (never shorter than four letters).
    static func stem(_ w: String) -> String {
        guard let e = endings.first(where: { w.hasSuffix($0) && w.count - $0.count >= 4 }) else { return w }
        return String(w.dropLast(e.count))
    }

    // ------------------------------------------------------------------ edits made in the field
    /// Find what became of `inserted` inside the current text of the field: the best-matching run of words,
    /// whatever was typed before or after it. `cost` = words changed, of `words`.
    public static func locate(_ inserted: String, in field: String) -> (segment: String, cost: Int, words: Int)? {
        let a = tokens(inserted).toks
        let (f, fs) = tokens(field)
        let m = a.count, n = f.count
        guard m > 0, n > 0, n <= 6000 else { return nil }
        var d = [[Int32]](repeating: [Int32](repeating: 0, count: n + 1), count: m + 1)
        for i in 1...m {
            d[i][0] = Int32(i)
            for j in 1...n {
                d[i][j] = min(d[i - 1][j] + 1, d[i][j - 1] + 1, d[i - 1][j - 1] + (a[i - 1].key != f[j - 1].key ? 1 : 0))
            }
        }
        var end = 1
        for j in 1...n where d[m][j] <= d[m][end] { end = j }
        guard d[m][end] < Int32(m) else { return nil }
        var i = m, j = end
        while i > 0 && j > 0 {
            if d[i][j] == d[i - 1][j - 1] + (a[i - 1].key != f[j - 1].key ? 1 : 0) { i -= 1; j -= 1 }
            else if d[i][j] == d[i - 1][j] + 1 { i -= 1 }
            else { j -= 1 }
        }
        guard j < end else { return nil }
        var e = f[end - 1].end
        while e < fs.count && ".!?…)»\"”".unicodeScalars.contains(fs[e]) { e += 1 }
        return (Py.str(fs[f[j].start..<e]), Int(d[m][end]), m)
    }
}

// ---------------------------------------------------------------------- files
/// dictionary.json (the rules) and corrections/<id>.json + .wav (the corrected dictations) in Application Support.
public enum CorrectionFiles {
    static let enc: JSONEncoder = {
        let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; e.outputFormatting = [.prettyPrinted, .sortedKeys]; return e
    }()
    static let dec: JSONDecoder = { let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d }()

    public static var rulesURL: URL { Paths.support.appendingPathComponent("dictionary.json") }

    public static func loadRules() -> [CorrectionRule] {
        (try? dec.decode([CorrectionRule].self, from: Data(contentsOf: rulesURL))) ?? []
    }

    public static func saveRules(_ rules: [CorrectionRule]) {
        try? enc.encode(rules).write(to: rulesURL, options: .atomic)
    }

    public static func loadEvents() -> [CorrectionEvent] {
        let files = (try? FileManager.default.contentsOfDirectory(at: Paths.corrections, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "json" }
            .compactMap { try? dec.decode(CorrectionEvent.self, from: Data(contentsOf: $0)) }
            .sorted { $0.date < $1.date }
    }

    /// Save the event; `audio` (the history WAV) is copied next to it so the example outlives the history.
    public static func save(_ event: CorrectionEvent, audio: URL?) {
        var e = event
        let fm = FileManager.default
        if let audio, fm.fileExists(atPath: audio.path) {
            let name = "\(e.id).wav"
            let dest = Paths.corrections.appendingPathComponent(name)
            if !fm.fileExists(atPath: dest.path) { try? fm.copyItem(at: audio, to: dest) }
            if fm.fileExists(atPath: dest.path) { e.audioFile = name }
        }
        try? enc.encode(e).write(to: Paths.corrections.appendingPathComponent("\(e.id).json"), options: .atomic)
    }

    public static func delete(_ id: UUID) {
        for ext in ["json", "wav"] { try? FileManager.default.removeItem(at: Paths.corrections.appendingPathComponent("\(id).\(ext)")) }
    }

    public static func log(_ line: String) {
        let url = Paths.logs.appendingPathComponent("corrections.log")
        let data = Data("\(ISO8601DateFormatter().string(from: Date())) \(line)\n".utf8)
        if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(data); try? h.close() }
        else { try? data.write(to: url) }
    }
}
