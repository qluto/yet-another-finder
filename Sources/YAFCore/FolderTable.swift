import Foundation

/// Per-folder aggregates for a *complete* index, built once: one pass over the entries totals
/// each folder's own files, then the totals are rolled up folder by folder, deepest first.
/// Afterwards `stats(scope:)` answers in O(children + recent) instead of rescanning every entry
/// like `DirectoryStats.compute`. Immutable after `build`, so it can be read from any thread.
public final class FolderTable: @unchecked Sendable {
    public let indexID: Int
    public let buildSeconds: Double
    private let chunks: [IndexChunk]
    private let ids: [String: Int32]          // relative dir path ("" = root) → id
    private let names: [String]
    private let childDirs: [[Int32]]
    /// Files (and packages) directly in folder `id`: `fileRefs[fileStart[id]..<fileStart[id + 1]]`.
    private let fileStart: [Int32]
    private let fileRefs: [Ref]
    // Totals over each folder's whole subtree, flat (no per-folder allocation).
    private let files: [Int]
    private let dirs: [Int]
    private let bytes: [Int64]
    private let newest: [Int64]
    private let kindFiles: [Int]              // [id * kindCount + kind]
    private let kindBytes: [Int64]
    private let recentCount: [UInt8]          // newest files below, slots [id * recentKeep ..< +count]
    private let recentMtime: [Int64]
    private let recentRef: [Ref]

    struct Ref { var chunk: Int32; var index: Int32 }
    static let recentKeep = 8
    private static let kindCount = FileKind.allCases.count

    private init(indexID: Int, buildSeconds: Double, chunks: [IndexChunk], ids: [String: Int32], names: [String],
                 childDirs: [[Int32]], fileStart: [Int32], fileRefs: [Ref], files: [Int], dirs: [Int], bytes: [Int64],
                 newest: [Int64], kindFiles: [Int], kindBytes: [Int64], recentCount: [UInt8], recentMtime: [Int64], recentRef: [Ref]) {
        self.indexID = indexID; self.buildSeconds = buildSeconds; self.chunks = chunks; self.ids = ids; self.names = names
        self.childDirs = childDirs; self.fileStart = fileStart; self.fileRefs = fileRefs; self.files = files; self.dirs = dirs
        self.bytes = bytes; self.newest = newest; self.kindFiles = kindFiles; self.kindBytes = kindBytes
        self.recentCount = recentCount; self.recentMtime = recentMtime; self.recentRef = recentRef
    }

    public var folderCount: Int { names.count }

    private static func isFolder(_ f: EntryFlags) -> Bool { f.contains(.directory) && !f.contains(.package) }

