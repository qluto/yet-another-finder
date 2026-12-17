import Foundation
import Testing
@testable import YAFCore

func score(_ q: String, _ path: String) -> Int32? {
    let query = FuzzyQuery(q)
    let bytes = Array(path.precomposedStringWithCanonicalMapping.utf8)
    let text = query.caseSensitive ? bytes : bytes.map { ($0 >= 65 && $0 <= 90) ? $0 | 0x20 : $0 }
    let base = (path.lastIndex(of: "/").map { path.utf8.distance(from: path.startIndex, to: $0) + 1 }) ?? 0
    return text.withUnsafeBufferPointer { FuzzyMatcher.score(query, text: $0, start: 0, end: text.count, baseOffset: base) }
}

@Suite struct MatcherTests {
    @Test func subsequenceMatching() {
        #expect(score("abc", "a/b/c") != nil)
        #expect(score("abc", "acb") == nil)
        #expect(score("", "anything") == 0)
    }

    @Test func smartCase() {
        #expect(score("readme", "README.md") != nil)
        #expect(score("README", "readme.md") == nil)
        #expect(score("Read", "Readme") != nil)
    }

    @Test func termsAreANDed() {
        #expect(score("src comp", "src/components/Button.tsx") != nil)
        #expect(score("src zzz", "src/components/Button.tsx") == nil)
    }

    @Test func boundaryAndBasenameRankHigher() {
        let tight = score("main", "Sources/main.swift")!
        let scattered = score("main", "my/app/in/node.swift")!
        #expect(tight > scattered)
        #expect(score("btn", "ui/Button.tsx")! < score("btn", "ui/btn.tsx")!)
    }

    @Test func wordInitialsBeatScatteredBasenameLetters() {
        let initials = score("yaf", "yet-another-finder/Sources/YAF/main.swift")!
        let scattered = score("yaf", "vista/YoutubeVistaForm.swift")!
        #expect(initials > scattered)
        // Highlight follows the chosen alignment (the contiguous "YAF" directory).
        #expect(FuzzyMatcher.matchedRanges(FuzzyQuery("yaf"), in: "yet-another-finder/Sources/YAF/main.swift") == [27..<28, 28..<29, 29..<30])
    }

    @Test func japaneseNFDPathMatchesNFCQuery() {
        // "が" stored decomposed (か + U+3099) on disk must match IME-composed input.
        let nfd = "資料/か\u{3099}いよう.txt"
        let chunkBuilt: IndexChunk = {
            var b = ChunkBuilder()
            Array(nfd.utf8).withUnsafeBytes { b.append(dirPrefix: [], name: $0, size: 0, mtime: 0, flags: []) }
            return b.take()!
        }()
        let stored = chunkBuilt.path(0)
        #expect(stored == "資料/がいよう.txt")
        #expect(score("がいよう", stored) != nil)
        #expect(score("資料", stored) != nil)
        #expect(score("が", "か") == nil)
    }

    @Test func multibyteUnitsDoNotMatchAcrossCharacters() {
        // "あ" = E3 81 82; "が" = E3 81 8C. Byte-level subsequence must not fake a match.
        #expect(score("が", "あいう\u{3063}") == nil)
    }

    @Test func refinesOnlyOnExtension() {
        #expect(FuzzyQuery("abc").refines(FuzzyQuery("ab")))
        #expect(!FuzzyQuery("ab").refines(FuzzyQuery("abc")))
        #expect(!FuzzyQuery("ax").refines(FuzzyQuery("ab")))
        #expect(FuzzyQuery("abC").refines(FuzzyQuery("ab")))
    }
}

@Suite struct SearchSessionTests {
    func buildIndex() throws -> (FileIndex, String) {
        var files = ["Sources/App/main.swift", "Sources/App/View.swift", "README.md", "docs/guide.md", "資料/がいよう.txt"]
        files += (0..<5000).map { "gen/batch\($0 / 100)/file\($0).txt" }
        let root = try makeTree(files)
        let index = FileIndex(root: root)
        ParallelWalker.walk(index: index)
        return (index, root)
    }

    func paths(_ r: SearchResult, _ snap: FileIndex.Snapshot) -> [String] {
        r.top.map { snap.chunks[Int($0.chunk)].path(Int($0.index)) }
    }

    @Test func incrementalEqualsFull() throws {
        let (index, root) = try buildIndex()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let snap = index.snapshot()
        let session = SearchSession(limit: 50)
        var last: SearchResult?
        for q in ["f", "fi", "fil", "file4", "file42"] {
            last = session.search(FuzzyQuery(q), in: snap)
            let full = SearchSession(limit: 50).search(FuzzyQuery(q), in: snap)
            #expect(last!.total == full.total)
            #expect(paths(last!, snap) == paths(full, snap))
        }
        #expect(last!.refined)
        #expect(paths(last!, snap).first == "gen/batch0/file42.txt")
    }

    @Test func sessionDoesNotReuseHitsAcrossIndexes() throws {
        let (a, rootA) = try buildIndex()
        defer { try? FileManager.default.removeItem(atPath: rootA) }
        let rootB = try makeTree(["only/one.swift"])
        defer { try? FileManager.default.removeItem(atPath: rootB) }
        let b = FileIndex(root: rootB)
        ParallelWalker.walk(index: b)
        let session = SearchSession(limit: 50)
        _ = session.search(FuzzyQuery("s"), in: a.snapshot())
        let r = session.search(FuzzyQuery("s"), in: b.snapshot())
        #expect(!r.refined)
        #expect(r.total == SearchSession(limit: 50).search(FuzzyQuery("s"), in: b.snapshot()).total)
    }

