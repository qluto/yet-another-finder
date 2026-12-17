import Foundation

/// Per-folder aggregates for a *complete* index, built once: one pass over the entries totals
/// each folder's own files, then the totals are rolled up folder by folder, deepest first.
/// Afterwards `stats(scope:)` answers in O(children + recent) instead of rescanning every entry
/// like `DirectoryStats.compute`. Immutable after `build`, so it can be read from any thread.
public final class FolderTable: @unchecked Sendable {
    public let indexID: Int
    public let buildSeconds: Double
    private let chunks: [IndexChunk]
    /// Folder id → its own entry in the chunks (id 0 is the root, which has none). Paths and
    /// names are read from there when needed: no String is kept per folder.
    private let dirRefs: Column<Ref>
    /// Relative folder path ("" = root) → id.
    private let lookup: FolderLookup
    /// Child folders of `id`: `childList[childStart[id]..<childStart[id + 1]]`, in index order.
    private let childStart: Column<Int32>
    private let childList: Column<Int32>
    /// Direct files of folder `id`: contiguous range `fileFirst[id]..<fileLast[id]` in chunk
    /// `fileChunk[id]` (-1 = no direct files, -2 = spans multiple chunks → scan fallback).
    /// Avoids storing a Ref per file across the whole index.
    private let fileChunk: Column<Int32>
    private let fileFirst: Column<Int32>
    private let fileLast: Column<Int32>
    // Totals over each folder's whole subtree, packed in one mmap-backed ChunkMemory.
    private let files: Column<Int32>
    private let dirs: Column<Int32>
    private let bytes: Column<Int64>
    private let newest: Column<Int64>
    // Sparse non-zero kind totals per folder (CSR): `kindStart[id]..<kindStart[id + 1]`.
    private let kindStart: Column<Int32>
    private let kindFiles: Column<Int32>
    private let kindBytes: Column<Int64>
    private let kindTag: Column<UInt8>
    // Sparse newest files below each folder (CSR, newest first): `recentStart[id]..<recentStart[id + 1]`.
    // mtimes are read from `chunks[ref.chunk].mtimes[ref.index]`, avoiding a duplicate 64 B/folder copy.
    private let recentStart: Column<Int32>
    private let recentRef: Column<Ref>

    struct Ref: BitwiseCopyable { var chunk: Int32; var index: Int32 }
    static let recentKeep = 8
    private static let kindCount = FileKind.allCases.count

    private init(indexID: Int, buildSeconds: Double, chunks: [IndexChunk], dirRefs: Column<Ref>, lookup: FolderLookup,
                 childStart: Column<Int32>, childList: Column<Int32>, fileChunk: Column<Int32>, fileFirst: Column<Int32>,
                 fileLast: Column<Int32>, files: Column<Int32>, dirs: Column<Int32>, bytes: Column<Int64>, newest: Column<Int64>,
                 kindStart: Column<Int32>, kindFiles: Column<Int32>, kindBytes: Column<Int64>, kindTag: Column<UInt8>,
                 recentStart: Column<Int32>, recentRef: Column<Ref>) {
        self.indexID = indexID; self.buildSeconds = buildSeconds; self.chunks = chunks; self.dirRefs = dirRefs
        self.lookup = lookup; self.childStart = childStart; self.childList = childList
        self.fileChunk = fileChunk; self.fileFirst = fileFirst; self.fileLast = fileLast
        self.files = files; self.dirs = dirs; self.bytes = bytes; self.newest = newest
        self.kindStart = kindStart; self.kindFiles = kindFiles; self.kindBytes = kindBytes; self.kindTag = kindTag
        self.recentStart = recentStart; self.recentRef = recentRef
    }

    public var folderCount: Int { dirRefs.count }

    private static func isFolder(_ f: EntryFlags) -> Bool { f.contains(.directory) && !f.contains(.package) }

    @inline(__always) private static func pad(_ n: Int) -> Int { (n + 7) & ~7 }