    /// Returns nil for an incomplete snapshot (aggregates would be wrong).
    public static func build(_ snap: FileIndex.Snapshot) -> FolderTable? {
        guard snap.complete else { return nil }
        let t0 = Date()
        let K = kindCount, R = recentKeep
        // 1) Folders: ids, names, parents, depth.
        var paths: [String] = [""]
        var dirRefs: [Ref] = [Ref(chunk: -1, index: -1)]
        for (ci, c) in snap.chunks.enumerated() {
            for i in 0..<c.count where isFolder(c.flags[i]) {
                paths.append(c.path(i))
                dirRefs.append(Ref(chunk: Int32(ci), index: Int32(i)))
            }
        }
        let n = paths.count
        var ids = [String: Int32](minimumCapacity: n)
        for (i, p) in paths.enumerated() { ids[p] = Int32(i) }
        var names = [String](repeating: "", count: n)
        var parent = [Int32](repeating: -1, count: n)
        var depth = [Int](repeating: 0, count: n)
        var childDirs = [[Int32]](repeating: [], count: n)
        var maxDepth = 0
        for id in 1..<max(n, 1) {
            let r = dirRefs[id], c = snap.chunks[Int(r.chunk)], i = Int(r.index)
            let s = Int(c.starts[i]), base = s + Int(c.baseOffsets[i]), e = Int(c.starts[i + 1])
            c.bytes.withUnsafeBufferPointer { t in
                names[id] = String(decoding: t[base..<e], as: UTF8.self)
                let par = base > s ? ids[String(decoding: t[s..<(base - 1)], as: UTF8.self)] ?? 0 : 0
                parent[id] = par
                childDirs[Int(par)].append(Int32(id))
                var d = 1
                for k in s..<base where t[k] == UInt8(ascii: "/") { d += 1 }
                depth[id] = d
                maxDepth = max(maxDepth, d)
            }
        }

        // 2) Each file counts toward the folder it is directly in (packages count as files,
        //    like in DirectoryStats).
        var files = [Int](repeating: 0, count: n), dirs = [Int](repeating: 0, count: n)
        var bytes = [Int64](repeating: 0, count: n), newest = [Int64](repeating: 0, count: n)
        var kindFiles = [Int](repeating: 0, count: n * K), kindBytes = [Int64](repeating: 0, count: n * K)
        var recentCount = [UInt8](repeating: 0, count: n)
        var recentMtime = [Int64](repeating: 0, count: n * R)
        var recentRef = [Ref](repeating: Ref(chunk: 0, index: 0), count: n * R)
        var fileDir: [Int32] = [], refs: [Ref] = []
        let total = snap.entryCount - (n - 1)
        fileDir.reserveCapacity(max(total, 0)); refs.reserveCapacity(max(total, 0))
        for (ci, c) in snap.chunks.enumerated() {
            c.bytes.withUnsafeBufferPointer { t in
                var lastStart = -1, lastLen = -1
                var dir: Int32 = 0
                for i in 0..<c.count {
                    let f = c.flags[i]
                    if isFolder(f) { continue }
                    let s = Int(c.starts[i]), base = s + Int(c.baseOffsets[i]), e = Int(c.starts[i + 1])
                    let len = max(0, base - 1 - s)    // parent path, without the trailing "/"
                    // A folder's entries are listed together: look its id up once per run.
                    if len != lastLen || (len > 0 && memcmp(t.baseAddress! + s, t.baseAddress! + lastStart, len) != 0) {
                        dir = len == 0 ? 0 : ids[String(decoding: t[s..<(s + len)], as: UTF8.self)] ?? 0
                        lastStart = s; lastLen = len
                    }
                    let ref = Ref(chunk: Int32(ci), index: Int32(i))
                    fileDir.append(dir); refs.append(ref)
                    let d = Int(dir), size = c.sizes[i], mtime = c.mtimes[i]
                    let k = FileKind.ordinal(text: t, start: base, end: e, isPackage: f.contains(.package))
                    files[d] += 1
                    bytes[d] += size
                    kindFiles[d * K + k] += 1
                    kindBytes[d * K + k] += size
                    if mtime > newest[d] { newest[d] = mtime }
                    // Keep the R newest, newest first (ties: first seen stays ahead).
                    let cnt = Int(recentCount[d]), o = d * R
                    if cnt < R || mtime > recentMtime[o + cnt - 1] {
                        var pos = cnt < R ? cnt : R - 1
                        while pos > 0 && recentMtime[o + pos - 1] < mtime {
                            recentMtime[o + pos] = recentMtime[o + pos - 1]; recentRef[o + pos] = recentRef[o + pos - 1]
                            pos -= 1
                        }
                        recentMtime[o + pos] = mtime; recentRef[o + pos] = ref
                        if cnt < R { recentCount[d] = UInt8(cnt + 1) }
                    }
                }
            }
        }
        // Files grouped by folder (counting sort; each folder's files keep their index order).
        var fileStart = [Int32](repeating: 0, count: n + 1)
        for d in fileDir { fileStart[Int(d) + 1] += 1 }
        for id in 0..<n { fileStart[id + 1] += fileStart[id] }
        var fill = fileStart
        var fileRefs = [Ref](repeating: Ref(chunk: 0, index: 0), count: refs.count)
        for (j, d) in fileDir.enumerated() { fileRefs[Int(fill[Int(d)])] = refs[j]; fill[Int(d)] += 1 }

        // 3) Roll each folder's totals into its parent, deepest folders first.
        var byDepth = [[Int32]](repeating: [], count: maxDepth + 1)
        for id in 1..<max(n, 1) { byDepth[depth[id]].append(Int32(id)) }
        var mergedM = [Int64](repeating: 0, count: R), mergedR = [Ref](repeating: Ref(chunk: 0, index: 0), count: R)
        for level in byDepth.reversed() {
            for cid in level {
                let c = Int(cid), p = Int(parent[c])
                files[p] += files[c]
                bytes[p] += bytes[c]
                dirs[p] += dirs[c] + 1
                if newest[c] > newest[p] { newest[p] = newest[c] }
                for k in 0..<K {
                    kindFiles[p * K + k] += kindFiles[c * K + k]
                    kindBytes[p * K + k] += kindBytes[c * K + k]
                }
                // Merge the two newest-first lists (the parent's entries win ties).
                let cc = Int(recentCount[c])
                guard cc > 0 else { continue }
                let pc = Int(recentCount[p]), po = p * R, co = c * R
                var a = 0, b = 0, m = 0
                while m < R && (a < pc || b < cc) {
                    if b >= cc || (a < pc && recentMtime[po + a] >= recentMtime[co + b]) {
                        mergedM[m] = recentMtime[po + a]; mergedR[m] = recentRef[po + a]; a += 1
                    } else {
                        mergedM[m] = recentMtime[co + b]; mergedR[m] = recentRef[co + b]; b += 1
                    }
                    m += 1
                }
                for j in 0..<m { recentMtime[po + j] = mergedM[j]; recentRef[po + j] = mergedR[j] }
                recentCount[p] = UInt8(m)
            }
        }
        return FolderTable(indexID: snap.indexID, buildSeconds: Date().timeIntervalSince(t0), chunks: snap.chunks, ids: ids,
                           names: names, childDirs: childDirs, fileStart: fileStart, fileRefs: fileRefs, files: files, dirs: dirs,
                           bytes: bytes, newest: newest, kindFiles: kindFiles, kindBytes: kindBytes,
                           recentCount: recentCount, recentMtime: recentMtime, recentRef: recentRef)
    }

