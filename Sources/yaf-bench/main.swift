import Foundation
import YAFCore

// Usage: yaf-bench <dir> [--hidden] [--queries a,b,c]
//        yaf-bench --thumbs <workdir>
if let i = CommandLine.arguments.firstIndex(of: "--find-tile-folders") {
    // Lists folders under <dir> that YAF would show as photo tiles (read-only).
    let root = (CommandLine.arguments[i + 1] as NSString).expandingTildeInPath
    let index = FileIndex(root: root)
    ParallelWalker.walk(index: index)
    var dirs: [String] = []
    for c in index.snapshot().chunks { for j in 0..<c.count where c.flags[j].contains(.directory) && !c.flags[j].contains(.package) { dirs.append(root + "/" + c.path(j)) } }
    var found = 0
    for d in dirs.sorted() {
        let items = DirectoryListing.list(d, includeHidden: false).items
        if FolderPresentation.prefersTiles(items) {
            print(items.filter(\.isVisualMedia).count, d)
            found += 1
            if found >= 40 { break }
        }
    }
    exit(0)
}
if let i = CommandLine.arguments.firstIndex(of: "--store"), CommandLine.arguments.count > i + 1 {
    // yaf-bench --store <dir>: walk vs. save / load of the saved index (written to a temp folder, removed afterwards).
    let root = (CommandLine.arguments[i + 1] as NSString).expandingTildeInPath
    let opts = WalkOptions()
    func secs(_ body: () -> Void) -> Double {
        let t0 = DispatchTime.now().uptimeNanoseconds
        body()
        return Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e9
    }
    let index = FileIndex(root: root)
    let walk = min(secs { ParallelWalker.walk(index: FileIndex(root: root), options: opts) },
                   secs { ParallelWalker.walk(index: index, options: opts) })
    let snap = index.snapshot()
    let n = snap.entryCount
    let store = IndexStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent("yaf-bench-store-\(UUID().uuidString)"), minEntries: 0)
    defer { try? FileManager.default.removeItem(at: store.directory) }
    var saved = false
    let save = (0..<3).map { _ in secs { saved = store.save(snap, root: root, options: opts, lastEventId: FSEventWatcher.currentEventId) } }.min()!
    guard saved else { print("not saved (no FSEvents history on this volume?)"); exit(1) }
    let url = store.fileURL(root: root, optionsKey: opts.key)
    let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
    var loadedCount = 0
    let load = (0..<3).map { _ in secs { loadedCount = store.load(root: root, options: opts)?.header.entryCount ?? -1 } }.min()!
    let catalog = secs { _ = store.catalog() }
    let restored = FileIndex(root: root)
    _ = store.restore(into: restored, options: opts)
    let updater = secs { _ = IndexUpdater(index: restored, options: opts) }
    let table = secs { _ = FolderTable.build(restored.snapshot()) }
    print("root: \(root)  entries: \(n)  chunks: \(snap.chunks.count)")
    print(String(format: "walk            %8.1f ms  %9.0f entries/s", walk * 1000, Double(n) / walk))
    print(String(format: "save            %8.1f ms  %9.0f entries/s  file %.1f MB (%.0f bytes/entry)", save * 1000, Double(n) / save, Double(size) / 1e6, Double(size) / Double(max(n, 1))))
    print(String(format: "load            %8.1f ms  %9.0f entries/s  (%d entries, %.1fx faster than the walk)", load * 1000, Double(n) / load, loadedCount, walk / load))
    print(String(format: "catalog (header) %7.2f ms", catalog * 1000))
    print(String(format: "after load, in the background: updater setup %.0f ms, folder table %.0f ms", updater * 1000, table * 1000))
    exit(loadedCount == n ? 0 : 1)
}
if let i = CommandLine.arguments.firstIndex(of: "--table"), CommandLine.arguments.count > i + 1 {
    // yaf-bench --table <store dir>: cost of the per-folder table (and of a full stats scan) on
    // saved indexes. Point it at a COPY of the cache: loading deletes files it can't use.
    let store = IndexStore(directory: URL(fileURLWithPath: CommandLine.arguments[i + 1]), minEntries: 0)
    func ms(_ body: () -> Void) -> Double {
        let t0 = DispatchTime.now().uptimeNanoseconds
        body()
        return Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6
    }
    for h in store.catalog().sorted(by: { $0.entryCount > $1.entryCount }) {
        guard let opts = [WalkOptions(includeHidden: false), WalkOptions(includeHidden: true)].first(where: { $0.key == h.optionsKey }) else { continue }
        let index = FileIndex(root: h.root)
        guard store.restore(into: index, options: opts) != nil else { continue }
        let snap = index.snapshot()
        var table: FolderTable?
        let build = (0..<3).map { _ in ms { table = FolderTable.build(snap) } }.min()!
        let scan = (0..<3).map { _ in ms { _ = DirectoryStats.compute(snapshot: snap, scope: "") } }.min()!
        print(String(format: "%@ (%@)  entries %d  folders %d  table build %.0f ms  stats scan %.0f ms",
                     h.root, opts.includeHidden ? "hidden" : "visible", snap.entryCount, table?.folderCount ?? 0, build, scan))
        // Same answers as the full scan, on real data (every 997th folder).
        var scopes = [""], mismatches = 0
        for c in snap.chunks { for j in 0..<c.count where c.flags[j].contains(.directory) && !c.flags[j].contains(.package) { scopes.append(c.path(j)) } }
        let checked = scopes.enumerated().filter { $0.offset % 997 == 0 }.map(\.element)
        for scope in checked {
            let full = DirectoryStats.compute(snapshot: snap, scope: scope)
            guard let fast = table?.stats(scope: scope) else { mismatches += 1; print("  missing \(scope)"); continue }
            func key(_ c: DirectoryStats.Child) -> String { "\(c.name)|\(c.bytes)|\(c.files)|\(c.isDirectory)|\(c.newest)|\(c.bytes > 0 ? c.dominantKind.rawValue : "-")" }
            let same = fast.fileCount == full.fileCount && fast.dirCount == full.dirCount && fast.totalBytes == full.totalBytes
                && Set(fast.children.map(key)) == Set(full.children.map(key))
                && Set(fast.kinds.map { "\($0.kind)|\($0.files)|\($0.bytes)" }) == Set(full.kinds.map { "\($0.kind)|\($0.files)|\($0.bytes)" })
                && fast.recent.map(\.mtime) == full.recent.map(\.mtime)
            if !same {
                mismatches += 1
                if mismatches <= 3 {
                    let fc = Set(fast.children.map(key)), uc = Set(full.children.map(key))
                    print("  differs: \(scope.isEmpty ? "(root)" : scope) totals=\(fast.fileCount == full.fileCount && fast.dirCount == full.dirCount && fast.totalBytes == full.totalBytes) children=\(fc == uc) kinds=\(Set(fast.kinds.map { "\($0.kind)|\($0.files)|\($0.bytes)" }) == Set(full.kinds.map { "\($0.kind)|\($0.files)|\($0.bytes)" })) recent=\(fast.recent.map(\.mtime) == full.recent.map(\.mtime))")
                    if fc != uc { print("    fast-full:", fc.subtracting(uc).prefix(3), "full-fast:", uc.subtracting(fc).prefix(3)) }
                }
            }
        }
        print("  checked \(checked.count) folders against the full scan: \(mismatches) differ")
    }
    exit(0)
}
if let i = CommandLine.arguments.firstIndex(of: "--save-index"), CommandLine.arguments.count > i + 2 {
    // yaf-bench --save-index <root> <store dir> [--hidden]: walk and save, as the app would (for --mem / --table).
    let root = (CommandLine.arguments[i + 1] as NSString).expandingTildeInPath
    let opts = WalkOptions(includeHidden: CommandLine.arguments.contains("--hidden"))
    let index = FileIndex(root: root)
    ParallelWalker.walk(index: index, options: opts)
    let store = IndexStore(directory: URL(fileURLWithPath: CommandLine.arguments[i + 2]), minEntries: 0)
    let ok = store.save(index.snapshot(), root: root, options: opts, lastEventId: FSEventWatcher.currentEventId)
    print("\(root): \(index.snapshot().entryCount) entries, saved: \(ok)")
    exit(ok ? 0 : 1)
}
if let i = CommandLine.arguments.firstIndex(of: "--mem"), CommandLine.arguments.count > i + 1 {
    // yaf-bench --mem <store dir> [--walk <dir>]: memory per entry of each saved index and of what
    // is built from it (folder table, updater). Point it at a COPY of the cache.
    func footprint() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        _ = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return Double(info.phys_footprint) / 1e6
    }
    func report(_ label: String, _ snap: FileIndex.Snapshot) {
        var used = 0
        for c in snap.chunks {
            used += c.bytes.count + c.starts.count * 4 + c.baseOffsets.count * 2 + c.count * 17
        }
        let pathBytes = snap.chunks.reduce(0) { $0 + $1.bytes.count }
        let n = Double(max(snap.entryCount, 1))
        print(String(format: "%@: %d entries, %d chunks, path %.0f B/entry; chunks hold %.0f MB (%.0f B/entry)",
                     label, snap.entryCount, snap.chunks.count, Double(pathBytes) / n, Double(used) / 1e6, Double(used) / n))
    }
    let store = IndexStore(directory: URL(fileURLWithPath: CommandLine.arguments[i + 1]), minEntries: 0)
    for h in store.catalog().sorted(by: { $0.entryCount < $1.entryCount }) {
        guard let opts = [WalkOptions(includeHidden: false), WalkOptions(includeHidden: true)].first(where: { $0.key == h.optionsKey }) else { continue }
        autoreleasepool {
            let f0 = footprint()
            let index = FileIndex(root: h.root)
            guard store.restore(into: index, options: opts) != nil else { return }
            let f1 = footprint()
            let snap = index.snapshot()
            report("\(h.root) (\(opts.includeHidden ? "hidden" : "visible"))", snap)
            let table = FolderTable.build(snap)
            let f2 = footprint()
            let updater = IndexUpdater(index: index, options: opts)
            let f3 = footprint()
            let n = Double(snap.entryCount)
            print(String(format: "  footprint: loaded +%.0f MB (%.0f B/entry), folder table +%.0f MB (%d folders), updater +%.0f MB, total %.0f B/entry",
                         f1 - f0, (f1 - f0) * 1e6 / n, f2 - f1, table?.folderCount ?? 0, f3 - f2, (f3 - f0) * 1e6 / n))
            // Full search (no refinement), best of 5: guards the matcher's speed.
            var line = "  search:"
            for q in ["s", "swift", "readme", "main.swift", "pkgjson", "src comp", "README", "ext:md note"] {
                let s = SearchSession(limit: 500)
                var best = Double.infinity, hits = 0
                for _ in 0..<5 { s.reset(); let r = s.search(FuzzyQuery(q), in: snap); best = min(best, r.elapsed); hits = r.total }
                line += String(format: " %@ %.1fms(%d)", q, best * 1000, hits)
            }
            print(line)
            withExtendedLifetime((table, updater)) {}
        }
    }
    if let w = CommandLine.arguments.firstIndex(of: "--walk"), CommandLine.arguments.count > w + 1 {
        let root = (CommandLine.arguments[w + 1] as NSString).expandingTildeInPath
        let f0 = footprint()
        let index = FileIndex(root: root)
        ParallelWalker.walk(index: index)
        let f1 = footprint()
        let snap = index.snapshot()
        report("walk \(root)", snap)
        let n = Double(max(snap.entryCount, 1))
        print(String(format: "  footprint: walked +%.1f MB (%.0f B/entry)", f1 - f0, (f1 - f0) * 1e6 / n))
        var table: FolderTable? = FolderTable.build(snap)
        let ft = footprint()
        let fCount = table?.folderCount ?? 0
        print(String(format: "  folder table: +%.1f MB (%d folders, %.0f B/folder, %.0f ms)",
                     ft - f1, fCount, (ft - f1) * 1e6 / Double(max(fCount, 1)), (table?.buildSeconds ?? 0) * 1000))
        table = nil
        let ftDrop = footprint()
        print(String(format: "  folder table dropped: %+.1f MB (back to %.1f MB)", ftDrop - ft, ftDrop - f0))
        let opts = WalkOptions()
        let updater = IndexUpdater(index: index, options: opts)
        let fu = footprint()
        print(String(format: "  updater: +%.1f MB (%.0f B/folder)", fu - ftDrop, (fu - ftDrop) * 1e6 / Double(max(fCount, 1))))
        // As the app does after a fresh walk: save, then use the mapped copy instead.
        let tmp = IndexStore(directory: FileManager.default.temporaryDirectory.appendingPathComponent("yaf-bench-mem-\(UUID().uuidString)"), minEntries: 0)
        defer { try? FileManager.default.removeItem(at: tmp.directory) }
        if let updater,
           tmp.save(index.snapshot(), root: root, options: opts, lastEventId: FSEventWatcher.currentEventId),
           let mapped = tmp.load(root: root, options: opts)?.chunks {
            let swapped = updater.useSaved(mapped)
            let f2 = footprint()
            print(String(format: "  switching to the saved copy (%@) %+.1f MB", swapped ? "ok" : "refused", f2 - fu))
        }
        withExtendedLifetime(updater) {}
    }
    exit(0)
}
if let i = CommandLine.arguments.firstIndex(of: "--thumbs") {
    ThumbBench.run(workdir: CommandLine.arguments[i + 1])
    exit(0)
}
var args = CommandLine.arguments.dropFirst()
guard let rootArg = args.first else {
    print("usage: yaf-bench <dir> [--hidden] [--queries q1,q2]")
    exit(2)
}
args = args.dropFirst()
let root = (rootArg as NSString).expandingTildeInPath
let hidden = args.contains("--hidden")
var queries = ["s", "sw", "swi", "swift", "readme", "main.swift", "pkgjson", "src comp"]
if let i = args.firstIndex(of: "--queries"), args.index(after: i) < args.endIndex {
    queries = args[args.index(after: i)].split(separator: ",").map(String.init)
}