    /// Whether folder `id`'s relative path is exactly `key`.
    @inline(__always)
    private static func samePath(_ chunks: [IndexChunk], _ dirRefs: UnsafeBufferPointer<Ref>, _ id: Int32, _ key: UnsafeRawBufferPointer) -> Bool {
        if id == 0 { return key.isEmpty }
        let r = dirRefs[Int(id)], c = chunks[Int(r.chunk)], i = Int(r.index)
        let s = Int(c.starts[i]), e = Int(c.starts[i + 1])
        guard e - s == key.count else { return false }
        return key.isEmpty || c.bytes.withUnsafeBytes { memcmp($0.baseAddress! + s, key.baseAddress!, key.count) == 0 }
    }

    @inline(__always)
    private static func find(_ lookup: FolderLookup, _ chunks: [IndexChunk], _ dirRefs: UnsafeBufferPointer<Ref>, _ key: UnsafeRawBufferPointer) -> Int32? {
        lookup.find(hash: FolderLookup.hash(key)) { samePath(chunks, dirRefs, $0, key) }
    }

    /// Returns nil for an incomplete snapshot (aggregates would be wrong).
    public static func build(_ snap: FileIndex.Snapshot) -> FolderTable? {
        guard snap.complete else { return nil }
        let t0 = Date()
        let K = kindCount, R = recentKeep
        let chunks = snap.chunks

        // 1) Folders: ids, parents, depth.
        var dirRefs: [Ref] = [Ref(chunk: -1, index: -1)]
        for (ci, c) in chunks.enumerated() {
            for i in 0..<c.count where isFolder(c.flags[i]) { dirRefs.append(Ref(chunk: Int32(ci), index: Int32(i))) }
        }
        let n = dirRefs.count
        var slotSize = 16
        while slotSize < n * 2 { slotSize <<= 1 }
        let mask = slotSize - 1
        var maxDepth = 0

        // Allocate the entire roll-up workspace in one mmap-backed ChunkMemory so all temporary
        // pages are unmapped immediately when `build` returns (zero malloc high-water bloat).
        let oBytes = 0
        let oNewest = oBytes + n * 8
        let oKindBytes = oNewest + n * 8
        let oRecentMtime = oKindBytes + n * K * 8
        let oRecentRef = oRecentMtime + n * R * 8
        let oFiles = oRecentRef + n * R * MemoryLayout<Ref>.stride
        let oDirs = oFiles + n * 4
        let oFileChunk = oDirs + n * 4
        let oFileFirst = oFileChunk + n * 4
        let oFileLast = oFileFirst + n * 4
        let oKindFiles = oFileLast + n * 4
        let oLookupSlots = oKindFiles + n * K * 4
        let oParent = oLookupSlots + slotSize * 4
        let oDepth = oParent + n * 4
        let oChildStart = oDepth + n * 4
        let oChildList = oChildStart + (n + 1) * 4
        let oRecentCount = oChildList + max(n - 1, 0) * 4
        let workMem = ChunkMemory(size: pad(oRecentCount + n))

        let bytes = workMem.zeroed(Int64.self, count: n, at: oBytes)
        let newest = workMem.zeroed(Int64.self, count: n, at: oNewest)
        let tmpKindBytes = workMem.zeroed(Int64.self, count: n * K, at: oKindBytes)
        let tmpRecentMtime = workMem.zeroed(Int64.self, count: n * R, at: oRecentMtime)
        let tmpRecentRef = workMem.zeroed(Ref.self, count: n * R, at: oRecentRef)
        let files = workMem.zeroed(Int32.self, count: n, at: oFiles)
        let dirs = workMem.zeroed(Int32.self, count: n, at: oDirs)
        let fileChunk = workMem.zeroed(Int32.self, count: n, at: oFileChunk)
        let fileFirst = workMem.zeroed(Int32.self, count: n, at: oFileFirst)
        let fileLast = workMem.zeroed(Int32.self, count: n, at: oFileLast)
        let tmpKindFiles = workMem.zeroed(Int32.self, count: n * K, at: oKindFiles)
        let lookupSlots = workMem.zeroed(Int32.self, count: slotSize, at: oLookupSlots)
        let parent = workMem.zeroed(Int32.self, count: n, at: oParent)
        let depth = workMem.zeroed(Int32.self, count: n, at: oDepth)
        let childStart = workMem.zeroed(Int32.self, count: n + 1, at: oChildStart)
        let childList = workMem.zeroed(Int32.self, count: max(n - 1, 0), at: oChildList)
        let tmpRecentCount = workMem.zeroed(UInt8.self, count: n, at: oRecentCount)
        for i in 0..<slotSize { lookupSlots[i] = -1 }
        for i in 0..<n { fileChunk[i] = -1; parent[i] = -1 }

        dirRefs.withUnsafeBufferPointer { dirBuf in
            func insertLookup(_ id: Int32, hash: Int, same: (Int32) -> Bool) {
                var i = hash & mask
                while lookupSlots[i] >= 0 && !same(lookupSlots[i]) { i = (i + 1) & mask }
                lookupSlots[i] = id
            }
            func findLookup(_ key: UnsafeRawBufferPointer) -> Int32? {
                var i = FolderLookup.hash(key) & mask
                while true {
                    let id = lookupSlots[i]
                    if id < 0 { return nil }
                    if samePath(chunks, dirBuf, id, key) { return id }
                    i = (i + 1) & mask
                }
            }
            insertLookup(0, hash: FolderLookup.hash(UnsafeRawBufferPointer(start: nil, count: 0))) { $0 == 0 }
            for id in 1..<max(n, 1) {
                let r = dirBuf[id], c = chunks[Int(r.chunk)], i = Int(r.index)
                let s = Int(c.starts[i]), e = Int(c.starts[i + 1])
                c.bytes.withUnsafeBytes { t in
                    let key = UnsafeRawBufferPointer(rebasing: t[s..<e])
                    insertLookup(Int32(id), hash: FolderLookup.hash(key)) { samePath(chunks, dirBuf, $0, key) }
                }
            }
            for id in 1..<max(n, 1) {
                let r = dirBuf[id], c = chunks[Int(r.chunk)], i = Int(r.index)
                let s = Int(c.starts[i]), base = s + Int(c.baseOffsets[i])
                c.bytes.withUnsafeBytes { t in
                    let par = base > s ? findLookup(UnsafeRawBufferPointer(rebasing: t[s..<(base - 1)])) ?? 0 : 0
                    parent[id] = par
                    childStart[Int(par) + 1] += 1
                    var d = 1
                    for k in s..<base where t[k] == UInt8(ascii: "/") { d += 1 }
                    depth[id] = Int32(d)
                    maxDepth = max(maxDepth, d)
                }
            }

            // 2) Each file counts toward the folder it is directly in (packages count as files,
            //    like in DirectoryStats). Direct-file ranges per folder are recorded without
            //    allocating a per-file Ref array.
            for (ci, c) in chunks.enumerated() {
                let ci32 = Int32(ci)
                c.bytes.withUnsafeBufferPointer { t in
                    var lastStart = -1, lastLen = -1
                    var dir: Int32 = 0
                    for i in 0..<c.count {
                        let f = c.flags[i]
                        if isFolder(f) { continue }
                        let s = Int(c.starts[i]), base = s + Int(c.baseOffsets[i]), e = Int(c.starts[i + 1])
                        let len = max(0, base - 1 - s)
                        if len != lastLen || (len > 0 && memcmp(t.baseAddress! + s, t.baseAddress! + lastStart, len) != 0) {
                            dir = len == 0 ? 0 : findLookup(UnsafeRawBufferPointer(start: t.baseAddress! + s, count: len)) ?? 0
                            lastStart = s; lastLen = len
                        }
                        let d = Int(dir), i32 = Int32(i)
                        let fc = fileChunk[d]
                        if fc == -1 {
                            fileChunk[d] = ci32; fileFirst[d] = i32; fileLast[d] = i32 + 1
                        } else if fc == ci32 {
                            fileLast[d] = i32 + 1
                        } else {
                            fileChunk[d] = -2 // spans multiple chunks: rare fallback
                        }
                        let ref = Ref(chunk: ci32, index: i32)
                        let size = c.sizes[i], mtime = c.mtimes[i]
                        let k = FileKind.ordinal(text: t, start: base, end: e, isPackage: f.contains(.package))
                        files[d] += 1
                        bytes[d] += size
                        tmpKindFiles[d * K + k] += 1
                        tmpKindBytes[d * K + k] += size
                        if mtime > newest[d] { newest[d] = mtime }
                        let cnt = Int(tmpRecentCount[d]), o = d * R
                        if cnt < R || mtime > tmpRecentMtime[o + cnt - 1] {
                            var pos = cnt < R ? cnt : R - 1
                            while pos > 0 && tmpRecentMtime[o + pos - 1] < mtime {
                                tmpRecentMtime[o + pos] = tmpRecentMtime[o + pos - 1]; tmpRecentRef[o + pos] = tmpRecentRef[o + pos - 1]
                                pos -= 1
                            }
                            tmpRecentMtime[o + pos] = mtime; tmpRecentRef[o + pos] = ref
                            if cnt < R { tmpRecentCount[d] = UInt8(cnt + 1) }
                        }
                    }
                }
            }
        }

        for id in 0..<n { childStart[id + 1] += childStart[id] }
        do {
            var fill = Array(childStart)
            for id in 1..<max(n, 1) { let p = Int(parent[id]); childList[Int(fill[p])] = Int32(id); fill[p] += 1 }
        }

        // 3) Roll each folder's totals into its parent, deepest folders first.
        var byDepth = [[Int32]](repeating: [], count: maxDepth + 1)
        for id in 1..<max(n, 1) { byDepth[Int(depth[id])].append(Int32(id)) }
        var mergedM = [Int64](repeating: 0, count: R), mergedR = [Ref](repeating: Ref(chunk: 0, index: 0), count: R)
        for level in byDepth.reversed() {
            for cid in level {
                let c = Int(cid), p = Int(parent[c])
                files[p] += files[c]
                bytes[p] += bytes[c]
                dirs[p] += dirs[c] + 1
                if newest[c] > newest[p] { newest[p] = newest[c] }
                for k in 0..<K {
                    tmpKindFiles[p * K + k] += tmpKindFiles[c * K + k]
                    tmpKindBytes[p * K + k] += tmpKindBytes[c * K + k]
                }
                let cc = Int(tmpRecentCount[c])
                guard cc > 0 else { continue }
                let pc = Int(tmpRecentCount[p]), po = p * R, co = c * R
                var a = 0, b = 0, m = 0
                while m < R && (a < pc || b < cc) {
                    if b >= cc || (a < pc && tmpRecentMtime[po + a] >= tmpRecentMtime[co + b]) {
                        mergedM[m] = tmpRecentMtime[po + a]; mergedR[m] = tmpRecentRef[po + a]; a += 1
                    } else {
                        mergedM[m] = tmpRecentMtime[co + b]; mergedR[m] = tmpRecentRef[co + b]; b += 1
                    }
                    m += 1
                }
                for j in 0..<m { tmpRecentMtime[po + j] = mergedM[j]; tmpRecentRef[po + j] = mergedR[j] }
                tmpRecentCount[p] = UInt8(m)
            }
        }

        // 4) Pack into one compact mmap-backed ChunkMemory (sparse kinds + sparse recents).
        var totalKinds = 0, totalRecents = 0
        for d in 0..<n {
            let ko = d * K
            for k in 0..<K where tmpKindFiles[ko + k] > 0 { totalKinds += 1 }
            totalRecents += Int(tmpRecentCount[d])
        }

        var off = 0
        func alloc(_ count: Int, _ stride: Int) -> Int { let o = off; off = pad(off + count * stride); return o }
        let pDirRefs = alloc(n, MemoryLayout<Ref>.stride)
        let pBytes = alloc(n, 8)
        let pNewest = alloc(n, 8)
        let pKindBytes = alloc(totalKinds, 8)
        let pRecentRef = alloc(totalRecents, MemoryLayout<Ref>.stride)
        let pSlots = alloc(slotSize, 4)
        let pChildStart = alloc(n + 1, 4)
        let pChildList = alloc(childList.count, 4)
        let pFileChunk = alloc(n, 4)
        let pFileFirst = alloc(n, 4)
        let pFileLast = alloc(n, 4)
        let pFiles = alloc(n, 4)
        let pDirs = alloc(n, 4)
        let pKindStart = alloc(n + 1, 4)
        let pKindFiles = alloc(totalKinds, 4)
        let pRecentStart = alloc(n + 1, 4)
        let pKindTag = alloc(totalKinds, 1)

        let mem = ChunkMemory(size: off)
        let colDirRefs = mem.column(dirRefs, at: pDirRefs)
        let colBytes = mem.column(from: UnsafeBufferPointer(bytes), at: pBytes)
        let colNewest = mem.column(from: UnsafeBufferPointer(newest), at: pNewest)
        let colSlots = mem.column(from: UnsafeBufferPointer(lookupSlots), at: pSlots)
        let colChildStart = mem.column(from: UnsafeBufferPointer(childStart), at: pChildStart)
        let colChildList = mem.column(from: UnsafeBufferPointer(childList), at: pChildList)
        let colFileChunk = mem.column(from: UnsafeBufferPointer(fileChunk), at: pFileChunk)
        let colFileFirst = mem.column(from: UnsafeBufferPointer(fileFirst), at: pFileFirst)
        let colFileLast = mem.column(from: UnsafeBufferPointer(fileLast), at: pFileLast)
        let colFiles = mem.column(from: UnsafeBufferPointer(files), at: pFiles)
        let colDirs = mem.column(from: UnsafeBufferPointer(dirs), at: pDirs)

        let outKindStart = mem.zeroed(Int32.self, count: n + 1, at: pKindStart)
        let outKindFiles = mem.zeroed(Int32.self, count: totalKinds, at: pKindFiles)
        let outKindBytes = mem.zeroed(Int64.self, count: totalKinds, at: pKindBytes)
        let outKindTag = mem.zeroed(UInt8.self, count: totalKinds, at: pKindTag)
        let outRecentStart = mem.zeroed(Int32.self, count: n + 1, at: pRecentStart)
        let outRecentRef = mem.zeroed(Ref.self, count: totalRecents, at: pRecentRef)

        var ki = 0, ri = 0
        for d in 0..<n {
            outKindStart[d] = Int32(ki)
            let ko = d * K
            for k in 0..<K {
                let kf = tmpKindFiles[ko + k]
                if kf > 0 {
                    outKindTag[ki] = UInt8(k)
                    outKindFiles[ki] = kf
                    outKindBytes[ki] = tmpKindBytes[ko + k]
                    ki += 1
                }
            }
            outRecentStart[d] = Int32(ri)
            let rc = Int(tmpRecentCount[d]), ro = d * R
            for j in 0..<rc {
                outRecentRef[ri] = tmpRecentRef[ro + j]
                ri += 1
            }
        }
        outKindStart[n] = Int32(ki)
        outRecentStart[n] = Int32(ri)

        return FolderTable(indexID: snap.indexID, buildSeconds: Date().timeIntervalSince(t0), chunks: chunks,
                           dirRefs: colDirRefs, lookup: FolderLookup(slots: colSlots),
                           childStart: colChildStart, childList: colChildList,
                           fileChunk: colFileChunk, fileFirst: colFileFirst, fileLast: colFileLast,
                           files: colFiles, dirs: colDirs, bytes: colBytes, newest: colNewest,
                           kindStart: mem.view(outKindStart), kindFiles: mem.view(outKindFiles),
                           kindBytes: mem.view(outKindBytes), kindTag: mem.view(outKindTag),
                           recentStart: mem.view(outRecentStart), recentRef: mem.view(outRecentRef))
    }

