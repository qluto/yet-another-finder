import Darwin
import Foundation
import Synchronization

/// A folder whose contents changed (FSEvents, or a file operation YAF ran itself).
public struct IndexChange: Sendable, Equatable {
    /// Path relative to the index root, as found on disk ("" = the root itself).
    public var relPath: String
    /// Anything below may have changed too (events were coalesced or dropped): re-walk the subtree.
    public var recursive: Bool

    public init(relPath: String, recursive: Bool = false) {
        self.relPath = relPath; self.recursive = recursive
    }
}

public struct IndexUpdateResult: Sendable {
    /// The index content differs (a new generation was published).
    public var changed = false
    /// Folders that were re-read (NFC, relative).
    public var relisted: [String] = []
    /// Folders newly walked (created, or re-walked after a coalesced event).
    public var walked = 0
    public var seconds: Double = 0
}

/// Keeps a complete `FileIndex` current by re-reading only the folders that changed.
///
/// Relies on the walk's layout: a folder's entries sit contiguously in exactly one chunk. So a
/// changed folder costs one listing plus a copy of the one chunk that held it; every other chunk
/// is shared with the previous generation. Not thread-safe: drive it from one serial queue.
public final class IndexUpdater: @unchecked Sendable {
    public let index: FileIndex
    private let rules: EntryRules
    private let lister: any DirectoryLister
    private var chunks: [IndexChunk]
    /// Every folder the walk descends into (NFC, relative; "" = root) → chunk holding its
    /// entries, or -1 when it has none. Stores chunk references instead of String copies.
    private var dirMap = DirMap()
    private var baselineChunks: Int

    /// nil if the index is still being walked or its root is gone.
    public init?(index: FileIndex, options: WalkOptions, lister: some DirectoryLister = BulkLister()) {
        let snap = index.snapshot()
        var st = stat()
        // stat, not lstat: the root may be a symlink (`yaf /tmp`); the walk lists through it.
        guard snap.complete, stat(index.root, &st) == 0 else { return nil }
        self.index = index
        self.rules = EntryRules(options: options, rootDevice: st.st_dev)
        self.lister = lister
        chunks = snap.chunks
        baselineChunks = max(chunks.count, 1)
        buildDirMap()
    }

    private func buildDirMap() {
        var est = 1
        for c in chunks {
            for i in 0..<c.count where c.flags[i].contains(.directory) { est += 1 }
        }
        dirMap = DirMap(capacity: est)
        // Pass 1: register every descended folder's own entry so its bytes are addressable.
        for ci in chunks.indices {
            let c = chunks[ci]
            c.bytes.withUnsafeBufferPointer { bytes in
                for i in 0..<c.count {
                    let s = Int(c.starts[i]), e = Int(c.starts[i + 1]), b = Int(c.baseOffsets[i])
                    if rules.descends(name: bytes[(s + b)..<e], flags: c.flags[i]) {
                        dirMap.insert(ownerChunk: Int32(ci), ownerIndex: Int32(i), entriesChunk: -1, in: chunks)
                    }
                }
            }
        }
        // Pass 2: record which chunk holds each folder's direct entries.
        for ci in chunks.indices { registerParents(ci) }
    }

    /// The index was just saved: from now on its chunks are read from the mapped file rather than
    /// kept in memory (`IndexStore`). Returns false when the saved copy doesn't line up.
    @discardableResult
    public func useSaved(_ mapped: [IndexChunk]) -> Bool {
        guard let map = index.swapStorage(mapped) else { return false }
        chunks = chunks.map { map[ObjectIdentifier($0)] ?? $0 }
        return true
    }

    var folderCount: Int { dirMap.count }
    var chunkCount: Int { chunks.count }

    /// Whether events for this folder matter (it is indexed and walked into).
    public func isIndexedFolder(_ relPath: String) -> Bool {
        let k = Self.key(relPath)
        return dirMap.find(string: k, in: chunks) != nil
    }

    // MARK: Update

