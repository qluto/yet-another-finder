import Foundation
import Synchronization
import YAFCore

/// Every index in memory, shared between windows, plus the saved ones on disk.
@MainActor
final class IndexPool {
    static let shared = IndexPool()

    /// Where indexes are saved; nil = nothing is saved or loaded. Self-tests never touch the
    /// user's cache unless they point this at a folder of their own.
    var store: IndexStore? {
        didSet { catalog = nil }
    }
    /// Referenced by a window, or idle (see below).
    private var live: [SharedIndex] = []
    /// Indexes no window uses any more, kept briefly so stepping out of a tree and back
    /// (`l` into node_modules, `h` back) neither re-walks nor reloads.
    private var idle: [(index: SharedIndex, timer: Timer)] = []
    static let idleLimit = 1
    static let idleSeconds: TimeInterval = 30
    /// Updated by AppDelegate; defaults true so headless self-tests stay active.
    var appIsActive = true
    /// Headers of the saved indexes (read lazily, dropped whenever a file is written or removed).
    private var catalog: [IndexStore.Header]?

    private(set) var walksStartedForTesting = 0
    private(set) var loadsForTesting = 0
    var liveCountForTesting: Int { live.count }

    private init() {
        let testing = CommandLine.arguments.contains { $0.hasPrefix("--selftest") || $0 == "--render-file" }
        store = testing ? nil : .appDefault
        if let store {
            // Keep the saved indexes bounded, deferred off the launch path.
            DispatchQueue.global(qos: .background).asyncAfter(deadline: .now() + 5) {
                IndexStore.removeOldFormats()
                store.prune()
            }
        }
    }

    /// The index to use for `path`: `current` if its walk reaches the folder, else the nearest
    /// one in memory that does, else a saved one, else a new walk rooted at `path`.
    ///
    /// A window that has no index yet only takes the index saved for exactly this folder:
    /// opening a small project must not load the whole home folder's index just because one was
    /// saved. A window leaving its index (going up, or out of a skipped folder) takes the
    /// nearest saved ancestor, so the way up never waits for a walk that was already done once.
    func acquire(path: String, options: WalkOptions, current: SharedIndex?) -> SharedIndex {
        let key = options.key
        func covers(_ root: String) -> Bool { IndexCoverage.covers(root: root, path: path, options: options) }
        if let current, current.optionsKey == key, live.contains(where: { $0 === current }), covers(current.root) { return current }
        let pooled = live.filter { $0.optionsKey == key && Self.isAncestor($0.root, of: path) }
            .sorted { $0.root.utf8.count > $1.root.utf8.count }
        if let hit = pooled.first(where: { covers($0.root) }) { return hit }
        if let store {
            let headers = catalog ?? store.catalog()
            catalog = headers
            for h in IndexStore.candidates(in: headers, covering: path, optionsKey: key) where current != nil || h.root == path {
                // Same event history as when it was saved? (Otherwise it can't be brought up to date.)
                guard IndexStore.volumeUUID(of: h.root)?.uuid == h.volumeUUID, covers(h.root) else { continue }
                return make(root: h.root, options: options, resume: h)
            }
        }
        return make(root: path, options: options, resume: nil)
    }

    private func make(root: String, options: WalkOptions, resume: IndexStore.Header?) -> SharedIndex {
        let s = SharedIndex(root: root, options: options, resume: resume)
        live.append(s)
        return s
    }

    static func isAncestor(_ root: String, of path: String) -> Bool {
        root == path || path.hasPrefix(root == "/" ? "/" : root + "/")
    }

    /// A window started using `s` (possibly an idle one: it stays).
    func retained(_ s: SharedIndex) {
        if let i = idle.firstIndex(where: { $0.index === s }) {
            idle[i].timer.invalidate()
            idle.remove(at: i)
        }
    }

    /// No window uses `s` any more.
    func released(_ s: SharedIndex) {
        guard live.contains(where: { $0 === s }), !idle.contains(where: { $0.index === s }) else { return }
        let timer = Timer.scheduledTimer(withTimeInterval: Self.idleSeconds, repeats: false) { [weak self, weak s] _ in
            MainActor.assumeIsolated { if let s { self?.drop(s) } }
        }
        idle.append((s, timer))
        while idle.count > Self.idleLimit { drop(idle[0].index) }
    }

