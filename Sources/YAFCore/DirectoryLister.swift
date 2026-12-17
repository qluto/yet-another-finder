import Darwin

public enum EntryKind: UInt8, Sendable {
    case file, directory, symlink, other
}

/// One directory entry as reported by a lister. `name` is only valid for the
/// duration of the callback (it points into the lister's buffer).
public struct RawEntry {
    public var name: UnsafeRawBufferPointer
    public var kind: EntryKind
    public var size: Int64
    public var mtime: Int64
    /// BSD flags (`UF_HIDDEN`, `SF_DATALESS`, ...).
    public var flags: UInt32
    public var device: Int32
}

/// Lists one directory without recursing. Implementations must not follow
/// symlinks and must never read file contents (so cloud placeholders stay dataless).
public protocol DirectoryLister: Sendable {
    /// Returns 0 on success or an errno value.
    func forEachEntry(inDirectory path: String, _ body: (borrowing RawEntry) -> Void) -> Int32
}

extension RawEntry {
    public var isHidden: Bool {
        (name.first == UInt8(ascii: ".")) || (flags & UInt32(UF_HIDDEN)) != 0
    }
    public var isDataless: Bool { (flags & UInt32(SF_DATALESS)) != 0 }
}

// MARK: - getattrlistbulk

/// Fastest-in-class single-syscall-per-batch lister (name, type, size, mtime, flags, dev).
public struct BulkLister: DirectoryLister {
    /// Default buffer for single-directory calls (small enough to avoid 256 KB heap churn on
    /// frequent folder reads while still fitting ~400 entries per syscall).
    public static let defaultBufferSize = 32 * 1024
    /// Larger buffer reused per worker thread during parallel walks.
    public static let walkBufferSize = 256 * 1024

    public init() {}

    public func forEachEntry(inDirectory path: String, _ body: (borrowing RawEntry) -> Void) -> Int32 {
        let buf = UnsafeMutableRawPointer.allocate(byteCount: Self.defaultBufferSize, alignment: 16)
        defer { buf.deallocate() }
        return forEachEntry(inDirectory: path, buffer: buf, bufferSize: Self.defaultBufferSize, body)
    }

    public func forEachEntry(inDirectory path: String, buffer buf: UnsafeMutableRawPointer, bufferSize bufSize: Int,
                             _ body: (borrowing RawEntry) -> Void) -> Int32 {
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        if fd < 0 { return errno }
        defer { close(fd) }

        var al = attrlist()
        al.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        al.commonattr = attrgroup_t(ATTR_CMN_RETURNED_ATTRS) | attrgroup_t(ATTR_CMN_NAME)
            | attrgroup_t(ATTR_CMN_ERROR) | attrgroup_t(ATTR_CMN_DEVID) | attrgroup_t(ATTR_CMN_OBJTYPE)
            | attrgroup_t(ATTR_CMN_MODTIME) | attrgroup_t(ATTR_CMN_FLAGS)
        al.fileattr = attrgroup_t(ATTR_FILE_TOTALSIZE)

        while true {
            let count = getattrlistbulk(fd, &al, buf, bufSize, 0)
            if count < 0 { return errno }
            if count == 0 { return 0 }
            var cur = UnsafeRawPointer(buf)
            for _ in 0..<count {
                let entryStart = cur
                let length = cur.loadUnaligned(as: UInt32.self)
                var p = cur + 4
                let returned = p.loadUnaligned(as: attribute_set_t.self)
                p += MemoryLayout<attribute_set_t>.size
                cur = entryStart + Int(length)

                if returned.commonattr & attrgroup_t(ATTR_CMN_ERROR) != 0 {
                    let err = p.loadUnaligned(as: UInt32.self)
                    p += 4
                    if err != 0 { continue }
                }
                var nameBuf = UnsafeRawBufferPointer(start: nil, count: 0)
                if returned.commonattr & attrgroup_t(ATTR_CMN_NAME) != 0 {
                    let ref = p.loadUnaligned(as: attrreference_t.self)
                    let nameStart = p + Int(ref.attr_dataoffset)
                    // attr_length includes the trailing NUL.
                    nameBuf = UnsafeRawBufferPointer(start: nameStart, count: max(0, Int(ref.attr_length) - 1))
                    p += MemoryLayout<attrreference_t>.size
                }
                var dev: Int32 = 0
                if returned.commonattr & attrgroup_t(ATTR_CMN_DEVID) != 0 {
                    dev = p.loadUnaligned(as: Int32.self)
                    p += 4
                }
                var kind = EntryKind.other
                if returned.commonattr & attrgroup_t(ATTR_CMN_OBJTYPE) != 0 {
                    let t = p.loadUnaligned(as: UInt32.self)
                    p += 4
                    switch t {
                    case VREG.rawValue: kind = .file
                    case VDIR.rawValue: kind = .directory
                    case VLNK.rawValue: kind = .symlink
                    default: kind = .other
                    }
                }
                var mtime: Int64 = 0
                if returned.commonattr & attrgroup_t(ATTR_CMN_MODTIME) != 0 {
                    let ts = p.loadUnaligned(as: timespec.self)
                    mtime = Int64(ts.tv_sec)
                    p += MemoryLayout<timespec>.size
                }
                var flags: UInt32 = 0
                if returned.commonattr & attrgroup_t(ATTR_CMN_FLAGS) != 0 {
                    flags = p.loadUnaligned(as: UInt32.self)
                    p += 4
                }
                var size: Int64 = 0
                if returned.fileattr & attrgroup_t(ATTR_FILE_TOTALSIZE) != 0 {
                    size = p.loadUnaligned(as: Int64.self)
                    p += 8
                }
                body(RawEntry(name: nameBuf, kind: kind, size: size, mtime: mtime, flags: flags, device: dev))
            }
        }
    }
}

// MARK: - readdir + fstatat

public struct ReaddirLister: DirectoryLister {
    public init() {}

    public func forEachEntry(inDirectory path: String, _ body: (borrowing RawEntry) -> Void) -> Int32 {
        guard let dir = opendir(path) else { return errno }
        defer { closedir(dir) }
        let dfd = dirfd(dir)
        var st = stat()
        while let ent = readdir(dir) {
            let namlen = Int(ent.pointee.d_namlen)
            let done: Bool = withUnsafePointer(to: &ent.pointee.d_name) { tuplePtr in
                tuplePtr.withMemoryRebound(to: CChar.self, capacity: namlen + 1) { cname in
                    if namlen == 1 && cname[0] == 0x2E { return false }
                    if namlen == 2 && cname[0] == 0x2E && cname[1] == 0x2E { return false }
                    if fstatat(dfd, cname, &st, AT_SYMLINK_NOFOLLOW) != 0 { return false }
                    let kind: EntryKind
                    switch st.st_mode & S_IFMT {
                    case S_IFREG: kind = .file
                    case S_IFDIR: kind = .directory
                    case S_IFLNK: kind = .symlink
                    default: kind = .other
                    }
                    let name = UnsafeRawBufferPointer(start: cname, count: namlen)
                    body(RawEntry(name: name, kind: kind, size: kind == .file ? Int64(st.st_size) : 0,
                                  mtime: Int64(st.st_mtimespec.tv_sec), flags: st.st_flags, device: st.st_dev))
                    return false
                }
            }
            if done { break }
        }
        return 0
    }
}
