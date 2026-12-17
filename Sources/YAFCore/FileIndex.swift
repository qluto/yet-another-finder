import Foundation
import Synchronization

/// Per-entry flag bits stored in an `IndexChunk`.
public struct EntryFlags: OptionSet, Sendable, BitwiseCopyable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }
    public static let directory = EntryFlags(rawValue: 1 << 0)
    public static let hidden = EntryFlags(rawValue: 1 << 1)
    public static let dataless = EntryFlags(rawValue: 1 << 2)
    public static let package = EntryFlags(rawValue: 1 << 3)
    public static let symlink = EntryFlags(rawValue: 1 << 4)
}

/// Read-only array of plain values that lives either in memory of its own or inside a
/// memory-mapped index file (`IndexStore`); `owner` keeps that memory alive. Mapped pages are
/// clean: they do not count toward the app's memory footprint, and the system can drop them
/// under pressure and read them back from the file.
public struct Column<T: BitwiseCopyable>: RandomAccessCollection, @unchecked Sendable {
    let base: UnsafeBufferPointer<T>
    private let owner: AnyObject?

    init(base: UnsafeBufferPointer<T>, owner: AnyObject) {
        self.base = base; self.owner = owner
    }

    /// A copy of `values` in an allocation of exactly their size.
    init(_ values: [T]) {
        let p = UnsafeMutableBufferPointer<T>.allocate(capacity: values.count)
        _ = p.initialize(fromContentsOf: values)
        base = UnsafeBufferPointer(p)
        owner = Allocation(p)
    }

    public var startIndex: Int { 0 }
    public var endIndex: Int { base.count }
    @inline(__always) public subscript(i: Int) -> T { base[i] }

    public func withUnsafeBufferPointer<R>(_ body: (UnsafeBufferPointer<T>) throws -> R) rethrows -> R { try body(base) }
    public func withUnsafeBytes<R>(_ body: (UnsafeRawBufferPointer) throws -> R) rethrows -> R { try body(UnsafeRawBufferPointer(base)) }

    private final class Allocation {
        let p: UnsafeMutableBufferPointer<T>
        init(_ p: UnsafeMutableBufferPointer<T>) { self.p = p }
        deinit { p.deallocate() }
    }
}

/// One region holding all of a chunk's columns. Big ones are mapped from the system directly,
/// so freeing a chunk gives its pages back at once (freed malloc memory of this size stays in
/// the process, still counted in its footprint).
final class ChunkMemory: @unchecked Sendable {
    let base: UnsafeMutableRawPointer
    private let size: Int
    private let mapped: Bool
    static let mapThreshold = 64 << 10

    init(size: Int) {
        self.size = max(size, 8)
        if self.size >= Self.mapThreshold,
           let p = mmap(nil, self.size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0), p != MAP_FAILED {
            base = p; mapped = true
        } else {
            base = UnsafeMutableRawPointer.allocate(byteCount: self.size, alignment: 8); mapped = false
        }
    }

    deinit { if mapped { munmap(base, size) } else { base.deallocate() } }

    /// Copies `values` to `offset` (aligned for `T`) and returns them as a column.
    func column<T: BitwiseCopyable>(_ values: [T], at offset: Int) -> Column<T> {
        let p = (base + offset).bindMemory(to: T.self, capacity: values.count)
        values.withUnsafeBufferPointer { src in if let s = src.baseAddress { p.initialize(from: s, count: values.count) } }
        return Column(base: UnsafeBufferPointer(start: p, count: values.count), owner: self)
    }

    /// Copies `src` to `offset` (aligned for `T`) and returns it as a column.
    func column<T: BitwiseCopyable>(from src: UnsafeBufferPointer<T>, at offset: Int) -> Column<T> {
        let p = (base + offset).bindMemory(to: T.self, capacity: src.count)
        if let s = src.baseAddress, src.count > 0 { p.initialize(from: s, count: src.count) }
        return Column(base: UnsafeBufferPointer(start: p, count: src.count), owner: self)
    }

    /// Zero-initialized mutable slice at `offset` (already zeroed by the kernel when `mapped`).
    func zeroed<T: BitwiseCopyable>(_ type: T.Type, count: Int, at offset: Int) -> UnsafeMutableBufferPointer<T> {
        let raw = base + offset
        if !mapped && count > 0 { memset(raw, 0, count * MemoryLayout<T>.stride) }
        let p = raw.bindMemory(to: T.self, capacity: count)
        return UnsafeMutableBufferPointer(start: p, count: count)
    }

    /// Wraps a slice already initialized inside `self` as a read-only `Column<T>`.
    func view<T: BitwiseCopyable>(_ buf: UnsafeMutableBufferPointer<T>) -> Column<T> {
        Column(base: UnsafeBufferPointer(buf), owner: self)
    }
}

