import Foundation
import Testing
@testable import YAFCore

/// Builds a throwaway tree; returns its path.
func makeTree(_ files: [String], dirs: [String] = []) throws -> String {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("yaf-\(UUID().uuidString)").path
    let fm = FileManager.default
    try fm.createDirectory(atPath: root, withIntermediateDirectories: true)
    for d in dirs { try fm.createDirectory(atPath: root + "/" + d, withIntermediateDirectories: true) }
    for f in files {
        let p = root + "/" + f
        try fm.createDirectory(atPath: (p as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try Data(repeating: 0x41, count: f.count).write(to: URL(fileURLWithPath: p))
    }
    return root
}

func allPaths(_ index: FileIndex) -> Set<String> {
    var s = Set<String>()
    for c in index.snapshot().chunks { for i in 0..<c.count { s.insert(c.path(i)) } }
    return s
}

@Suite struct WalkerTests {
    @Test(arguments: [false, true])
    func bulkListerMatchesFoundation(hidden: Bool) throws {
        let root = try makeTree(["a.txt", "b/c.swift", "b/d/e.md", ".hidden", "b/.dot/f", "日本語/が.txt"])
        defer { try? FileManager.default.removeItem(atPath: root) }
        // Reference: FileManager enumerator (no symlink following).
        var expected = Set<String>()
        let opts: FileManager.DirectoryEnumerationOptions = hidden ? [] : [.skipsHiddenFiles]
        let en = FileManager.default.enumerator(at: URL(fileURLWithPath: root), includingPropertiesForKeys: nil, options: opts)!
        let base = URL(fileURLWithPath: root).resolvingSymlinksInPath().path
        for case let u as URL in en {
            expected.insert(String(u.resolvingSymlinksInPath().path.dropFirst(base.count + 1)).precomposedStringWithCanonicalMapping)
        }
        for lister in [BulkLister() as any DirectoryLister, ReaddirLister()] {
            let index = FileIndex(root: root)
            ParallelWalker.walk(index: index, options: WalkOptions(includeHidden: hidden, prunedNames: []), lister: AnyDirLister(lister))
            #expect(allPaths(index) == expected)
            #expect(index.snapshot().complete)
        }
    }

    @Test func sizesAndFlags() throws {
        let root = try makeTree(["x/12345.bin", "My.app/Contents/Info.plist"])
        defer { try? FileManager.default.removeItem(atPath: root) }
        let index = FileIndex(root: root)
        ParallelWalker.walk(index: index)
        let snap = index.snapshot()
        var found: [String: (Int64, EntryFlags)] = [:]
        for c in snap.chunks { for i in 0..<c.count { found[c.path(i)] = (c.sizes[i], c.flags[i]) } }
        #expect(found["x/12345.bin"]?.0 == Int64("x/12345.bin".count))
        #expect(found["x"]?.1.contains(.directory) == true)
        // Packages are listed but not descended into.
        #expect(found["My.app"]?.1.contains(.package) == true)
        #expect(found["My.app/Contents"] == nil)
    }

    @Test func doesNotFollowSymlinksAndPrunes() throws {
        let root = try makeTree(["real/file.txt", "node_modules/pkg/index.js"])
        defer { try? FileManager.default.removeItem(atPath: root) }
        try FileManager.default.createSymbolicLink(atPath: root + "/link", withDestinationPath: root + "/real")
        let index = FileIndex(root: root)
        ParallelWalker.walk(index: index)
        let paths = allPaths(index)
        #expect(paths.contains("link"))
        #expect(!paths.contains("link/file.txt"))
        #expect(paths.contains("node_modules"))
        #expect(!paths.contains("node_modules/pkg"))
    }

    @Test func unreadableDirectoryDoesNotStall() throws {
        let root = try makeTree(["ok/a.txt", "locked/b.txt"])
        defer {
            chmod(root + "/locked", 0o755)
            try? FileManager.default.removeItem(atPath: root)
        }
        chmod(root + "/locked", 0o000)
        let index = FileIndex(root: root)
        ParallelWalker.walk(index: index)
        let paths = allPaths(index)
        #expect(paths.contains("ok/a.txt"))
        #expect(paths.contains("locked"))
        #expect(!paths.contains("locked/b.txt"))
    }

    @Test func cancellationStopsEarly() throws {
        let root = try makeTree((0..<200).map { "d\($0)/f.txt" })
        defer { try? FileManager.default.removeItem(atPath: root) }
        let token = CancelToken()
        token.cancel()
        let index = FileIndex(root: root)
        ParallelWalker.walk(index: index, cancel: token)
        #expect(index.snapshot().entryCount < 200)
    }

    @Test func directoryListingSortsFoldersFirstNaturally() throws {
        let root = try makeTree(["file10.txt", "file2.txt", "zdir/x"], dirs: ["adir"])
        defer { try? FileManager.default.removeItem(atPath: root) }
        let names = DirectoryListing.list(root, includeHidden: false).items.map(\.name)
        #expect(names == ["adir", "zdir", "file2.txt", "file10.txt"])
    }
}

struct AnyDirLister: DirectoryLister {
    let base: any DirectoryLister
    init(_ b: any DirectoryLister) { base = b }
    func forEachEntry(inDirectory path: String, _ body: (borrowing RawEntry) -> Void) -> Int32 {
        base.forEachEntry(inDirectory: path, body)
    }
}