    public func apply(_ changes: [IndexChange]) -> IndexUpdateResult {
        let t0 = Date()
        var result = IndexUpdateResult()

        // Normalize, keep only indexed folders, merge duplicates, shallowest first.
        var wanted: [String: (raw: String, recursive: Bool)] = [:]
        for c in changes {
            let raw = Self.trim(c.relPath)
            let k = Self.key(raw)
            guard dirMap.find(string: k, in: chunks) != nil else { continue }
            wanted[k] = (wanted[k]?.raw ?? raw, (wanted[k]?.recursive ?? false) || c.recursive)
        }
        let ordered = wanted.keys.sorted { Self.depth($0) < Self.depth($1) || (Self.depth($0) == Self.depth($1) && $0 < $1) }

        var exactParents: Set<String> = []          // folders whose direct entries are replaced
        var contentRoots: Set<String> = []          // folders whose whole subtree is dropped
        var goneRoots: Set<String> = []             // …and which themselves stop being folders
        var emptyNow: [String] = []                 // relisted, no entries
        var mtimePatches: [String: Int64] = [:]     // folder → its new mtime (entry in its parent)
        var walkRoots: [WalkItem] = []
        var builder = ChunkBuilder(reserveFull: false)
        var listedChunks: [IndexChunk] = []
        var recursiveDone: Set<String> = []
        var removedHash = EntryHash(), addedHash = EntryHash()

        for k in ordered {
            if Self.ancestors(of: k).contains(where: recursiveDone.contains) { continue }
            let (raw, recursive) = wanted[k]!
            let abs = raw.isEmpty ? index.root : (index.root == "/" ? "/" : index.root + "/") + raw
            var st = stat()
            let exists = (k.isEmpty ? stat(abs, &st) : lstat(abs, &st)) == 0
            let listable = exists && (st.st_mode & S_IFMT) == S_IFDIR && st.st_dev == rules.rootDevice
                && (st.st_flags & UInt32(SF_DATALESS)) == 0
            if !k.isEmpty, exists { mtimePatches[k] = Int64(st.st_mtimespec.tv_sec) }
            guard listable else {
                // Gone, replaced by a file, now cloud-only or another volume: drop what was inside.
                // Its own entry goes when its parent is re-read.
                contentRoots.insert(k)
                result.relisted.append(k)
                continue
            }
            // Old walkable children, from the one chunk holding this folder's entries.
            let old: [String: Int64] = recursive ? [:] : walkableChildren(of: k)
            var new: [WalkItem] = []
            let before = builder.count
            let item = WalkItem(absPath: abs == "/" ? "" : abs, relPath: Array(k.utf8))
            let err = ParallelWalker.list(item, rules: rules, lister: lister, into: &builder) { new.append($0) }
            if err != 0 && err != EACCES && err != EPERM {
                contentRoots.insert(k) // vanished between lstat and open
                result.relisted.append(k)
                continue
            }
            if builder.count == before { emptyNow.append(k) }
            if builder.count >= ChunkBuilder.capacity, let c = builder.take() { listedChunks.append(c) }
            result.relisted.append(k)
            if recursive {
                contentRoots.insert(k)
                recursiveDone.insert(k)
                walkRoots += new
            } else {
                exactParents.insert(k)
                var newKeys: Set<String> = []
                for n in new {
                    let nk = String(decoding: n.relPath, as: UTF8.self)
                    newKeys.insert(nk)
                    if let om = old[nk] {
                        // Same name, different mtime and no event of its own: possibly another
                        // folder renamed into place (`mv d d.old; mv d.new d`). Re-walk it.
                        if om != n.mtime && wanted[nk] == nil {
                            contentRoots.insert(nk)
                            walkRoots.append(n)
                        }
                    } else {
                        walkRoots.append(n)
                    }
                }
                for g in old.keys where !newKeys.contains(g) { contentRoots.insert(g); goneRoots.insert(g) }
            }
        }
        if let c = builder.take() { listedChunks.append(c) }
        guard !result.relisted.isEmpty else { result.seconds = Date().timeIntervalSince(t0); return result }

        // Which folders lose their entries, and which chunks hold them.
        var removeParents = exactParents
        var affected: Set<Int> = []
        for p in exactParents {
            if let id = dirMap.find(string: p, in: chunks) {
                let ci = Int(dirMap.entriesChunk(of: id))
                if ci >= 0 { affected.insert(ci) }
            }
        }
        var forgetIds: [Int32] = []
        var emptiedIds: [Int32] = []
        if !contentRoots.isEmpty {
            let rootsBytes: [[UInt8]] = contentRoots.map { Array($0.utf8) }
            let smallRoots = rootsBytes.count <= 16
            dirMap.forEachActive(in: chunks) { id, pathBytes, ci in
                let matchedRoot: String?
                if smallRoots {
                    matchedRoot = rootsBytes.first { r in
                        if r.isEmpty { return true }
                        if pathBytes.count == r.count { return memcmp(pathBytes.baseAddress!, r, r.count) == 0 }
                        return pathBytes.count > r.count && pathBytes[r.count] == UInt8(ascii: "/")
                            && memcmp(pathBytes.baseAddress!, r, r.count) == 0
                    }.map { String(decoding: $0, as: UTF8.self) }
                } else {
                    let key = String(decoding: pathBytes, as: UTF8.self)
                    matchedRoot = ([key] + Self.ancestors(of: key)).first(where: contentRoots.contains)
                }
                guard let root = matchedRoot else { return }
                let key = String(decoding: pathBytes, as: UTF8.self)
                removeParents.insert(key)
                if ci >= 0 { affected.insert(Int(ci)) }
                if key != root || goneRoots.contains(key) {
                    forgetIds.append(id)
                } else {
                    emptiedIds.append(id)
                }
            }
        }
        // Parents of patched folders: their chunk is rewritten to carry the new mtime.
        let patchParents = Set(mtimePatches.keys.map(Self.parent))
        for p in patchParents {
            if let id = dirMap.find(string: p, in: chunks) {
                let ci = Int(dirMap.entriesChunk(of: id))
                if ci >= 0 { affected.insert(ci) }
            }
        }

        // Walk new folders (in parallel) while nothing else runs.
        let walked = Mutex<[IndexChunk]>([])
        if !walkRoots.isEmpty {
            _ = ParallelWalker.walk(walkRoots, rules: rules, lister: lister, cancel: CancelToken()) { c in
                walked.withLock { $0.append(c) }
            }
        }
        result.walked = walkRoots.count

        // Phase 1: keep oldChunks intact while removing deleted folders and mapping surviving
        // folder entries to their new (chunk, index) positions.
        let oldChunks = chunks
        for id in forgetIds { dirMap.remove(id: id, in: oldChunks) }
        for id in emptiedIds { dirMap.setEntriesChunk(id, -1) }

        var rebuilt: [(Int, IndexChunk)] = []
        var ownerUpdates: [(id: Int32, chunk: Int32, index: Int32)] = []
        for ci in affected.sorted() {
            let newChunk = rebuild(oldChunks[ci], dropping: removeParents, patches: mtimePatches,
                                   patchParents: patchParents, removed: &removedHash, added: &addedHash)
            rebuilt.append((ci, newChunk))
            newChunk.bytes.withUnsafeBufferPointer { bytes in
                for i in 0..<newChunk.count {
                    let s = Int(newChunk.starts[i]), e = Int(newChunk.starts[i + 1]), b = Int(newChunk.baseOffsets[i])
                    if rules.descends(name: bytes[(s + b)..<e], flags: newChunk.flags[i]) {
                        let raw = UnsafeRawBufferPointer(start: bytes.baseAddress! + s, count: e - s)
                        if let id = dirMap.find(bytes: raw, in: oldChunks) {
                            ownerUpdates.append((id, Int32(ci), Int32(i)))
                        }
                    }
                }
            }
        }

        let fresh = listedChunks + walked.withLock { $0 }
        let firstFresh = oldChunks.count
        var newDirs: [(chunk: Int32, index: Int32)] = []
        for (offset, c) in fresh.enumerated() {
            let newCi = Int32(firstFresh + offset)
            c.bytes.withUnsafeBufferPointer { bytes in
                for i in 0..<c.count {
                    let s = Int(c.starts[i]), e = Int(c.starts[i + 1]), b = Int(c.baseOffsets[i])
                    if rules.descends(name: bytes[(s + b)..<e], flags: c.flags[i]) {
                        let raw = UnsafeRawBufferPointer(start: bytes.baseAddress! + s, count: e - s)
                        if let id = dirMap.find(bytes: raw, in: oldChunks) {
                            ownerUpdates.append((id, newCi, Int32(i)))
                        } else {
                            newDirs.append((newCi, Int32(i)))
                        }
                    }
                }
            }
            addedHash.add(c, 0..<c.count)
        }

        // Phase 2: install new chunks and update dirMap references.
        for (ci, c) in rebuilt { chunks[ci] = c }
        chunks.append(contentsOf: fresh)
        for u in ownerUpdates { dirMap.setOwner(u.id, chunk: u.chunk, index: u.index) }
        for d in newDirs { dirMap.insert(ownerChunk: d.chunk, ownerIndex: d.index, entriesChunk: -1, in: chunks) }
        for k in emptyNow {
            if let id = dirMap.find(string: k, in: chunks) { dirMap.setEntriesChunk(id, -1) }
        }
        for ci in firstFresh..<chunks.count { registerParents(ci) }

        // A patched mtime counts as a change too (it only differs when the folder changed).
        result.changed = removedHash != addedHash || !walkRoots.isEmpty
        if !compactIfNeeded() && dirMap.needsCompaction { buildDirMap() }
        if result.changed { index.replace(chunks: chunks) }
        result.seconds = Date().timeIntervalSince(t0)
        return result
    }

