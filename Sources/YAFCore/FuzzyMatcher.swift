import Foundation

/// fzf-style query: whitespace-separated terms are ANDed; each term is a fuzzy
/// subsequence. Smart case: any ASCII upper-case letter makes the query case-sensitive.
public struct FuzzyQuery: Sendable, Equatable {
    struct Term: Sendable, Equatable {
        /// Each unit is the UTF-8 encoding of one Unicode scalar.
        var units: [[UInt8]]
    }

    let terms: [Term]
    public let caseSensitive: Bool
    public let raw: String
    /// `ext:` / `kind:` / size / age conditions found among the words.
    public let filter: QueryFilter
    /// Reference time for `new:` / `old:` (seconds since 1970).
    public let now: Int64

    public init(_ text: String, now: Date = Date()) {
        raw = text
        self.now = Int64(now.timeIntervalSince1970)
        let nfc = text.precomposedStringWithCanonicalMapping
        var filter = QueryFilter()
        var words: [Substring] = []
        for word in nfc.split(whereSeparator: { $0 == " " || $0 == "\u{3000}" }) {
            if filter.consume(word) == .notAFilter { words.append(word) }
        }
        self.filter = filter
        // Smart case looks at the search words only: `>10MB` must not make the query case-sensitive.
        let sensitive = words.contains { $0.unicodeScalars.contains { $0.isASCII && $0.properties.isUppercase } }
        caseSensitive = sensitive
        terms = words.map { word in
            Term(units: word.unicodeScalars.map { scalar in
                var bytes = Array(String(scalar).utf8)
                if !sensitive && bytes.count == 1 && bytes[0] >= 65 && bytes[0] <= 90 { bytes[0] |= 0x20 }
                return bytes
            })
        }
    }

    /// Nothing to search for: no words and no filters.
    public var isEmpty: Bool { terms.isEmpty && filter.isEmpty }
    /// Only filters: results are ranked by `QueryFilter.rank` instead of a match score.
    public var hasTerms: Bool { !terms.isEmpty }

    /// True when every match of `self` is also a match of `previous`, so results can be refined
    /// instead of recomputed (typing more characters only ever narrows an AND of subsequences).
    /// Filters must be unchanged: `<1` → `<10` or `ext:m` → `ext:md` can match more, not less.
    public func refines(_ previous: FuzzyQuery) -> Bool {
        !previous.isEmpty && raw.hasPrefix(previous.raw) && (caseSensitive || !previous.caseSensitive)
            && filter == previous.filter
    }
}

enum CharClass { case lower, upper, digit, delimiter, slash, other }

@inline(__always)
func charClass(_ b: UInt8) -> CharClass {
    switch b {
    case 97...122: return .lower
    case 65...90: return .upper
    case 48...57: return .digit
    case 47: return .slash
    case 32, 45, 46, 95: return .delimiter // space - . _
    case 0x80...: return .lower // treat multi-byte (e.g. Japanese) as word characters
    default: return .other
    }
}

enum Score {
    static let match: Int32 = 16
    static let gapStart: Int32 = -3
    static let gapExtension: Int32 = -1
    static let bonusSlash: Int32 = 10
    static let bonusBoundary: Int32 = 8
    static let bonusCamel: Int32 = 7
    static let bonusConsecutive: Int32 = 4
    static let bonusBasename: Int32 = 12
}

@inline(__always)
func bonus(prev: CharClass, cur: CharClass) -> Int32 {
    switch (prev, cur) {
    case (.slash, _): return Score.bonusSlash
    case (.delimiter, _), (.other, _): return cur == .delimiter ? 0 : Score.bonusBoundary
    case (.lower, .upper): return Score.bonusCamel
    case (.lower, .digit), (.upper, .digit): return Score.bonusCamel
    default: return 0
    }
}