    /// The index keeps paths as on disk (no lower-cased copy): a case-insensitive search folds
    /// while it reads, and must score exactly like matching an already lower-cased path.
    @Test func foldingWhileReadingEqualsLowerCasedText() {
        let paths = ["Sources/YAF/BrowserWindowController.swift", "Docs/README.md", "IMG_0042.JPG", "a/B/c/D-e_F.Txt",
                     "資料/がいよう.TXT", "Library/Caches/com.Apple.X", "[x]/@at/`tick`/{b}", "Icon\r"]
        let queries = ["yaf", "bwc", "readme", "img", "jpg", "dfe", "がい txt", "lib cache apple", "@", "`", "[", "{", "icon"]
        for p in paths {
            let raw = Array(p.utf8)
            let base = (raw.lastIndex(of: UInt8(ascii: "/")).map { $0 + 1 }) ?? 0
            for q in queries {
                let query = FuzzyQuery(q)
                #expect(!query.caseSensitive)
                let folded = raw.withUnsafeBufferPointer { FuzzyMatcher.score(query, $0, 0, raw.count, base, ASCIILower.self) }
                #expect(folded == score(q, p), "\(q) in \(p)")
            }
        }
    }

    @Test func searchIgnoresCaseUnlessTheQueryHasUpperCase() throws {
        let root = try makeTree(["Docs/README.md", "notes/readme.txt", "Photos/IMG_0001.JPG", "Photos/img_0002.jpg"])
        defer { try? FileManager.default.removeItem(atPath: root) }
        let index = FileIndex(root: root)
        ParallelWalker.walk(index: index)
        let snap = index.snapshot()
        func found(_ q: String) -> Set<String> { Set(paths(SearchSession(limit: 50).search(FuzzyQuery(q), in: snap), snap)) }
        #expect(found("readme") == ["Docs/README.md", "notes/readme.txt"])
        #expect(found("README") == ["Docs/README.md"])
        #expect(found("ext:jpg") == ["Photos/IMG_0001.JPG", "Photos/img_0002.jpg"])
        #expect(found("ext:JPG img") == ["Photos/IMG_0001.JPG", "Photos/img_0002.jpg"])
        #expect(found("kind:image") == ["Photos/IMG_0001.JPG", "Photos/img_0002.jpg"])
    }

    @Test func scopeRestrictsAndRelativizes() throws {
        let (index, root) = try buildIndex()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let snap = index.snapshot()
        let r = SearchSession(scope: "Sources", limit: 50).search(FuzzyQuery("swift"), in: snap)
        let ps = paths(r, snap)
        #expect(Set(ps) == ["Sources/App/main.swift", "Sources/App/View.swift"])
        // "s" of "Sources" must not count: the scope prefix is not part of the haystack.
        let none = SearchSession(scope: "docs", limit: 50).search(FuzzyQuery("docs"), in: snap)
        #expect(none.total == 0)
    }

    @Test func statsAggregateByChild() throws {
        let root = try makeTree(["a/1.png", "a/2.png", "b/c/3.swift", "top.md"])
        defer { try? FileManager.default.removeItem(atPath: root) }
        let index = FileIndex(root: root)
        ParallelWalker.walk(index: index)
        let st = DirectoryStats.compute(snapshot: index.snapshot(), scope: "")
        #expect(st.fileCount == 4)
        #expect(st.dirCount == 3)
        let a = st.children.first { $0.name == "a" }!
        #expect(a.files == 2 && a.isDirectory && a.dominantKind == .image)
        #expect(st.children.first { $0.name == "top.md" }?.isDirectory == false)
        // Size-only pass (used for the folder size column) must not track recents.
        let sizesOnly = DirectoryStats.compute(snapshot: index.snapshot(), scope: "", recentLimit: 0)
        #expect(sizesOnly.recent.isEmpty && sizesOnly.fileCount == 4)
        let sub = DirectoryStats.compute(snapshot: index.snapshot(), scope: "b")
        #expect(sub.children.map(\.name) == ["c"])
    }
}

@Suite struct HighlightAndTreemapTests {
    @Test func highlightRanges() {
        let r = FuzzyMatcher.matchedRanges(FuzzyQuery("mns"), in: "Sources/main.swift")
        #expect(r.count == 3)
        #expect(FuzzyMatcher.matchedRanges(FuzzyQuery("が"), in: "a/がx") == [2..<5])
    }

    @Test func treemapConservesAreaAndStaysInside() {
        let rect = CGRect(x: 0, y: 0, width: 300, height: 200)
        let values: [Double] = [50, 30, 10, 5, 3, 2]
        let rects = Treemap.layout(values, in: rect)
        let area = rects.reduce(0.0) { $0 + Double($1.width * $1.height) }
        #expect(abs(area - 60000) < 1)
        for (r, v) in zip(rects, values) {
            #expect(rect.insetBy(dx: -0.01, dy: -0.01).contains(r))
            #expect(abs(Double(r.width * r.height) - v / 100 * 60000) < 1)
        }
    }
}