func fts(_ root: String, hidden: Bool) -> Int {
    var count = 0
    let pruned: Set<String> = WalkOptions().prunedNames
    root.withCString { cpath in
        var paths: [UnsafeMutablePointer<CChar>?] = [strdup(cpath), nil]
        defer { free(paths[0]) }
        guard let stream = fts_open(&paths, FTS_PHYSICAL | FTS_NOCHDIR | FTS_XDEV, nil) else { return }
        defer { fts_close(stream) }
        while let ent = fts_read(stream) {
            let info = Int32(ent.pointee.fts_info)
            if info == FTS_DP { continue }
            if ent.pointee.fts_level == 0 { continue }
            let namePtr = UnsafeRawPointer(ent) + MemoryLayout<FTSENT>.offset(of: \FTSENT.fts_name)!
            let name = String(decoding: UnsafeRawBufferPointer(start: namePtr, count: Int(ent.pointee.fts_namelen)), as: UTF8.self)
            if !hidden && name.hasPrefix(".") {
                if info == FTS_D { fts_set(stream, ent, FTS_SKIP) }
                continue
            }
            count += 1
            if info == FTS_D && pruned.contains(name) { fts_set(stream, ent, FTS_SKIP) }
        }
    }
    return count
}

func time<T>(_ label: String, _ body: () -> T) -> (T, Double) {
    let t0 = DispatchTime.now().uptimeNanoseconds
    let r = body()
    let dt = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e9
    return (r, dt)
}

