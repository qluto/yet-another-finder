import Foundation
import Testing
@testable import YAFCore

@Suite struct FileEditTests {
    let fm = FileManager.default

    @Test func renameMovesAndUndoes() throws {
        let root = try makeTree(["a.txt", "b.txt"])
        defer { try? fm.removeItem(atPath: root) }
        let r = FileOperator.rename(root + "/a.txt", to: "c.txt")
        #expect(r.failures.isEmpty)
        #expect(r.journal.records == [.moved(from: root + "/a.txt", to: root + "/c.txt")])
        #expect(fm.fileExists(atPath: root + "/c.txt") && !fm.fileExists(atPath: root + "/a.txt"))
        #expect(FileOperator.undo(r.journal, trash: { _ in nil }).isEmpty)
        #expect(fm.fileExists(atPath: root + "/a.txt") && !fm.fileExists(atPath: root + "/c.txt"))
    }

    @Test func renameNeverReplaces() throws {
        let root = try makeTree(["a.txt", "b.txt"])
        defer { try? fm.removeItem(atPath: root) }
        let r = FileOperator.rename(root + "/a.txt", to: "b.txt")
        #expect(r.failures.count == 1)
        #expect(r.journal.records.isEmpty)
        #expect((try fm.attributesOfItem(atPath: root + "/b.txt")[.size] as? Int) == 5) // untouched
        #expect(fm.fileExists(atPath: root + "/a.txt"))
    }

    @Test func renameToSameNameIsNoOp() throws {
        let root = try makeTree(["a.txt"])
        defer { try? fm.removeItem(atPath: root) }
        let r = FileOperator.rename(root + "/a.txt", to: "a.txt")
        #expect(r.failures.isEmpty && r.journal.records.isEmpty)
    }

    /// On a case-insensitive volume "A.txt" already "exists" when renaming a.txt: still allowed.
    @Test func caseOnlyRenameAndUndo() throws {
        let root = try makeTree(["a.txt"])
        defer { try? fm.removeItem(atPath: root) }
        let r = FileOperator.rename(root + "/a.txt", to: "A.txt")
        #expect(r.failures.isEmpty)
        #expect(try fm.contentsOfDirectory(atPath: root) == ["A.txt"])
        #expect(FileOperator.undo(r.journal, trash: { _ in nil }).isEmpty)
        #expect(try fm.contentsOfDirectory(atPath: root) == ["a.txt"])
    }

    @Test func createFileAndFolderWithoutReplacing() throws {
        let root = try makeTree(["a.txt"])
        defer { try? fm.removeItem(atPath: root) }
        let f = FileOperator.create(name: "new.md", in: root, directory: false)
        #expect(f.journal.records == [.created(root + "/new.md")])
        #expect((try fm.attributesOfItem(atPath: root + "/new.md")[.size] as? Int) == 0)
        let d = FileOperator.create(name: "dir", in: root, directory: true)
        var isDir: ObjCBool = false
        #expect(fm.fileExists(atPath: root + "/dir", isDirectory: &isDir) && isDir.boolValue)
        #expect(d.journal.targets == [root + "/dir"])
        // Existing names are refused, and the existing file keeps its contents.
        #expect(FileOperator.create(name: "a.txt", in: root, directory: false).failures.count == 1)
        #expect(FileOperator.create(name: "a.txt", in: root, directory: true).failures.count == 1)
        #expect((try fm.attributesOfItem(atPath: root + "/a.txt")[.size] as? Int) == 5)
        // Undo sends what was created to the (injected) trash.
        let trashed = Mutexed<[String]>([])
        _ = FileOperator.undo(f.journal, trash: { url in trashed.append(url.path); return nil })
        #expect(trashed.value == [root + "/new.md"])
    }

    @Test func nameProblems() {
        #expect(FileOperator.problem(withName: "") == .empty)
        #expect(FileOperator.problem(withName: "a/b") == .containsSlash)
        #expect(FileOperator.problem(withName: "..") == .reserved)
        #expect(FileOperator.problem(withName: "メモ 2.txt") == nil)
    }
}

final class Mutexed<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var v: T
    init(_ v: T) { self.v = v }
    var value: T { lock.lock(); defer { lock.unlock() }; return v }
    func append<E>(_ e: E) where T == [E] { lock.lock(); v.append(e); lock.unlock() }
}

@Suite struct SortingTests {
    func item(_ name: String, dir: Bool = false, size: Int64 = 0, mtime: Int64 = 0, pkg: Bool = false) -> FileItem {
        FileItem(name: name, path: "/x/" + name, isDirectory: dir, isPackage: pkg, isSymlink: false,
                 isHidden: false, isDataless: false, size: size, mtime: mtime)
    }

    @Test func nameKeepsFoldersOnTopBothWays() {
        let items = [item("b.txt"), item("z", dir: true), item("a10.txt"), item("a2.txt"), item("m", dir: true)]
        #expect(ListOrder().sort(items).map(\.name) == ["m", "z", "a2.txt", "a10.txt", "b.txt"])
        #expect(ListOrder(key: .name, reversed: true).sort(items).map(\.name) == ["z", "m", "b.txt", "a10.txt", "a2.txt"])
    }