    // MARK: Helpers

    /// Copy of `chunk` without entries whose parent is in `drop`; patched folder mtimes applied.
    private func rebuild(_ chunk: IndexChunk, dropping drop: Set<String>, patches: [String: Int64],
                         patchParents: Set<String>, removed: inout EntryHash, added: inout EntryHash) -> IndexChunk {
        var b = ChunkBuilder(byteCapacity: chunk.bytes.count, entryCapacity: chunk.count)
        var lastParent: [UInt8]? = nil
        var dropGroup = false, patchGroup = false
        for i in 0..<chunk.count {
            let p = parentBytes(chunk, i)
            if lastParent.map({ !$0.elementsEqual(p) }) ?? true {
                lastParent = Array(p)
                let ps = String(decoding: p, as: UTF8.self)
                dropGroup = drop.contains(ps)
                patchGroup = patchParents.contains(ps)
            }
            if dropGroup { removed.add(chunk, i..<i + 1); continue }
            var mtime = chunk.mtimes[i]
            if patchGroup, let m = patches[chunk.path(i)], m != mtime {
                removed.add(chunk, i..<i + 1)
                mtime = m
                added.add(chunk, i..<i + 1, mtime: m)
            }
            b.appendCopy(chunk, i, mtime: mtime)
        }
        return b.take() ?? ChunkBuilder.emptyChunk
    }

