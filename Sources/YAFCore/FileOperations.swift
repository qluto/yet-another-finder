import Darwin
import Foundation

public enum PasteMode: Sendable, Equatable { case copy, move }

/// What to do when a name already exists in the destination.
public enum ConflictPolicy: Sendable, Equatable {
    /// Keep the existing item and paste as "name 2.ext" (the safe default).
    case keepBoth
    /// Move the existing item to the Trash, then paste (undo restores it).
    case replace
    /// Leave the existing item alone and don't paste that one.
    case skip
}

/// What `p` / `P` would do, worked out before touching anything so the user can confirm it.
public struct PastePlan: Sendable, Equatable {
    public enum Blocked: Sendable, Equatable {
        case missing        // gone since it was shelved
        case intoItself     // a folder into itself or one of its subfolders
        case alreadyHere    // moving into the folder it is already in
    }
    public struct Entry: Sendable, Equatable {
        public let source: String
        public let name: String
        public let isDirectory: Bool
        /// Something with this name already exists in the destination.
        public let conflict: Bool
        public let blocked: Blocked?
    }
    public struct Step: Sendable, Equatable {
        public let source: String
        public let target: String
        /// The existing item at `target` goes to the Trash first.
        public let replaces: Bool

        public init(source: String, target: String, replaces: Bool) {
            self.source = source; self.target = target; self.replaces = replaces
        }
    }

    public let mode: PasteMode
    public let destination: String
    public let entries: [Entry]

    public var conflicts: Int { entries.filter { $0.conflict && $0.blocked == nil }.count }
    public var blocked: Int { entries.filter { $0.blocked != nil }.count }
    public var actionable: Int { entries.count - blocked }

    public static func make(items: [Shelf.Item], into destination: String, mode: PasteMode,
                            exists: (String) -> Bool = PastePlan.exists) -> PastePlan {
        let dest = (destination as NSString).standardizingPath
        let entries = items.map { item -> Entry in
            let src = (item.path as NSString).standardizingPath
            let name = item.name
            let blocked: Blocked? =
                !exists(src) ? .missing
                : (item.isDirectory && (dest == src || dest.hasPrefix(src + "/"))) ? .intoItself
                : (mode == .move && item.parent == dest) ? .alreadyHere
                : nil
            return Entry(source: src, name: name, isDirectory: item.isDirectory,
                         conflict: blocked == nil && exists(dest + "/" + name), blocked: blocked)
        }
        return PastePlan(mode: mode, destination: dest, entries: entries)
    }

    /// Concrete source → target pairs. Names are unique against the destination and within the
    /// batch (two shelved "a.txt" from different folders become "a.txt" and "a 2.txt").
    public func steps(_ policy: ConflictPolicy, exists: (String) -> Bool = PastePlan.exists) -> [Step] {
        var used = Set<String>() // names this batch has claimed (case-insensitive, like APFS default)
        var out: [Step] = []
        for e in entries where e.blocked == nil {
            let key = Self.nameKey(e.name)
            let selfCopy = (e.source as NSString).deletingLastPathComponent == destination
            if e.conflict && !used.contains(key) && !selfCopy {
                switch policy {
                case .skip: continue
                case .replace:
                    used.insert(key)
                    out.append(Step(source: e.source, target: destination + "/" + e.name, replaces: true))
                    continue
                case .keepBoth: break
                }
            }
            let name = Self.uniqueName(e.name, isDirectory: e.isDirectory) { cand in
                used.contains(Self.nameKey(cand)) || exists(destination + "/" + cand)
            }
            used.insert(Self.nameKey(name))
            out.append(Step(source: e.source, target: destination + "/" + name, replaces: false))
        }
        return out
    }

    /// Finder-style: "photo.jpg" → "photo 2.jpg", "photo 3.jpg"…; folders keep dots in the name.
    public static func uniqueName(_ name: String, isDirectory: Bool, taken: (String) -> Bool) -> String {
        guard taken(name) else { return name }
        let ns = name as NSString
        let ext = isDirectory ? "" : ns.pathExtension
        var stem = ext.isEmpty ? name : ns.deletingPathExtension
        // "photo 2" → keep counting from 2 instead of making "photo 2 2"
        var n = 2
        if let r = stem.range(of: #" (\d+)$"#, options: .regularExpression), let v = Int(stem[r].dropFirst()), v < 10_000 {
            stem = String(stem[..<r.lowerBound]); n = v + 1
        }
        while true {
            let cand = "\(stem) \(n)" + (ext.isEmpty ? "" : "." + ext)
            if !taken(cand) { return cand }
            n += 1
        }
    }

