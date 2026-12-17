import Foundation
import Synchronization

public struct WalkOptions: Sendable {
    public var includeHidden: Bool
    /// Directory names never descended into (but still listed as entries).
    public var prunedNames: Set<String>
    /// Extensions of directories shown as single items, like Finder packages.
    public var packageExtensions: Set<String>
    public var threads: Int

    public init(includeHidden: Bool = false,
                prunedNames: Set<String> = ["node_modules", ".git", ".build", "DerivedData", "Pods", ".Trash"],
                packageExtensions: Set<String> = ["app", "bundle", "framework", "xcodeproj", "xcworkspace",
                                                  "photoslibrary", "musiclibrary", "pkg", "plugin", "kext",
                                                  "rtfd", "pages", "numbers", "key", "xcarchive", "xcresult", "playground"],
                threads: Int = ProcessInfo.processInfo.activeProcessorCount) {
        self.includeHidden = includeHidden
        self.prunedNames = prunedNames
        self.packageExtensions = packageExtensions
        self.threads = max(1, threads)
    }

    /// UserDefaults key: folder names the walk never descends into (string array). Absent = the
    /// built-in list. `defaults write dev.qluto.yaf YAFPrunedNames -array node_modules .git target`
    public static let prunedNamesDefaultsKey = "YAFPrunedNames"

    /// Options as the user configured them.
    public static func configured(includeHidden: Bool, defaults: UserDefaults = .standard) -> WalkOptions {
        var o = WalkOptions(includeHidden: includeHidden)
        if let names = defaults.stringArray(forKey: prunedNamesDefaultsKey) {
            o.prunedNames = Set(names.filter { !$0.isEmpty && !$0.contains("/") })
        }
        return o
    }

    /// Identifies what a walk with these options indexes (not how fast it runs): two indexes of
    /// the same root are interchangeable iff their keys are equal.
    public var key: String {
        "h\(includeHidden ? 1 : 0)|" + prunedNames.sorted().joined(separator: "/") + "|"
            + Set(packageExtensions.map { $0.lowercased() }).sorted().joined(separator: "/")
    }
}

/// Cancellation token shared between the UI and walker threads.
public final class CancelToken: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    public init() {}
    public func cancel() { lock.lock(); cancelled = true; lock.unlock() }
    public var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
}

/// What the walker does with one directory entry. Shared by the full walk and the incremental
/// updater so the two can never disagree about what is indexed or descended into.
struct EntryRules: Sendable {
    let options: WalkOptions
    let rootDevice: Int32
    let pruned: Set<[UInt8]>
    let packages: Set<[UInt8]>

    init(options: WalkOptions, rootDevice: Int32) {
        self.options = options
        self.rootDevice = rootDevice
        pruned = Set(options.prunedNames.map { Array($0.utf8) })
        packages = Set(options.packageExtensions.map { Array($0.lowercased().utf8) })
    }

    /// nil → not indexed (hidden while hidden files are off). Otherwise its flags, and whether
    /// the walk goes inside it.
    func classify(_ e: borrowing RawEntry) -> (flags: EntryFlags, descend: Bool)? {
        let hidden = e.isHidden
        if hidden && !options.includeHidden { return nil }
        var f: EntryFlags = []
        if hidden { f.insert(.hidden) }
        if e.isDataless { f.insert(.dataless) }
        var descend = false
        switch e.kind {
        case .directory:
            f.insert(.directory)
            if Self.isPackage(e.name, packages) {
                f.insert(.package)
            } else {
                // Dataless dirs are cloud placeholders: listing them would materialize them.
                let name = Array(e.name), sameDevice = e.device == rootDevice, dataless = e.isDataless
                descend = sameDevice && !dataless && !pruned.contains(name)
            }
        case .symlink: f.insert(.symlink)
        default: break
        }
        return (f, descend)
    }

    /// Same decision from what the index stored (device is not stored: entries on another
    /// device are caught when the updater lstat()s the folder before listing it).
    func descends(name: some Collection<UInt8>, flags f: EntryFlags) -> Bool {
        f.contains(.directory) && !f.contains(.package) && !f.contains(.dataless) && !f.contains(.symlink)
            && !pruned.contains(Array(name))
    }

    static func isPackage(_ name: UnsafeRawBufferPointer, _ exts: Set<[UInt8]>) -> Bool {
        guard let dot = name.lastIndex(of: UInt8(ascii: ".")), dot > 0 else { return false }
        let ext = name[(dot + 1)...].map { ($0 >= 65 && $0 <= 90) ? $0 | 0x20 : $0 }
        return exts.contains(ext)
    }

    /// NFC form of a name, as stored in the index (APFS keeps whatever form the creator used).
    static func nfc(_ name: UnsafeRawBufferPointer) -> [UInt8] {
        name.contains(where: { $0 >= 0x80 })
            ? Array(String(decoding: name, as: UTF8.self).precomposedStringWithCanonicalMapping.utf8)
            : Array(name)
    }
}

