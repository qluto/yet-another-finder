import Foundation
import Testing
@testable import YAFCore

@Suite struct HighlighterTests {
    func kinds(_ src: String, _ ext: String) -> [(String, TokenKind)] {
        let toks = SyntaxHighlighter.tokenize(src, LanguageSpec.forExtension(ext)!)
        let ns = src as NSString
        return toks.map { (ns.substring(with: NSRange(location: $0.location, length: $0.length)), $0.kind) }
    }

    @Test func python() {
        let k = kinds("@dataclass\ndef f(x):  # hi\n    return \"\"\"doc\n\"\"\" + 'a' + 42\n", "py")
        #expect(k.contains { $0 == ("@dataclass", .attribute) })
        #expect(k.contains { $0 == ("def", .keyword) })
        #expect(k.contains { $0 == ("# hi", .comment) })
        #expect(k.contains { $0 == ("\"\"\"doc\n\"\"\"", .string) })
        #expect(k.contains { $0 == ("'a'", .string) })
        #expect(k.contains { $0 == ("42", .number) })
    }

    @Test func swiftAndUTF16Offsets() {
        // Non-ASCII before tokens must not shift offsets (UTF-16 based ranges).
        let k = kinds("let 名前 = \"値\" // コメント\nstruct Foo {}", "swift")
        #expect(k.contains { $0 == ("let", .keyword) })
        #expect(k.contains { $0 == ("\"値\"", .string) })
        #expect(k.contains { $0 == ("// コメント", .comment) })
        #expect(k.contains { $0 == ("Foo", .type) })
    }

    @Test func jsonKeysVsValues() {
        let k = kinds("{\"name\": \"yaf\", \"n\": 1, \"ok\": true}", "json")
        #expect(k.contains { $0 == ("\"name\"", .key) })
        #expect(k.contains { $0 == ("\"yaf\"", .string) })
        #expect(k.contains { $0 == ("true", .keyword) })
    }

    @Test func yamlKeys() {
        let k = kinds("name: yaf\nitems:\n  - id: 1  # c\n", "yaml")
        #expect(k.contains { $0 == ("name", .key) })
        #expect(k.contains { $0 == ("id", .key) })
        #expect(k.contains { $0 == ("# c", .comment) })
    }

    @Test func unterminatedStringStopsAtLineEnd() {
        let k = kinds("x = \"oops\ny = 1\n", "py")
        #expect(k.contains { $0 == ("\"oops", .string) })
        #expect(k.contains { $0 == ("1", .number) })
    }

    @Test func fenceInfoLookup() {
        #expect(LanguageSpec.forFenceInfo("python title=x")?.name == "Python")
        #expect(LanguageSpec.forFenceInfo("ts")?.name == "JavaScript")
        #expect(LanguageSpec.forFenceInfo("unknownlang") == nil)
    }
}

@Suite struct TextLoaderTests {
    func write(_ name: String, _ data: Data) -> String {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("yaf-text-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let p = dir.appendingPathComponent(name).path
        FileManager.default.createFile(atPath: p, contents: data)
        return p
    }

    func doc(_ r: TextLoader.Result) -> TextDocument? { if case .text(let d) = r { return d }; return nil }

    @Test func smallFileRendersFully() {
        let p = write("a.py", Data("print(1)\nprint(2)\n".utf8))
        let d = doc(TextLoader.load(path: p, format: .code("Python")))!
        #expect(d.totalLines == 2 && !d.truncated)
        #expect(RenderPolicy().decide(d, force: false) == .render)
    }

    @Test func tenThousandLinesIsSuppressedButForceable() {
        let body = (0..<12_000).map { "line \($0)" }.joined(separator: "\n")
        let p = write("big.py", Data(body.utf8))
        let d = doc(TextLoader.load(path: p, format: .code("Python")))!
        #expect(d.totalLines == 12_000)
        #expect(TextDocument.lineCount(d.head(lines: 2_000, bytes: TextLoader.headLimitBytes)) == 2_000)
        if case .suppressed = RenderPolicy().decide(d, force: false) {} else { Issue.record("expected suppression") }
        #expect(RenderPolicy().decide(d, force: true) == .render)
    }

    @Test func hugeFileReadsOnlyTheHead() {
        let line = String(repeating: "x", count: 99) + "\n"
        let p = write("huge.log", Data(String(repeating: line, count: 40_000).utf8)) // 4 MB > read limit
        let d = doc(TextLoader.load(path: p, format: .plain))!
        #expect(d.truncated)
        #expect(d.totalLines == 40_000) // still counted (streamed, ≤ 64 MB)
        #expect(d.text.utf8.count <= TextLoader.readLimitBytes)
    }

    @Test func giantSingleLineHeadIsCapped() {
        let p = write("blob.txt", Data(String(repeating: "a", count: 1_500_000).utf8))
        let d = doc(TextLoader.load(path: p, format: .plain))!
        #expect(d.text.utf8.count == 1_500_000)  // whole read window kept (forced render can use it)
        #expect(d.head(lines: 2_000, bytes: TextLoader.headLimitBytes).utf8.count <= TextLoader.headLimitBytes)
        // UTF-8 safe cut.
        let jp = TextDocument(text: String(repeating: "あ", count: 1000), format: .plain, fileBytes: 3000, totalLines: 1,
                              truncated: false, longestLine: 3000, encodingName: "UTF-8")
        #expect(jp.head(lines: 10, bytes: 100) == String(repeating: "あ", count: 33))
    }

    @Test func longLineSuppresses() {
        let p = write("min.js", Data(("var a=" + String(repeating: "1,", count: 10_000)).utf8))
        let d = doc(TextLoader.load(path: p, format: .code("JavaScript")))!
        if case .suppressed(let r) = RenderPolicy().decide(d, force: false) { #expect(r.contains("長い行")) }
        else { Issue.record("expected suppression") }
    }

    @Test func binaryAndShiftJIS() {
        #expect({ if case .binary = TextLoader.load(path: write("x.txt", Data([0x41, 0, 0x42])), format: .plain) { return true }; return false }())
        let sjis = "日本語のテキスト\n".data(using: .shiftJIS)!
        let d = doc(TextLoader.load(path: write("j.txt", sjis), format: .plain))!
        #expect(d.text == "日本語のテキスト\n")
        #expect(d.encodingName == "Shift_JIS")
    }

    @Test func lineCounting() {
        #expect(TextDocument.lineCount("a\nb") == 2)
        #expect(TextDocument.lineCount("a\nb\n") == 2)
        #expect(TextDocument.lineCount("") == 1)
    }

    @Test func formatsByExtension() {
        #expect(TextLoader.format(forExtension: "md") == .markdown)
        #expect(TextLoader.format(forExtension: "PY") == .code("Python"))
        #expect(TextLoader.format(forExtension: "log") == .plain)
        #expect(TextLoader.format(forExtension: "png") == nil)
        #expect(TextLoader.format(forExtension: "pdf") == nil)
    }
}
