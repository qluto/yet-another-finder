import CoreServices
import Darwin
import Foundation

/// Saves complete indexes to disk and loads them back, so a folder tree is walked once, not on
/// every launch.
///
/// A saved index goes stale the moment anything changes, so each file records the FSEvents id
/// it is current as of (`lastEventId`) and the volume's FSEvents UUID. After loading, a stream
/// started at that id replays everything that changed since (`FSEventWatcher(sinceWhen:)`) and
/// `IndexUpdater` patches it in. If the volume's event history was reset (different UUID), the
/// file is useless and is discarded.
///
/// File layout (host byte order): magic, UInt32 header length, JSON header, then per chunk
/// `UInt32 count, UInt32 byteCount, bytes, starts[count+1], baseOffsets[count], sizes[count],
/// mtimes[count], flags[count]`. The lower-cased copy of `bytes` is rebuilt on load.
public struct IndexStore: Sendable {
    public struct Header: Codable, Sendable, Equatable {
        public var root: String
        /// `WalkOptions.key` the index was walked with.
        public var optionsKey: String
        public var entryCount: Int
        public var chunkCount: Int
        public var volumeUUID: String
        /// Every change up to this FSEvents id is in the saved chunks.
        public var lastEventId: UInt64
        /// Informational only: device numbers are not stable across restarts.
        public var device: Int32
        public var savedAt: Double
    }

    public let directory: URL
    /// Smaller indexes are not saved: walking them again is as fast as loading.
    public let minEntries: Int

    static let magic = Array("YAFIDX01".utf8)
    static let fileExtension = "yafidx"
    static let maxHeaderBytes = 1 << 20

    public init(directory: URL, minEntries: Int = 20_000) {
        self.directory = directory
        self.minEntries = minEntries
    }

    /// `~/Library/Caches/dev.qluto.yaf/index/v1`
    public static var appDefault: IndexStore {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return IndexStore(directory: caches.appendingPathComponent("dev.qluto.yaf/index/v1", isDirectory: true))
    }

    // MARK: Volume identity

    /// The FSEvents UUID of the volume holding `path`; nil when nothing may be saved or loaded
    /// for it: the path is gone, the volume keeps no event history, or it is a removable /
    /// external volume. Event ids are counted per Mac, so a drive that was changed on another
    /// machine could not be brought up to date from a saved id; such volumes are always walked.
    public static func volumeUUID(of path: String) -> (uuid: String, device: Int32)? {
        var st = stat()
        guard stat(path, &st) == 0, let uuid = FSEventsCopyUUIDForDevice(st.st_dev),
              let text = CFUUIDCreateString(nil, uuid) else { return nil }
        let v = try? URL(fileURLWithPath: path).resourceValues(forKeys: [.volumeIsInternalKey, .volumeIsRemovableKey, .volumeIsEjectableKey])
        guard v?.volumeIsInternal == true, v?.volumeIsRemovable != true, v?.volumeIsEjectable != true else { return nil }
        return (text as String, st.st_dev)
    }

    // MARK: Save

    public func fileURL(root: String, optionsKey: String) -> URL {
        var h: UInt64 = 0xcbf29ce484222325
        for b in (root + "\u{0}" + optionsKey).utf8 { h = (h ^ UInt64(b)) &* 0x100000001b3 }
        return directory.appendingPathComponent(String(h, radix: 16) + "." + Self.fileExtension)
    }