    private func drop(_ s: SharedIndex) {
        if let i = idle.firstIndex(where: { $0.index === s }) {
            idle[i].timer.invalidate()
            idle.remove(at: i)
        }
        live.removeAll { $0 === s }
        s.teardown()
    }

    /// The app is quitting: write out whatever changed since the last save (blocks until done).
    func flush() {
        for s in live { s.saveNow() }
        catalog = nil
    }

    /// Reclaims memory when the app is idle in the background or under memory pressure.
    func trimForIdle(dropIdle: Bool, dropTables: Bool, remapDrifted: Bool) {
        if dropIdle {
            for s in idle.map(\.index) { drop(s) }
        }
        for s in live {
            if dropTables && !s.hasVisibleClient { s.dropTable() }
            if remapDrifted { s.remapIfDrifted() }
        }
    }

    func catalogChanged() { catalog = nil }
    func noteWalkStarted() { walksStartedForTesting += 1 }
    func noteLoaded() { loadsForTesting += 1 }

    /// Tests: forget every index no window uses (saving the changed ones first).
    func dropIdleForTesting() {
        for s in idle.map(\.index) { s.saveNow(); drop(s) }
    }
}

/// One index and everything that keeps it current: the walk (or the load from disk), the
/// FSEvents stream, the incremental updater, and the per-folder table. Used by any number of
/// windows (`IndexManager`s); each has its own focus folder.
@MainActor
final class SharedIndex {
    let root: String
    let options: WalkOptions
    let optionsKey: String
    private(set) var index: FileIndex
    /// Per-folder aggregates, built once the walk completes (nil until then or while dormant).
    private(set) var table: FolderTable?
    private(set) var lastUpdate: IndexUpdateResult?
    private(set) var tableBuilds = 0

    private struct Client { weak var manager: IndexManager?; var isVisible: Bool }
    private var clients: [ObjectIdentifier: Client] = [:]
    private var cancel = CancelToken()
    private var timer: Timer?
    private var watcher: FSEventWatcher?
    private var session: UpdateSession?
    private var tableBuilding = false
    private var tableDirty = false
    private var tableStale = false
    private var stopped = false
    /// Index updates are published (table rebuild, stats, search rerun) at most once per
    /// `publishInterval`, so a file growing under the root doesn't keep the CPU busy. The listing
    /// refresh is not throttled.
    static let minPublishInterval: TimeInterval = 1.0
    /// The interval grows with the cost of the last table build (a whole-disk index takes a few
    /// hundred ms): keeping the table current then costs at most 1/this of one core.
    static let buildCostFactor: Double = 5
    private var publishInterval: TimeInterval {
        let base = table?.buildSeconds ?? 0
        if IndexPool.shared.appIsActive {
            return max(Self.minPublishInterval, Self.buildCostFactor * base)
        }
        // Visible in background behind another app: gentler cadence to keep idle CPU minimal.
        return max(4.0, 10.0 * base)
    }
    private var lastPublish = Date.distantPast
    private var publishScheduled = false
    /// Where events, updates and saves run (one at a time).
    private let queue = DispatchQueue(label: "yaf.index.update", qos: .utility)

    var hasVisibleClient: Bool {
        clients.values.contains { $0.manager != nil && $0.isVisible }
    }

    init(root: String, options: WalkOptions, resume: IndexStore.Header?) {
        self.root = root
        self.options = options
        optionsKey = options.key
        index = FileIndex(root: root)
        start(resume: resume, focuses: [:])
    }

    // MARK: Clients

    func add(_ m: IndexManager, visible: Bool = true) {
        let wasVisible = hasVisibleClient
        clients[ObjectIdentifier(m)] = Client(manager: m, isVisible: visible)
        IndexPool.shared.retained(self)
        updateVisibilityState(wasVisible: wasVisible)
    }

    func remove(_ m: IndexManager) {
        let wasVisible = hasVisibleClient
        let id = ObjectIdentifier(m)
        clients[id] = nil
        session?.focuses.withLock { $0[id] = nil }
        if clients.isEmpty {
            dropTable()
            IndexPool.shared.released(self)
        }
        updateVisibilityState(wasVisible: wasVisible)
    }

