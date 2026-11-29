import Foundation
import Testing
@testable import YAFCore

@Suite struct LaunchRequestTests {
    @Test func parsesOpenAndReveal() {
        let o = LaunchRequest(url: URL(string: "yaf://open?path=/Users/me/dev")!)
        #expect(o == LaunchRequest(action: .open, path: "/Users/me/dev"))
        #expect(o?.target.folder == "/Users/me/dev" && o?.target.select == nil)
        let r = LaunchRequest(url: URL(string: "yaf://reveal?path=/tmp/a%20b/%E3%81%8C.txt")!)
        #expect(r?.target.folder == "/tmp/a b")
        #expect(r?.target.select == "が.txt")
        #expect(LaunchRequest(url: URL(string: "yaf://reveal?path=/x")!)?.target.folder == "/")
    }

    @Test func rejectsGarbage() {
        #expect(LaunchRequest(url: URL(string: "yaf://delete?path=/tmp")!) == nil)
        #expect(LaunchRequest(url: URL(string: "yaf://open?path=relative/dir")!) == nil)
        #expect(LaunchRequest(url: URL(string: "yaf://open")!) == nil)
        #expect(LaunchRequest(url: URL(string: "https://open?path=/tmp")!) == nil)
    }

    /// End-to-end through the real shell script with a stub `open` that just prints its arguments.
    @Test func cliBuildsURLsForFoldersAndFiles() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("yaf-cli-\(UUID().uuidString)").path
        defer { try? fm.removeItem(atPath: root) }
        try fm.createDirectory(atPath: root + "/stub", withIntermediateDirectories: true)
        try fm.createDirectory(atPath: root + "/写真 フォルダ", withIntermediateDirectories: true)
        fm.createFile(atPath: root + "/写真 フォルダ/a&b.png", contents: Data())
        try "#!/bin/sh\nfor a in \"$@\"; do echo \"$a\"; done\n".write(toFile: root + "/stub/open", atomically: true, encoding: .utf8)
        chmod(root + "/stub/open", 0o755)
        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("scripts/yaf").path

        func run(_ args: [String]) throws -> [String] {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: script)
            p.arguments = args
            p.currentDirectoryURL = URL(fileURLWithPath: root + "/写真 フォルダ")
            var env = ProcessInfo.processInfo.environment
            env["PATH"] = root + "/stub:/usr/bin:/bin"
            env["YAF_APP"] = root + "/Fake.app"
            p.environment = env
            let out = Pipe()
            p.standardOutput = out
            p.standardError = out
            try p.run()
            p.waitUntilExit()
            return String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                .split(separator: "\n").map(String.init)
        }
        try fm.createDirectory(atPath: root + "/Fake.app", withIntermediateDirectories: false)

        let lines = try run(["-g", ".", "a&b.png"])
        #expect(lines.prefix(3) == ["-a", root + "/Fake.app", "-g"])
        let urls = lines.dropFirst(3).compactMap { URL(string: $0) }.compactMap(LaunchRequest.init(url:))
        let realRoot = URL(fileURLWithPath: root).resolvingSymlinksInPath().path
        #expect(urls.count == 2)
        #expect(urls[0].action == .open)
        #expect(URL(fileURLWithPath: urls[0].path).resolvingSymlinksInPath().path == realRoot + "/写真 フォルダ")
        #expect(urls[1].action == .reveal && urls[1].target.select == "a&b.png")
        #expect(try run(["/definitely/missing"]).first?.contains("No such file") == true)
    }
}