    /// Same shape as `DirectoryStats.compute(snapshot:scope:)`, answered from the table.
    public func stats(scope: String, recentLimit: Int = 8) -> DirectoryStats? {
        guard let id32 = ids[scope.precomposedStringWithCanonicalMapping] else { return nil }
        let id = Int(id32), K = Self.kindCount
        let kinds = FileKind.allCases
        var children: [DirectoryStats.Child] = childDirs[id].map { cid in
            let c = Int(cid)
            let kb = kindBytes[(c * K)..<(c * K + K)]
            let dominant = kb.indices.max { kb[$0] < kb[$1] }.map { kb[$0] > 0 ? kinds[$0 - c * K] : .other } ?? .other
            return DirectoryStats.Child(name: names[c], bytes: bytes[c], files: files[c], isDirectory: true,
                                        dominantKind: dominant, newest: newest[c])
        }
        for r in fileRefs[Int(fileStart[id])..<Int(fileStart[id + 1])] {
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
        let kindTotals = (0..<K).filter { kindFiles[id * K + $0] > 0 }
            .map { DirectoryStats.KindTotal(kind: kinds[$0], bytes: kindBytes[id * K + $0], files: kindFiles[id * K + $0]) }
            .sorted { $0.bytes > $1.bytes }
        let drop = scope.isEmpty ? 0 : scope.precomposedStringWithCanonicalMapping.utf8.count + 1
        let o = id * Self.recentKeep
        let recent = (0..<min(Int(recentCount[id]), max(recentLimit, 0))).map { j -> DirectoryStats.Recent in
            let r = recentRef[o + j], c = chunks[Int(r.chunk)], i = Int(r.index)
            return DirectoryStats.Recent(path: String(decoding: c.path(i).utf8.dropFirst(drop), as: UTF8.self),
                                         mtime: recentMtime[o + j], size: c.sizes[i])
        }
        return DirectoryStats(children: children, kinds: kindTotals, recent: recent, totalBytes: bytes[id],
                              fileCount: files[id], dirCount: dirs[id], complete: true)
    }
}