    /// Walkable child folders of `k` as indexed (path → mtime).
    private func walkableChildren(of k: String) -> [String: Int64] {
        guard let id = dirMap.find(string: k, in: chunks) else { return [:] }
        let ci = Int(dirMap.entriesChunk(of: id))
        guard ci >= 0 else { return [:] }
        let c = chunks[ci]
        let target = Array(k.utf8)
        var out: [String: Int64] = [:]
        c.bytes.withUnsafeBufferPointer { bytes in
            for i in 0..<c.count {
                let s = Int(c.starts[i]), e = Int(c.starts[i + 1]), b = Int(c.baseOffsets[i])
                let pEnd = b > 0 ? s + b - 1 : s
                guard bytes[s..<pEnd].elementsEqual(target) else { continue }
                if rules.descends(name: bytes[(s + b)..<e], flags: c.flags[i]) {
                    out[String(decoding: bytes[s..<e], as: UTF8.self)] = c.mtimes[i]
                }
            }
        }
        return out
    }

    /// Records which folder's direct entries chunk `ci` holds.
    private func registerParents(_ ci: Int) {
        let c = chunks[ci]
        c.bytes.withUnsafeBufferPointer { bytes in
            var lastStart = -1, lastLen = -1
            for i in 0..<c.count {
                let s = Int(c.starts[i]), b = Int(c.baseOffsets[i])
                let pLen = b > 0 ? b - 1 : 0
                if pLen != lastLen || (pLen > 0 && memcmp(bytes.baseAddress! + s, bytes.baseAddress! + lastStart, pLen) != 0) {
                    lastStart = s; lastLen = pLen
                    let raw = UnsafeRawBufferPointer(start: pLen > 0 ? bytes.baseAddress! + s : nil, count: pLen)
                    if let id = dirMap.find(bytes: raw, in: chunks) {
                        dirMap.setEntriesChunk(id, Int32(ci))
                    }
                }
            }
        }
    }