    /// Writes the snapshot (temp file, then an atomic rename). Returns false when nothing was
    /// written: incomplete or too small an index, a volume without event history, or an I/O error.
    @discardableResult
    public func save(_ snap: FileIndex.Snapshot, root: String, options: WalkOptions, lastEventId: UInt64) -> Bool {
        guard snap.complete, snap.entryCount >= minEntries, let volume = Self.volumeUUID(of: root) else { return false }
        let header = Header(root: root, optionsKey: options.key, entryCount: snap.entryCount, chunkCount: snap.chunks.count,
                            volumeUUID: volume.uuid, lastEventId: lastEventId, device: volume.device,
                            savedAt: Date().timeIntervalSince1970)
        guard let json = try? JSONEncoder().encode(header), json.count <= Self.maxHeaderBytes else { return false }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let final = fileURL(root: root, optionsKey: options.key)
        let temp = directory.appendingPathComponent("." + final.lastPathComponent + ".tmp-" + String(UInt32.random(in: 0...UInt32.max), radix: 36))
        let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return false }
        var ok = true
        func put(_ p: UnsafeRawBufferPointer) {
            var done = 0
            while ok && done < p.count {
                let n = write(fd, p.baseAddress! + done, p.count - done)
                if n > 0 { done += n } else if errno != EINTR { ok = false }
            }
        }
        func put32(_ v: Int) { withUnsafeBytes(of: UInt32(v)) { put($0) } }
        Self.magic.withUnsafeBytes { put($0) }
        put32(json.count)
        json.withUnsafeBytes { put($0) }
        for c in snap.chunks where ok {
            put32(c.count)
            put32(c.bytes.count)
            c.bytes.withUnsafeBytes { put($0) }
            c.starts.withUnsafeBytes { put($0) }
            c.baseOffsets.withUnsafeBytes { put($0) }
            c.sizes.withUnsafeBytes { put($0) }
            c.mtimes.withUnsafeBytes { put($0) }
            c.flags.withUnsafeBytes { put($0) }
        }
        close(fd)
        if ok { ok = rename(temp.path, final.path) == 0 }
        if !ok { unlink(temp.path) }
        return ok
    }

    // MARK: Load

    /// The saved chunks for exactly this root and these options, or nil (the caller walks).
    /// A file that is damaged, was written with other options, or belongs to an event history
    /// that no longer exists is deleted.
    public func load(root: String, options: WalkOptions) -> (chunks: [IndexChunk], header: Header)? {
        let url = fileURL(root: root, optionsKey: options.key)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        // Root gone (unmounted volume?): not usable now, but not the file's fault.
        guard let volume = Self.volumeUUID(of: root) else { return nil }
        guard let data = try? Data(contentsOf: url, options: .alwaysMapped),
              let (header, body) = Self.parseHeader(data),
              header.root == root, header.optionsKey == options.key, header.volumeUUID == volume.uuid,
              let chunks = Self.parseChunks(data, from: body, header: header) else {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        return (chunks, header)
    }

    /// Fills the (empty) `index` from its saved file, as if a very fast walk had just finished.
    /// Returns nil, leaving the index untouched, when there is nothing usable to load.
    public func restore(into index: FileIndex, options: WalkOptions) -> Header? {
        let t0 = Date()
        guard let (chunks, header) = load(root: index.root, options: options) else { return nil }
        index.adopt(chunks: chunks, elapsed: Date().timeIntervalSince(t0))
        return header
    }

    public func remove(root: String, options: WalkOptions) {
        try? FileManager.default.removeItem(at: fileURL(root: root, optionsKey: options.key))
    }

    static func parseHeader(_ data: Data) -> (Header, bodyStart: Int)? {
        let m = magic.count
        guard data.count >= m + 4, data.prefix(m).elementsEqual(magic) else { return nil }
        let len = Int(data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: m, as: UInt32.self) })
        guard len > 0, len <= maxHeaderBytes, data.count >= m + 4 + len,
              let header = try? JSONDecoder().decode(Header.self, from: data.subdata(in: (m + 4)..<(m + 4 + len))),
              header.entryCount >= 0, header.chunkCount >= 0 else { return nil }
        return (header, m + 4 + len)
    }

    private struct Spec { let offset: Int, count: Int, byteCount: Int }
    private struct SendablePointer<T>: @unchecked Sendable { let p: T }

    /// Every length is checked against the file before anything is read, and each chunk's
    /// offsets are checked for consistency, so a truncated or corrupt file yields nil.
    static func parseChunks(_ data: Data, from bodyStart: Int, header: Header) -> [IndexChunk]? {
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> [IndexChunk]? in
            guard let base = raw.baseAddress else { return nil }
            var specs: [Spec] = []
            var off = bodyStart, entries = 0
            for _ in 0..<header.chunkCount {
                guard off + 8 <= raw.count else { return nil }
                let count = Int(raw.loadUnaligned(fromByteOffset: off, as: UInt32.self))
                let byteCount = Int(raw.loadUnaligned(fromByteOffset: off + 4, as: UInt32.self))
                guard count <= 1 << 24 else { return nil }
                let need = byteCount + (count + 1) * 4 + count * (2 + 8 + 8 + 1)
                guard need <= raw.count - off - 8 else { return nil }
                specs.append(Spec(offset: off + 8, count: count, byteCount: byteCount))
                off += 8 + need
                entries += count
            }
            guard off == raw.count, entries == header.entryCount else { return nil }

            var out = [IndexChunk?](repeating: nil, count: specs.count)
            let src = SendablePointer(p: base)
            let allSpecs = specs
            out.withUnsafeMutableBufferPointer { buffer in
                let dst = SendablePointer(p: buffer.baseAddress)
                DispatchQueue.concurrentPerform(iterations: allSpecs.count) { i in
                    dst.p![i] = chunk(src.p, allSpecs[i])
                }
            }
            let chunks = out.compactMap { $0 }
            return chunks.count == specs.count ? chunks : nil
        }
    }

    private static func chunk(_ base: UnsafeRawPointer, _ s: Spec) -> IndexChunk? {
        func array<T>(_ type: T.Type, at offset: Int, count: Int) -> [T] {
            [T](unsafeUninitializedCapacity: count) { buf, n in
                if count > 0 { memcpy(buf.baseAddress!, base + offset, count * MemoryLayout<T>.stride) }
                n = count
            }
        }
        var off = s.offset
        let bytes = array(UInt8.self, at: off, count: s.byteCount); off += s.byteCount
        let starts = array(UInt32.self, at: off, count: s.count + 1); off += (s.count + 1) * 4
        let baseOffsets = array(UInt16.self, at: off, count: s.count); off += s.count * 2
        let sizes = array(Int64.self, at: off, count: s.count); off += s.count * 8
        let mtimes = array(Int64.self, at: off, count: s.count); off += s.count * 8
        let flags = array(EntryFlags.self, at: off, count: s.count)
        guard starts[0] == 0, Int(starts[s.count]) == s.byteCount else { return nil }
        for i in 0..<s.count {
            guard starts[i] <= starts[i + 1], UInt32(baseOffsets[i]) <= starts[i + 1] - starts[i] else { return nil }
        }
        let lower = [UInt8](unsafeUninitializedCapacity: s.byteCount) { buf, n in
            for i in 0..<s.byteCount {
                let b = bytes[i]
                buf[i] = (b >= 65 && b <= 90) ? b | 0x20 : b
            }
            n = s.byteCount
        }
        return IndexChunk(bytes: bytes, lower: lower, starts: starts, baseOffsets: baseOffsets,
                          sizes: sizes, mtimes: mtimes, flags: flags)
    }

    // MARK: Catalog

    /// Headers of every saved index (reads only the first bytes of each file).
    public func catalog() -> [Header] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == Self.fileExtension }.compactMap { url in
            guard let fh = try? FileHandle(forReadingFrom: url) else { return nil }
            defer { try? fh.close() }
            guard let head = try? fh.read(upToCount: Self.magic.count + 4), head.count == Self.magic.count + 4 else { return nil }
            let len = Int(head.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: Self.magic.count, as: UInt32.self) })
            guard len > 0, len <= Self.maxHeaderBytes, let rest = try? fh.read(upToCount: len) else { return nil }
            return Self.parseHeader(head + rest)?.0
        }
    }

    /// Saved indexes whose root is `path` or one of its ancestors, nearest root first. Whether
    /// the walk from that root actually reaches `path` is for `IndexCoverage` to say.
    public static func candidates(in catalog: [Header], covering path: String, optionsKey: String) -> [Header] {
        catalog.filter { h in
            guard h.optionsKey == optionsKey else { return false }
            return h.root == path || path.hasPrefix(h.root == "/" ? "/" : h.root + "/")
        }.sorted { $0.root.utf8.count > $1.root.utf8.count }
    }

    // MARK: Housekeeping

    /// Keeps the newest files within both limits and deletes the rest (and stray temp files).
    public func prune(maxFiles: Int = 8, maxBytes: Int64 = 512 << 20) {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey]
        let all = (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys, options: [])) ?? []
        var saved: [(url: URL, date: Date, size: Int64)] = []
        for url in all {
            let v = try? url.resourceValues(forKeys: Set(keys))
            let date = v?.contentModificationDate ?? .distantPast
            if url.pathExtension == Self.fileExtension {
                saved.append((url, date, Int64(v?.fileSize ?? 0)))
            } else if url.lastPathComponent.contains(".tmp-"), Date().timeIntervalSince(date) > 3600 {
                try? fm.removeItem(at: url) // left behind by a crash mid-save
            }
        }
        saved.sort { $0.date > $1.date }
        var bytes: Int64 = 0
        for (i, f) in saved.enumerated() {
            bytes += f.size
            if i >= maxFiles || bytes > maxBytes { try? fm.removeItem(at: f.url) }
        }
    }
}