    @Test func sizeMixesFoldersUsingIndexedSizes() {
        let items = [item("small.txt", size: 10), item("big", dir: true), item("huge.mov", size: 900), item("unknown", dir: true), item("App.app", dir: true, size: 50, pkg: true)]
        let order = ListOrder(key: .size)
        #expect(order.sort(items, folderSizes: ["big": 500]).map(\.name) == ["huge.mov", "big", "App.app", "small.txt", "unknown"])
        #expect(order.choosing(.size).sort(items, folderSizes: ["big": 500]).map(\.name) == ["small.txt", "App.app", "big", "huge.mov", "unknown"])
    }

    @Test func modifiedNewestFirstAndToggle() {
        let items = [item("old", mtime: 1), item("new", mtime: 9), item("dir", dir: true, mtime: 5)]
        #expect(ListOrder(key: .modified).sort(items).map(\.name) == ["new", "dir", "old"])
        #expect(ListOrder(key: .modified).choosing(.modified) == ListOrder(key: .modified, reversed: true))
        #expect(ListOrder(key: .modified, reversed: true).choosing(.name) == ListOrder(key: .name))
    }
}

@Suite struct PlacesTests {
    @Test func frecencyPrefersRecentAndFrequent() {
        var log = VisitLog()
        let now: Int64 = 1_000_000_000
        for _ in 0..<5 { log.visit("/often-long-ago", now: now - 60 * 86_400) }
        for _ in 0..<2 { log.visit("/twice-today", now: now - 600) }
        log.visit("/once-yesterday", now: now - 30 * 3_600)
        // 5×0.25 = 1.25, 2×4 = 8, 1×1 = 1
        #expect(log.ranked(now: now) == ["/twice-today", "/often-long-ago", "/once-yesterday"])
        log.forget("/twice-today")
        #expect(log.ranked(now: now).first == "/often-long-ago")
    }

    @Test func logStaysBounded() {
        var log = VisitLog()
        for i in 0..<3_000 { log.visit("/d\(i)", now: Int64(i)) }
        #expect(log.entries.count <= VisitLog.maxEntries)
        #expect(log.entries["/d2999"] != nil) // the newest survive
    }

    @Test func survivesEncoding() throws {
        var log = VisitLog()
        log.visit("/a", now: 5); log.visit("/a", now: 6)
        let back = try JSONDecoder().decode(VisitLog.self, from: JSONEncoder().encode(log))
        #expect(back == log)
    }

    @Test func jumpListOrderAndDedup() {
        var log = VisitLog()
        log.visit("/proj", now: 10); log.visit("/home/Downloads", now: 10); log.visit("/here", now: 10)
        let list = Place.list(marks: ["d": "/home/Downloads", "a": "/alpha"], visits: log,
                              standard: ["/home", "/home/Downloads"], volumes: ["/Volumes/X"], now: 10, excluding: "/here")
        #expect(list.map(\.path) == ["/alpha", "/home/Downloads", "/proj", "/home", "/Volumes/X"])
        #expect(list.map(\.source) == [.mark("a"), .mark("d"), .visited, .standard, .volume])
    }

    @Test func pathSplitting() {
        func split(_ t: String) -> [String] {
            let (f, p) = PathCompletion.split(t, base: "/cur/dir", home: "/Users/me")
            return [f, p]
        }
        #expect(split("") == ["/cur/dir", ""])
        #expect(split("~") == ["/Users/me", ""])
        #expect(split("~/de") == ["/Users/me", "de"])
        #expect(split("~/dev/") == ["/Users/me/dev", ""])
        #expect(split("/") == ["/", ""])
        #expect(split("/us") == ["/", "us"])
        #expect(split("sub/x") == ["/cur/dir/sub", "x"])
        #expect(split("../x") == ["/cur", "x"])
        #expect(PathCompletion.expand("~/a b", base: "/c", home: "/h") == "/h/a b")
    }

    @Test func completionCandidates() {
        let s = SortingTests()
        let items = [s.item("Desktop", dir: true), s.item("dev", dir: true), s.item("notes.txt")]
        #expect(PathCompletion.candidates(items, prefix: "de").map(\.name) == ["Desktop", "dev"])
        #expect(PathCompletion.candidates(items, prefix: "").count == 3)
    }
}

@Suite struct QueryFilterTests {
    @Test func parsing() {
        let q = FuzzyQuery("foo ext:MD,.txt >1.5mb new:7d Bar")
        #expect(q.filter.exts == [Array("md".utf8), Array("txt".utf8)])
        #expect(q.filter.minSize == 1_572_864)
        #expect(q.filter.newerThan == Int64(604_800))
        #expect(q.terms.count == 2)
        #expect(q.caseSensitive) // from "Bar", not from "MD"
        #expect(!FuzzyQuery("x >10MB").caseSensitive)
        #expect(FuzzyQuery("kind:im").filter.kinds == [.image])
        #expect(FuzzyQuery("kind:folder").filter.folder == true)
        #expect(FuzzyQuery("kind:file").filter.folder == false)
        #expect(FuzzyQuery("<2k old:1y").filter.maxSize == 2048)
        #expect(FuzzyQuery("old:1y").filter.olderThan == Int64(31_536_000))
    }

