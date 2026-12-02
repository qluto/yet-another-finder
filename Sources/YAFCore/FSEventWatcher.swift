import CoreServices
import Darwin
import Foundation

/// Directory-level FSEvents for one folder tree. Paths are reported relative to the watched
/// root, in the spelling found on disk, whatever symlinks the root's path goes through
/// (`/var/…` is reported by FSEvents as `/private/var/…`).
public final class FSEventWatcher: @unchecked Sendable {
    public struct Event: Sendable, Equatable {
        /// Relative to the watched root ("" = the root itself).
        public var relPath: String
        /// Changes below it may have been coalesced or dropped: rescan the subtree.
        public var mustScanSubdirs: Bool
        /// The root itself was moved, deleted or replaced.
        public var rootChanged: Bool
    }

    /// One callback's worth of events.
    public struct Batch: Sendable {
        public var events: [Event]
        /// Highest event id in this callback: once these events are applied, a later stream can
        /// resume from here (`sinceWhen`) without missing anything.
        public var lastEventId: UInt64
        /// The replay of past events (a stream started with `sinceWhen`) is complete.
        public var historyDone: Bool
    }

    /// The id a stream started now would begin after (capture it before reading the disk).
    public static var currentEventId: UInt64 { FSEventsGetCurrentEventId() }

    public let root: String
    private let realRoot: String
    private var stream: FSEventStreamRef?
    private let queue: DispatchQueue
    /// What the callback needs. The stream holds it (+1) independently of the watcher, and it is
    /// released on the stream's serial queue after invalidation, behind any callback in flight.
    private final class Box {
        let realRoot: String
        let handler: @Sendable (Batch) -> Void
        init(realRoot: String, handler: @escaping @Sendable (Batch) -> Void) { self.realRoot = realRoot; self.handler = handler }
    }
    private let box: Unmanaged<Box>

    /// Starts watching. `handler` runs on `queue` with each coalesced batch (`latency` seconds).
    /// - Parameter sinceWhen: nil = from now. An event id saved earlier first replays everything
    ///   that changed under `root` since then (the volume keeps that history), ending with a
    ///   batch whose `historyDone` is set.
    public init?(root: String, latency: Double = 0.3, sinceWhen: UInt64? = nil, queue: DispatchQueue,
                 handler: @escaping @Sendable (Batch) -> Void) {
        self.root = root
        var buf = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
        guard let real = realpath(root, &buf) else { return nil }
        realRoot = String(cString: real)
        self.queue = queue
        box = Unmanaged.passRetained(Box(realRoot: realRoot, handler: handler))
        var ctx = FSEventStreamContext(version: 0, info: box.toOpaque(), retain: nil, release: nil, copyDescription: nil)
        let flags = UInt32(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagWatchRoot)
        guard let s = FSEventStreamCreate(nil, Self.callback, &ctx, [realRoot] as CFArray,
                                          sinceWhen ?? FSEventStreamEventId(kFSEventStreamEventIdSinceNow), latency, flags) else {
            box.release()
            return nil
        }
        stream = s
        FSEventStreamSetDispatchQueue(s, queue)
        guard FSEventStreamStart(s) else { stop(); return nil }
    }

    /// Stops delivery. Safe to call more than once and from any thread; also done on deinit.
    public func stop() {
        guard let s = stream else { return }
        stream = nil
        FSEventStreamStop(s)
        FSEventStreamInvalidate(s)
        FSEventStreamRelease(s)
        let b = box
        queue.async { b.release() }
    }

    deinit { stop() }

    private static let callback: FSEventStreamCallback = { _, info, count, paths, flags, ids in
        guard let info else { return }
        let box = Unmanaged<Box>.fromOpaque(info).takeUnretainedValue()
        let list = unsafeBitCast(paths, to: NSArray.self) as? [String] ?? []
        var events: [Event] = []
        var lastId: UInt64 = 0
        var historyDone = false
        for i in 0..<min(count, list.count) {
            let f = Int(flags[i])
            lastId = max(lastId, ids[i])
            // Marker after the replayed history, not a change.
            if f & kFSEventStreamEventFlagHistoryDone != 0 { historyDone = true; continue }
            // Ids started over: the id we resumed from means nothing now, anything may have changed.
            if f & kFSEventStreamEventFlagEventIdsWrapped != 0 {
                events.append(Event(relPath: "", mustScanSubdirs: true, rootChanged: false)); continue
            }
            let rootChanged = f & kFSEventStreamEventFlagRootChanged != 0
            let dropped = f & (kFSEventStreamEventFlagUserDropped | kFSEventStreamEventFlagKernelDropped) != 0
            let scan = f & kFSEventStreamEventFlagMustScanSubDirs != 0 || dropped
            if rootChanged { events.append(Event(relPath: "", mustScanSubdirs: true, rootChanged: true)); continue }
            guard let rel = relative(list[i], to: box.realRoot) else {
                // Dropped events can come with a path above the root: everything may have changed.
                if dropped { events.append(Event(relPath: "", mustScanSubdirs: true, rootChanged: false)) }
                continue
            }
            events.append(Event(relPath: rel, mustScanSubdirs: scan, rootChanged: false))
        }
        if !events.isEmpty || historyDone {
            box.handler(Batch(events: events, lastEventId: lastId, historyDone: historyDone))
        }
    }

    static func relative(_ path: String, to realRoot: String) -> String? {
        var p = Substring(path)
        while p.count > 1 && p.hasSuffix("/") { p = p.dropLast() }
        if p == realRoot { return "" }
        let prefix = realRoot == "/" ? "/" : realRoot + "/"
        guard p.hasPrefix(prefix) else { return nil }
        return String(p.dropFirst(prefix.count))
    }
}
