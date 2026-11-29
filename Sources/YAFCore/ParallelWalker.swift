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
}

/// Cancellation token shared between the UI and walker threads.
public final class CancelToken: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    public init() {}
    public func cancel() { lock.lock(); cancelled = true; lock.unlock() }
    public var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
}

/// Breadth-agnostic parallel tree walk: a shared LIFO of directories serviced by
/// one worker per core. Never follows symlinks, never crosses devices, and skips
/// unreadable (EACCES/EPERM, TCC-protected) directories without stalling.
public enum ParallelWalker {
    private struct WorkItem {
        var absPath: String
        var relPath: [UInt8]
    }

    private final class Queue: @unchecked Sendable {
        let cond = NSCondition()
        var stack: [WorkItem] = []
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
        let rootDev = rootStat.st_dev
        let q = Queue()
        q.stack.append(WorkItem(absPath: root == "/" ? "" : root, relPath: []))
        let pruned = Set(options.prunedNames.map { Array($0.utf8) })
        let packages = Set(options.packageExtensions.map { Array($0.lowercased().utf8) })
        let total = Atomic(0)

        DispatchQueue.concurrentPerform(iterations: options.threads) { _ in
            var builder = ChunkBuilder()
            var subdirs: [WorkItem] = []
            var listed = 0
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

                _ = lister.forEachEntry(inDirectory: item.absPath.isEmpty ? "/" : item.absPath) { e in
                    if !options.includeHidden && e.isHidden { return }
                    var f: EntryFlags = []
                    if e.isHidden { f.insert(.hidden) }
                    if e.isDataless { f.insert(.dataless) }
                    switch e.kind {
                    case .directory:
                        f.insert(.directory)
                        if isPackage(e.name, packages) {
                            f.insert(.package)
                        } else if e.device == rootDev && !e.isDataless && !pruned.contains(Array(e.name)) {
                            // Dataless dirs are cloud placeholders: listing them would materialize them.
                            let rel = item.relPath.isEmpty ? Array(e.name) : item.relPath + [UInt8(ascii: "/")] + Array(e.name)
                            let abs = item.absPath + "/" + String(decoding: e.name, as: UTF8.self)
                            subdirs.append(WorkItem(absPath: abs, relPath: rel))
                        }
                    case .symlink: f.insert(.symlink)
                    default: break
                    }
                    builder.append(dirPrefix: item.relPath, name: e.name, size: e.size, mtime: e.mtime, flags: f)
                    listed += 1
                }
                if builder.count >= ChunkBuilder.capacity, let c = builder.take() { index.append(c) }

                q.cond.lock()
                q.stack.append(contentsOf: subdirs)
                q.active -= 1
                q.cond.broadcast()
                q.cond.unlock()
                subdirs.removeAll(keepingCapacity: true)
            }
            if let c = builder.take() { index.append(c) }
            total.add(listed, ordering: .relaxed)
        }
        index.markComplete(elapsed: Date().timeIntervalSince(started))
        return total.load(ordering: .relaxed)
    }

    private static func isPackage(_ name: UnsafeRawBufferPointer, _ exts: Set<[UInt8]>) -> Bool {
        guard let dot = name.lastIndex(of: UInt8(ascii: ".")), dot > 0 else { return false }
        let ext = name[(dot + 1)...].map { ($0 >= 65 && $0 <= 90) ? $0 | 0x20 : $0 }
        return exts.contains(ext)
    }
}