/// A directory to list: its on-disk path and its index-relative path (NFC).
struct WalkItem: Sendable {
    var absPath: String
    var relPath: [UInt8]
    /// The folder's own mtime as listed in its parent (0 for walk roots).
    var mtime: Int64 = 0
}

/// Breadth-agnostic parallel tree walk: a shared LIFO of directories serviced by
/// one worker per core. Never follows symlinks, never crosses devices, and skips
/// unreadable (EACCES/EPERM, TCC-protected) directories without stalling.
public enum ParallelWalker {
    private final class Queue: @unchecked Sendable {
        let cond = NSCondition()
        var stack: [WalkItem] = []
        var active = 0
        var stopped = false
    }

    /// Blocks until the walk finishes or is cancelled. Chunks are appended to `index` as they fill.
    @discardableResult
    public static func walk(index: FileIndex, options: WalkOptions = WalkOptions(),
                            lister: some DirectoryLister = BulkLister(),
                            cancel: CancelToken = CancelToken()) -> Int {
        let started = Date()
        let root = index.root
        var rootStat = stat()
        guard lstat(root, &rootStat) == 0 else {
            index.markComplete(elapsed: 0)
            return 0
        }
        let rules = EntryRules(options: options, rootDevice: rootStat.st_dev)
        let total = walk([WalkItem(absPath: root == "/" ? "" : root, relPath: [])], rules: rules,
                         lister: lister, cancel: cancel) { index.append($0) }
        index.markComplete(elapsed: Date().timeIntervalSince(started))
        return total
    }

    /// Walks the given directories and everything below them. Each directory's entries land
    /// contiguously in one chunk (chunks are only cut between directories).
    static func walk(_ start: [WalkItem], rules: EntryRules, lister: some DirectoryLister,
                     cancel: CancelToken, emit: @escaping @Sendable (IndexChunk) -> Void) -> Int {
        let q = Queue()
        q.stack = start
        let total = Atomic(0)

        DispatchQueue.concurrentPerform(iterations: rules.options.threads) { _ in
            var builder = ChunkBuilder()
            var subdirs: [WalkItem] = []
            // Reuse one buffer per worker thread across all directories instead of malloc/free per folder.
            let bulkBuf = (lister is BulkLister)
                ? UnsafeMutableRawPointer.allocate(byteCount: BulkLister.walkBufferSize, alignment: 16)
                : nil
            defer { bulkBuf?.deallocate() }
            while true {
                q.cond.lock()
                while q.stack.isEmpty && q.active > 0 && !q.stopped { q.cond.wait() }
                if q.stopped || (q.stack.isEmpty && q.active == 0) {
                    q.cond.broadcast()
                    q.cond.unlock()
                    break
                }
                let item = q.stack.removeLast()
                q.active += 1
                q.cond.unlock()

                if cancel.isCancelled {
                    q.cond.lock(); q.stopped = true; q.active -= 1; q.cond.broadcast(); q.cond.unlock()
                    break
                }

                _ = list(item, rules: rules, lister: lister, bulkBuffer: bulkBuf, into: &builder) { subdirs.append($0) }
                if builder.count >= ChunkBuilder.capacity, let c = builder.take() { total.add(c.count, ordering: .relaxed); emit(c) }

                q.cond.lock()
                q.stack.append(contentsOf: subdirs)
                q.active -= 1
                q.cond.broadcast()
                q.cond.unlock()
                subdirs.removeAll(keepingCapacity: true)
            }
            if let c = builder.take() { total.add(c.count, ordering: .relaxed); emit(c) }
        }
        return total.load(ordering: .relaxed)
    }

    /// Lists one directory into `builder` (all of it, never split) and reports the subdirectories
    /// to descend into. Returns 0 or an errno.
    static func list(_ item: WalkItem, rules: EntryRules, lister: some DirectoryLister,
                     bulkBuffer: UnsafeMutableRawPointer? = nil,
                     into builder: inout ChunkBuilder, subdir: (WalkItem) -> Void) -> Int32 {
        let dirPath = item.absPath.isEmpty ? "/" : item.absPath
        func handle(_ e: borrowing RawEntry) {
            guard let (f, descend) = rules.classify(e) else { return }
            if descend {
                let name = EntryRules.nfc(e.name)
                let rel = item.relPath.isEmpty ? name : item.relPath + [UInt8(ascii: "/")] + name
                subdir(WalkItem(absPath: item.absPath + "/" + String(decoding: e.name, as: UTF8.self), relPath: rel, mtime: e.mtime))
            }
            builder.append(dirPrefix: item.relPath, name: e.name, size: e.size, mtime: e.mtime, flags: f)
        }
        if let bulkBuffer, let bulk = lister as? BulkLister {
            return bulk.forEachEntry(inDirectory: dirPath, buffer: bulkBuffer, bufferSize: BulkLister.walkBufferSize, handle)
        }
        return lister.forEachEntry(inDirectory: dirPath, handle)
    }
}
