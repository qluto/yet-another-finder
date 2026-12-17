import AppKit
import YAFCore

extension SelfTest {
    /// `YAF --selftest-indexpool`: indexes are shared between windows, chosen by what their walk
    /// reaches, and saved / loaded / caught up from disk. Headless; the store is a temp folder.
    static func indexPool() -> Bool {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("yaf-pool-\(UUID().uuidString)").path
        let root = base + "/tree"
        defer { try? fm.removeItem(atPath: base) }
        func file(_ p: String, _ text: String = "x") {
            try? fm.createDirectory(atPath: ((root + "/" + p) as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            fm.createFile(atPath: root + "/" + p, contents: Data(text.utf8))
        }
        file("a.txt"); file("sub/one.txt"); file("sub/deep/two.txt"); file("other/z.txt")
        file("node_modules/pkg/index.js"); file("node_modules/pkg/lib/util.js")

        let pool = IndexPool.shared
        let store = IndexStore(directory: URL(fileURLWithPath: base + "/store"), minEntries: 0)
        pool.store = store
        let shelf = ShelfStore(defaultsKey: nil)

        var ok = true
        func report(_ name: String, _ cond: Bool, _ detail: String = "") {
            ok = ok && cond
            print("  \(cond ? "ok" : "NG") \(name)\(detail.isEmpty ? "" : ": " + detail)")
        }
        func spin(_ t: Double) {
            let end = Date().addingTimeInterval(t)
            while Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.005)) }
        }
        func wait(_ limit: Double = 8, _ cond: () -> Bool) -> Double? {
            let t0 = Date()
            while Date().timeIntervalSince(t0) < limit {
                if cond() { return Date().timeIntervalSince(t0) }
                spin(0.01)
            }
            return nil
        }
        func ms(_ t: Double?) -> String { t.map { String(format: "%.0fms", $0 * 1000) } ?? "timeout" }
        func open(_ path: String) -> BrowserWindowController {
            let c = BrowserWindowController(path: path, shelf: shelf)
            c.window!.setFrame(NSRect(x: 0, y: 0, width: 1240, height: 780), display: false)
            return c
        }
        func ready(_ c: BrowserWindowController) -> Bool {
            wait { c.indexForTesting?.snapshot().complete == true && c.folderTableReadyForTesting } != nil
        }
        func paths(_ c: BrowserWindowController) -> Set<String> {
            var s = Set<String>()
            for ch in c.indexForTesting?.snapshot().chunks ?? [] { for i in 0..<ch.count { s.insert(ch.path(i)) } }
            return s
        }
        func search(_ c: BrowserWindowController, _ q: String, finds name: String) -> Bool {
            c.beginSearchForTesting(q)
            let found = wait(4) { c.rowNamesForTesting.contains(name) } != nil
            c.endSearchForTesting()
            return found
        }

        // 1. Two windows on one folder: one walk, one index.
        let c1 = open(root), c2 = open(root)
        report("both windows indexed", ready(c1) && ready(c2))
        let shared = c1.indexForTesting
        report("two windows share one index", shared != nil && shared === c2.indexForTesting, "walks=\(pool.walksStartedForTesting)")
        report("…from a single walk", pool.walksStartedForTesting == 1 && pool.liveCountForTesting == 1,
               "walks=\(pool.walksStartedForTesting) live=\(pool.liveCountForTesting)")
        c2.navigate(to: root + "/sub", select: nil)
        report("a subfolder stays on the same index", c2.indexForTesting === shared && pool.walksStartedForTesting == 1)
        report("…and its search is scoped to it", search(c2, "two", finds: "two.txt") && !search(c2, "z", finds: "z.txt"))

