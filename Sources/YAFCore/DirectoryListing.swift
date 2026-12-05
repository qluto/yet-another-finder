import Foundation

public struct FileItem: Sendable, Hashable {
    public let name: String
    public let path: String
    public let isDirectory: Bool
    public let isPackage: Bool
    public let isSymlink: Bool
    public let isHidden: Bool
    public let isDataless: Bool
    public let size: Int64
    public let mtime: Int64

    public init(name: String, path: String, isDirectory: Bool, isPackage: Bool, isSymlink: Bool,
                isHidden: Bool, isDataless: Bool, size: Int64, mtime: Int64) {
        self.name = name; self.path = path; self.isDirectory = isDirectory; self.isPackage = isPackage
        self.isSymlink = isSymlink; self.isHidden = isHidden; self.isDataless = isDataless
        self.size = size; self.mtime = mtime
    }

    public var url: URL { URL(fileURLWithPath: path, isDirectory: isDirectory) }
    public var ext: String { (name as NSString).pathExtension.lowercased() }
}

public enum DirectoryListing {
    /// Lists one directory, folders first, Finder-style natural ordering.
    /// - Parameter sorted: false leaves the entries in directory order, for a caller that orders
    ///   them by something else anyway (comparing names is the expensive part of a big listing).
    public static func list(_ path: String, includeHidden: Bool,
                            packageExtensions: Set<String> = WalkOptions().packageExtensions,
                            lister: some DirectoryLister = BulkLister(), sorted: Bool = true) -> (items: [FileItem], error: Int32) {
        var items: [FileItem] = []
        let prefix = path == "/" ? "" : path
        let err = lister.forEachEntry(inDirectory: path) { e in
            if !includeHidden && e.isHidden { return }
            let name = String(decoding: e.name, as: UTF8.self).precomposedStringWithCanonicalMapping
            let isDir = e.kind == .directory
            let ext = (name as NSString).pathExtension.lowercased()
            items.append(FileItem(name: name, path: prefix + "/" + String(decoding: e.name, as: UTF8.self),
                                  isDirectory: isDir, isPackage: isDir && packageExtensions.contains(ext),
                                  isSymlink: e.kind == .symlink, isHidden: e.isHidden, isDataless: e.isDataless,
                                  size: e.size, mtime: e.mtime))
        }
        if !sorted { return (items, err) }
        items.sort { a, b in
            let ad = a.isDirectory && !a.isPackage, bd = b.isDirectory && !b.isPackage
            if ad != bd { return ad }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
        return (items, err)
    }
}

/// Aggregates computed from an index for one directory: what a terminal can't show at a glance.
public struct DirectoryStats: Sendable {
    public struct Child: Sendable, Identifiable {
        public var id: String { name }
        public let name: String
        public var bytes: Int64
        public var files: Int
        public let isDirectory: Bool
        public var dominantKind: FileKind
        /// Newest modification time of any file inside (or of the file itself).
        public var newest: Int64 = 0
    }
    public struct KindTotal: Sendable, Identifiable {
        public var id: FileKind { kind }
        public let kind: FileKind
        public var bytes: Int64
        public var files: Int
    }
    public struct Recent: Sendable, Identifiable {
        public var id: String { path }
        public let path: String
        public let mtime: Int64
        public let size: Int64
    }

    public var children: [Child]
    public var kinds: [KindTotal]
    public var recent: [Recent]
    public var totalBytes: Int64
    public var fileCount: Int
    public var dirCount: Int
    public var complete: Bool