    private func parentBytes(_ c: IndexChunk, _ i: Int) -> Slice<Column<UInt8>> {
        let s = Int(c.starts[i]), b = Int(c.baseOffsets[i])
        return c.bytes[s..<(b > 0 ? s + b - 1 : s)]
    }

    /// Updates leave holes and small chunks behind; merge small ones (whole chunks, so each
    /// folder stays contiguous) once there are many.
    @discardableResult
    private func compactIfNeeded() -> Bool {
        let small = chunks.indices.filter { chunks[$0].count < ChunkBuilder.capacity / 2 }
        guard small.count > 64 || chunks.count > baselineChunks * 2 + 64 else { return false }
        let smallSet = Set(small)
        var out: [IndexChunk] = []
        var b = ChunkBuilder(reserveFull: false)
        func flush() {
            if let c = b.take() { out.append(c) }
        }
        for (ci, c) in chunks.enumerated() {
            if smallSet.contains(ci) {
                if c.count == 0 { continue }
                for i in 0..<c.count { b.appendCopy(c, i, mtime: c.mtimes[i]) }
                if b.count >= ChunkBuilder.capacity { flush() }
            } else {
                out.append(c)
            }
        }
        flush()
        chunks = out
        baselineChunks = max(baselineChunks, out.count)
        buildDirMap()
        return true
    }

    public static func key(_ rel: String) -> String { trim(rel).precomposedStringWithCanonicalMapping }
    static func trim(_ rel: String) -> String {
        var r = Substring(rel)
        while r.hasPrefix("/") { r = r.dropFirst() }
        while r.hasSuffix("/") { r = r.dropLast() }
        return String(r)
    }
    static func depth(_ k: String) -> Int { k.isEmpty ? 0 : k.utf8.reduce(1) { $0 + ($1 == UInt8(ascii: "/") ? 1 : 0) } }
    static func parent(_ k: String) -> String {
        guard let slash = k.utf8.lastIndex(of: UInt8(ascii: "/")) else { return "" }
        return String(k[..<slash])
    }
    /// Strict ancestors, nearest first, ending with the root "".
    static func ancestors(of k: String) -> [String] {
        guard !k.isEmpty else { return [] }
        var out: [String] = []
        var cur = k
        while !cur.isEmpty { cur = parent(cur); out.append(cur) }
        return out
    }
}

/// Zero-String open-addressed folder table for `IndexUpdater`: each active folder is stored as
/// its `(ownerChunk, ownerIndex)` inside `chunks` plus the `entriesChunk` holding its direct
/// children. Root `""` is always id `0` (`ownerChunk = -1`).
private struct DirMap {
    private struct Record {
        /// -1 = root "", -2 = deleted tombstone, >= 0 = chunk index of this folder's own entry.
        var ownerChunk: Int32
        var ownerIndex: Int32
        /// Chunk holding this folder's direct entries (-1 = empty).
        var entriesChunk: Int32
    }

    private static let emptySlot: Int32 = -1
    private static let tombstoneSlot: Int32 = -2

