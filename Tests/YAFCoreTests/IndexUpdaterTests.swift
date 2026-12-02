import Foundation
import Synchronization
import Testing
@testable import YAFCore

/// The incremental update must leave the index exactly as a fresh walk would.
@Suite struct IndexUpdaterTests {
    struct Entry: Hashable, CustomStringConvertible {
        let path: String, size: Int64, mtime: Int64, flags: UInt8
        var description: String { "\(path) \(size) \(mtime) \(flags)" }
    }

    func entries(_ index: FileIndex) -> [Entry] {
        var out: [Entry] = []
        for c in index.snapshot().chunks {
            for i in 0..<c.count { out.append(Entry(path: c.path(i), size: c.sizes[i], mtime: c.mtimes[i], flags: c.flags[i].rawValue)) }
        }
        return out.sorted { $0.path < $1.path }
    }

    func walked(_ root: String, _ opts: WalkOptions) -> FileIndex {
        let idx = FileIndex(root: root)
        ParallelWalker.walk(index: idx, options: opts)
        return idx
    }

    /// Walks `root`, runs `mutate`, applies `changes`, and compares with a fresh walk.
    @discardableResult
    func check(_ root: String, opts: WalkOptions = WalkOptions(threads: 2),
               mutate: () throws -> Void, changes: [IndexChange],
               sourceLocation: SourceLocation = #_sourceLocation) throws -> IndexUpdateResult {
        let idx = walked(root, opts)
        let up = try #require(IndexUpdater(index: idx, options: opts))
        try mutate()
        let r = up.apply(changes)
        let want = entries(walked(root, opts)), got = entries(idx)
        #expect(got == want, "diff: missing \(Set(want).subtracting(got)) extra \(Set(got).subtracting(want))", sourceLocation: sourceLocation)
        #expect(got.count == idx.snapshot().entryCount, sourceLocation: sourceLocation)
        return r
    }

