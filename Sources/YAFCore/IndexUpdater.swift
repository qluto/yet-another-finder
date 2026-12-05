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
    /// entries, or -1 when it has none.
    private var dirChunk: [String: Int] = [:]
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
        dirChunk[""] = -1
        for ci in chunks.indices { register(ci) }
    }

    var folderCount: Int { dirChunk.count }
    var chunkCount: Int { chunks.count }

    /// Whether events for this folder matter (it is indexed and walked into).
    public func isIndexedFolder(_ relPath: String) -> Bool {
        dirChunk[Self.key(relPath)] != nil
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
            guard dirChunk[k] != nil else { continue }
            wanted[k] = (wanted[k]?.raw ?? raw, (wanted[k]?.recursive ?? false) || c.recursive)
        }
        let ordered = wanted.keys.sorted { Self.depth($0) < Self.depth($1) || (Self.depth($0) == Self.depth($1) && $0 < $1) }

        var exactParents: Set<String> = []          // folders whose direct entries are replaced
        var contentRoots: Set<String> = []          // folders whose whole subtree is dropped
        var goneRoots: Set<String> = []             // …and which themselves stop being folders
        var emptyNow: [String] = []                 // relisted, no entries
        var mtimePatches: [String: Int64] = [:]     // folder → its new mtime (entry in its parent)
        var walkRoots: [WalkItem] = []
        var builder = ChunkBuilder()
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
        var affected = Set(exactParents.compactMap { dirChunk[$0] }.filter { $0 >= 0 })
        if !contentRoots.isEmpty {
            // Few roots (the usual case): byte-prefix checks, no allocation per folder.
            let roots = Array(contentRoots)
            func owner(_ key: String) -> String? {
                if roots.count <= 16 {
                    return roots.first { r in r.isEmpty || key == r || (key.hasPrefix(r) && key.utf8.count > r.utf8.count
                        && key.utf8[key.utf8.index(key.utf8.startIndex, offsetBy: r.utf8.count)] == UInt8(ascii: "/")) }
                }
                return ([key] + Self.ancestors(of: key)).first(where: contentRoots.contains)
            }
            // Removed after the loop: removing while iterating would copy the whole map.
            var forget: [String] = []
            for (key, ci) in dirChunk {
                guard let root = owner(key) else { continue }
                removeParents.insert(key)
                if ci >= 0 { affected.insert(ci) }
                if key != root || goneRoots.contains(key) { forget.append(key) }
            }
            for key in forget { dirChunk[key] = nil }
        }
        // Parents of patched folders: their chunk is rewritten to carry the new mtime.
        let patchParents = Set(mtimePatches.keys.map(Self.parent))
        for p in patchParents { if let ci = dirChunk[p], ci >= 0 { affected.insert(ci) } }

        // Walk new folders (in parallel) while nothing else runs.
        let walked = Mutex<[IndexChunk]>([])
        if !walkRoots.isEmpty {
            _ = ParallelWalker.walk(walkRoots, rules: rules, lister: lister, cancel: CancelToken()) { c in
                walked.withLock { $0.append(c) }
            }
        }
        result.walked = walkRoots.count

        for ci in affected.sorted() {
            chunks[ci] = rebuild(chunks[ci], dropping: removeParents, patches: mtimePatches,
                                 patchParents: patchParents, removed: &removedHash, added: &addedHash)
        }
        for k in emptyNow { dirChunk[k] = -1 }
        let fresh = listedChunks + walked.withLock { $0 }
        for c in fresh {
            chunks.append(c)
            register(chunks.count - 1)
            addedHash.add(c, 0..<c.count)
        }
        // A patched mtime counts as a change too (it only differs when the folder changed).
        result.changed = removedHash != addedHash || !walkRoots.isEmpty
        compactIfNeeded()
        if result.changed { index.replace(chunks: chunks) }
        result.seconds = Date().timeIntervalSince(t0)
        return result
    }

    // MARK: Helpers

    /// Copy of `chunk` without entries whose parent is in `drop`; patched folder mtimes applied.
    private func rebuild(_ chunk: IndexChunk, dropping drop: Set<String>, patches: [String: Int64],
                         patchParents: Set<String>, removed: inout EntryHash, added: inout EntryHash) -> IndexChunk {
        var b = ChunkBuilder()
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
        guard let ci = dirChunk[k], ci >= 0 else { return [:] }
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

    /// Records which folder's entries chunk `ci` holds, and the walkable folders it lists.
    private func register(_ ci: Int) {
        let c = chunks[ci]
        var lastParent: [UInt8]? = nil
        c.bytes.withUnsafeBufferPointer { bytes in
            for i in 0..<c.count {
                let s = Int(c.starts[i]), e = Int(c.starts[i + 1]), b = Int(c.baseOffsets[i])
                let p = bytes[s..<(b > 0 ? s + b - 1 : s)]
                if lastParent.map({ !$0.elementsEqual(p) }) ?? true {
                    lastParent = Array(p)
                    dirChunk[String(decoding: p, as: UTF8.self)] = ci
                }
                if rules.descends(name: bytes[(s + b)..<e], flags: c.flags[i]) {
                    let path = String(decoding: bytes[s..<e], as: UTF8.self)
                    if dirChunk[path] == nil { dirChunk[path] = -1 }
                }
            }
        }
    }

    private func parentBytes(_ c: IndexChunk, _ i: Int) -> ArraySlice<UInt8> {
        let s = Int(c.starts[i]), b = Int(c.baseOffsets[i])
        return c.bytes[s..<(b > 0 ? s + b - 1 : s)]
    }

    /// Updates leave holes and small chunks behind; merge small ones (whole chunks, so each
    /// folder stays contiguous) once there are many.
    private func compactIfNeeded() {
        let small = chunks.indices.filter { chunks[$0].count < ChunkBuilder.capacity / 2 }
        guard small.count > 64 || chunks.count > baselineChunks * 2 + 64 else { return }
        let smallSet = Set(small)
        var out: [IndexChunk] = []
        var map = [Int](repeating: -1, count: chunks.count)
        var b = ChunkBuilder()
        var pending: [Int] = []
        func flush() {
            guard let c = b.take() else { pending.removeAll(); return }
            out.append(c)
            for o in pending { map[o] = out.count - 1 }
            pending.removeAll()
        }
        for (ci, c) in chunks.enumerated() {
            if smallSet.contains(ci) {
                if c.count == 0 { continue }
                for i in 0..<c.count { b.appendCopy(c, i, mtime: c.mtimes[i]) }
                pending.append(ci)
                if b.count >= ChunkBuilder.capacity { flush() }
            } else {
                out.append(c)
                map[ci] = out.count - 1
            }
        }
        flush()
        for (k, ci) in dirChunk where ci >= 0 { dirChunk[k] = map[ci] }
        chunks = out
        baselineChunks = max(baselineChunks, out.count)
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