extension Column: Equatable where T: Equatable {
    public static func == (a: Column, b: Column) -> Bool { a.elementsEqual(b) }
}

/// Immutable block of up to a few thousand entries. Paths are stored as NFC UTF-8
/// relative to the index root in one contiguous buffer, so matching never allocates.
/// There is no lower-cased copy: a case-insensitive search folds ASCII as it reads
/// (`FuzzyMatcher`), which halves what the paths cost in memory.
public final class IndexChunk: Sendable {
    public let bytes: Column<UInt8>
    /// `starts[i]..<starts[i+1]` is entry i's path.
    public let starts: Column<UInt32>
    /// Offset of the basename inside the entry's path.
    public let baseOffsets: Column<UInt16>
    public let sizes: Column<Int64>
    public let mtimes: Column<Int64>
    public let flags: Column<EntryFlags>

    public var count: Int { sizes.count }

    init(bytes: Column<UInt8>, starts: Column<UInt32>, baseOffsets: Column<UInt16>,
         sizes: Column<Int64>, mtimes: Column<Int64>, flags: Column<EntryFlags>) {
        self.bytes = bytes; self.starts = starts; self.baseOffsets = baseOffsets
        self.sizes = sizes; self.mtimes = mtimes; self.flags = flags
    }

    public func path(_ i: Int) -> String {
        let s = Int(starts[i]), e = Int(starts[i + 1])
        return bytes.withUnsafeBufferPointer { String(decoding: $0[s..<e], as: UTF8.self) }
    }

    public func pathLength(_ i: Int) -> Int { Int(starts[i + 1] - starts[i]) }
}

struct ChunkBuilder {
    static let capacity = 4096
    var bytes: [UInt8] = []
    var starts: [UInt32] = [0]
    var baseOffsets: [UInt16] = []
    var sizes: [Int64] = []
    var mtimes: [Int64] = []
    var flags: [EntryFlags] = []

    init(reserveFull: Bool = true) {
        if reserveFull { reserve() }
    }

    init(byteCapacity: Int, entryCapacity: Int) {
        bytes.reserveCapacity(byteCapacity)
        starts.reserveCapacity(entryCapacity + 1)
        baseOffsets.reserveCapacity(entryCapacity)
        sizes.reserveCapacity(entryCapacity)
        mtimes.reserveCapacity(entryCapacity)
        flags.reserveCapacity(entryCapacity)
    }

    private mutating func reserve() {
        bytes.reserveCapacity(Self.capacity * 128)
        starts.reserveCapacity(Self.capacity + 1)
        baseOffsets.reserveCapacity(Self.capacity)
        sizes.reserveCapacity(Self.capacity)
        mtimes.reserveCapacity(Self.capacity)
        flags.reserveCapacity(Self.capacity)
    }

    var count: Int { sizes.count }

    mutating func append(dirPrefix: [UInt8], name: UnsafeRawBufferPointer, size: Int64, mtime: Int64, flags f: EntryFlags) {
        if !dirPrefix.isEmpty {
            bytes.append(contentsOf: dirPrefix)
            bytes.append(UInt8(ascii: "/"))
        }
        let base = Int(starts[starts.count - 1])
        let baseOffset = bytes.count - base
        appendNormalized(name)
        starts.append(UInt32(bytes.count))
        baseOffsets.append(UInt16(clamping: baseOffset))
        sizes.append(size)
        mtimes.append(mtime)
        flags.append(f)
    }

    /// APFS preserves whatever normalization the creator used (often NFD from
    /// older apps); IME input is NFC. Store NFC so "が" matches either form.
    private mutating func appendNormalized(_ name: UnsafeRawBufferPointer) {
        if name.contains(where: { $0 >= 0x80 }) {
            let s = String(decoding: name, as: UTF8.self).precomposedStringWithCanonicalMapping
            bytes.append(contentsOf: s.utf8)
        } else {
            bytes.append(contentsOf: name)
        }
    }

    /// Copies entry `i` of an existing chunk (already NFC), optionally with a new mtime.
    mutating func appendCopy(_ c: IndexChunk, _ i: Int, mtime: Int64) {
        let s = Int(c.starts[i]), e = Int(c.starts[i + 1])
        bytes.append(contentsOf: c.bytes[s..<e])
        starts.append(UInt32(bytes.count))
        baseOffsets.append(c.baseOffsets[i])
        sizes.append(c.sizes[i])
        mtimes.append(mtime)
        flags.append(c.flags[i])
    }

    static let emptyChunk = IndexChunk(bytes: Column([]), starts: Column([0]), baseOffsets: Column([]),
                                       sizes: Column([]), mtimes: Column([]), flags: Column([]))

