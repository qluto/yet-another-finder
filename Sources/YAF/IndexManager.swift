import Foundation
import Synchronization
import YAFCore

/// Owns the background index for the folder being browsed. Navigating into a
/// subfolder reuses the existing index (search is scoped by path prefix), so
/// drilling down never re-walks the disk.
///
/// The index is kept current with FSEvents: changed folders are re-read and patched in
/// (`IndexUpdater`) instead of re-walking everything. Changes during the initial walk are
/// held back and applied once it completes.
@MainActor
final class IndexManager {
    private(set) var index: FileIndex?
    /// Per-folder aggregates, built once the walk completes (nil until then).
    private(set) var table: FolderTable?
    private var cancel = CancelToken()
    private var includeHidden = false
    private var timer: Timer?
    private var watcher: FSEventWatcher?
    private var session: UpdateSession?
    private var tableBuilding = false
    private var tableDirty = false
    /// Index updates are published (table rebuild, stats, search rerun) at most this often, so a
    /// file growing under the root doesn't keep the CPU busy. The listing refresh is not throttled.
    static let publishInterval: TimeInterval = 1.0
    private var lastPublish = Date.distantPast
    private var publishScheduled = false
    /// FolderTable builds started (tests: bounded under sustained change).
    private(set) var tableBuildsForTesting = 0
    /// Closed window: never start walking or watching again (a late paste callback may navigate).
    private var isShutDown = false
    /// Index content changed (walk progress, or an update was applied).
    var onProgress: (() -> Void)?
    /// The folder being shown (see `focus`) changed on disk: re-read its listing.
    var onFocusChanged: (() -> Void)?
    /// Where events and updates run (one at a time).
    private let queue = DispatchQueue(label: "yaf.index.update", qos: .utility)
    /// Last applied update, for tests and diagnostics.
    private(set) var lastUpdate: IndexUpdateResult?

    /// Returns the relative scope of `path` inside the active index, starting a new walk if needed.
    @discardableResult
    func ensure(for path: String, includeHidden hidden: Bool) -> String {
        guard !isShutDown else { return "" }
        if let idx = index, hidden == includeHidden, let scope = Self.scope(of: path, under: idx.root) {
            session?.focus.withLock { $0 = IndexUpdater.key(scope) }
            return scope
        }
        stop()
        let token = CancelToken()
        cancel = token
        includeHidden = hidden
        let idx = FileIndex(root: path)
        index = idx
        table = nil
        let opts = WalkOptions(includeHidden: hidden)
        let s = UpdateSession(index: idx, options: opts)
        session = s
        // Watch before walking: anything that changes during the walk is replayed afterwards.
        watcher = FSEventWatcher(root: path, queue: queue) { [weak self] events in
            s.received(events) { focusChanged, rootChanged, result in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { self?.delivered(idx, focusChanged, rootChanged, result) }
                }
            }
        }
        DispatchQueue.global(qos: .userInitiated).async {
            ParallelWalker.walk(index: idx, options: opts, cancel: token)
        }
        timer?.invalidate()
        // Coalesced progress ticks: results stream into an open search ~10×/s while walking.
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick(idx) }
        }
        return ""
    }

    private func tick(_ idx: FileIndex) {
        guard index === idx else { return }
        let snap = idx.snapshot()
        onProgress?()
        if snap.complete {
            timer?.invalidate(); timer = nil
            rebuildTable(idx)
            // Now updates can be applied (including whatever changed during the walk).
            let s = session
            queue.async {
                s?.walkFinished { result in
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated { [weak self] in self?.delivered(idx, false, false, result) }
                    }
                }
            }
        }
    }

    private func delivered(_ idx: FileIndex, _ focusChanged: Bool, _ rootChanged: Bool, _ result: IndexUpdateResult?) {
        guard index === idx else { return }
        if rootChanged {
            // The root itself moved or vanished: start over.
            let root = idx.root, hidden = includeHidden
            let focus = session?.focus.withLock { $0 } ?? ""
            stop()
            index = nil
            ensure(for: root, includeHidden: hidden)
            session?.focus.withLock { $0 = focus }
            onProgress?()
            onFocusChanged?()
            return
        }
        if let result {
            lastUpdate = result
            if result.changed { publish(idx) }
        }
        if focusChanged { onFocusChanged?() }
    }

    /// Leading edge right away, then at most one trailing publish per interval.
    private func publish(_ idx: FileIndex) {
        let since = Date().timeIntervalSince(lastPublish)
        if since >= Self.publishInterval {
            lastPublish = Date()
            rebuildTable(idx)
            onProgress?()
        } else if !publishScheduled {
            publishScheduled = true
            DispatchQueue.main.asyncAfter(deadline: .now() + (Self.publishInterval - since)) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.publishScheduled = false
                    guard self.index === idx else { return }
                    self.lastPublish = Date()
                    self.rebuildTable(idx)
                    self.onProgress?()
                }
            }
        }
    }

    /// One pass over the finished index; afterwards per-folder stats are table lookups.
    /// Coalesced: at most one build in flight, one more queued if the index changed meanwhile.
    private func rebuildTable(_ idx: FileIndex) {
        if tableBuilding { tableDirty = true; return }
        tableBuilding = true
        tableBuildsForTesting += 1
        let snap = idx.snapshot()
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let built = FolderTable.build(snap)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.tableBuilding = false
                    let dirty = self.tableDirty
                    self.tableDirty = false
                    guard let current = self.index else { return }
                    if current === idx {
                        self.table = built
                        self.onProgress?()
                    }
                    // Changed (or replaced: a new index finished while this one built) meanwhile.
                    if dirty || current !== idx, current.snapshot().complete { self.rebuildTable(current) }
                }
            }
        }
    }

    /// YAF changed files itself: patch those folders in now instead of waiting for FSEvents
    /// (whose echo then finds nothing new).
    func refresh(folders: Set<String>) {
        guard let idx = index, let s = session else { return }
        let changes = folders.compactMap { Self.scope(of: $0, under: idx.root) }.map { IndexChange(relPath: $0) }
        guard !changes.isEmpty else { return }
        queue.async {
            s.apply(changes) { result in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { [weak self] in self?.delivered(idx, false, false, result) }
                }
            }
        }
    }

    /// Waits until queued updates have run (tests).
    func drainForTesting() { queue.sync {} }

    /// The window is closing: stop watching and walking now (deallocation may come later).
    func shutdown() {
        isShutDown = true
        stop()
        index = nil
        table = nil
    }

    private func stop() {
        cancel.cancel()
        timer?.invalidate(); timer = nil
        watcher?.stop(); watcher = nil
        session?.cancelled.withLock { $0 = true }
        session = nil
        tableDirty = false
        publishScheduled = false
        lastPublish = .distantPast
    }

    static func scope(of path: String, under root: String) -> String? {
        if path == root { return "" }
        let prefix = root == "/" ? "/" : root + "/"
        guard path.hasPrefix(prefix) else { return nil }
        return String(path.dropFirst(prefix.count))
    }
}

