import Foundation
import Testing
@testable import YAFCore

@Suite struct FolderDescriptionTests {
    func describe(_ files: [String: String]) throws -> FolderDescription? {
        let root = try makeTree(Array(files.keys))
        defer { try? FileManager.default.removeItem(atPath: root) }
        for (name, text) in files { try text.write(toFile: root + "/" + name, atomically: true, encoding: .utf8) }
        return FolderDescription.read(folder: root, entries: DirectoryListing.list(root, includeHidden: true).items)
    }

    @Test func packageJsonAndReadme() throws {
        let d = try describe([
            "package.json": #"{"name": "web-app", "description": "A tiny web app"}"#,
            "README.md": """
            ---
            layout: x
            ---
            # Web App
            [![CI](https://x/badge.svg)](https://x)

            Build **fast** UIs with `vite` and [docs](https://x).
            Second line of the same paragraph.

            ## Install
            npm i
            """,
        ])
        #expect(d?.name == "web-app")
        #expect(d?.summary == "A tiny web app")
        #expect(d?.excerpt == "Build fast UIs with vite and docs. Second line of the same paragraph.")
        #expect(d?.sources == ["package.json", "README.md"])
    }

    @Test func tomlManifests() throws {
        let py = try describe(["pyproject.toml": "[build-system]\nname = \"nope\"\n[project]\nname = \"tool\"\ndescription = 'Does things'\n"])
        #expect(py?.name == "tool" && py?.summary == "Does things")
        let rs = try describe(["Cargo.toml": "[package]\nname = \"crate-x\"\nversion = \"0.1.0\"\n"])
        #expect(rs?.name == "crate-x" && rs?.summary == nil)
        let go = try describe(["go.mod": "module github.com/a/b\n\ngo 1.22\n"])
        #expect(go?.name == "github.com/a/b")
        let sw = try describe(["Package.swift": "let package = Package(\n    name: \"YetAnotherFinder\",\n"])
        #expect(sw?.name == "YetAnotherFinder")
    }

    @Test func readmeTitleOnlyAndLongExcerpt() throws {
        let t = try describe(["README.md": "# Only Title\n\n```\ncode\n```\n"])
        #expect(t?.name == "Only Title" && t?.excerpt == nil)
        let long = try describe(["readme.md": "# T\n\n" + String(repeating: "word ", count: 200)])
        #expect((long?.excerpt?.count ?? 0) <= 360 && long?.excerpt?.hasSuffix("…") == true)
        #expect(try describe(["notes.txt": "hello"]) == nil)
    }

    @Test func neverReadsSymlinks() throws {
        let root = try makeTree(["real.md"])
        defer { try? FileManager.default.removeItem(atPath: root) }
        try "# Secret\n\nhidden".write(toFile: root + "/real.md", atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(atPath: root + "/README.md", withDestinationPath: root + "/real.md")
        #expect(FolderDescription.read(folder: root, entries: DirectoryListing.list(root, includeHidden: true).items) == nil)
    }

    @Test func cacheKeyFollowsReadmeAndManifests() throws {
        let root = try makeTree(["README.md", "src/a.swift"])
        defer { try? FileManager.default.removeItem(atPath: root) }
        let k1 = FolderDescription.cacheKey(folder: root, entries: DirectoryListing.list(root, includeHidden: true).items)
        try "{\"name\":\"x\"}".write(toFile: root + "/package.json", atomically: true, encoding: .utf8)
        let k2 = FolderDescription.cacheKey(folder: root, entries: DirectoryListing.list(root, includeHidden: true).items)
        #expect(k1 != k2)
        try Data("y".utf8).write(to: URL(fileURLWithPath: root + "/src/b.swift")) // unrelated change
        #expect(FolderDescription.cacheKey(folder: root, entries: DirectoryListing.list(root, includeHidden: true).items) == k2)
    }

    @Test func chains() throws {
        let root = try makeTree(["src/main/java/com/app/Main.java", "src/main/java/com/app/Util.java", "flat/a.txt", "flat/b/c.txt"])
        defer { try? FileManager.default.removeItem(atPath: root) }
        #expect(FolderChain.collapse(root + "/src", includeHidden: false) == ["main", "java", "com", "app"])
        #expect(FolderChain.collapse(root + "/flat", includeHidden: false) == [])
    }
}