    func setVisible(_ m: IndexManager, _ visible: Bool) {
        let wasVisible = hasVisibleClient
        clients[ObjectIdentifier(m)]?.isVisible = visible
        updateVisibilityState(wasVisible: wasVisible)
    }

    private func updateVisibilityState(wasVisible: Bool) {
        let nowVisible = hasVisibleClient
        session?.paused.withLock { $0 = !nowVisible }
        if !wasVisible && nowVisible && !stopped {
            let idx = index
            if let s = session {
                queue.async {
                    s.flushPaused { result in
                        DispatchQueue.main.async {
                            MainActor.assumeIsolated { [weak self] in
                                guard let self else { return }
                                if let result { self.delivered(idx, [], false, result, false) }
                                if self.index === idx, !self.stopped, self.hasVisibleClient,
                                   (self.table == nil || self.tableStale), idx.snapshot().complete {
                                    self.tableStale = false
                                    self.rebuildTable(idx)
                                }
                            }
                        }
                    }
                }
            } else if (table == nil || tableStale) && idx.snapshot().complete {
                tableStale = false
                rebuildTable(idx)
            }
        }
    }

    func dropTable() {
        guard table != nil else { return }
        table = nil
        tableStale = true
    }

    /// Periodically re-maps chunks that drifted into anonymous dirty RAM due to FSEvents updates.
    func remapIfDrifted() {
        guard !stopped, let s = session else { return }
        let idx = index
        queue.async {
            s.remapIfDrifted { saved, mapped in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { [weak self] in
                        if saved { IndexPool.shared.catalogChanged() }
                        guard let self, self.index === idx, !self.stopped, mapped else { return }
                        if self.hasVisibleClient {
                            if self.table != nil { self.rebuildTable(idx) }
                        } else {
                            self.dropTable()
                        }
                    }
                }
            }
        }
    }

    func setFocus(_ m: IndexManager, scope: String) {
        let key = IndexUpdater.key(scope)
        session?.focuses.withLock { $0[ObjectIdentifier(m)] = key }
    }

    private func notifyProgress() {
        for c in clients.values where c.isVisible { c.manager?.onProgress?() }
    }

    // MARK: Start: load from disk, or walk

    private func start(resume: IndexStore.Header?, focuses: [ObjectIdentifier: String]) {
        let idx = FileIndex(root: root)
        index = idx
        table = nil
        tableStale = false
        let token = CancelToken()
        cancel = token
        let store = IndexPool.shared.store
        // A fresh walk is current as of "now" (changes during it are replayed afterwards); a
        // loaded index is current as of the id it was saved with.
        let s = UpdateSession(index: idx, options: options, store: store,
                              eventId: resume?.lastEventId ?? FSEventWatcher.currentEventId, focuses: focuses)
        s.paused.withLock { $0 = !clients.isEmpty && !hasVisibleClient }
        session = s
        // Watch before reading the disk: anything that changes meanwhile is replayed afterwards.
        // For a saved index the stream starts at its event id, so what changed while YAF was not
        // running comes first.
        watcher = FSEventWatcher(root: root, sinceWhen: resume?.lastEventId, queue: queue) { [weak self] batch in
            s.received(batch) { clients, rootChanged, result, saved in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { self?.delivered(idx, clients, rootChanged, result, saved) }
                }
            }
        }
        if resume == nil { IndexPool.shared.noteWalkStarted() }
        let options = self.options
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var loaded = false
            if resume != nil, let store { loaded = store.restore(into: idx, options: options) != nil }
            if !loaded {
                if resume != nil { DispatchQueue.main.async { MainActor.assumeIsolated { IndexPool.shared.noteWalkStarted() } } }
                ParallelWalker.walk(index: idx, options: options, cancel: token)
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.finished(idx, loaded: loaded) }
            }
        }
        timer?.invalidate()
        // Coalesced progress ticks: results stream into an open search ~10×/s while walking.
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.index === idx, !self.stopped else { return }
                self.notifyProgress()
            }
        }
    }

    /// The walk (or the load) is done: build the table and start applying updates, beginning
    /// with whatever changed in the meantime.
    private func finished(_ idx: FileIndex, loaded: Bool) {
        guard index === idx, !stopped else { return }
        timer?.invalidate(); timer = nil
        if loaded { IndexPool.shared.noteLoaded() }
        notifyProgress()
        // When a fresh walk is about to be saved and mapped (~30ms), wait to build the table
        // once on the mapped chunks instead of building it twice and doubling peak memory.
        let store = IndexPool.shared.store
        let willSave = !loaded && store != nil && idx.snapshot().entryCount >= (store?.minEntries ?? Int.max)
        if !willSave {
            if hasVisibleClient { rebuildTable(idx) } else { tableStale = true }
        }
        let s = session
        queue.async {
            s?.walkFinished(loaded: loaded) { result, saved, mapped in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { [weak self] in
                        guard let self else { return }
                        self.delivered(idx, [], false, result, saved)
                        guard self.index === idx, !self.stopped else { return }
                        if !self.hasVisibleClient {
                            self.dropTable()
                        } else if mapped || self.table == nil {
                            self.rebuildTable(idx)
                        }
                    }
                }
            }
        }
    }

    private func delivered(_ idx: FileIndex, _ focusChanged: [ObjectIdentifier], _ rootChanged: Bool,
                           _ result: IndexUpdateResult?, _ saved: Bool) {
        if saved { IndexPool.shared.catalogChanged() }
        guard index === idx, !stopped else { return }
        if rootChanged {
            // The root itself moved or vanished: start over (and forget the saved copy).
            let focuses = session?.focuses.withLock { $0 } ?? [:]
            stopWork()
            IndexPool.shared.store?.remove(root: root, options: options)
            IndexPool.shared.catalogChanged()
            start(resume: nil, focuses: focuses)
            for c in clients.values {
                c.manager?.onProgress?()
                c.manager?.onFocusChanged?()
            }
            return
        }
        if let result {
            lastUpdate = result
            if result.changed { publish(idx) }
        }
        for id in focusChanged { clients[id]?.manager?.onFocusChanged?() }
    }

    // MARK: Publishing

    /// Leading edge right away, then at most one trailing publish per interval.
    private func publish(_ idx: FileIndex) {
        guard hasVisibleClient else {
            tableStale = true
            return
        }
        let since = Date().timeIntervalSince(lastPublish)
        let interval = publishInterval
        if since >= interval {
            lastPublish = Date()
            rebuildTable(idx)
            notifyProgress()
        } else if !publishScheduled {
            publishScheduled = true
            DispatchQueue.main.asyncAfter(deadline: .now() + (interval - since)) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.publishScheduled = false
                    guard self.index === idx, !self.stopped else { return }
                    guard self.hasVisibleClient else { self.tableStale = true; return }
                    self.lastPublish = Date()
                    self.rebuildTable(idx)
                    self.notifyProgress()
                }
            }
        }
    }

    /// One pass over the finished index; afterwards per-folder stats are table lookups.
    /// Coalesced: at most one build in flight, one more queued if the index changed meanwhile.
    private func rebuildTable(_ idx: FileIndex) {
        if tableBuilding { tableDirty = true; return }
        tableBuilding = true
        tableStale = false
        tableBuilds += 1
        let snap = idx.snapshot()
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let built = FolderTable.build(snap)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.tableBuilding = false
                    let dirty = self.tableDirty
                    self.tableDirty = false
                    guard !self.stopped else { return }
                    let current = self.index
                    if current === idx {
                        if self.hasVisibleClient {
                            self.table = built
                            self.notifyProgress()
                        } else {
                            self.table = nil
                            self.tableStale = true
                        }
                    }
                    // Replaced meanwhile (a restarted index finished while this one built): build now.
                    // Changed meanwhile: through the throttle, or a build longer than the interval
                    // would start the next one right away, again and again.
                    if current !== idx, current.snapshot().complete, self.hasVisibleClient {
                        self.rebuildTable(current)
                    } else if dirty {
                        self.publish(current)
                    }
                }
            }
        }
    }

    // MARK: Updates from YAF itself, saving, teardown

    func refresh(folders: Set<String>) {
        guard !stopped, let s = session else { return }
        let idx = index
        let changes = folders.compactMap { IndexManager.scope(of: $0, under: root) }.map { IndexChange(relPath: $0) }
        guard !changes.isEmpty else { return }
        queue.async {
            s.apply(changes) { result in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { [weak self] in self?.delivered(idx, [], false, result, false) }
                }
            }
        }
    }

    func drainForTesting() { queue.sync {} }

    /// Writes the index out now if it changed since the last save (blocks: app termination, tests).
    func saveNow() {
        guard let s = session else { return }
        queue.sync { _ = s.saveIfDirty() }
    }

    /// Dropped from the pool: save what changed (in the background) and stop everything.
    func teardown() {
        guard !stopped else { return }
        let s = session
        stopWork()
        table = nil
        stopped = true
        queue.async {
            if s?.saveIfDirty() == true {
                DispatchQueue.main.async { MainActor.assumeIsolated { IndexPool.shared.catalogChanged() } }
            }
        }
    }

    private func stopWork() {
        cancel.cancel()
        timer?.invalidate(); timer = nil
        watcher?.stop(); watcher = nil
        session?.cancelled.withLock { $0 = true }
        session = nil
        tableDirty = false
        tableStale = false
        publishScheduled = false
        lastPublish = .distantPast
    }
}