    /// How APFS compares names by default: case- and normalization-insensitive.
    static func nameKey(_ name: String) -> String { name.precomposedStringWithCanonicalMapping.lowercased() }

    public static func exists(_ path: String) -> Bool {
        var st = stat()
        return lstat(path, &st) == 0
    }
}

/// Everything a paste changed, in order, so it can be undone.
public struct FileJournal: Sendable, Equatable {
    public enum Record: Sendable, Equatable {
        case created(String)
        case moved(from: String, to: String)
        case trashed(original: String, trashURL: String)
    }
    public let mode: PasteMode
    public let destination: String
    public internal(set) var records: [Record] = []

    public init(mode: PasteMode, destination: String) {
        self.mode = mode; self.destination = destination
    }

    /// Paths created in the destination (to select them afterwards).
    public var targets: [String] {
        records.compactMap {
            switch $0 {
            case .created(let p): return p
            case .moved(_, let to): return to
            case .trashed: return nil
            }
        }
    }
    /// Items this journal sent to the Trash on purpose (⌘⌫), not as part of a replace.
    public var trashedCount: Int {
        targets.isEmpty ? records.filter { if case .trashed = $0 { return true }; return false }.count : 0
    }
    public var moves: [String: String] {
        var m: [String: String] = [:]
        for case .moved(let from, let to) in records { m[from] = to }
        return m
    }
}

public struct FileOpFailure: Sendable, Equatable {
    public let path: String
    public let message: String
}

public struct FileOpProgress: Sendable {
    public var itemsDone: Int
    public var itemsTotal: Int
    public var bytesDone: Int64
    public var current: String
}

public struct FileOpResult: Sendable {
    public var journal: FileJournal
    public var failures: [FileOpFailure] = []
    public var cancelled = false
}

/// Moves an item to the Trash and returns where it ended up (injectable so tests don't touch ~/.Trash).
public typealias Trasher = @Sendable (URL) throws -> URL?
public let systemTrash: Trasher = { url in
    var out: NSURL?
    try FileManager.default.trashItem(at: url, resultingItemURL: &out)
    return out as URL?
}

/// Runs paste steps off the main thread. Copies use APFS clones when possible (instant, no extra
/// space) and fall back to a real copy with byte progress. Same-volume moves are renames;
/// cross-volume moves copy, then delete the source only after the copy succeeded.
public enum FileOperator {
    public static func run(_ steps: [PastePlan.Step], mode: PasteMode, destination: String,
                           cancel: CancelToken = CancelToken(), trash: Trasher = systemTrash,
                           progress: @escaping @Sendable (FileOpProgress) -> Void = { _ in }) -> FileOpResult {
        var result = FileOpResult(journal: FileJournal(mode: mode, destination: destination))
        let fm = FileManager.default
        let ctx = CopyContext(cancel: cancel)
        var p = FileOpProgress(itemsDone: 0, itemsTotal: steps.count, bytesDone: 0, current: "")
        ctx.report = { bytes in p.bytesDone = bytes; progress(p) }
        let destDevice = device(of: destination)

        for step in steps {
            if cancel.isCancelled { result.cancelled = true; break }
            p.current = (step.source as NSString).lastPathComponent
            progress(p)
            var trashed: (String, URL)?
            if step.replaces {
                do {
                    if let out = try trash(URL(fileURLWithPath: step.target)) { trashed = (step.target, out) }
                } catch {
                    result.failures.append(FileOpFailure(path: step.source, message: error.localizedDescription))
                    continue
                }
            }
            var done = false
            if mode == .move, destDevice != nil, device(of: step.source) == destDevice {
                // RENAME_EXCL: never overwrite something that appeared at the target meanwhile.
                if renamex_np(step.source, step.target, UInt32(RENAME_EXCL)) == 0 {
                    done = true
                } else {
                    result.failures.append(FileOpFailure(path: step.source, message: String(cString: strerror(errno))))
                }
            } else {
                let err = copy(step.source, to: step.target, ctx)
                if err == 0 {
                    if mode == .move {
                        do {
                            try fm.removeItem(atPath: step.source)
                        } catch {
                            // The copy is complete; keep it and say the original stayed behind.
                            result.journal.records.append(.created(step.target))
                            result.failures.append(FileOpFailure(path: step.source, message: error.localizedDescription))
                            p.itemsDone += 1
                            continue
                        }
                    }
                    done = true
                } else {
                    if err == ECANCELED || cancel.isCancelled {
                        result.cancelled = true
                    } else {
                        result.failures.append(FileOpFailure(path: step.source, message: String(cString: strerror(err))))
                    }
                }
            }
            if let (orig, url) = trashed {
                if done {
                    result.journal.records.append(.trashed(original: orig, trashURL: url.path))
                } else {
                    try? fm.moveItem(at: url, to: URL(fileURLWithPath: orig)) // put it back
                }
            }
            if done {
                result.journal.records.append(mode == .move ? .moved(from: step.source, to: step.target) : .created(step.target))
                p.itemsDone += 1
                progress(p)
            }
            if result.cancelled { break }
        }
        return result
    }