        // 2. Each window is told about its own folder only.
        let m1 = IndexManager(), m2 = IndexManager()
        var hits1 = 0, hits2 = 0
        m1.onFocusChanged = { hits1 += 1 }
        m2.onFocusChanged = { hits2 += 1 }
        m1.ensure(for: root + "/sub", includeHidden: false)
        m2.ensure(for: root + "/other", includeHidden: false)
        report("more clients, still one index", m1.index === shared && m2.index === shared && pool.liveCountForTesting == 1)
        spin(0.5) // let the stream settle
        hits1 = 0; hits2 = 0
        file("other/new.txt")
        let tf = wait { hits2 > 0 }
        spin(0.8)
        report("a change in one folder reaches its window", tf != nil, ms(tf))
        report("…and not the window showing another folder", hits1 == 0, "other window got \(hits1)")
        file("sub/new.txt")
        let tf2 = wait { hits1 > 0 }
        report("…which hears about its own", tf2 != nil, ms(tf2))
        report("the index has both new files", wait { paths(c1).isSuperset(of: ["other/new.txt", "sub/new.txt"]) } != nil)
        m1.shutdown(); m2.shutdown()
        c2.window!.close()

        // 3. A folder the walk skips gets its own index; coming back re-adopts the first one.
        report("node_modules contents are not in the tree's index", !paths(c1).contains("node_modules/pkg/lib/util.js")
               && paths(c1).contains("node_modules"))
        c1.navigate(to: root + "/node_modules", select: nil)
        report("entering node_modules starts an index rooted there", ready(c1) && c1.indexForTesting !== shared
               && c1.indexForTesting?.root == root + "/node_modules" && pool.walksStartedForTesting == 2,
               "root=\(c1.indexForTesting?.root ?? "nil") walks=\(pool.walksStartedForTesting)")
        report("search finds files inside it", search(c1, "util", finds: "util.js"), "\(c1.rowNamesForTesting)")
        c1.navigate(to: root + "/node_modules/pkg", select: nil)
        report("deeper inside stays on that index", c1.indexForTesting?.root == root + "/node_modules" && pool.walksStartedForTesting == 2)
        c1.navigate(to: root, select: nil)
        report("going back re-adopts the first index, no new walk", c1.indexForTesting === shared && pool.walksStartedForTesting == 2,
               "walks=\(pool.walksStartedForTesting) loads=\(pool.loadsForTesting)")

        // 4. Saved after the walk; a new session loads it and catches up with what changed.
        let ts = wait { store.catalog().contains { $0.root == root } }
        report("the finished walk was saved", ts != nil, ms(ts))
        c1.window!.close()
        pool.dropIdleForTesting()
        report("nothing left in memory", pool.liveCountForTesting == 0, "live=\(pool.liveCountForTesting)")
        let savedId = store.catalog().first { $0.root == root }?.lastEventId ?? 0
        file("sub/added-while-away.txt")
        try? fm.removeItem(atPath: root + "/a.txt")
        file("brand/new/folder/inside.txt")
        spin(0.6)
        let walks0 = pool.walksStartedForTesting, loads0 = pool.loadsForTesting
        let t0 = Date()
        let c3 = open(root)
        let loadedIn = wait { c3.indexForTesting?.snapshot().complete == true }
        report("a new window loads the saved index instead of walking", loadedIn != nil
               && wait(2) { pool.loadsForTesting == loads0 + 1 } != nil && pool.walksStartedForTesting == walks0,
               "complete after \(ms(loadedIn)) (since open \(ms(Date().timeIntervalSince(t0)))), loads +\(pool.loadsForTesting - loads0) walks +\(pool.walksStartedForTesting - walks0)")
        let tr = wait { let p = paths(c3); return p.contains("sub/added-while-away.txt") && !p.contains("a.txt") && p.contains("brand/new/folder/inside.txt") }
        report("what changed while away is replayed into it", tr != nil, ms(tr))
        report("…and found by search", search(c3, "addedwhile", finds: "added-while-away.txt"))
        report("…without rewriting the saved file yet", store.catalog().first { $0.root == root }?.lastEventId == savedId)
        c3.window!.close()
        pool.dropIdleForTesting()
        let newId = store.catalog().first { $0.root == root }?.lastEventId ?? 0
        report("letting go of the caught-up index saves it with a newer event id", newId > savedId, "\(savedId) → \(newId)")