    private var records: [Record] = []
    private var slots: [Int32] = []
    private var mask: Int = 0
    private(set) var count: Int = 0
    private var usedSlots: Int = 0 // active + tombstones

    init(capacity: Int = 16) {
        var size = 16
        while size < capacity * 2 { size <<= 1 }
        slots = [Int32](repeating: Self.emptySlot, count: size)
        mask = size - 1
        records.reserveCapacity(max(capacity, 1))
        // id 0 = root ""
        records.append(Record(ownerChunk: -1, ownerIndex: -1, entriesChunk: -1))
        let h = hash(UnsafeRawBufferPointer(start: nil, count: 0))
        slots[h & mask] = 0
        count = 1
        usedSlots = 1
    }

    var needsCompaction: Bool { records.count > 64 && (records.count - count) > records.count / 4 }

    @inline(__always)
    func entriesChunk(of id: Int32) -> Int32 { records[Int(id)].entriesChunk }

    @inline(__always)
    mutating func setEntriesChunk(_ id: Int32, _ ci: Int32) { records[Int(id)].entriesChunk = ci }

    @inline(__always)
    mutating func setOwner(_ id: Int32, chunk: Int32, index: Int32) {
        records[Int(id)].ownerChunk = chunk
        records[Int(id)].ownerIndex = index
    }

    @inline(__always)
    private func hash(_ key: UnsafeRawBufferPointer) -> Int {
        var h: UInt64 = 0xcbf29ce484222325
        for b in key { h = (h ^ UInt64(b)) &* 0x100000001b3 }
        return Int(truncatingIfNeeded: h ^ (h >> 29))
    }

    @inline(__always)
    private func matches(_ id: Int32, _ key: UnsafeRawBufferPointer, in chunks: [IndexChunk]) -> Bool {
        if id == 0 { return key.isEmpty }
        let r = records[Int(id)]
        let c = chunks[Int(r.ownerChunk)], i = Int(r.ownerIndex)
        let s = Int(c.starts[i]), e = Int(c.starts[i + 1])
        guard e - s == key.count else { return false }
        return key.isEmpty || c.bytes.withUnsafeBytes { memcmp($0.baseAddress! + s, key.baseAddress!, key.count) == 0 }
    }

    func find(string: String, in chunks: [IndexChunk]) -> Int32? {
        if string.isEmpty { return 0 }
        var copy = string
        return copy.withUTF8 { buf in
            find(bytes: UnsafeRawBufferPointer(buf), in: chunks)
        }
    }

    func find(bytes key: UnsafeRawBufferPointer, in chunks: [IndexChunk]) -> Int32? {
        if key.isEmpty { return 0 }
        var i = hash(key) & mask
        while true {
            let slot = slots[i]
            if slot == Self.emptySlot { return nil }
            if slot >= 0 && matches(slot, key, in: chunks) { return slot }
            i = (i + 1) & mask
        }
    }

    mutating func insert(ownerChunk: Int32, ownerIndex: Int32, entriesChunk: Int32, in chunks: [IndexChunk]) {
        if (usedSlots + 1) * 10 >= slots.count * 7 { rehash(in: chunks) }
        let c = chunks[Int(ownerChunk)], idx = Int(ownerIndex)
        let s = Int(c.starts[idx]), e = Int(c.starts[idx + 1])
        c.bytes.withUnsafeBytes { raw in
            let key = UnsafeRawBufferPointer(rebasing: raw[s..<e])
            var i = hash(key) & mask
            var firstTomb = -1
            while true {
                let slot = slots[i]
                if slot == Self.emptySlot {
                    let target = firstTomb >= 0 ? firstTomb : i
                    let id = Int32(records.count)
                    records.append(Record(ownerChunk: ownerChunk, ownerIndex: ownerIndex, entriesChunk: entriesChunk))
                    slots[target] = id
                    count += 1
                    if firstTomb < 0 { usedSlots += 1 }
                    return
                }
                if slot == Self.tombstoneSlot {
                    if firstTomb < 0 { firstTomb = i }
                } else if matches(slot, key, in: chunks) {
                    records[Int(slot)].ownerChunk = ownerChunk
                    records[Int(slot)].ownerIndex = ownerIndex
                    return
                }
                i = (i + 1) & mask
            }
        }
    }

