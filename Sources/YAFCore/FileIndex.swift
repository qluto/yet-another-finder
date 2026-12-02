import Foundation
import Synchronization

/// Per-entry flag bits stored in an `IndexChunk`.
public struct EntryFlags: OptionSet, Sendable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }
    public static let directory = EntryFlags(rawValue: 1 << 0)
    public static let hidden = EntryFlags(rawValue: 1 << 1)
    public static let dataless = EntryFlags(rawValue: 1 << 2)
    public static let package = EntryFlags(rawValue: 1 << 3)
    public static let symlink = EntryFlags(rawValue: 1 << 4)
}

/// Immutable block of up to a few thousand entries. Paths are stored as NFC UTF-8
/// relative to the index root in one contiguous buffer, so matching never allocates.
public final class IndexChunk: Sendable {
    public let bytes: [UInt8]
    /// Same as `bytes` with ASCII folded to lower case (for smart-case matching).
    public let lower: [UInt8]
    /// `starts[i]..<starts[i+1]` is entry i's path.
    public let starts: [UInt32]
    /// Offset of the basename inside the entry's path.
    public let baseOffsets: [UInt16]
    public let sizes: [Int64]
    public let mtimes: [Int64]
    public let flags: [EntryFlags]

    public var count: Int { sizes.count }

    init(bytes: [UInt8], lower: [UInt8], starts: [UInt32], baseOffsets: [UInt16],
         sizes: [Int64], mtimes: [Int64], flags: [EntryFlags]) {
        self.bytes = bytes; self.lower = lower; self.starts = starts; self.baseOffsets = baseOffsets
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
    var lower: [UInt8] = []
    var starts: [UInt32] = [0]
    var baseOffsets: [UInt16] = []
    var sizes: [Int64] = []
    var mtimes: [Int64] = []
    var flags: [EntryFlags] = []

    init() { reserve() }

    private mutating func reserve() {
        bytes.reserveCapacity(Self.capacity * 64)
        lower.reserveCapacity(Self.capacity * 64)
        starts.reserveCapacity(Self.capacity + 1)
        sizes.reserveCapacity(Self.capacity)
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
        let end = bytes.count
        // ASCII-only lowercase fold; multi-byte sequences are copied unchanged.
        for i in lower.count..<end {
            let b = bytes[i]
            lower.append((b >= 65 && b <= 90) ? b | 0x20 : b)
        }
        starts.append(UInt32(end))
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
        lower.append(contentsOf: c.lower[s..<e])
        starts.append(UInt32(bytes.count))
        baseOffsets.append(c.baseOffsets[i])
        sizes.append(c.sizes[i])
        mtimes.append(mtime)
        flags.append(c.flags[i])
    }

    static let emptyChunk = IndexChunk(bytes: [], lower: [], starts: [0], baseOffsets: [], sizes: [], mtimes: [], flags: [])

    mutating func take() -> IndexChunk? {
        guard count > 0 else { return nil }
        let c = IndexChunk(bytes: bytes, lower: lower, starts: starts, baseOffsets: baseOffsets,
                           sizes: sizes, mtimes: mtimes, flags: flags)
        self = ChunkBuilder()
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
