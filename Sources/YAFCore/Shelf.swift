import Darwin
import Foundation

/// A temporary holding area for files gathered from anywhere (Path Finder's Drop Stack,
/// Yoink): `y` adds, `p`/`P` copy or move everything into the current folder.
/// Order is insertion order; a path is held at most once.
public struct Shelf: Sendable, Equatable {
    public struct Item: Sendable, Hashable, Identifiable {
        public var id: String { path }
        public var path: String
        public let isDirectory: Bool
        public var name: String { (path as NSString).lastPathComponent }
        public var parent: String { (path as NSString).deletingLastPathComponent }

        public init(path: String, isDirectory: Bool) {
            self.path = path; self.isDirectory = isDirectory
        }
        public init(_ f: FileItem) { self.init(path: f.path, isDirectory: f.isDirectory && !f.isSymlink) }
    }

    public private(set) var items: [Item] = []

    public init(_ items: [Item] = []) {
        for i in items { add(i) }
    }

    public var isEmpty: Bool { items.isEmpty }
    public var count: Int { items.count }
    public var paths: [String] { items.map(\.path) }
    public func contains(_ path: String) -> Bool { items.contains { $0.path == path } }

    /// Adds if absent; returns false when it was already there.
    @discardableResult
    public mutating func add(_ item: Item) -> Bool {
        guard !contains(item.path) else { return false }
        items.append(item)
        return true
    }

    /// Returns the number actually added.
    @discardableResult
    public mutating func add(contentsOf new: [Item]) -> Int {
        var seen = Set(paths), n = 0
        for i in new where seen.insert(i.path).inserted { items.append(i); n += 1 }
        return n
    }

    /// Adds when absent, removes when present. Returns true if it is now on the shelf.
    @discardableResult
    public mutating func toggle(_ item: Item) -> Bool {
        if let i = items.firstIndex(where: { $0.path == item.path }) { items.remove(at: i); return false }
        items.append(item)
        return true
    }

    public mutating func remove(paths: Set<String>) { items.removeAll { paths.contains($0.path) } }
    public mutating func clear() { items.removeAll() }

    /// After a move (or its undo) the shelf keeps pointing at the same files.
    /// A moved or renamed folder takes the shelved items inside it along.
    public mutating func relocate(_ map: [String: String]) {
        for i in items.indices {
            let p = items[i].path
            if let to = map[p] {
                items[i].path = to
            } else if let (from, to) = map.first(where: { p.hasPrefix($0.key + "/") }) {
                items[i].path = to + p.dropFirst(from.count)
            }
        }
    }

    /// Where the items came from, most common folder first.
    public var sources: [(folder: String, count: Int)] {
        var order: [String] = [], counts: [String: Int] = [:]
        for i in items {
            if counts[i.parent] == nil { order.append(i.parent) }
            counts[i.parent, default: 0] += 1
        }
        return order.enumerated().sorted { a, b in
            let ca = counts[a.element]!, cb = counts[b.element]!
            return ca != cb ? ca > cb : a.offset < b.offset
        }.map { ($0.element, counts[$0.element]!) }
    }

    /// Rebuilds a persisted shelf, dropping paths that no longer exist (no file contents are read).
    public static func restore(paths: [String]) -> Shelf {
        var s = Shelf()
        for p in paths {
            var st = stat()
            guard lstat(p, &st) == 0 else { continue }
            s.add(Item(path: p, isDirectory: (st.st_mode & S_IFMT) == S_IFDIR))
        }
        return s
    }
}

/// Size of a set of items, recursing into folders with the bulk lister (metadata only:
/// cloud placeholders are counted, never downloaded).
public struct ShelfMeasure: Sendable, Equatable {
    public var bytes: Int64 = 0
    public var files = 0
    public var folders = 0
    /// Files that exist only in the cloud: copying them downloads them first.
    public var datalessFiles = 0
    public var datalessBytes: Int64 = 0

    public init() {}

    public static func measure(_ paths: [String], lister: some DirectoryLister = BulkLister(),
                               cancelled: () -> Bool = { false }) -> ShelfMeasure {
        var m = ShelfMeasure()
        var stack: [String] = []
        for p in paths {
            var st = stat()
            guard lstat(p, &st) == 0 else { continue }
            if (st.st_mode & S_IFMT) == S_IFDIR {
                m.folders += 1
                stack.append(p)
            } else {
                m.add(size: Int64(st.st_size), dataless: (st.st_flags & UInt32(SF_DATALESS)) != 0)
            }
        }
        while let dir = stack.popLast() {
            if cancelled() { break }
            _ = lister.forEachEntry(inDirectory: dir) { e in
                switch e.kind {
                case .directory:
                    m.folders += 1
                    stack.append(dir + "/" + String(decoding: e.name, as: UTF8.self))
                default:
                    m.add(size: e.size, dataless: e.isDataless)
                }
            }
        }
        return m
    }

    private mutating func add(size: Int64, dataless: Bool) {
        files += 1; bytes += size
        if dataless { datalessFiles += 1; datalessBytes += size }
    }
}
