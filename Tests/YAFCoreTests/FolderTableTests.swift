import Foundation
import Testing
@testable import YAFCore

@Suite struct FolderTableTests {
    @Test func matchesFullScanForEveryScope() throws {
        var files = ["README.md", "a/x.swift", "a/y.png", "a/b/c/deep.txt", "a/b/c/deep2.json", "My.app/Contents/Info.plist",
                     "docs/guide.md", "docs/img/one.png", "日本語/がいよう.txt"]
        files += (0..<40).map { "gen/batch\($0 % 4)/file\($0).log" }
        let root = try makeTree(files, dirs: ["empty"])
        defer { try? FileManager.default.removeItem(atPath: root) }
        // Distinct sizes and mtimes so sorting is deterministic.
        for (i, f) in files.enumerated() {
            try Data(repeating: 1, count: 10 + i * 7).write(to: URL(fileURLWithPath: root + "/" + f))
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000_000 + Double(i) * 60)],
                                                  ofItemAtPath: root + "/" + f)
        }
        let index = FileIndex(root: root)
        ParallelWalker.walk(index: index)
        let snap = index.snapshot()
        let table = try #require(FolderTable.build(snap))
        for scope in ["", "a", "a/b", "a/b/c", "docs", "gen", "gen/batch2", "empty", "日本語"] {
            let full = DirectoryStats.compute(snapshot: snap, scope: scope)
            let fast = try #require(table.stats(scope: scope), "scope \(scope)")
            #expect(fast.fileCount == full.fileCount && fast.dirCount == full.dirCount && fast.totalBytes == full.totalBytes, "totals \(scope)")
            func key(_ c: DirectoryStats.Child) -> String {
                "\(c.name)|\(c.bytes)|\(c.files)|\(c.isDirectory)|\(c.newest)|\(c.bytes > 0 ? c.dominantKind.rawValue : "-")"
            }
            #expect(Set(fast.children.map(key)) == Set(full.children.map(key)), "children \(scope)")
            #expect(fast.children.map(\.bytes) == full.children.map(\.bytes), "child order by size \(scope)")
            #expect(Set(fast.kinds.map { "\($0.kind)|\($0.files)|\($0.bytes)" }) == Set(full.kinds.map { "\($0.kind)|\($0.files)|\($0.bytes)" }), "kinds \(scope)")
            #expect(fast.recent.map(\.path) == full.recent.map(\.path), "recent \(scope)")
        }
        #expect(table.stats(scope: "nope") == nil)
    }

    @Test func refusesIncompleteSnapshot() {
        let index = FileIndex(root: "/tmp")
        #expect(FolderTable.build(index.snapshot()) == nil)
    }
}