    /// The entries so far as a chunk: copied into one region of exactly their size, laid out like
    /// a chunk in a saved file (the builder's arrays grow by doubling; handing those over kept
    /// ~50% unused capacity alive). The builder keeps its buffers for the next chunk.
    mutating func take() -> IndexChunk? {
        guard count > 0 else { return nil }
        func pad(_ n: Int) -> Int { (n + 7) & ~7 }
        let n = count
        let oStarts = pad(bytes.count), oBase = pad(oStarts + (n + 1) * 4), oSizes = pad(oBase + n * 2)
        let oMtimes = oSizes + n * 8, oFlags = oMtimes + n * 8
        let mem = ChunkMemory(size: oFlags + n)
        let c = IndexChunk(bytes: mem.column(bytes, at: 0), starts: mem.column(starts, at: oStarts),
                           baseOffsets: mem.column(baseOffsets, at: oBase), sizes: mem.column(sizes, at: oSizes),
                           mtimes: mem.column(mtimes, at: oMtimes), flags: mem.column(flags, at: oFlags))
        bytes.removeAll(keepingCapacity: true)
        starts.removeAll(keepingCapacity: true); starts.append(0)
        baseOffsets.removeAll(keepingCapacity: true)
        sizes.removeAll(keepingCapacity: true)
        mtimes.removeAll(keepingCapacity: true)
        flags.removeAll(keepingCapacity: true)
        return c
    }
}

/// Growing, thread-safe collection of chunks for one root directory.
public final class FileIndex: Sendable {
    private static let nextID = Atomic(0)
    public let root: String
    /// Unique per index (unlike ObjectIdentifier, never reused after deallocation).
    public let id: Int
    private struct State {
        /// Changes whenever existing entries change (not when the walk appends): positions
        /// from an older generation must not be reused.
        var generation: Int
        var chunks: [IndexChunk] = []
        var entryCount = 0
        var complete = false
        var elapsed: Double = 0
    }
    private let state: Mutex<State>

    public init(root: String) {
        self.root = root
        let id = Self.nextID.add(1, ordering: .relaxed).newValue
        self.id = id
        state = Mutex(State(generation: id))
    }

    public func append(_ chunk: IndexChunk) {
        state.withLock {
            $0.chunks.append(chunk)
            $0.entryCount += chunk.count
        }
    }

    /// Swaps in updated chunks (incremental update of a complete index) under a new generation.
    func replace(chunks: [IndexChunk]) {
        let gen = Self.nextID.add(1, ordering: .relaxed).newValue
        let n = chunks.reduce(0) { $0 + $1.count }
        state.withLock { $0.chunks = chunks; $0.entryCount = n; $0.generation = gen }
    }

    /// Puts `mapped` (the same entries, as just saved and mapped back from disk) in place of the
    /// chunks in memory, keeping the generation: positions stay valid. Returns which chunk
    /// replaced which, or nil (nothing changed) when the shapes differ.
    func swapStorage(_ mapped: [IndexChunk]) -> [ObjectIdentifier: IndexChunk]? {
        state.withLock { st -> [ObjectIdentifier: IndexChunk]? in
            guard st.complete, st.chunks.count == mapped.count,
                  zip(st.chunks, mapped).allSatisfy({ $0.count == $1.count && $0.bytes.count == $1.bytes.count }) else { return nil }
            var map: [ObjectIdentifier: IndexChunk] = [:]
            for (old, new) in zip(st.chunks, mapped) { map[ObjectIdentifier(old)] = new }
            st.chunks = mapped
            return map
        }
    }

    /// Fills an empty index from saved chunks in one step and completes it ("a walk that took
    /// `elapsed`"): readers see either nothing or all of it.
    func adopt(chunks: [IndexChunk], elapsed: Double) {
        let n = chunks.reduce(0) { $0 + $1.count }
        state.withLock { $0.chunks = chunks; $0.entryCount = n; $0.complete = true; $0.elapsed = elapsed }
    }

    func markComplete(elapsed: Double) {
        state.withLock { $0.complete = true; $0.elapsed = elapsed }
    }

    public struct Snapshot: Sendable {
        /// Identity of the index *generation* this came from; chunk positions are only comparable
        /// within one generation (an incremental update starts a new one).
        public let indexID: Int
        public let chunks: [IndexChunk]
        public let entryCount: Int
        public let complete: Bool
        public let elapsed: Double
    }

    public func snapshot() -> Snapshot {
        return state.withLock { Snapshot(indexID: $0.generation, chunks: $0.chunks, entryCount: $0.entryCount, complete: $0.complete, elapsed: $0.elapsed) }
    }
}
