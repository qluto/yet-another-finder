import Foundation
import Testing
@testable import YAFCore

@Suite struct ShelfTests {
    @Test func toggleAddDedupAndSources() {
        var s = Shelf()
        let a = Shelf.Item(path: "/x/a.txt", isDirectory: false)
        let b = Shelf.Item(path: "/y/b.txt", isDirectory: false)
        let c = Shelf.Item(path: "/x/c", isDirectory: true)
        #expect(s.toggle(a) == true)
        #expect(s.add(contentsOf: [a, b, c, b]) == 2)
        #expect(s.paths == ["/x/a.txt", "/y/b.txt", "/x/c"])
        #expect(s.sources.map(\.folder) == ["/x", "/y"])
        #expect(s.sources.map(\.count) == [2, 1])
        #expect(s.toggle(a) == false)
        #expect(s.paths == ["/y/b.txt", "/x/c"])
        s.relocate(["/y/b.txt": "/z/b.txt"])
        #expect(s.paths == ["/z/b.txt", "/x/c"])
    }

    @Test func restoreDropsMissing() throws {
        let root = try makeTree(["a.txt"], dirs: ["d"])
        defer { try? FileManager.default.removeItem(atPath: root) }
        let s = Shelf.restore(paths: [root + "/a.txt", root + "/gone", root + "/d"])
        #expect(s.paths == [root + "/a.txt", root + "/d"])
        #expect(s.items[1].isDirectory)
    }

    @Test func measureRecurses() throws {
        let root = try makeTree(["one", "d/two22", "d/e/three"])
        defer { try? FileManager.default.removeItem(atPath: root) }
        let m = ShelfMeasure.measure([root + "/one", root + "/d"])
        #expect(m.files == 3)
        #expect(m.bytes == Int64("one".count + "d/two22".count + "d/e/three".count))
        #expect(m.folders == 2)
        #expect(m.datalessFiles == 0)
    }
}

@Suite struct PastePlanTests {
    @Test func uniqueNames() {
        let taken: Set<String> = ["a.txt", "a 2.txt", "dir.v1", "shot 2.png"]
        #expect(PastePlan.uniqueName("b.txt", isDirectory: false) { taken.contains($0) } == "b.txt")
        #expect(PastePlan.uniqueName("a.txt", isDirectory: false) { taken.contains($0) } == "a 3.txt")
        #expect(PastePlan.uniqueName("dir.v1", isDirectory: true) { taken.contains($0) } == "dir.v1 2")
        #expect(PastePlan.uniqueName("shot 2.png", isDirectory: false) { taken.contains($0) } == "shot 3.png")
        #expect(PastePlan.uniqueName(".zshrc", isDirectory: false) { $0 == ".zshrc" } == ".zshrc 2")
    }

    @Test func planDetectsConflictsAndBlocks() throws {
        let root = try makeTree(["src/a.txt", "src/b.txt", "other/a.txt", "dst/a.txt"], dirs: ["src/sub"])
        defer { try? FileManager.default.removeItem(atPath: root) }
        let items = [
            Shelf.Item(path: root + "/src/a.txt", isDirectory: false),
            Shelf.Item(path: root + "/other/a.txt", isDirectory: false),
            Shelf.Item(path: root + "/src/b.txt", isDirectory: false),
            Shelf.Item(path: root + "/src", isDirectory: true),
            Shelf.Item(path: root + "/gone.txt", isDirectory: false),
        ]
        let plan = PastePlan.make(items: items, into: root + "/dst", mode: .copy)
        #expect(plan.conflicts == 2)
        #expect(plan.blocked == 1)
        let keep = plan.steps(.keepBoth).map { ($0.target as NSString).lastPathComponent }
        #expect(keep == ["a 2.txt", "a 3.txt", "b.txt", "src"])
        let replace = plan.steps(.replace)
        #expect(replace.map { ($0.target as NSString).lastPathComponent } == ["a.txt", "a 2.txt", "b.txt", "src"])
        #expect(replace.map(\.replaces) == [true, false, false, false])
        #expect(plan.steps(.skip).map { ($0.target as NSString).lastPathComponent } == ["b.txt", "src"])
        // a folder into its own subfolder; moving into the same folder
        let into = PastePlan.make(items: [items[3]], into: root + "/src/sub", mode: .copy)
        #expect(into.entries[0].blocked == .intoItself)
        let same = PastePlan.make(items: [items[0]], into: root + "/src", mode: .move)
        #expect(same.entries[0].blocked == .alreadyHere)
        // copying into the same folder duplicates instead of replacing itself
        let dup = PastePlan.make(items: [items[0]], into: root + "/src", mode: .copy)
        #expect(dup.steps(.replace).map { ($0.target as NSString).lastPathComponent } == ["a 2.txt"])
    }
}