    /// Moves items to the Trash (⌘⌫). The journal's `.trashed` records let `undo` put them back.
    public static func trash(_ paths: [String], in folder: String, trash: Trasher = systemTrash) -> FileOpResult {
        var result = FileOpResult(journal: FileJournal(mode: .move, destination: folder))
        for p in paths {
            do {
                guard let out = try trash(URL(fileURLWithPath: p)) else {
                    result.failures.append(FileOpFailure(path: p, message: "no Trash location")); continue
                }
                result.journal.records.append(.trashed(original: p, trashURL: out.path))
            } catch {
                result.failures.append(FileOpFailure(path: p, message: error.localizedDescription))
            }
        }
        return result
    }

    /// Reverses a journal, newest first: pasted copies go to the Trash (recoverable), moved
    /// items go back where they came from, replaced items come back out of the Trash.
    public static func undo(_ journal: FileJournal, trash: Trasher = systemTrash) -> [FileOpFailure] {
        let fm = FileManager.default
        var failures: [FileOpFailure] = []
        for r in journal.records.reversed() {
            do {
                switch r {
                case .created(let p):
                    _ = try trash(URL(fileURLWithPath: p))
                case .moved(let from, let to):
                    if sameFile(from, to) {
                        // Only the spelling changed (README.md → Readme.md): the old name "exists".
                        guard Darwin.rename(to, from) == 0 else {
                            failures.append(FileOpFailure(path: to, message: String(cString: strerror(errno)))); continue
                        }
                        continue
                    }
                    guard !PastePlan.exists(from) else {
                        failures.append(FileOpFailure(path: to, message: "exists: \(from)")); continue
                    }
                    try fm.moveItem(atPath: to, toPath: from)
                case .trashed(let original, let trash):
                    guard !PastePlan.exists(original) else {
                        failures.append(FileOpFailure(path: original, message: "exists")); continue
                    }
                    try fm.moveItem(atPath: trash, toPath: original)
                }
            } catch {
                let path: String
                switch r {
                case .created(let p): path = p
                case .moved(_, let to): path = to
                case .trashed(let o, _): path = o
                }
                failures.append(FileOpFailure(path: path, message: error.localizedDescription))
            }
        }
        return failures
    }

    // MARK: rename / create (one item, instant: run inline)

    public enum NameProblem: Sendable, Equatable { case empty, containsSlash, reserved }

    /// What is wrong with a proposed file name, if anything.
    public static func problem(withName name: String) -> NameProblem? {
        if name.isEmpty { return .empty }
        if name.contains("/") || name.contains("\0") { return .containsSlash }
        if name == "." || name == ".." { return .reserved }
        return nil
    }

    /// Renames in place. Never replaces another item (RENAME_EXCL); changing only the case or
    /// the Unicode form of a name is allowed. An unchanged name is a no-op with an empty journal.
    public static func rename(_ path: String, to newName: String) -> FileOpResult {
        let folder = (path as NSString).deletingLastPathComponent
        var result = FileOpResult(journal: FileJournal(mode: .move, destination: folder))
        let target = (folder == "/" ? "" : folder) + "/" + newName
        guard target != path else { return result }
        var rc = renamex_np(path, target, UInt32(RENAME_EXCL))
        if rc != 0 && errno == EEXIST && sameFile(path, target) { rc = Darwin.rename(path, target) }
        if rc == 0 {
            result.journal.records.append(.moved(from: path, to: target))
        } else {
            result.failures.append(FileOpFailure(path: path, message: String(cString: strerror(errno))))
        }
        return result
    }

    /// Creates an empty file or a folder. Fails (EEXIST) rather than touching an existing item.
    public static func create(name: String, in folder: String, directory: Bool) -> FileOpResult {
        var result = FileOpResult(journal: FileJournal(mode: .copy, destination: folder))
        let path = (folder == "/" ? "" : folder) + "/" + name
        var ok: Bool
        if directory {
            ok = mkdir(path, 0o777) == 0
        } else {
            let fd = open(path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o666)
            ok = fd >= 0
            if ok { close(fd) }
        }
        if ok {
            result.journal.records.append(.created(path))
        } else {
            result.failures.append(FileOpFailure(path: path, message: String(cString: strerror(errno))))
        }
        return result
    }