print("root: \(root)  hidden: \(hidden)  cores: \(ProcessInfo.processInfo.activeProcessorCount)")
print("--- walk (warm cache after first run; each run twice, best shown) ---")

func bestOf2<T>(_ body: () -> T) -> (T, Double) {
    let a = time("", body), b = time("", body)
    return a.1 < b.1 ? a : b
}

let (ftsCount, ftsT) = bestOf2 { fts(root, hidden: hidden) }
print(String(format: "fts (1 thread, lstat)          %8d entries  %7.3fs  %9.0f/s", ftsCount, ftsT, Double(ftsCount) / ftsT))

for (name, lister, threads) in [("getattrlistbulk ×1 thread", AnyLister(BulkLister()), 1),
                                 ("readdir+fstatat ×N threads", AnyLister(ReaddirLister()), 0),
                                 ("getattrlistbulk ×N threads", AnyLister(BulkLister()), 0)] {
    var opts = WalkOptions(includeHidden: hidden)
    if threads > 0 { opts.threads = threads }
    let (n, t) = bestOf2 { ParallelWalker.walk(index: FileIndex(root: root), options: opts, lister: lister) }
    print(String(format: "%-30@ %8d entries  %7.3fs  %9.0f/s", name as NSString, n, t, Double(n) / t))
}