    let fm = FileManager.default
    func write(_ p: String, _ s: String = "x") throws {
        try fm.createDirectory(atPath: (p as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try Data(s.utf8).write(to: URL(fileURLWithPath: p))
    }
    /// Directory mtimes have 1 s resolution in the index: make sure a change is visible.
    func tick() { Thread.sleep(forTimeInterval: 1.05) }

    @Test func addAndDeleteFiles() throws {
        let root = try makeTree(["a/one.txt", "a/two.txt", "b/x.txt"])
        defer { try? fm.removeItem(atPath: root) }
        tick()
        let r = try check(root, mutate: {
            try write(root + "/a/three.txt")
            try fm.removeItem(atPath: root + "/a/one.txt")
        }, changes: [IndexChange(relPath: "a")])
        #expect(r.changed && r.relisted == ["a"])
    }

    @Test func sizeChangeSameCount() throws {
        let root = try makeTree(["a/f.txt"])
        defer { try? fm.removeItem(atPath: root) }
        let r = try check(root, mutate: { try write(root + "/a/f.txt", "much longer content") },
                          changes: [IndexChange(relPath: "a/")])
        #expect(r.changed)
    }

    @Test func nothingChangedIsNoOp() throws {
        let root = try makeTree(["a/f.txt", "b/g.txt"])
        defer { try? fm.removeItem(atPath: root) }
        let idx = walked(root, WalkOptions(threads: 2))
        let up = try #require(IndexUpdater(index: idx, options: WalkOptions(threads: 2)))
        let gen = idx.snapshot().indexID
        let r = up.apply([IndexChange(relPath: "a"), IndexChange(relPath: "")])
        #expect(!r.changed)
        #expect(idx.snapshot().indexID == gen) // search/table caches stay valid
    }

    @Test func emptyFolderGainsFile() throws {
        let root = try makeTree(["a/f.txt"], dirs: ["empty"])
        defer { try? fm.removeItem(atPath: root) }
        tick()
        try check(root, mutate: { try write(root + "/empty/new.txt") }, changes: [IndexChange(relPath: "empty")])
    }

    @Test func newNestedFolderIsWalked() throws {
        let root = try makeTree(["a/f.txt"])
        defer { try? fm.removeItem(atPath: root) }
        tick()
        let r = try check(root, mutate: {
            try write(root + "/a/new/deep/er/x.txt")
            try write(root + "/a/new/y.txt")
        }, changes: [IndexChange(relPath: "a")]) // FSEvents may only report the top one
        #expect(r.walked == 1)
    }

    @Test func deletedFolderTakesItsSubtree() throws {
        let root = try makeTree(["a/sub/deep/x.txt", "a/sub/y.txt", "a/keep.txt"])
        defer { try? fm.removeItem(atPath: root) }
        tick()
        try check(root, mutate: { try fm.removeItem(atPath: root + "/a/sub") },
                  changes: [IndexChange(relPath: "a"), IndexChange(relPath: "a/sub"), IndexChange(relPath: "a/sub/deep")])
    }

    @Test func renameFolderAcrossParents() throws {
        let root = try makeTree(["a/d/x.txt", "a/d/e/y.txt", "b/z.txt"])
        defer { try? fm.removeItem(atPath: root) }
        tick()
        try check(root, mutate: { try fm.moveItem(atPath: root + "/a/d", toPath: root + "/b/renamed") },
                  changes: [IndexChange(relPath: "a"), IndexChange(relPath: "b")])
    }

    @Test func fileFolderTypeFlip() throws {
        let root = try makeTree(["a/thing/inner.txt", "a/other.txt"])
        defer { try? fm.removeItem(atPath: root) }
        tick()
        try check(root, mutate: {
            try fm.removeItem(atPath: root + "/a/thing")
            try write(root + "/a/thing", "now a file")
            try fm.removeItem(atPath: root + "/a/other.txt")
            try write(root + "/a/other.txt/inside.txt")
        }, changes: [IndexChange(relPath: "a"), IndexChange(relPath: "a/thing")])
    }

    @Test func recursiveRescan() throws {
        let root = try makeTree(["a/b/c/x.txt", "a/b/y.txt"])
        defer { try? fm.removeItem(atPath: root) }
        tick()
        // Only the top folder is reported, but with MustScanSubDirs.
        try check(root, mutate: {
            try write(root + "/a/b/c/new.txt")
            try fm.removeItem(atPath: root + "/a/b/y.txt")
        }, changes: [IndexChange(relPath: "a", recursive: true)])
    }

    @Test func rootChange() throws {
        let root = try makeTree(["top.txt", "a/x.txt"])
        defer { try? fm.removeItem(atPath: root) }
        tick()
        try check(root, mutate: { try write(root + "/new-top.txt"); try fm.removeItem(atPath: root + "/a") },
                  changes: [IndexChange(relPath: "")])
        try check(root, mutate: { try write(root + "/a2/deep/x.txt") }, changes: [IndexChange(relPath: "", recursive: true)])
    }

    @Test func nfdNamesMatchNFCKeys() throws {
        let nfd = "が".decomposedStringWithCanonicalMapping // as older apps write it
        let root = try makeTree(["\(nfd)/x.txt"])
        defer { try? fm.removeItem(atPath: root) }
        tick()
        // FSEvents reports the on-disk (NFD) spelling.
        let r = try check(root, mutate: { try write(root + "/\(nfd)/y.txt") }, changes: [IndexChange(relPath: nfd)])
        #expect(r.changed)
    }

    @Test func folderSwappedByRenames() throws {
        let root = try makeTree(["a/d/old.txt", "a/d/sub/o.txt", "a/new/fresh.txt"])
        defer { try? fm.removeItem(atPath: root) }
        tick()
        try write(root + "/a/new/touch.txt") // new's mtime now differs from d's
        let idx = walked(root, WalkOptions(threads: 2))
        let up = try #require(IndexUpdater(index: idx, options: WalkOptions(threads: 2)))
        tick()
        try fm.moveItem(atPath: root + "/a/d", toPath: root + "/a/d.old")
        try fm.moveItem(atPath: root + "/a/new", toPath: root + "/a/d")
        _ = up.apply([IndexChange(relPath: "a")]) // FSEvents reports only the parent for renames
        #expect(entries(idx) == entries(walked(root, WalkOptions(threads: 2))))
    }

    @Test func symlinkedRoot() throws {
        let real = try makeTree(["a/x.txt"])
        let link = real + "-link"
        try fm.createSymbolicLink(atPath: link, withDestinationPath: real)
        defer { try? fm.removeItem(atPath: real); try? fm.removeItem(atPath: link) }
        tick()
        // `yaf /tmp`: the root is a symlink the walk lists through.
        let r = try check(link, mutate: { try write(real + "/new.txt") }, changes: [IndexChange(relPath: "")])
        #expect(r.changed && !entries(walked(link, WalkOptions(threads: 2))).isEmpty)
    }

    /// Stats and the folder table take a scope typed / listed in either form; stored paths are NFC.
    @Test func nfdFolderAsScope() throws {
        let nfd = "がぎ".decomposedStringWithCanonicalMapping
        let root = try makeTree(["\(nfd)/x.txt", "\(nfd)/inner/y.txt"])
        defer { try? fm.removeItem(atPath: root) }
        let snap = walked(root, WalkOptions(threads: 2)).snapshot()
        #expect(DirectoryStats.compute(snapshot: snap, scope: nfd).fileCount == 2)
        #expect(FolderTable.build(snap)?.stats(scope: nfd)?.fileCount == 2)
        #expect(FolderTable.build(snap)?.stats(scope: nfd + "/inner")?.fileCount == 1)
    }

    @Test func ignoresFoldersOutsideTheIndex() throws {
        let root = try makeTree(["a/x.txt", "node_modules/pkg/i.js", ".hidden/h.txt"])
        defer { try? fm.removeItem(atPath: root) }
        let idx = walked(root, WalkOptions(threads: 2))
        let up = try #require(IndexUpdater(index: idx, options: WalkOptions(threads: 2)))
        #expect(!up.isIndexedFolder("node_modules") && !up.isIndexedFolder(".hidden") && up.isIndexedFolder("a") && up.isIndexedFolder(""))
        try write(root + "/node_modules/pkg/new.js")
        let r = up.apply([IndexChange(relPath: "node_modules/pkg"), IndexChange(relPath: ".hidden")])
        #expect(r.relisted.isEmpty && !r.changed)
    }

    /// Random edits, each reported the way FSEvents would (the parent folders of what changed).
    @Test func randomEdits() throws {
        var rng = SystemRandomNumberGenerator()
        let root = try makeTree((0..<40).map { "d\($0 % 6)/s\($0 % 3)/f\($0).txt" })
        defer { try? fm.removeItem(atPath: root) }
        let opts = WalkOptions(threads: 2)
        let idx = walked(root, opts)
        let up = try #require(IndexUpdater(index: idx, options: opts))
        tick()
        for round in 0..<30 {
            var changed: [IndexChange] = []
            func rel(_ p: String) -> String { String(p.dropFirst(root.count + 1)) }
            let all = (fm.enumerator(atPath: root)?.allObjects as? [String] ?? []).map { root + "/" + $0 }
            let dirs = [root] + all.filter { var d: ObjCBool = false; return fm.fileExists(atPath: $0, isDirectory: &d) && d.boolValue }
            for _ in 0..<3 {
                let dir = dirs.randomElement(using: &rng)!
                switch Int.random(in: 0..<5, using: &rng) {
                case 0, 1:
                    let p = dir + "/n\(round)-\(Int.random(in: 0..<1000, using: &rng)).txt"
                    try write(p, String(repeating: "z", count: Int.random(in: 1..<50, using: &rng)))
                    changed.append(IndexChange(relPath: dir == root ? "" : rel(dir)))
                case 2:
                    let p = dir + "/nd\(round)/inner/deep.txt"
                    try write(p)
                    changed.append(IndexChange(relPath: dir == root ? "" : rel(dir)))
                case 3:
                    if let victim = all.filter({ $0.hasPrefix(dir + "/") && fm.fileExists(atPath: $0) }).randomElement(using: &rng) {
                        try? fm.removeItem(atPath: victim)
                        let parent = (victim as NSString).deletingLastPathComponent
                        changed.append(IndexChange(relPath: parent == root ? "" : rel(parent)))
                    }
                default:
                    if let victim = all.filter({ $0.hasPrefix(dir + "/") && fm.fileExists(atPath: $0) }).randomElement(using: &rng) {
                        let to = root + "/moved\(round)-\(Int.random(in: 0..<1000, using: &rng))"
                        if (try? fm.moveItem(atPath: victim, toPath: to)) != nil {
                            let parent = (victim as NSString).deletingLastPathComponent
                            changed.append(IndexChange(relPath: parent == root ? "" : rel(parent)))
                            changed.append(IndexChange(relPath: ""))
                        }
                    }
                }
            }
            _ = up.apply(changed)
            let want = entries(walked(root, opts)), got = entries(idx)
            #expect(got == want, "round \(round): missing \(Set(want).subtracting(got)) extra \(Set(got).subtracting(want))")
            if got != want { break }
        }
    }

    @Test func compactionKeepsContent() throws {
        let root = try makeTree((0..<100).map { "d\($0)/f.txt" })
        defer { try? fm.removeItem(atPath: root) }
        let opts = WalkOptions(threads: 2)
        let idx = walked(root, opts)
        let up = try #require(IndexUpdater(index: idx, options: opts))
        tick()
        // Each update makes a new small chunk: enough of them trigger a merge.
        for i in 0..<100 {
            try write(root + "/d\(i)/g.txt")
            _ = up.apply([IndexChange(relPath: "d\(i)")])
        }
        #expect(up.chunkCount < 70)
        #expect(entries(idx) == entries(walked(root, opts)))
        // …and later updates still find each folder's chunk.
        try write(root + "/d5/h.txt")
        try fm.removeItem(atPath: root + "/d7/f.txt")
        _ = up.apply([IndexChange(relPath: "d5"), IndexChange(relPath: "d7")])
        #expect(entries(idx) == entries(walked(root, opts)))
    }
}

@Suite struct FSEventWatcherTests {
    /// Real FSEvents on a temp folder (under /var → /private/var, so the realpath mapping is exercised).
    @Test func reportsChangedFolderRelativeToRoot() throws {
        let root = try makeTree(["a/b/x.txt"])
        defer { try? FileManager.default.removeItem(atPath: root) }
        let got = Mutex<[FSEventWatcher.Event]>([])
        let q = DispatchQueue(label: "test.fsevents")
        let w = try #require(FSEventWatcher(root: root, latency: 0.05, queue: q) { batch in got.withLock { $0 += batch.events } })
        defer { w.stop() }
        Thread.sleep(forTimeInterval: 0.3) // the stream only reports changes after it started
        try Data("y".utf8).write(to: URL(fileURLWithPath: root + "/a/b/new.txt"))
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline && !got.withLock({ $0.contains { $0.relPath == "a/b" } }) { Thread.sleep(forTimeInterval: 0.05) }
        let events = got.withLock { $0 }
        #expect(events.contains { $0.relPath == "a/b" }, "\(events)")
        #expect(!events.contains { $0.relPath.hasPrefix("/") })
    }
}
