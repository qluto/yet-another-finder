import Foundation

/// Per-folder aggregates for a *complete* index, built once (one pass over all entries, each
/// file walking up its ancestor chain by integer id). Afterwards `stats(scope:)` answers in
/// O(children + recent) instead of rescanning every entry like `DirectoryStats.compute`.
/// Immutable after `build`, so it can be read from any thread.
public final class FolderTable: @unchecked Sendable {
    public let indexID: Int
    public let buildSeconds: Double
    private let chunks: [IndexChunk]
    private let ids: [String: Int32]          // relative dir path ("" = root) → id
    private let names: [String]
    private let parent: [Int32]
    private let childDirs: [[Int32]]
    private let directFiles: [[Ref]]
    private let aggs: [Agg]

    struct Ref { let chunk: Int32; let index: Int32 }
    struct Agg {
        var files = 0, dirs = 0
        var bytes: Int64 = 0, newest: Int64 = 0
        var kindFiles = [Int](repeating: 0, count: FileKind.allCases.count)
        var kindBytes = [Int64](repeating: 0, count: FileKind.allCases.count)
        var recent: [(mtime: Int64, ref: Ref)] = []
    }
    static let recentKeep = 8

    private init(indexID: Int, buildSeconds: Double, chunks: [IndexChunk], ids: [String: Int32], names: [String],
                 parent: [Int32], childDirs: [[Int32]], directFiles: [[Ref]], aggs: [Agg]) {
        self.indexID = indexID; self.buildSeconds = buildSeconds; self.chunks = chunks; self.ids = ids
        self.names = names; self.parent = parent; self.childDirs = childDirs; self.directFiles = directFiles; self.aggs = aggs
    }

    public var folderCount: Int { names.count }

    /// Returns nil for an incomplete snapshot (aggregates would be wrong).
    public static func build(_ snap: FileIndex.Snapshot) -> FolderTable? {
        guard snap.complete else { return nil }
        let t0 = Date()
        let kinds = FileKind.allCases
        let kindIndex = Dictionary(uniqueKeysWithValues: kinds.enumerated().map { ($1, $0) })
        // 1) folders: ids, names, parents
        var paths: [String] = [""]
        for c in snap.chunks {
            for i in 0..<c.count where c.flags[i].contains(.directory) && !c.flags[i].contains(.package) { paths.append(c.path(i)) }
        }
        var ids = [String: Int32](minimumCapacity: paths.count)
        for (i, p) in paths.enumerated() { ids[p] = Int32(i) }
        var names = [String](repeating: "", count: paths.count)
        var parent = [Int32](repeating: -1, count: paths.count)
        var childDirs = [[Int32]](repeating: [], count: paths.count)
        for (i, p) in paths.enumerated() where i > 0 {
            let slash = p.lastIndex(of: "/")
            names[i] = slash.map { String(p[p.index(after: $0)...]) } ?? p
            let par = ids[slash.map { String(p[..<$0]) } ?? ""] ?? 0
            parent[i] = par
            childDirs[Int(par)].append(Int32(i))
        }
        var aggs = [Agg](repeating: Agg(), count: paths.count)
        for i in 1..<paths.count {            // folder counts go to every ancestor
            var a = parent[i]
            while a >= 0 { aggs[Int(a)].dirs += 1; a = parent[Int(a)] }
        }
        // 2) files (and packages, which count as files like in DirectoryStats)
        var directFiles = [[Ref]](repeating: [], count: paths.count)
        for (ci, c) in snap.chunks.enumerated() {
            var lastPrefix: ArraySlice<UInt8> = []
            var lastID: Int32 = 0
            c.bytes.withUnsafeBufferPointer { text in
                for i in 0..<c.count {
                    let f = c.flags[i]
                    if f.contains(.directory) && !f.contains(.package) { continue }
                    let s = Int(c.starts[i]), base = s + Int(c.baseOffsets[i])
                    let prefixEnd = max(s, base - 1)   // without the trailing "/"
                    let prefix = c.bytes[s..<prefixEnd]
                    var dir: Int32
                    if prefix == lastPrefix { dir = lastID } else {
                        dir = ids[String(decoding: prefix, as: UTF8.self)] ?? 0
                        lastPrefix = prefix; lastID = dir
                    }
                    let ref = Ref(chunk: Int32(ci), index: Int32(i))
                    directFiles[Int(dir)].append(ref)
                    let size = c.sizes[i], mtime = c.mtimes[i]
                    let k = kindIndex[FileKind.classify(text: text, start: base, end: Int(c.starts[i + 1]), isPackage: f.contains(.package))]!
                    var a = dir
                    while a >= 0 {
                        let ai = Int(a)
                        aggs[ai].files += 1
                        aggs[ai].bytes += size
                        aggs[ai].kindFiles[k] += 1
                        aggs[ai].kindBytes[k] += size
                        if mtime > aggs[ai].newest { aggs[ai].newest = mtime }
                        var r = aggs[ai].recent
                        if r.count < recentKeep || mtime > r[r.count - 1].mtime {
                            let pos = r.firstIndex { $0.mtime < mtime } ?? r.count
                            r.insert((mtime, ref), at: pos)
                            if r.count > recentKeep { r.removeLast() }
                            aggs[ai].recent = r
                        }
                        a = parent[ai]
                    }
                }
            }
        }
        return FolderTable(indexID: snap.indexID, buildSeconds: Date().timeIntervalSince(t0), chunks: snap.chunks, ids: ids,
                           names: names, parent: parent, childDirs: childDirs, directFiles: directFiles, aggs: aggs)
    }