/// State for one index's updates. Everything except `focuses` / `cancelled` / `paused` is touched
/// only on the SharedIndex's serial queue.
private final class UpdateSession: @unchecked Sendable {
    let index: FileIndex
    let options: WalkOptions
    let store: IndexStore?
    private var updater: IndexUpdater?
    private var pending: [IndexChange] = []
    private var walkDone = false
    /// Coalesced changes buffered while no window showing this index is visible.
    private var pausedChanges: [String: Bool] = [:]
    private var pausedEventId: UInt64 = 0
    /// Every FSEvents change up to this id is in the index (saved with it, to resume from).
    private var eventId: UInt64
    /// Highest id among the events held in `pending`.
    private var pendingEventId: UInt64 = 0
    /// Differs from what is on disk.
    private var dirty = false
    /// How many mutating updates ran since the chunks were last mapped from disk.
    private var dirtyUpdates = 0
    /// Window → NFC scope of the folder it shows ("" = root).
    let focuses: Mutex<[ObjectIdentifier: String]>
    let cancelled = Mutex(false)
    let paused = Mutex(false)

    init(index: FileIndex, options: WalkOptions, store: IndexStore?, eventId: UInt64, focuses: [ObjectIdentifier: String]) {
        self.index = index; self.options = options; self.store = store; self.eventId = eventId
        self.focuses = Mutex(focuses)
    }