/// State for one index's updates. Everything except `focus` / `cancelled` is touched only on
/// the IndexManager's serial queue.
private final class UpdateSession: @unchecked Sendable {
    let index: FileIndex
    let options: WalkOptions
    private var updater: IndexUpdater?
    private var pending: [IndexChange] = []
    private var walkDone = false
    /// NFC scope of the folder on screen ("" = root).
    let focus = Mutex("")
    let cancelled = Mutex(false)

    init(index: FileIndex, options: WalkOptions) {
        self.index = index; self.options = options
    }

    typealias Deliver = (_ focusChanged: Bool, _ rootChanged: Bool, _ result: IndexUpdateResult?) -> Void

    func received(_ events: [FSEventWatcher.Event], deliver: Deliver) {
        guard !cancelled.withLock({ $0 }) else { return }
        if events.contains(where: \.rootChanged) { deliver(false, true, nil); return }
        let focus = self.focus.withLock { $0 }
        // The on-screen folder is checked against the raw events: it may be one the index
        // skips (hidden, node_modules…), whose listing still changed.
        let focusChanged = events.contains { e in
            let k = IndexUpdater.key(e.relPath)
            return k == focus || (e.mustScanSubdirs && (k.isEmpty || focus.hasPrefix(k + "/")))
        }
        let changes = events.map { IndexChange(relPath: $0.relPath, recursive: $0.mustScanSubdirs) }
        if walkDone {
            deliver(focusChanged, false, run(changes))
        } else {
            pending += changes
            if focusChanged { deliver(true, false, nil) }
        }
    }

    func walkFinished(deliver: (IndexUpdateResult?) -> Void) {
        guard !walkDone, !cancelled.withLock({ $0 }) else { return }
        walkDone = true
        updater = IndexUpdater(index: index, options: options)
        let p = pending
        pending = []
        if !p.isEmpty { deliver(run(p)) }
    }

    func apply(_ changes: [IndexChange], deliver: (IndexUpdateResult?) -> Void) {
        guard !cancelled.withLock({ $0 }) else { return }
        if walkDone { deliver(run(changes)) } else { pending += changes }
    }

    private func run(_ changes: [IndexChange]) -> IndexUpdateResult? {
        guard let updater, !changes.isEmpty else { return nil }
        // Cheap filter first: most events (caches, .git, node_modules…) are outside the index.
        let relevant = changes.filter { $0.recursive || updater.isIndexedFolder($0.relPath) || $0.relPath.isEmpty }
        guard !relevant.isEmpty else { return nil }
        return updater.apply(relevant)
    }
}