    mutating func remove(id: Int32, in chunks: [IndexChunk]) {
        guard id > 0 else { return }
        let r = records[Int(id)]
        guard r.ownerChunk >= 0 else { return }
        let c = chunks[Int(r.ownerChunk)], idx = Int(r.ownerIndex)
        let s = Int(c.starts[idx]), e = Int(c.starts[idx + 1])
        c.bytes.withUnsafeBytes { raw in
            let key = UnsafeRawBufferPointer(rebasing: raw[s..<e])
            var i = hash(key) & mask
            while true {
                let slot = slots[i]
                if slot == Self.emptySlot { return }
                if slot == id {
                    slots[i] = Self.tombstoneSlot
                    records[Int(id)].ownerChunk = -2
                    records[Int(id)].entriesChunk = -1
                    count -= 1
                    return
                }
                i = (i + 1) & mask
            }
        }
    }

    func forEachActive(in chunks: [IndexChunk], _ body: (Int32, UnsafeRawBufferPointer, Int32) -> Void) {
        // Root "" (id 0)
        body(0, UnsafeRawBufferPointer(start: nil, count: 0), records[0].entriesChunk)
        for id in 1..<records.count {
            let r = records[id]
            guard r.ownerChunk >= 0 else { continue }
            let c = chunks[Int(r.ownerChunk)], idx = Int(r.ownerIndex)
            let s = Int(c.starts[idx]), e = Int(c.starts[idx + 1])
            c.bytes.withUnsafeBytes { raw in
                body(Int32(id), UnsafeRawBufferPointer(rebasing: raw[s..<e]), r.entriesChunk)
            }
        }
    }

    private mutating func rehash(in chunks: [IndexChunk]) {
        var newSize = 16
        while newSize < max(count * 2, 16) { newSize <<= 1 }
        var newSlots = [Int32](repeating: Self.emptySlot, count: newSize)
        let newMask = newSize - 1
        // Root ""
        newSlots[hash(UnsafeRawBufferPointer(start: nil, count: 0)) & newMask] = 0
        for id in 1..<records.count {
            let r = records[id]
            guard r.ownerChunk >= 0 else { continue }
            let c = chunks[Int(r.ownerChunk)], idx = Int(r.ownerIndex)
            let s = Int(c.starts[idx]), e = Int(c.starts[idx + 1])
            c.bytes.withUnsafeBytes { raw in
                let key = UnsafeRawBufferPointer(rebasing: raw[s..<e])
                var i = hash(key) & newMask
                while newSlots[i] != Self.emptySlot { i = (i + 1) & newMask }
                newSlots[i] = Int32(id)
            }
        }
        slots = newSlots
        mask = newMask
        usedSlots = count
    }
}

/// Order-independent fingerprint of a set of entries (path, size, mtime, flags): tells whether
/// re-reading a folder actually changed anything, without keeping the old entries around.
struct EntryHash: Equatable {
    private var sum: UInt64 = 0
    private var xor: UInt64 = 0
    private var count = 0

    mutating func add(_ c: IndexChunk, _ range: Range<Int>, mtime override: Int64? = nil) {
        for i in range {
            var h: UInt64 = 0xcbf29ce484222325
            let s = Int(c.starts[i]), e = Int(c.starts[i + 1])
            for j in s..<e { h = (h ^ UInt64(c.bytes[j])) &* 0x100000001b3 }
            for v in [UInt64(bitPattern: c.sizes[i]), UInt64(bitPattern: override ?? c.mtimes[i]), UInt64(c.flags[i].rawValue)] {
                h = (h ^ v) &* 0x100000001b3
                h ^= h >> 29
            }
            sum &+= h
            xor ^= h &* 0x9E3779B97F4A7C15
            count += 1
        }
    }
}