    typealias Deliver = (_ focusChanged: [ObjectIdentifier], _ rootChanged: Bool, _ result: IndexUpdateResult?, _ saved: Bool) -> Void

    func received(_ batch: FSEventWatcher.Batch, deliver: Deliver) {
        guard !cancelled.withLock({ $0 }) else { return }
        let events = batch.events
        if events.contains(where: \.rootChanged) { deliver([], true, nil, false); return }
        // Each window's folder is checked against the raw events: it may be one the index
        // skips (hidden, node_modules…), whose listing still changed.
        let keys = events.map { (IndexUpdater.key($0.relPath), $0.mustScanSubdirs) }
        let hit = focuses.withLock { $0 }.filter { _, focus in
            keys.contains { k, scan in k == focus || (scan && (k.isEmpty || focus.hasPrefix(k + "/"))) }
        }.map(\.key)
        let changes = events.map { IndexChange(relPath: $0.relPath, recursive: $0.mustScanSubdirs) }
        guard walkDone else {
            pending += changes
            pendingEventId = max(pendingEventId, batch.lastEventId)
            if !hit.isEmpty { deliver(hit, false, nil, false) }
            return
        }
        // No visible window is watching this index: coalesce events without touching the disk
        // or dirtying mmap'd chunks until a window comes back on screen.
        if paused.withLock({ $0 }) {
            for c in changes {
                if pausedChanges[""] == true { break }
                if c.relPath.isEmpty && c.recursive {
                    pausedChanges = ["": true]
                    break
                }
                pausedChanges[c.relPath] = (pausedChanges[c.relPath] ?? false) || c.recursive
                if pausedChanges.count > 2048 {
                    pausedChanges = ["": true]
                    break
                }
            }
            pausedEventId = max(pausedEventId, batch.lastEventId)
            if !hit.isEmpty { deliver(hit, false, nil, false) }
            return
        }
        let result = run(changes)
        eventId = max(eventId, batch.lastEventId)
        if result?.changed == true { dirty = true; dirtyUpdates += 1 }
        if result != nil || !hit.isEmpty { deliver(hit, false, result, false) }
    }

