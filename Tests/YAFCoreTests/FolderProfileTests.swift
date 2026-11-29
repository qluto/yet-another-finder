import Foundation
import Testing
@testable import YAFCore

@Suite struct FolderProfileTests {
    func items(_ root: String, hidden: Bool = true) -> [FileItem] {
        DirectoryListing.list(root, includeHidden: hidden).items
    }

    @Test func swiftPackageWithGit() throws {
        let root = try makeTree(["Package.swift", "README.md", "Sources/A/a.swift", ".git/HEAD"])
        defer { try? FileManager.default.removeItem(atPath: root) }
        try "ref: refs/heads/feature/x\n".write(toFile: root + "/.git/HEAD", atomically: true, encoding: .utf8)
        let p = FolderProfile.detect(items(root), includeHidden: false)
        #expect(p.badges == [.git, .swiftPackage])
        #expect(p.folders == 1 && p.files == 2) // .git hidden from counts, still a badge
        #expect(p.shape == .regular)
        #expect(GitInfo.branch(inFolder: root) == "feature/x")
    }

    @Test func worktreeAndDetachedHead() throws {
        let root = try makeTree(["main/.git/worktrees/wt/HEAD", "wt/file.txt"])
        defer { try? FileManager.default.removeItem(atPath: root) }
        try "0123456789abcdef0123456789abcdef01234567\n".write(toFile: root + "/main/.git/worktrees/wt/HEAD", atomically: true, encoding: .utf8)
        try "gitdir: ../main/.git/worktrees/wt\n".write(toFile: root + "/wt/.git", atomically: true, encoding: .utf8)
        #expect(GitInfo.branch(inFolder: root + "/wt") == "0123456")
        #expect(GitInfo.branch(inFolder: root) == nil)
    }

    @Test func shapes() throws {
        let fof = try makeTree(["a/x", "b/y", "c/z", "notes.txt"])
        let empty = try makeTree([], dirs: ["e"])
        defer { try? FileManager.default.removeItem(atPath: fof); try? FileManager.default.removeItem(atPath: empty) }
        #expect(FolderProfile.detect(items(fof), includeHidden: false).shape == .folderOfFolders)
        #expect(FolderProfile.detect(items(empty + "/e"), includeHidden: false).shape == .empty)
        let node = try makeTree(["package.json", "src/index.ts", "Dockerfile", "x.xcodeproj/project.pbxproj"])
        defer { try? FileManager.default.removeItem(atPath: node) }
        #expect(FolderProfile.detect(items(node), includeHidden: false).badges == [.xcode, .node, .docker])
    }

    @Test func childNewestFromStats() throws {
        let root = try makeTree(["a/old.txt", "a/new.txt", "b.txt"])
        defer { try? FileManager.default.removeItem(atPath: root) }
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1000)], ofItemAtPath: root + "/a/old.txt")
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 5000)], ofItemAtPath: root + "/a/new.txt")
        let index = FileIndex(root: root)
        ParallelWalker.walk(index: index)
        let a = DirectoryStats.compute(snapshot: index.snapshot(), scope: "").children.first { $0.name == "a" }!
        #expect(a.newest == 5000 && a.files == 2)
    }
}