    /// Folder `id`'s own name (its last path component).
    private func name(_ id: Int) -> String {
        let r = dirRefs[id], c = chunks[Int(r.chunk)], i = Int(r.index)
        let s = Int(c.starts[i]), base = s + Int(c.baseOffsets[i]), e = Int(c.starts[i + 1])
        return c.bytes.withUnsafeBufferPointer { String(decoding: $0[base..<e], as: UTF8.self) }
    }

    /// Same shape as `DirectoryStats.compute(snapshot:scope:)`, answered from the table.
    public func stats(scope: String, recentLimit: Int = 8) -> DirectoryStats? {
        let key = Array(scope.precomposedStringWithCanonicalMapping.utf8)
        let id32: Int32? = dirRefs.withUnsafeBufferPointer { dirBuf in
            key.withUnsafeBytes { Self.find(lookup, chunks, dirBuf, $0) }
        }
        guard let id32 else { return nil }
        let id = Int(id32)
        let kinds = FileKind.allCases
        var children: [DirectoryStats.Child] = childList[Int(childStart[id])..<Int(childStart[id + 1])].map { cid in
            let c = Int(cid)
            var bestBytes: Int64 = 0
            var dominant = FileKind.other
            for j in Int(kindStart[c])..<Int(kindStart[c + 1]) {
                let b = kindBytes[j]
                if b > bestBytes {
                    bestBytes = b
                    dominant = kinds[Int(kindTag[j])]
                }
            }
            return DirectoryStats.Child(name: name(c), bytes: bytes[c], files: Int(files[c]), isDirectory: true,
                                        dominantKind: dominant, newest: newest[c])
        }
        // Direct files of folder `id` from its chunk slice (or multi-chunk fallback).
        let fc = fileChunk[id]
        func collectFiles(in c: IndexChunk, range: Range<Int>) {
            c.bytes.withUnsafeBufferPointer { t in
                for i in range {
                    let f = c.flags[i]
                    if Self.isFolder(f) { continue }
                    let s = Int(c.starts[i]), base = s + Int(c.baseOffsets[i]), e = Int(c.starts[i + 1])
                    let len = max(0, base - 1 - s)
                    guard len == key.count else { continue }
                    if len > 0 && memcmp(t.baseAddress! + s, key, len) != 0 { continue }
                    let name = String(decoding: t[base..<e], as: UTF8.self)
                    let kind = FileKind.classify(text: t, start: base, end: e, isPackage: f.contains(.package))
                    children.append(DirectoryStats.Child(name: name, bytes: c.sizes[i], files: 1, isDirectory: false,
                                                         dominantKind: kind, newest: c.mtimes[i]))
                }
            }
        }
        if fc >= 0 {
            collectFiles(in: chunks[Int(fc)], range: Int(fileFirst[id])..<Int(fileLast[id]))
        } else if fc == -2 {
            for c in chunks { collectFiles(in: c, range: 0..<c.count) }
        }
        children.sort { $0.bytes > $1.bytes }
        let kindTotals = (Int(kindStart[id])..<Int(kindStart[id + 1]))
            .map { DirectoryStats.KindTotal(kind: kinds[Int(kindTag[$0])], bytes: kindBytes[$0], files: Int(kindFiles[$0])) }
            .sorted { $0.bytes > $1.bytes }
        let drop = scope.isEmpty ? 0 : key.count + 1
        let rStart = Int(recentStart[id]), rEnd = Int(recentStart[id + 1])
        let rCount = min(rEnd - rStart, max(recentLimit, 0))
        let recent = (0..<rCount).map { j -> DirectoryStats.Recent in
            let r = recentRef[rStart + j], c = chunks[Int(r.chunk)], i = Int(r.index)
            return DirectoryStats.Recent(path: String(decoding: c.path(i).utf8.dropFirst(drop), as: UTF8.self),
                                         mtime: c.mtimes[i], size: c.sizes[i])
        }
        return DirectoryStats(children: children, kinds: kindTotals, recent: recent, totalBytes: bytes[id],
                              fileCount: Int(files[id]), dirCount: Int(dirs[id]), complete: true)
    }
}

/// Folder path → id without a String per folder: open addressing over a hash of the path's
/// bytes. A slot only holds an id; whether that folder's path really is the key is for the
/// caller to say (`same`), against the path stored in the index.
struct FolderLookup: Sendable {
    private let slots: Column<Int32>
    private let mask: Int

    init(slots: Column<Int32>) {
        self.slots = slots
        self.mask = slots.count - 1
    }

    @inline(__always)
    static func hash(_ key: UnsafeRawBufferPointer) -> Int {
        var h: UInt64 = 0xcbf29ce484222325
        for b in key { h = (h ^ UInt64(b)) &* 0x100000001b3 }
        return Int(truncatingIfNeeded: h ^ (h >> 29))
    }

    @inline(__always)
    func find(hash: Int, same: (Int32) -> Bool) -> Int32? {
        var i = hash & mask
        while true {
            let id = slots[i]
            if id < 0 { return nil }
            if same(id) { return id }
            i = (i + 1) & mask
        }
    }
}