    func flushPaused(deliver: (IndexUpdateResult?) -> Void) {
        guard walkDone, !cancelled.withLock({ $0 }) else { deliver(nil); return }
        guard !pausedChanges.isEmpty else {
            eventId = max(eventId, pausedEventId)
            pausedEventId = 0
            deliver(nil)
            return
        }
        let changes = pausedChanges.map { IndexChange(relPath: $0.key, recursive: $0.value) }
        pausedChanges.removeAll(keepingCapacity: false)
        let eid = pausedEventId
        pausedEventId = 0
        let result = run(changes)
        eventId = max(eventId, eid)
        if result?.changed == true { dirty = true; dirtyUpdates += 1 }
        deliver(result)
    }

    func walkFinished(loaded: Bool, deliver: (IndexUpdateResult?, _ saved: Bool, _ mapped: Bool) -> Void) {
        guard !walkDone, !cancelled.withLock({ $0 }) else { return }
        walkDone = true
        updater = IndexUpdater(index: index, options: options)
        let p = pending
        pending = []
        let result = p.isEmpty ? nil : run(p)
        eventId = max(eventId, pendingEventId)
        if !loaded || result?.changed == true { dirty = true }
        // A fresh walk is saved right away. A loaded index is not written again until the window
        // lets go of it or the app quits: the copy on disk is only further behind, never wrong
        // (the next launch replays from its event id), and each save rewrites the whole file.
        let saved = !loaded && saveIfDirty()
        // Read the saved copy back, mapped: the walk's chunks can leave memory (as after a load).
        var mapped = false
        if saved, let store, let chunks = store.load(root: index.root, options: options)?.chunks {
            mapped = updater?.useSaved(chunks) ?? false
            if mapped { dirtyUpdates = 0 }
        }
        deliver(result, saved, mapped)
    }

    func apply(_ changes: [IndexChange], deliver: (IndexUpdateResult?) -> Void) {
        guard !cancelled.withLock({ $0 }) else { return }
        guard walkDone else { pending += changes; return }
        let result = run(changes)
        if result?.changed == true { dirty = true; dirtyUpdates += 1 }
        deliver(result)
    }

    /// Saves and swaps back to clean mapped pages once enough chunks have been dirtied by updates.
    func remapIfDrifted(minUpdates: Int = 16, deliver: (_ saved: Bool, _ mapped: Bool) -> Void) {
        guard walkDone, !cancelled.withLock({ $0 }), dirty, dirtyUpdates >= minUpdates, let store else {
            deliver(false, false)
            return
        }
        guard saveIfDirty() else { deliver(false, false); return }
        var mapped = false
        if let chunks = store.load(root: index.root, options: options)?.chunks {
            mapped = updater?.useSaved(chunks) ?? false
        }
        if mapped { dirtyUpdates = 0 }
        deliver(true, mapped)
    }

    /// Writes the index and the event id it is current as of. Runs on the update queue, so the
    /// two always belong together. Still works after `cancelled` (the last save on teardown).
    func saveIfDirty() -> Bool {
        guard walkDone, dirty, let store else { return false }
        dirty = false
        return store.save(index.snapshot(), root: index.root, options: options, lastEventId: eventId)
    }

    private func run(_ changes: [IndexChange]) -> IndexUpdateResult? {
        guard let updater, !changes.isEmpty else { return nil }
        // Cheap filter first: most events (caches, .git, node_modules…) are outside the index.
        let relevant = changes.filter { $0.recursive || updater.isIndexedFolder($0.relPath) || $0.relPath.isEmpty }
        guard !relevant.isEmpty else { return nil }
        return updater.apply(relevant)
    }
}