    /// One pass over the entries under `scope` (relative path, "" = root).
    public static func compute(snapshot: FileIndex.Snapshot, scope: String, recentLimit: Int = 8) -> DirectoryStats {
        let prefix: [UInt8] = scope.isEmpty ? [] : Array(scope.precomposedStringWithCanonicalMapping.utf8) + [UInt8(ascii: "/")]
        struct Acc { var bytes: Int64 = 0; var files = 0; var isDir = false; var kindBytes: [FileKind: Int64] = [:]; var newest: Int64 = 0 }
        var children: [String: Acc] = [:]
        var kinds: [FileKind: KindTotal] = [:]
        var recent: [Recent] = []
        var total: Int64 = 0, files = 0, dirs = 0
        var minRecent: Int64 = .min

        for chunk in snapshot.chunks {
            chunk.bytes.withUnsafeBufferPointer { text in
                for i in 0..<chunk.count {
                    let s = Int(chunk.starts[i]), e = Int(chunk.starts[i + 1])
                    guard e - s > prefix.count, prefix.isEmpty || hasPrefix(text, s, prefix) else { continue }
                    let rs = s + prefix.count
                    var slash = rs
                    while slash < e && text[slash] != UInt8(ascii: "/") { slash += 1 }
                    let isTopLevel = slash == e
                    let childName = String(decoding: text[rs..<slash], as: UTF8.self)
                    let f = chunk.flags[i]
                    if f.contains(.directory) && !f.contains(.package) {
                        dirs += 1
                        if isTopLevel { children[childName, default: Acc()].isDir = true }
                        continue
                    }
                    let size = chunk.sizes[i]
                    let kind = FileKind.classify(text: text, start: Int(chunk.baseOffsets[i]) + s, end: e, isPackage: f.contains(.package))
                    total += size; files += 1
                    kinds[kind, default: KindTotal(kind: kind, bytes: 0, files: 0)].bytes += size
                    kinds[kind]!.files += 1
                    var acc = children[childName, default: Acc()]
                    acc.bytes += size; acc.files += 1
                    acc.newest = max(acc.newest, chunk.mtimes[i])
                    if !isTopLevel { acc.isDir = true }
                    acc.kindBytes[kind, default: 0] += size
                    children[childName] = acc
                    let mt = chunk.mtimes[i]
                    if recentLimit > 0 && (recent.count < recentLimit || mt > minRecent) {
                        recent.append(Recent(path: String(decoding: text[rs..<e], as: UTF8.self), mtime: mt, size: size))
                        if recent.count > recentLimit * 4 {
                            recent.sort { $0.mtime > $1.mtime }
                            recent.removeLast(recent.count - recentLimit)
                            minRecent = recent.last!.mtime
                        }
                    }
                }
            }
        }
        recent.sort { $0.mtime > $1.mtime }
        if recent.count > recentLimit { recent.removeLast(recent.count - recentLimit) }
        let childList = children.map { name, a in
            Child(name: name, bytes: a.bytes, files: a.files, isDirectory: a.isDir,
                  dominantKind: a.kindBytes.max { $0.value < $1.value }?.key ?? .other, newest: a.newest)
        }.sorted { $0.bytes > $1.bytes }
        return DirectoryStats(children: childList, kinds: kinds.values.sorted { $0.bytes > $1.bytes },
                              recent: recent, totalBytes: total, fileCount: files, dirCount: dirs,
                              complete: snapshot.complete)
    }
}

public enum FileKind: String, Sendable, CaseIterable {
    case code, image, video, audio, document, archive, data, app, other

    static let table: [String: FileKind] = {
        var t: [String: FileKind] = [:]
        for e in ["swift", "m", "mm", "h", "c", "cc", "cpp", "rs", "go", "py", "rb", "js", "mjs", "ts", "tsx", "jsx", "java", "kt",
                  "cs", "php", "sh", "zsh", "lua", "html", "css", "scss", "vue", "svelte", "toml", "yaml", "yml", "sql"] { t[e] = .code }
        for e in ["png", "jpg", "jpeg", "gif", "heic", "webp", "tiff", "tif", "bmp", "svg", "psd", "raw", "dng", "ico", "icns", "avif"] { t[e] = .image }
        for e in ["mov", "mp4", "m4v", "mkv", "avi", "webm"] { t[e] = .video }
        for e in ["mp3", "m4a", "aac", "wav", "flac", "aiff", "ogg", "caf", "pcm"] { t[e] = .audio }
        for e in ["pdf", "md", "txt", "rtf", "doc", "docx", "pages", "key", "pptx", "xls", "xlsx", "numbers", "epub"] { t[e] = .document }
        for e in ["zip", "gz", "tgz", "bz2", "xz", "7z", "rar", "dmg", "tar", "zst", "pkg", "iso"] { t[e] = .archive }
        for e in ["json", "csv", "xml", "plist", "sqlite", "db", "parquet", "bin", "dat", "log"] { t[e] = .data }
        return t
    }()

    public static func classify(ext: String, isPackage: Bool = false) -> FileKind {
        if isPackage && ext == "app" { return .app }
        return table[ext] ?? .other
    }

    static func classify(text: UnsafeBufferPointer<UInt8>, start: Int, end: Int, isPackage: Bool) -> FileKind {
        allCases[ordinal(text: text, start: start, end: end, isPackage: isPackage)]
    }

    /// Position in `allCases` of the kind of the name in `text[start..<end]`. Allocation-free
    /// (called once per file when aggregating a whole index).
    static func ordinal(text: UnsafeBufferPointer<UInt8>, start: Int, end: Int, isPackage: Bool) -> Int {
        var dot = end - 1
        while dot > start && text[dot] != UInt8(ascii: ".") { dot -= 1 }
        guard dot > start, end - dot <= 10 else { return isPackage ? appOrdinal : otherOrdinal }
        // Every known extension fits in 8 bytes: a longer one is unknown (.other).
        guard end - dot - 1 <= 8 else { return otherOrdinal }
        var key: UInt64 = 0
        for k in (dot + 1)..<end {
            let b = text[k]
            key = key << 8 | UInt64((b >= 65 && b <= 90) ? b | 0x20 : b)
        }
        if isPackage && key == appKey { return appOrdinal }
        return packedTable[key] ?? otherOrdinal
    }

    private static func pack(_ ext: String) -> UInt64? {
        guard ext.utf8.count <= 8 else { return nil }
        return ext.utf8.reduce(0) { $0 << 8 | UInt64($1) }
    }
    private static let packedTable: [UInt64: Int] = {
        var t: [UInt64: Int] = [:]
        for (ext, kind) in table { if let k = pack(ext) { t[k] = allCases.firstIndex(of: kind)! } }
        return t
    }()
    private static let appKey = pack("app")!
    private static let appOrdinal = allCases.firstIndex(of: .app)!
    private static let otherOrdinal = allCases.firstIndex(of: .other)!
}