    @Test func halfTypedTokensAreIgnoredAndOddOnesStayTerms() {
        for half in ["ext:", "kind:", ">", "<", "new:", ">1x", "kind:zzz"] {
            let q = FuzzyQuery(half)
            #expect(q.isEmpty, "\(half)")
        }
        let q = FuzzyQuery(">abc a:b")
        #expect(q.filter.isEmpty && q.terms.count == 2)
        #expect(FuzzyQuery("ext:md").hasTerms == false)
        #expect(!FuzzyQuery("ext:md").isEmpty)
    }

    @Test func refineOnlyWhenFiltersAreUnchanged() {
        #expect(FuzzyQuery("ab ext:md").refines(FuzzyQuery("ab ext:md")) )
        #expect(FuzzyQuery("ext:md ab").refines(FuzzyQuery("ext:md a")))
        #expect(FuzzyQuery("ext:md a").refines(FuzzyQuery("ext:md")))
        #expect(!FuzzyQuery("a <10").refines(FuzzyQuery("a <1")))      // can match more
        #expect(!FuzzyQuery("a ext:md").refines(FuzzyQuery("a ext:m"))) // different set
    }

    func search(_ q: String, _ snap: FileIndex.Snapshot, now: Int64) -> [String] {
        let r = SearchSession(limit: 100).search(FuzzyQuery(q, now: Date(timeIntervalSince1970: TimeInterval(now))), in: snap)
        return r.top.map { snap.chunks[Int($0.chunk)].path(Int($0.index)) }
    }

    @Test func filtersInSearch() throws {
        // makeTree writes as many bytes as the relative path is long, so size == path length.
        let root = try makeTree(["src/main.swift", "src/View.swift", "README.md", "docs/guide.md", "img/a.png", "img/b.JPG",
                                 "big/" + String(repeating: "x", count: 200) + ".bin", "noext"], dirs: ["empty"])
        defer { try? FileManager.default.removeItem(atPath: root) }
        // One old file: modified 400 days ago.
        let now = Int64(Date().timeIntervalSince1970)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: TimeInterval(now - 400 * 86_400))],
                                              ofItemAtPath: root + "/docs/guide.md")
        let index = FileIndex(root: root)
        ParallelWalker.walk(index: index)
        let snap = index.snapshot()
        #expect(Set(search("ext:md", snap, now: now)) == ["README.md", "docs/guide.md"])
        #expect(Set(search("ext:swift,png", snap, now: now)) == ["src/main.swift", "src/View.swift", "img/a.png"])
        #expect(Set(search("kind:image", snap, now: now)) == ["img/a.png", "img/b.JPG"])  // extension case folded
        #expect(Set(search("kind:folder", snap, now: now)) == ["src", "docs", "img", "big", "empty"])
        #expect(search(">150", snap, now: now).count == 1)
        #expect(search(">150", snap, now: now).first?.hasSuffix(".bin") == true)
        #expect(Set(search("<10", snap, now: now)) == ["README.md", "img/a.png", "img/b.JPG", "noext"]) // files only
        #expect(search("old:1y", snap, now: now) == ["docs/guide.md"])
        #expect(!search("new:7d", snap, now: now).contains("docs/guide.md"))
        // Combined with words, and scored by the words.
        #expect(search("view ext:swift", snap, now: now) == ["src/View.swift"])
        #expect(search("main ext:md", snap, now: now).isEmpty)
        // Filter-only size queries list the biggest first.
        #expect(search(">1", snap, now: now).first?.hasSuffix(".bin") == true)
    }

    @Test func refinedFilterSearchEqualsFull() throws {
        let root = try makeTree((0..<300).map { "d\($0 % 7)/file\($0).\($0 % 2 == 0 ? "md" : "txt")" })
        defer { try? FileManager.default.removeItem(atPath: root) }
        let index = FileIndex(root: root)
        ParallelWalker.walk(index: index)
        let snap = index.snapshot()
        let session = SearchSession(limit: 500)
        var last: SearchResult?
        for q in ["ext:md", "ext:md f", "ext:md fi", "ext:md file1"] {
            last = session.search(FuzzyQuery(q), in: snap)
            let full = SearchSession(limit: 500).search(FuzzyQuery(q), in: snap)
            #expect(last!.total == full.total, "\(q)")
        }
        #expect(last!.refined)
        #expect(last!.total > 0 && last!.total < 150)
    }

    @Test func matchesListedItems() {
        let s = SortingTests()
        let q = FuzzyQuery("re ext:md")
        #expect(FuzzyMatcher.matches(q, item: s.item("README.md")))
        #expect(!FuzzyMatcher.matches(q, item: s.item("readme.txt")))
        #expect(!FuzzyMatcher.matches(q, item: s.item("notes.md")))
        #expect(FuzzyMatcher.matches(FuzzyQuery("kind:folder"), item: s.item("src", dir: true)))
        #expect(FuzzyMatcher.score(FuzzyQuery("dev"), string: "~/dev/projects") != nil)
    }
}
