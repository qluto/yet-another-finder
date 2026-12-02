import Foundation

/// Non-fuzzy conditions typed into the search box: `ext:md,txt` `kind:image` `>100mb` `<1kb`
/// `new:7d` `old:1y`. All of them must hold (AND). A token that doesn't parse stays a normal
/// search term; a token still being typed (`ext:`, `>`) is ignored until it means something.
public struct QueryFilter: Sendable, Equatable {
    /// Lower-case extensions without the dot; any of them matches.
    public var exts: [[UInt8]] = []
    public var kinds: Set<FileKind> = []
    /// `kind:folder` → true, `kind:file` → false.
    public var folder: Bool?
    public var minSize: Int64?
    public var maxSize: Int64?
    /// Modified within the last / not within the last this many seconds.
    public var newerThan: Int64?
    public var olderThan: Int64?

    public init() {}

    public var isEmpty: Bool { self == QueryFilter() }

    enum Parsed { case filter, incomplete, notAFilter }

    /// Folds one whitespace-separated token into the filter if it is one.
    mutating func consume(_ token: Substring) -> Parsed {
        let lower = token.lowercased()
        func value(_ prefix: String) -> Substring? { lower.hasPrefix(prefix) ? Substring(lower.dropFirst(prefix.count)) : nil }
        if let v = value("ext:") {
            let list = v.split(separator: ",").map { Array($0.drop { $0 == "." }.utf8) }.filter { !$0.isEmpty }
            if list.isEmpty { return .incomplete }
            exts += list
            return .filter
        }
        if let v = value("kind:") {
            if v.isEmpty { return .incomplete }
            var any = false
            for part in v.split(separator: ",") {
                if "folder".hasPrefix(part) || part == "dir" { folder = true; any = true; continue }
                if "file".hasPrefix(part) && part.count >= 2 { folder = false; any = true; continue }
                let matched = FileKind.allCases.filter { $0.rawValue.hasPrefix(part) }
                kinds.formUnion(matched)
                any = any || !matched.isEmpty
            }
            return any ? .filter : .incomplete
        }
        if lower.hasPrefix(">") || lower.hasPrefix("<") {
            let body = lower.dropFirst()
            if body.isEmpty { return .incomplete }
            guard let n = Self.bytes(body) else { return body.first!.isNumber ? .incomplete : .notAFilter }
            if lower.hasPrefix(">") { minSize = max(minSize ?? 0, n) } else { maxSize = min(maxSize ?? .max, n) }
            return .filter
        }
        for (prefix, newer) in [("new:", true), ("old:", false)] {
            guard let v = value(prefix) else { continue }
            guard let secs = Self.seconds(v) else { return .incomplete }
            if newer { newerThan = min(newerThan ?? .max, secs) } else { olderThan = max(olderThan ?? 0, secs) }
            return .filter
        }
        return .notAFilter
    }

    /// "100mb", "1.5g", "300" (bytes), "20k". Binary units, like the sizes shown in the list.
    static func bytes(_ s: Substring) -> Int64? {
        let digits = s.prefix { $0.isNumber || $0 == "." }
        guard let v = Double(digits), v >= 0 else { return nil }
        let unit = s.dropFirst(digits.count)
        let mult: Double
        switch unit {
        case "", "b": mult = 1
        case "k", "kb": mult = 1024
        case "m", "mb": mult = 1_048_576
        case "g", "gb": mult = 1_073_741_824
        case "t", "tb": mult = 1_099_511_627_776
        default: return nil
        }
        return Int64(min(v * mult, 9e18))
    }

    /// "7d", "12h", "2w", "3m" (months), "1y"; a bare number means days.
    static func seconds(_ s: Substring) -> Int64? {
        let digits = s.prefix { $0.isNumber }
        guard let v = Int64(digits), v > 0, v < 1_000_000 else { return nil }
        switch s.dropFirst(digits.count) {
        case "h": return v * 3_600
        case "", "d": return v * 86_400
        case "w": return v * 7 * 86_400
        case "m": return v * 30 * 86_400
        case "y": return v * 365 * 86_400
        default: return nil
        }
    }

    /// - Parameters:
    ///   - name: the entry's basename, ASCII-lower-cased (as stored in `IndexChunk.lower`).
    @inline(__always)
    func matches(name: UnsafeBufferPointer<UInt8>.SubSequence, isFolder: Bool, isPackage: Bool,
                 size: Int64, mtime: Int64, now: Int64) -> Bool {
        if let folder, folder != isFolder { return false }
        if minSize != nil || maxSize != nil {
            if isFolder { return false } // folders carry no size of their own
            if let minSize, size < minSize { return false }
            if let maxSize, size > maxSize { return false }
        }
        if let newerThan, mtime < now - newerThan { return false }
        if let olderThan, mtime > now - olderThan { return false }
        if !exts.isEmpty || !kinds.isEmpty {
            if isFolder { return false }
            guard let dot = name.lastIndex(of: UInt8(ascii: ".")), dot > name.startIndex else {
                return exts.isEmpty && (kinds.contains(.other) || (isPackage && kinds.contains(.app)))
            }
            let ext = name[(dot + 1)...]
            if !exts.isEmpty && !exts.contains(where: { $0.elementsEqual(ext) }) { return false }
            if !kinds.isEmpty {
                let k = FileKind.classify(ext: String(decoding: ext, as: UTF8.self), isPackage: isPackage)
                if !kinds.contains(k) { return false }
            }
        }
        return true
    }

    /// Order for results when there are no search terms to score: biggest first when the query is
    /// about size or age ("what can I delete"), newest first for `new:`, otherwise by path length.
    @inline(__always)
    func rank(size: Int64, mtime: Int64) -> Int32 {
        if minSize != nil || maxSize != nil || olderThan != nil {
            // Exact up to 16 MB, then in 4 KB steps (monotonic; fits sizes up to ~8 TB in an Int32).
            return Int32(clamping: size < 1 << 24 ? size : (1 << 24) + (size >> 12))
        }
        if newerThan != nil { return Int32(clamping: mtime >> 1) }
        return 0
    }
}

extension FuzzyMatcher {
    /// Scores one name or path held as a String (short lists in the UI: folder filter, jump list).
    /// Filters are not applied here; see `matches(_:item:)`.
    public static func score(_ q: FuzzyQuery, string: String) -> Int32? {
        var bytes = Array(string.precomposedStringWithCanonicalMapping.utf8)
        if !q.caseSensitive { for i in bytes.indices where bytes[i] >= 65 && bytes[i] <= 90 { bytes[i] |= 0x20 } }
        let base = (bytes.lastIndex(of: UInt8(ascii: "/")).map { $0 + 1 }) ?? 0
        return bytes.withUnsafeBufferPointer { score(q, text: $0, start: 0, end: $0.count, baseOffset: base) }
    }

    /// Whether a listed item passes the query's terms (against its name) and filters.
    public static func matches(_ q: FuzzyQuery, item: FileItem) -> Bool {
        if !q.filter.isEmpty {
            let lower = Array(item.name.precomposedStringWithCanonicalMapping.utf8).map { ($0 >= 65 && $0 <= 90) ? $0 | 0x20 : $0 }
            let ok = lower.withUnsafeBufferPointer {
                q.filter.matches(name: $0[...], isFolder: item.isDirectory && !item.isPackage, isPackage: item.isPackage,
                                 size: item.size, mtime: item.mtime, now: q.now)
            }
            if !ok { return false }
        }
        return score(q, string: item.name) != nil
    }
}