print("--- search (index built with getattrlistbulk ×N) ---")
let index = FileIndex(root: root)
ParallelWalker.walk(index: index, options: WalkOptions(includeHidden: hidden))
let snap = index.snapshot()
let bytes = snap.chunks.reduce(0) { $0 + $1.bytes.count + $1.count * 27 }
print(String(format: "index: %d entries, %d chunks, ~%.1f MB", snap.entryCount, snap.chunks.count, Double(bytes) / 1e6))

let session = SearchSession(limit: 500)
for q in queries {
    let fresh = SearchSession(limit: 500)
    let (r, _) = bestOf2 { () -> SearchResult in fresh.reset(); return fresh.search(FuzzyQuery(q), in: snap) }
    let inc = session.search(FuzzyQuery(q), in: snap)
    let topPath = r.top.first.map { snap.chunks[Int($0.chunk)].path(Int($0.index)) } ?? "-"
    print(String(format: "%-14@ full %6.2fms  incremental %6.2fms (scanned %8d)  hits %8d  top: %@",
                 "\"\(q)\"" as NSString, r.elapsed * 1000, inc.elapsed * 1000, inc.scanned, r.total, topPath as NSString))
}

let (stats, statT) = time("") { DirectoryStats.compute(snapshot: snap, scope: "") }
print(String(format: "stats: %d files %d dirs %.1f GB in %.1fms", stats.fileCount, stats.dirCount, Double(stats.totalBytes) / 1e9, statT * 1000))