@Suite struct FileOperatorTests {
    /// A Trash inside the temp tree so tests never touch ~/.Trash.
    func fakeTrash(_ root: String) -> Trasher {
        let dir = root + "/.trash"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return { url in
            let to = URL(fileURLWithPath: dir + "/" + UUID().uuidString + "-" + url.lastPathComponent)
            try FileManager.default.moveItem(at: url, to: to)
            return to
        }
    }
    func read(_ p: String) -> String? { try? String(contentsOfFile: p, encoding: .utf8) }

    @Test func copyReplaceAndUndo() throws {
        let root = try makeTree(["src/a.txt", "src/d/x.bin", "dst/a.txt"])
        defer { try? FileManager.default.removeItem(atPath: root) }
        try "new".write(toFile: root + "/src/a.txt", atomically: true, encoding: .utf8)
        try "old".write(toFile: root + "/dst/a.txt", atomically: true, encoding: .utf8)
        let trash = fakeTrash(root)
        let items = [Shelf.Item(path: root + "/src/a.txt", isDirectory: false), Shelf.Item(path: root + "/src/d", isDirectory: true)]
        let plan = PastePlan.make(items: items, into: root + "/dst", mode: .copy)
        let res = FileOperator.run(plan.steps(.replace), mode: .copy, destination: plan.destination, trash: trash)
        #expect(res.failures.isEmpty)
        #expect(read(root + "/dst/a.txt") == "new")
        #expect(PastePlan.exists(root + "/dst/d/x.bin"))
        #expect(PastePlan.exists(root + "/src/a.txt")) // copy keeps the source
        #expect(res.journal.targets == [root + "/dst/a.txt", root + "/dst/d"])
        let undo = FileOperator.undo(res.journal, trash: trash)
        #expect(undo.isEmpty)
        #expect(read(root + "/dst/a.txt") == "old") // replaced item restored from the Trash
        #expect(!PastePlan.exists(root + "/dst/d"))
    }

    @Test func trashAndUndo() throws {
        let root = try makeTree(["src/a.txt", "src/d/x.bin"])
        defer { try? FileManager.default.removeItem(atPath: root) }
        let trash = fakeTrash(root)
        let res = FileOperator.trash([root + "/src/a.txt", root + "/src/d"], in: root + "/src", trash: trash)
        #expect(res.failures.isEmpty)
        #expect(!PastePlan.exists(root + "/src/a.txt") && !PastePlan.exists(root + "/src/d"))
        #expect(res.journal.trashedCount == 2 && res.journal.targets.isEmpty)
        #expect(FileOperator.undo(res.journal, trash: trash).isEmpty)
        #expect(PastePlan.exists(root + "/src/a.txt") && PastePlan.exists(root + "/src/d/x.bin"))
        // A replace also leaves .trashed records, but that journal is not a trash.
        #expect(FileJournal(mode: .copy, destination: root).trashedCount == 0)
    }

    @Test func moveAndUndo() throws {
        let root = try makeTree(["src/a.txt", "src/d/x.bin"], dirs: ["dst"])
        defer { try? FileManager.default.removeItem(atPath: root) }
        let items = [Shelf.Item(path: root + "/src/a.txt", isDirectory: false), Shelf.Item(path: root + "/src/d", isDirectory: true)]
        let plan = PastePlan.make(items: items, into: root + "/dst", mode: .move)
        let res = FileOperator.run(plan.steps(.keepBoth), mode: .move, destination: plan.destination, trash: fakeTrash(root))
        #expect(res.failures.isEmpty)
        #expect(!PastePlan.exists(root + "/src/a.txt") && PastePlan.exists(root + "/dst/a.txt"))
        #expect(PastePlan.exists(root + "/dst/d/x.bin"))
        #expect(res.journal.moves == [root + "/src/a.txt": root + "/dst/a.txt", root + "/src/d": root + "/dst/d"])
        #expect(FileOperator.undo(res.journal).isEmpty)
        #expect(PastePlan.exists(root + "/src/a.txt") && PastePlan.exists(root + "/src/d/x.bin"))
        #expect(!PastePlan.exists(root + "/dst/a.txt"))
    }