/// How the matcher reads text bytes: as they are, or with ASCII folded to lower case. The index
/// stores each path once, as on disk; a case-insensitive query folds while it reads.
protocol ByteFold { static func fold(_ b: UInt8) -> UInt8 }
enum AsStored: ByteFold {
    @inline(__always) static func fold(_ b: UInt8) -> UInt8 { b }
}
enum ASCIILower: ByteFold {
    @inline(__always) static func fold(_ b: UInt8) -> UInt8 { b &- 65 < 26 ? b | 0x20 : b }
}

public enum FuzzyMatcher {
    /// Scores `text[start..<end]`, already folded the way the query expects (lower case unless
    /// `q.caseSensitive`). Returns nil when any term does not match.
    @inline(__always)
    public static func score(_ q: FuzzyQuery, text: UnsafeBufferPointer<UInt8>, start: Int, end: Int, baseOffset: Int) -> Int32? {
        score(q, text, start, end, baseOffset, AsStored.self)
    }

    @inline(__always)
    static func score<F: ByteFold>(_ q: FuzzyQuery, _ text: UnsafeBufferPointer<UInt8>, _ start: Int, _ end: Int, _ baseOffset: Int, _ f: F.Type) -> Int32? {
        var total: Int32 = 0
        for term in q.terms {
            guard let s = scoreTerm(term, text, start, end, baseOffset, f) else { return nil }
            total += s
        }
        return total
    }

    @inline(__always)
    static func unitMatches<F: ByteFold>(_ u: [UInt8], _ t: UnsafeBufferPointer<UInt8>, _ pos: Int, _ end: Int, _: F.Type) -> Bool {
        let n = u.count
        if n == 1 { return F.fold(t[pos]) == u[0] }
        // Several bytes = one non-ASCII scalar: nothing to fold.
        if pos + n > end { return false }
        for k in 0..<n where t[pos + k] != u[k] { return false }
        return true
    }

    static func scoreTerm<F: ByteFold>(_ term: FuzzyQuery.Term, _ t: UnsafeBufferPointer<UInt8>, _ start: Int, _ end: Int, _ baseOffset: Int, _ f: F.Type) -> Int32? {
        if term.units.isEmpty { return 0 }
        return bestWindow(term.units, t, start, end, baseOffset, f)?.score
    }

    /// Picks the best-scoring alignment among a few candidates: the tightest window
    /// (fzf v1) plus greedy alignments starting at word boundaries, so "yaf" prefers
    /// `Sources/YAF/` or `yet-another-finder` over letters scattered in a basename.
    /// Bounded work (≤ 8 candidates) keeps it O(n) per path.
    static func bestWindow<F: ByteFold>(_ units: [[UInt8]], _ t: UnsafeBufferPointer<UInt8>, _ start: Int, _ end: Int, _ baseOffset: Int, _ f: F.Type) -> (start: Int, score: Int32)? {
        // 1) forward: earliest position where the whole subsequence completes. Most paths fail
        //    here, so the unit being looked for is kept in locals (first byte, length).
        var pos = start
        var ui = 0
        var lead = units[0][0], n = units[0].count
        while pos < end {
            if F.fold(t[pos]) == lead && (n == 1 || unitMatches(units[ui], t, pos, end, f)) {
                pos += n; ui += 1
                if ui == units.count { break }
                lead = units[ui][0]; n = units[ui].count
            } else {
                pos += 1
            }
        }
        if ui < units.count { return nil }
        let matchEnd = pos
        // 2) backward: latest start for that end, which gives the tightest window.
        var bpos = matchEnd - units[units.count - 1].count
        ui = units.count - 1
        var windowStart = bpos
        while bpos >= start && ui >= 0 {
            let u = units[ui]
            if bpos + u.count <= matchEnd && unitMatches(u, t, bpos, matchEnd, f) {
                windowStart = bpos
                ui -= 1
                if ui >= 0 { bpos -= units[ui].count } else { break }
            } else {
                bpos -= 1
            }
        }
        var best = (start: windowStart, score: alignedScore(units, t, start, end, baseOffset, from: windowStart, f)!)
        // 3) boundary-anchored alternatives.
        let first = units[0]
        var tried = 0
        var p = start
        let lastStart = end - units.reduce(0) { $0 + $1.count }
        while p <= lastStart && tried < 8 {
            if p != windowStart && unitMatches(first, t, p, end, f) {
                let prev: CharClass = p == start ? .slash : charClass(F.fold(t[p - 1]))
                if bonus(prev: prev, cur: charClass(F.fold(t[p]))) >= Score.bonusCamel {
                    tried += 1
                    if let sc = alignedScore(units, t, start, end, baseOffset, from: p, f), sc > best.score {
                        best = (p, sc)
                    }
                }
            }
            p += 1
        }
        return best
    }