        // 5. A new window only takes the index saved for its own folder (a small folder must not
        //    pull in a big saved tree); going up from it takes the nearest saved ancestor.
        let loads1 = pool.loadsForTesting, walks1 = pool.walksStartedForTesting
        let c4 = open(root + "/sub/deep")
        report("a new window inside a saved tree walks just its folder", ready(c4) && c4.indexForTesting?.root == root + "/sub/deep"
               && pool.loadsForTesting == loads1 && pool.walksStartedForTesting == walks1 + 1,
               "root=\(c4.indexForTesting?.root ?? "nil") loads +\(pool.loadsForTesting - loads1) walks +\(pool.walksStartedForTesting - walks1)")
        c4.navigate(to: root + "/sub", select: nil)
        report("going up loads the saved tree instead of walking", ready(c4) && c4.indexForTesting?.root == root
               && wait(2) { pool.loadsForTesting == loads1 + 1 } != nil && pool.walksStartedForTesting == walks1 + 1,
               "root=\(c4.indexForTesting?.root ?? "nil") loads +\(pool.loadsForTesting - loads1) walks +\(pool.walksStartedForTesting - walks1)")
        report("…scoped to the folder", search(c4, "two", finds: "two.txt") && !search(c4, "z", finds: "z.txt"))
        c4.window!.close()
        pool.dropIdleForTesting()
        // A folder the tree's walk skips never uses the tree's saved index.
        let c5 = open(root + "/node_modules/pkg")
        report("a skipped folder does not use the tree's saved index", ready(c5)
               && c5.indexForTesting?.root == root + "/node_modules/pkg" && search(c5, "util", finds: "util.js"),
               "root=\(c5.indexForTesting?.root ?? "nil")")
        c5.navigate(to: root + "/node_modules", select: nil)
        report("…and going up from it takes the index saved for node_modules, not the tree's", ready(c5)
               && c5.indexForTesting?.root == root + "/node_modules", "root=\(c5.indexForTesting?.root ?? "nil")")
        c5.window!.close()
        pool.dropIdleForTesting()

        // 6. A damaged file: walk instead, same root, still correct.
        let url = store.fileURL(root: root, optionsKey: WalkOptions.configured(includeHidden: false).key)
        if let data = try? Data(contentsOf: url) { try? data.prefix(data.count - 9).write(to: url) }
        let loads3 = pool.loadsForTesting, walks3 = pool.walksStartedForTesting
        let c6 = open(root)
        report("a damaged file falls back to a walk", ready(c6) && wait(2) { pool.walksStartedForTesting == walks3 + 1 } != nil
               && pool.loadsForTesting == loads3 && paths(c6).contains("sub/deep/two.txt"),
               "loads +\(pool.loadsForTesting - loads3) walks +\(pool.walksStartedForTesting - walks3)")
        let ts3 = wait { store.load(root: root, options: WalkOptions.configured(includeHidden: false)) != nil }
        report("…and is replaced by a good one", ts3 != nil, ms(ts3))

        // 7. Dormancy: when invisible, idle trim drops FolderTable and FSEvents buffer without
        //    rebuilding; waking flushes buffered changes and rebuilds the table.
        c6.setVisibleForTesting(false)
        pool.trimForIdle(dropIdle: false, dropTables: true, remapDrifted: false)
        let buildsDormant = c6.tableBuildsForTesting
        report("idle trim drops FolderTable while invisible", !c6.folderTableReadyForTesting)
        file("sub/while-dormant.txt")
        spin(0.8)
        report("no FolderTable rebuild while dormant", !c6.folderTableReadyForTesting && c6.tableBuildsForTesting == buildsDormant,
               "builds +\(c6.tableBuildsForTesting - buildsDormant)")
        c6.setVisibleForTesting(true)
        let twake = wait { paths(c6).contains("sub/while-dormant.txt") && c6.folderTableReadyForTesting }
        report("waking flushes buffered FSEvents and rebuilds table", twake != nil, ms(twake))

        c6.window!.close()
        pool.dropIdleForTesting()
        print(ok ? "selftest-indexpool: OK" : "selftest-indexpool: FAILED")
        return ok
    }
}