struct AnyLister: DirectoryLister {
    let base: any DirectoryLister
    init(_ b: any DirectoryLister) { base = b }
    func forEachEntry(inDirectory path: String, _ body: (borrowing RawEntry) -> Void) -> Int32 {
        base.forEachEntry(inDirectory: path, body)
    }
}

// Folder table: build once, then per-folder stats vs. a full scan.
if let table = FolderTable.build(snap) {
    print(String(format: "folder table: %d folders built in %.0f ms", table.folderCount, table.buildSeconds * 1000))
    let scopes = [""] + snap.chunks.prefix(1).flatMap { c in (0..<min(c.count, 400)).filter { c.flags[$0].contains(.directory) }.prefix(3).map { c.path($0) } }
    for scope in scopes {
        let (_, scan) = time("") { DirectoryStats.compute(snapshot: snap, scope: scope) }
        let (_, fast) = time("") { table.stats(scope: scope) }
        print(String(format: "  scope %-40@ scan %7.2f ms  table %6.3f ms", (scope.isEmpty ? "(root)" : scope) as NSString, scan * 1000, fast * 1000))
    }
}

// Incremental update (FSEvents path): re-reading changed folders vs. walking everything again.
// Read-only: folders are re-read as they are, nothing on disk is touched.
do {
    print("--- incremental update (vs. full walk above) ---")
    let opts = WalkOptions(includeHidden: hidden)
    let (updater, initT) = time("") { IndexUpdater(index: index, options: opts) }
    if let updater {
        print(String(format: "updater setup (folder map): %.0f ms", initT * 1000))
        let snapNow = index.snapshot()
        let dirs = snapNow.chunks.prefix(2).flatMap { c in (0..<c.count).filter { c.flags[$0].contains(.directory) && !c.flags[$0].contains(.package) }.map { c.path($0) } }
            .filter { updater.isIndexedFolder($0) }.prefix(3)
        for d in [""] + dirs {
            let (r, t) = bestOf2 { updater.apply([IndexChange(relPath: d)]) }
            print(String(format: "  re-read %-40@ %7.2f ms  (changed=%@)", (d.isEmpty ? "(root)" : d) as NSString, t * 1000, r.changed ? "yes" : "no"))
        }
        if let d = dirs.first {
            let (r, t) = bestOf2 { updater.apply([IndexChange(relPath: d, recursive: true)]) }
            print(String(format: "  rescan subtree %-33@ %7.2f ms  (%d folders walked)", d as NSString, t * 1000, r.walked))
        }
        let many = Array(snapNow.chunks.flatMap { c in (0..<c.count).filter { c.flags[$0].contains(.directory) }.map { c.path($0) } }.filter { updater.isIndexedFolder($0) }.prefix(500))
        let (_, tm) = bestOf2 { updater.apply(many.map { IndexChange(relPath: $0) }) }
        print(String(format: "  re-read %d folders at once: %.1f ms", many.count, tm * 1000))
        print(String(format: "  entries after: %d (before %d)", index.snapshot().entryCount, snapNow.entryCount))
    }
}
