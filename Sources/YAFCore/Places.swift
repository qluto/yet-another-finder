import Foundation

/// Folders the user has been to, ranked by "frecency" (how often × how recently), like zoxide.
public struct VisitLog: Sendable, Equatable, Codable {
    public struct Entry: Sendable, Equatable, Codable {
        public var count: Double
        public var last: Int64
    }
    public private(set) var entries: [String: Entry] = [:]
    /// Once the counts add up to this, everything ages (×0.9) and rarely visited folders drop out.
    static let agingThreshold = 2_000.0
    static let maxEntries = 500

    public init() {}

    public mutating func visit(_ path: String, now: Int64) {
        var e = entries[path] ?? Entry(count: 0, last: now)
        e.count += 1
        e.last = now
        entries[path] = e
        if entries.count > Self.maxEntries || entries.values.reduce(0, { $0 + $1.count }) > Self.agingThreshold { age(now: now) }
    }

    public mutating func forget(_ path: String) { entries[path] = nil }

    private mutating func age(now: Int64) {
        for k in Array(entries.keys) {
            entries[k]!.count *= 0.9
            if entries[k]!.count < 1 { entries[k] = nil }
        }
        if entries.count > Self.maxEntries {
            let keep = Set(ranked(now: now).prefix(Self.maxEntries * 3 / 4))
            entries = entries.filter { keep.contains($0.key) }
        }
    }

    public func score(_ path: String, now: Int64) -> Double {
        guard let e = entries[path] else { return 0 }
        let age = now - e.last
        let recency: Double = age < 3_600 ? 4 : age < 86_400 ? 2 : age < 7 * 86_400 ? 1 : age < 30 * 86_400 ? 0.5 : 0.25
        return e.count * recency
    }

    /// Best first; ties broken by path so the order is stable.
    public func ranked(now: Int64) -> [String] {
        entries.keys.map { ($0, score($0, now: now)) }
            .sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0 < $1.0 }
            .map(\.0)
    }
}

/// One line of the jump list (`z` / ⌘P).
public struct Place: Sendable, Equatable {
    public enum Source: Sendable, Equatable { case mark(Character), visited, standard, volume }
    public var path: String
    public var source: Source

    public init(path: String, source: Source) { self.path = path; self.source = source }

    /// Bookmarks (a→z), then visited folders by frecency, then the standard places and volumes;
    /// a folder appears once, under its first source.
    public static func list(marks: [Character: String], visits: VisitLog, standard: [String], volumes: [String],
                            now: Int64, excluding current: String? = nil) -> [Place] {
        var seen: Set<String> = current.map { [$0] } ?? []
        var out: [Place] = []
        func add(_ p: String, _ s: Source) { if seen.insert(p).inserted { out.append(Place(path: p, source: s)) } }
        for (c, p) in marks.sorted(by: { $0.key < $1.key }) { add(p, .mark(c)) }
        for p in visits.ranked(now: now) { add(p, .visited) }
        for p in standard { add(p, .standard) }
        for p in volumes { add(p, .volume) }
        return out
    }
}

/// What typing a path shows (`⇧⌘G`): the folder typed so far and the entries completing its last part.
public enum PathCompletion {
    /// Splits "~/de" into the folder to list ("/Users/me") and the name prefix ("de").
    /// A trailing "/" means "inside this folder" (empty prefix). Relative input resolves against `base`.
    public static func split(_ text: String, base: String, home: String) -> (folder: String, prefix: String) {
        let full = expand(text, base: base, home: home)
        if text.isEmpty { return (base, "") }
        if text.hasSuffix("/") || text == "~" { return (standardize(full), "") }
        let ns = full as NSString
        return (standardize(ns.deletingLastPathComponent), ns.lastPathComponent)
    }

    /// "~", "~/x" and relative paths made absolute (no symlink resolution).
    public static func expand(_ text: String, base: String, home: String) -> String {
        if text == "~" { return home }
        if text.hasPrefix("~/") { return home + String(text.dropFirst(1)) }
        if text.hasPrefix("/") { return text }
        return text.isEmpty ? base : (base == "/" ? "/" : base + "/") + text
    }

    static func standardize(_ p: String) -> String {
        let s = (p as NSString).standardizingPath
        return s.isEmpty ? "/" : s
    }

    /// Names starting with `prefix` (case- and normalization-insensitive), folders first.
    public static func candidates(_ items: [FileItem], prefix: String) -> [FileItem] {
        let key = prefix.precomposedStringWithCanonicalMapping.lowercased()
        return items.filter { key.isEmpty || $0.name.lowercased().hasPrefix(key) }
    }
}