    /// Greedy left-to-right alignment from `from`; nil if the term doesn't fit.
    static func alignedScore<F: ByteFold>(_ units: [[UInt8]], _ t: UnsafeBufferPointer<UInt8>, _ start: Int, _ end: Int, _ baseOffset: Int, from: Int, _ f: F.Type) -> Int32? {
        var score: Int32 = 0
        var inGap = false
        var consecutive = 0
        var firstBonus: Int32 = 0
        var prevClass: CharClass = from == start ? .slash : charClass(F.fold(t[from - 1]))
        var pos = from
        var ui = 0
        while pos < end && ui < units.count {
            let u = units[ui]
            if unitMatches(u, t, pos, end, f) {
                let cls = charClass(F.fold(t[pos]))
                var b = bonus(prev: prevClass, cur: cls)
                if consecutive == 0 {
                    firstBonus = b
                } else {
                    if b >= Score.bonusBoundary && b > firstBonus { firstBonus = b }
                    b = max(b, firstBonus, Score.bonusConsecutive)
                }
                score += Score.match + (ui == 0 ? b * 2 : b)
                consecutive += 1
                inGap = false
                prevClass = charClass(F.fold(t[pos + u.count - 1]))
                pos += u.count
                ui += 1
            } else {
                if ui == 0 { return nil } // `from` must be a match of the first unit
                score += inGap ? Score.gapExtension : Score.gapStart
                inGap = true
                consecutive = 0
                firstBonus = 0
                prevClass = charClass(F.fold(t[pos]))
                pos += 1
            }
        }
        if ui < units.count { return nil }
        if from - start >= baseOffset { score += Score.bonusBasename }
        return score
    }
}

extension FuzzyMatcher {
    /// Byte ranges (relative to `start`) of matched characters, for highlighting. Only call for visible rows.
    public static func matchedRanges(_ q: FuzzyQuery, text: UnsafeBufferPointer<UInt8>, start: Int, end: Int, baseOffset: Int) -> [Range<Int>] {
        var ranges: [Range<Int>] = []
        for term in q.terms where !term.units.isEmpty {
            let units = term.units
            guard let w = bestWindow(units, text, start, end, baseOffset, AsStored.self) else { return [] }
            var pos = w.start, ui = 0
            while pos < end && ui < units.count {
                let u = units[ui]
                if unitMatches(u, text, pos, end, AsStored.self) {
                    ranges.append((pos - start)..<(pos - start + u.count))
                    pos += u.count; ui += 1
                } else { pos += 1 }
            }
        }
        return ranges.sorted { $0.lowerBound < $1.lowerBound }
    }

    /// Convenience for a single string (UI layer).
    public static func matchedRanges(_ q: FuzzyQuery, in string: String) -> [Range<Int>] {
        var bytes = Array(string.utf8)
        if !q.caseSensitive { bytes = bytes.map { ($0 >= 65 && $0 <= 90) ? $0 | 0x20 : $0 } }
        let base = (bytes.lastIndex(of: UInt8(ascii: "/")).map { $0 + 1 }) ?? 0
        return bytes.withUnsafeBufferPointer { matchedRanges(q, text: $0, start: 0, end: $0.count, baseOffset: base) }
    }
}