    /// APFS treats NFC and NFD spellings as one name: the batch must not send both to the same target.
    @Test func normalizationTwinsBothSurvive() throws {
        let nfc = "ガ.txt".precomposedStringWithCanonicalMapping
        let nfd = "ガ.txt".decomposedStringWithCanonicalMapping
        #expect(Array(nfc.utf8) != Array(nfd.utf8))
        let root = try makeTree([], dirs: ["x", "y", "dst"])
        defer { try? FileManager.default.removeItem(atPath: root) }
        try "x".write(toFile: root + "/x/" + nfc, atomically: false, encoding: .utf8)
        try "y".write(toFile: root + "/y/" + nfd, atomically: false, encoding: .utf8)
        let items = [Shelf.Item(path: root + "/x/" + nfc, isDirectory: false), Shelf.Item(path: root + "/y/" + nfd, isDirectory: false)]
        for mode in [PasteMode.copy, .move] {
            let plan = PastePlan.make(items: items.map { Shelf.Item(path: mode == .copy ? $0.path : $0.path, isDirectory: false) },
                                      into: root + "/dst", mode: mode)
            let res = FileOperator.run(plan.steps(.keepBoth), mode: mode, destination: plan.destination, trash: fakeTrash(root))
            #expect(res.failures.isEmpty, "\(mode): \(res.failures)")
            let out = try FileManager.default.contentsOfDirectory(atPath: root + "/dst").sorted()
            #expect(out.count == 2, "\(mode): \(out)")
            let texts = Set(out.compactMap { read(root + "/dst/" + $0) })
            #expect(texts == ["x", "y"], "\(mode)")
            #expect(FileOperator.undo(res.journal, trash: fakeTrash(root)).isEmpty)
        }
    }

    /// A target that appears between planning and running is never overwritten or deleted.
    @Test func targetAppearingLateIsLeftAlone() throws {
        let root = try makeTree(["src/a.txt", "src/b.txt"], dirs: ["dst"])
        defer { try? FileManager.default.removeItem(atPath: root) }
        let items = [Shelf.Item(path: root + "/src/a.txt", isDirectory: false), Shelf.Item(path: root + "/src/b.txt", isDirectory: false)]
        for mode in [PasteMode.copy, .move] {
            let plan = PastePlan.make(items: items, into: root + "/dst", mode: mode)
            let steps = plan.steps(.keepBoth)
            try "intruder".write(toFile: root + "/dst/a.txt", atomically: false, encoding: .utf8)
            let res = FileOperator.run(steps, mode: mode, destination: plan.destination, trash: fakeTrash(root))
            #expect(read(root + "/dst/a.txt") == "intruder", "\(mode)")
            #expect(res.failures.count == 1, "\(mode): \(res.failures)")
            #expect(PastePlan.exists(root + "/src/a.txt"), "\(mode)")
            #expect(FileOperator.undo(res.journal, trash: fakeTrash(root)).isEmpty)
            try FileManager.default.removeItem(atPath: root + "/dst/a.txt")
        }
        // Same for a folder: an existing folder at the target is neither merged into nor nested into.
        try FileManager.default.createDirectory(atPath: root + "/src/d", withIntermediateDirectories: true)
        try "new".write(toFile: root + "/src/d/f.txt", atomically: false, encoding: .utf8)
        for mode in [PasteMode.copy, .move] {
            let plan = PastePlan.make(items: [Shelf.Item(path: root + "/src/d", isDirectory: true)], into: root + "/dst", mode: mode)
            let steps = plan.steps(.keepBoth)
            try FileManager.default.createDirectory(atPath: root + "/dst/d", withIntermediateDirectories: true)
            try "keep".write(toFile: root + "/dst/d/k.txt", atomically: false, encoding: .utf8)
            let res = FileOperator.run(steps, mode: mode, destination: plan.destination, trash: fakeTrash(root))
            #expect(res.failures.count == 1, "\(mode)")
            #expect(try FileManager.default.contentsOfDirectory(atPath: root + "/dst/d") == ["k.txt"], "\(mode)")
            #expect(read(root + "/src/d/f.txt") == "new")
            #expect(try FileManager.default.contentsOfDirectory(atPath: root + "/dst").filter { $0.contains("partial") }.isEmpty)
            try FileManager.default.removeItem(atPath: root + "/dst/d")
        }
    }