    /// Same shape as `DirectoryStats.compute(snapshot:scope:)`, answered from the table.
    public func stats(scope: String, recentLimit: Int = 8) -> DirectoryStats? {
        guard let id = ids[scope.precomposedStringWithCanonicalMapping] else { return nil }
        let kinds = FileKind.allCases
        let a = aggs[Int(id)]
        var children: [DirectoryStats.Child] = childDirs[Int(id)].map { cid in
            let c = aggs[Int(cid)]
            let dominant = c.kindBytes.indices.max { c.kindBytes[$0] < c.kindBytes[$1] }.map { c.kindBytes[$0] > 0 ? kinds[$0] : .other } ?? .other
            return DirectoryStats.Child(name: names[Int(cid)], bytes: c.bytes, files: c.files, isDirectory: true,
                                        dominantKind: dominant, newest: c.newest)
        }
        for r in directFiles[Int(id)] {
            let c = chunks[Int(r.chunk)], i = Int(r.index)
            let s = Int(c.starts[i]), base = s + Int(c.baseOffsets[i]), e = Int(c.starts[i + 1])
            let (name, kind) = c.bytes.withUnsafeBufferPointer { t in
                (String(decoding: t[base..<e], as: UTF8.self),
                 FileKind.classify(text: t, start: base, end: e, isPackage: c.flags[i].contains(.package)))
            }
            children.append(DirectoryStats.Child(name: name, bytes: c.sizes[i], files: 1, isDirectory: false,
                                                 dominantKind: kind, newest: c.mtimes[i]))
        }
        children.sort { $0.bytes > $1.bytes }
        let kindTotals = kinds.indices.filter { a.kindFiles[$0] > 0 }
            .map { DirectoryStats.KindTotal(kind: kinds[$0], bytes: a.kindBytes[$0], files: a.kindFiles[$0]) }
            .sorted { $0.bytes > $1.bytes }
        let drop = scope.isEmpty ? 0 : scope.precomposedStringWithCanonicalMapping.utf8.count + 1
        let recent = a.recent.prefix(recentLimit).map { item -> DirectoryStats.Recent in
            let c = chunks[Int(item.ref.chunk)], i = Int(item.ref.index)
            let p = c.path(i)
            return DirectoryStats.Recent(path: String(decoding: p.utf8.dropFirst(drop), as: UTF8.self), mtime: item.mtime, size: c.sizes[i])
        }
        return DirectoryStats(children: children, kinds: kindTotals, recent: Array(recent), totalBytes: a.bytes,
                              fileCount: a.files, dirCount: a.dirs, complete: true)
    }
}