    /// Two paths naming the same item (differing only in case / normalization on APFS).
    static func sameFile(_ a: String, _ b: String) -> Bool {
        var sa = stat(), sb = stat()
        return a != b && lstat(a, &sa) == 0 && lstat(b, &sb) == 0 && sa.st_ino == sb.st_ino && sa.st_dev == sb.st_dev
    }

    static func device(of path: String) -> dev_t? {
        var st = stat()
        return lstat(path, &st) == 0 ? st.st_dev : nil
    }

    // MARK: copyfile with progress + cancel

    final class CopyContext: @unchecked Sendable {
        let cancel: CancelToken
        var committed: Int64 = 0   // bytes of fully copied items
        var itemDone: Int64 = 0    // bytes of finished files inside the current item
        var report: (Int64) -> Void = { _ in }
        init(cancel: CancelToken) { self.cancel = cancel }
    }

    private static let callback: copyfile_callback_t = { what, stage, state, src, _, ctx in
        guard let ctx else { return COPYFILE_CONTINUE }
        let c = Unmanaged<CopyContext>.fromOpaque(ctx).takeUnretainedValue()
        if c.cancel.isCancelled { return COPYFILE_QUIT }
        if what == COPYFILE_COPY_DATA && stage == COPYFILE_PROGRESS {
            var copied: off_t = 0
            copyfile_state_get(state, UInt32(COPYFILE_STATE_COPIED), &copied)
            c.report(c.committed + c.itemDone + Int64(copied))
        } else if what == COPYFILE_RECURSE_FILE && stage == COPYFILE_FINISH, let src {
            var st = stat()
            if lstat(src, &st) == 0 { c.itemDone += Int64(st.st_size) }
            c.report(c.committed + c.itemDone)
        }
        return COPYFILE_CONTINUE
    }

    /// Returns 0 or an errno (ECANCELED when the user cancelled). Never touches an existing `dst`:
    /// a file is copied with COPYFILE_EXCL (atomic). A folder is copied to a hidden staging name
    /// next to `dst`, then renamed into place with RENAME_EXCL — recursive copyfile onto an existing
    /// path nests or merges into it and reports success. On failure only what this call created is removed.
    static func copy(_ src: String, to dst: String, _ ctx: CopyContext) -> Int32 {
        var st = stat()
        guard lstat(src, &st) == 0 else { return errno }
        let isDir = (st.st_mode & S_IFMT) == S_IFDIR
        if !isDir {
            let err = copyfileWithProgress(src, dst, isDir: false, ctx)
            if err != 0 && err != EEXIST { unlink(dst) } // ours: EXCL guarantees it didn't exist
            return err
        }
        if PastePlan.exists(dst) { return EEXIST }
        let ns = dst as NSString
        let staging = ns.deletingLastPathComponent + "/." + ns.lastPathComponent + ".yaf-partial-" + String(UInt32.random(in: 0...UInt32.max), radix: 36)
        var err = copyfileWithProgress(src, staging, isDir: true, ctx)
        if err == 0 && renamex_np(staging, dst, UInt32(RENAME_EXCL)) != 0 { err = errno }
        if err != 0 { try? FileManager.default.removeItem(atPath: staging) }
        return err
    }

    private static func copyfileWithProgress(_ src: String, _ dst: String, isDir: Bool, _ ctx: CopyContext) -> Int32 {
        guard let state = copyfile_state_alloc() else { return ENOMEM }
        defer { copyfile_state_free(state) }
        let box = Unmanaged.passUnretained(ctx).toOpaque()
        copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CB), unsafeBitCast(callback, to: UnsafeRawPointer.self))
        copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CTX), box)
        ctx.itemDone = 0
        let flags = isDir
            ? copyfile_flags_t(COPYFILE_ALL | COPYFILE_RECURSIVE | COPYFILE_CLONE | COPYFILE_NOFOLLOW)
            : copyfile_flags_t(COPYFILE_ALL | COPYFILE_CLONE | COPYFILE_EXCL | COPYFILE_NOFOLLOW)
        let rc = withExtendedLifetime(ctx) { copyfile(src, dst, state, flags) }
        let err: Int32 = rc == 0 ? 0 : (errno == 0 ? ECANCELED : errno)
        if ctx.cancel.isCancelled { return ECANCELED }
        if err == 0 {
            if ctx.itemDone == 0 { // a single file: no per-file recursion callbacks
                var st = stat()
                if lstat(dst, &st) == 0 { ctx.itemDone = Int64(st.st_size) }
            }
            ctx.committed += ctx.itemDone
            ctx.report(ctx.committed)
        }
        return err
    }
}