    @Test func copyReportsBytesAndHonorsCancel() throws {
        let root = try makeTree(["src/a", "src/b"], dirs: ["dst"])
        defer { try? FileManager.default.removeItem(atPath: root) }
        try Data(count: 300_000).write(to: URL(fileURLWithPath: root + "/src/a"))
        let items = [Shelf.Item(path: root + "/src/a", isDirectory: false), Shelf.Item(path: root + "/src/b", isDirectory: false)]
        let plan = PastePlan.make(items: items, into: root + "/dst", mode: .copy)
        final class Box: @unchecked Sendable { var last: FileOpProgress? }
        let box = Box()
        let res = FileOperator.run(plan.steps(.keepBoth), mode: .copy, destination: plan.destination, progress: { box.last = $0 })
        #expect(box.last?.itemsDone == 2)
        #expect(box.last?.bytesDone == 300_000 + Int64("src/b".count))
        #expect(res.journal.targets.count == 2)
        // cancelled before starting: nothing copied, reported as cancelled
        let token = CancelToken(); token.cancel()
        let plan2 = PastePlan.make(items: items, into: root + "/dst", mode: .copy)
        let res2 = FileOperator.run(plan2.steps(.keepBoth), mode: .copy, destination: plan2.destination, cancel: token)
        #expect(res2.cancelled && res2.journal.records.isEmpty)
    }
}

/// Cross-volume paths (real copy + byte progress + cancel). Opt-in: set YAF_XVOL_DIR to a folder
/// on another volume (e.g. a mounted HFS+ disk image) — temp dirs are on the boot volume.
@Suite struct CrossVolumeTests {
    @Test func moveAcrossVolumesWithProgressAndCancel() throws {
        guard let other = ProcessInfo.processInfo.environment["YAF_XVOL_DIR"] else { return }
        let root = try makeTree([], dirs: ["src"])
        defer { try? FileManager.default.removeItem(atPath: root) }
        let dst = other + "/yaf-xvol-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dst, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dst) }
        let big = 64 << 20
        try Data(count: big).write(to: URL(fileURLWithPath: root + "/src/big.bin"))
        let item = [Shelf.Item(path: root + "/src/big.bin", isDirectory: false)]
        // cancel part-way: partial copy removed, source kept
        let token = CancelToken()
        let plan = PastePlan.make(items: item, into: dst, mode: .move)
        let r1 = FileOperator.run(plan.steps(.keepBoth), mode: .move, destination: dst, cancel: token,
                                  progress: { p in if p.bytesDone > 0 { token.cancel() } })
        #expect(r1.cancelled)
        #expect(PastePlan.exists(root + "/src/big.bin"))
        #expect(!PastePlan.exists(dst + "/big.bin"))
        // full move: progress reaches the size, source deleted, undo brings it back
        final class Box: @unchecked Sendable { var updates = 0; var last: Int64 = 0 }
        let box = Box()
        let r2 = FileOperator.run(plan.steps(.keepBoth), mode: .move, destination: dst,
                                  progress: { p in box.updates += 1; box.last = p.bytesDone })
        #expect(r2.failures.isEmpty && !r2.cancelled)
        #expect(box.updates > 3 && box.last == Int64(big))
        #expect(!PastePlan.exists(root + "/src/big.bin") && PastePlan.exists(dst + "/big.bin"))
        #expect(FileOperator.undo(r2.journal).isEmpty)
        #expect(PastePlan.exists(root + "/src/big.bin") && !PastePlan.exists(dst + "/big.bin"))
    }
}
