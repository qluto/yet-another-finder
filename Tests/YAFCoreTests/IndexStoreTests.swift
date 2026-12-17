import Foundation
import Synchronization
import Testing
@testable import YAFCore

@Suite struct IndexStoreTests {
    let fm = FileManager.default

    func tempStore(minEntries: Int = 0) -> IndexStore {
        IndexStore(directory: fm.temporaryDirectory.appendingPathComponent("yaf-store-\(UUID().uuidString)"), minEntries: minEntries)
    }

    func walked(_ root: String, _ opts: WalkOptions = WalkOptions(threads: 2)) -> FileIndex {
        let idx = FileIndex(root: root)
        ParallelWalker.walk(index: idx, options: opts)
        return idx
    }

    struct Entry: Hashable, CustomStringConvertible {
        let path: String, size: Int64, mtime: Int64, flags: UInt8
        var description: String { "\(path) \(size) \(mtime) \(flags)" }
    }
    func entries(_ index: FileIndex) -> [Entry] {
        var out: [Entry] = []
        for c in index.snapshot().chunks {
            for i in 0..<c.count { out.append(Entry(path: c.path(i), size: c.sizes[i], mtime: c.mtimes[i], flags: c.flags[i].rawValue)) }
        }
        return out.sorted { $0.path < $1.path }
    }

    static let files = ["a.txt", "B/Upper.SWIFT", "b2/d/e.md", "日本語/が.txt", "b2/pkg.app/Contents/x", "deep/1/2/3/4/f.c"]

    // MARK: Round trip

    @Test func roundTripKeepsEveryArray() throws {
        let root = try makeTree(Self.files, dirs: ["empty"])
        let store = tempStore()
        defer { try? fm.removeItem(atPath: root); try? fm.removeItem(at: store.directory) }
        let opts = WalkOptions(threads: 2)
        let idx = walked(root, opts)
        #expect(store.save(idx.snapshot(), root: root, options: opts, lastEventId: 12345))
        let (chunks, header) = try #require(store.load(root: root, options: opts))
        #expect(header.root == root && header.lastEventId == 12345 && header.optionsKey == opts.key)
        #expect(header.entryCount == idx.snapshot().entryCount)
        let orig = idx.snapshot().chunks
        #expect(chunks.count == orig.count)
        for (a, b) in zip(chunks, orig) {
            #expect(a.bytes == b.bytes)
            #expect(a.starts == b.starts)
            #expect(a.baseOffsets == b.baseOffsets)
            #expect(a.sizes == b.sizes)
            #expect(a.mtimes == b.mtimes)
            #expect(a.flags.map(\.rawValue) == b.flags.map(\.rawValue))
        }
        // restore(): a complete index, searchable like the walked one.
        let fresh = FileIndex(root: root)
        #expect(store.restore(into: fresh, options: opts) != nil)
        let snap = fresh.snapshot()
        #expect(snap.complete && snap.entryCount == idx.snapshot().entryCount)
        #expect(SearchSession().search(FuzzyQuery("upper"), in: snap).total == 1)
        #expect(entries(fresh) == entries(idx))
    }

    @Test func smallIndexesAndIncompleteOnesAreNotSaved() throws {
        let root = try makeTree(Self.files)
        let store = tempStore(minEntries: 1000)
        defer { try? fm.removeItem(atPath: root); try? fm.removeItem(at: store.directory) }
        let opts = WalkOptions(threads: 2)
        #expect(!store.save(walked(root, opts).snapshot(), root: root, options: opts, lastEventId: 1))
        #expect(!tempStore().save(FileIndex(root: root).snapshot(), root: root, options: opts, lastEventId: 1)) // not complete
        #expect(store.load(root: root, options: opts) == nil)
        #expect(store.catalog().isEmpty)
    }

    // MARK: Bad files

    @Test func truncatedFilesLoadAsNilAndAreDeleted() throws {
        let root = try makeTree(Self.files)
        let store = tempStore()
        defer { try? fm.removeItem(atPath: root); try? fm.removeItem(at: store.directory) }
        let opts = WalkOptions(threads: 2)
        #expect(store.save(walked(root, opts).snapshot(), root: root, options: opts, lastEventId: 7))
        let url = store.fileURL(root: root, optionsKey: opts.key)
        let good = try Data(contentsOf: url)
        for cut in 0..<good.count {
            try good.prefix(cut).write(to: url)
            #expect(store.load(root: root, options: opts) == nil, "prefix of \(cut) bytes")
            #expect(!fm.fileExists(atPath: url.path))
        }
        try (good + Data([0])).write(to: url) // trailing junk
        #expect(store.load(root: root, options: opts) == nil)
        try good.write(to: url)
        #expect(store.load(root: root, options: opts) != nil)
    }

    @Test func garbageAndFlippedBytesNeverCrash() throws {
        let root = try makeTree(Self.files)
        let store = tempStore()
        defer { try? fm.removeItem(atPath: root); try? fm.removeItem(at: store.directory) }
        let opts = WalkOptions(threads: 2)
        let idx = walked(root, opts)
        #expect(store.save(idx.snapshot(), root: root, options: opts, lastEventId: 7))
        let url = store.fileURL(root: root, optionsKey: opts.key)
        let good = try Data(contentsOf: url)
        var rng = SystemRandomNumberGenerator()
        try Data((0..<4096).map { _ in UInt8.random(in: 0...255, using: &rng) }).write(to: url)
        #expect(store.load(root: root, options: opts) == nil)
        // Every single byte set to 0xFF in turn: either rejected, or loaded into something that
        // can be walked over safely (a changed size or name byte is not detectable).
        for i in 0..<good.count {
            var bad = good
            bad[i] = 0xFF
            try bad.write(to: url)
            if let (chunks, header) = store.load(root: root, options: opts) {
                var n = 0
                for c in chunks { for j in 0..<c.count { n += c.path(j).utf8.count >= 0 ? 1 : 0 } }
                #expect(n == header.entryCount)
            }
        }
    }

    @Test func otherOptionsOrAnotherEventHistoryAreRejected() throws {
        let root = try makeTree(Self.files)
        let store = tempStore()
        defer { try? fm.removeItem(atPath: root); try? fm.removeItem(at: store.directory) }
        let opts = WalkOptions(threads: 2)
        #expect(store.save(walked(root, opts).snapshot(), root: root, options: opts, lastEventId: 7))
        let url = store.fileURL(root: root, optionsKey: opts.key)
        let good = try Data(contentsOf: url)

        // Other options: a different file name, so nothing is found…
        let hidden = WalkOptions(includeHidden: true, threads: 2)
        #expect(hidden.key != opts.key)
        var pruned = opts
        pruned.prunedNames.insert("deep")
        #expect(pruned.key != opts.key)
        #expect(store.load(root: root, options: hidden) == nil)
        // …and a file that claims to be for them but was written with others is thrown away.
        let wrong = store.fileURL(root: root, optionsKey: hidden.key)
        try good.write(to: wrong)
        #expect(store.load(root: root, options: hidden) == nil)
        #expect(!fm.fileExists(atPath: wrong.path))

        // The volume's event history was reset since (different UUID): the saved id is meaningless.
        let uuid = try #require(IndexStore.volumeUUID(of: root)).uuid
        let other = String(uuid.reversed())
        #expect(other != uuid)
        let text = try #require(String(data: good, encoding: .isoLatin1)).replacingOccurrences(of: uuid, with: other)
        try #require(text.data(using: .isoLatin1)).write(to: url)
        #expect(store.load(root: root, options: opts) == nil)
        #expect(!fm.fileExists(atPath: url.path))

        // Root gone: nothing to load, but the file is left alone (the volume may come back).
        try good.write(to: url)
        try fm.moveItem(atPath: root, toPath: root + "-moved")
        defer { try? fm.removeItem(atPath: root + "-moved") }
        #expect(store.load(root: root, options: opts) == nil)
        #expect(fm.fileExists(atPath: url.path))
    }

    // MARK: Catalog

    @Test func catalogFindsNearestSavedAncestor() throws {
        let root = try makeTree(["a/b/c/f.txt", "a/x.txt", "z/y.txt"])
        let store = tempStore()
        defer { try? fm.removeItem(atPath: root); try? fm.removeItem(at: store.directory) }
        let opts = WalkOptions(threads: 2), hidden = WalkOptions(includeHidden: true, threads: 2)
        for (r, o) in [(root, opts), (root + "/a", opts), (root + "/a/b", hidden), (root + "/z", opts)] {
            #expect(store.save(walked(r, o).snapshot(), root: r, options: o, lastEventId: 1))
        }
        let cat = store.catalog()
        #expect(cat.count == 4)
        func roots(_ p: String, _ o: WalkOptions) -> [String] {
            IndexStore.candidates(in: cat, covering: p, optionsKey: o.key).map(\.root)
        }
        #expect(roots(root + "/a/b/c", opts) == [root + "/a", root])
        #expect(roots(root + "/a/b/c", hidden) == [root + "/a/b"])
        #expect(roots(root + "/a", opts) == [root + "/a", root])
        #expect(roots(root, opts) == [root])
        #expect(roots(root + "-sibling", opts) == [])      // a prefix of the name is not an ancestor
        #expect(roots((root as NSString).deletingLastPathComponent, opts) == [])

        // prune keeps the newest files only.
        store.prune(maxFiles: 2)
        #expect(store.catalog().count == 2)
        store.prune(maxFiles: 8, maxBytes: 1)
        #expect(store.catalog().isEmpty)
    }

    // MARK: Coverage

    @Test(arguments: [false, true])
    func coverageAgreesWithTheWalk(hidden: Bool) throws {
        let root = try makeTree(["real/sub/f", "real/sub/deeper/g", "node_modules/x/y/f", ".dot/in/f", "My.app/Contents/f",
                                 "real/.hid/k/f", "real/node_modules/m/f", "real/Doc.rtfd/r/f", "plain.txt"], dirs: ["real/empty"])
        defer { try? fm.removeItem(atPath: root) }
        try fm.createSymbolicLink(atPath: root + "/link", withDestinationPath: root + "/real")
        try fm.createSymbolicLink(atPath: root + "/real/sub/loop", withDestinationPath: root)
        let opts = WalkOptions(includeHidden: hidden, threads: 2)
        let idx = walked(root, opts)
        let updater = try #require(IndexUpdater(index: idx, options: opts))
        // Every path on disk (files and links too), plus paths *through* the symlink.
        var candidates = ["", "link/sub", "link/empty", "missing", "real/missing/x"]
        let e = try #require(fm.enumerator(atPath: root))
        while let rel = e.nextObject() as? String { candidates.append(rel) }
        #expect(candidates.count > 25)
        var covered = 0
        for rel in candidates {
            let path = rel.isEmpty ? root : root + "/" + rel
            let want = updater.isIndexedFolder(rel)
            #expect(IndexCoverage.covers(root: root, path: path, options: opts) == want, "\(rel) (hidden=\(hidden))")
            if want { covered += 1 }
        }
        // "", real, real/sub, real/sub/deeper, real/empty (+ .dot, .dot/in, real/.hid, real/.hid/k).
        // Not: node_modules and below, the packages, anything through a symlink, files.
        #expect(covered == (hidden ? 9 : 5))
        #expect(!IndexCoverage.covers(root: root, path: root + "/node_modules", options: opts))
        #expect(!IndexCoverage.covers(root: root, path: root + "/node_modules/x", options: opts))
        #expect(IndexCoverage.covers(root: root + "/node_modules", path: root + "/node_modules/x/y", options: opts))
        #expect(IndexCoverage.covers(root: root, path: root + "/.dot/in", options: opts) == hidden)
        #expect(!IndexCoverage.covers(root: root, path: (root as NSString).deletingLastPathComponent, options: opts))
        #expect(!IndexCoverage.covers(root: root + "/gone", path: root + "/gone", options: opts))
    }

    @Test func configuredOptionsReadPrunedNames() throws {
        let suite = "yaf-test-\(UUID().uuidString)"
        let d = try #require(UserDefaults(suiteName: suite))
        defer { d.removePersistentDomain(forName: suite) }
        #expect(WalkOptions.configured(includeHidden: false, defaults: d).prunedNames == WalkOptions().prunedNames)
        #expect(WalkOptions.configured(includeHidden: false, defaults: d).key == WalkOptions().key)
        d.set(["target", "", "a/b", "node_modules"], forKey: WalkOptions.prunedNamesDefaultsKey)
        let o = WalkOptions.configured(includeHidden: true, defaults: d)
        #expect(o.prunedNames == ["target", "node_modules"] && o.includeHidden)
        #expect(o.key != WalkOptions(includeHidden: true).key)
        var threads = WalkOptions(); threads.threads = 1
        #expect(threads.key == WalkOptions().key) // how fast, not what
    }

    // MARK: Replay

    /// Save, change the disk while nobody watches, load, replay from the saved event id:
    /// the result must equal a fresh walk.
    @Test func loadThenReplayCatchesUpWithTheDisk() throws {
        let root = try makeTree(["keep/a.txt", "keep/b.txt", "gone/x.txt", "gone/in/y.txt", "edit/f.txt", "mv/old/q.txt"], dirs: ["void"])
        let store = tempStore()
        defer { try? fm.removeItem(atPath: root); try? fm.removeItem(at: store.directory) }
        let opts = WalkOptions(threads: 2)
        // As the app does: the id first, then the walk.
        let id = FSEventWatcher.currentEventId
        let before = walked(root, opts)
        #expect(store.save(before.snapshot(), root: root, options: opts, lastEventId: id))

        Thread.sleep(forTimeInterval: 1.05) // directory mtimes have 1 s resolution
        try Data("x".utf8).write(to: URL(fileURLWithPath: root + "/keep/new.txt"))
        try fm.removeItem(atPath: root + "/keep/a.txt")
        try fm.removeItem(atPath: root + "/gone")
        try Data("much longer than before".utf8).write(to: URL(fileURLWithPath: root + "/edit/f.txt"))
        try fm.createDirectory(atPath: root + "/fresh/deep/er", withIntermediateDirectories: true)
        try Data("n".utf8).write(to: URL(fileURLWithPath: root + "/fresh/deep/er/n.txt"))
        try fm.moveItem(atPath: root + "/mv/old", toPath: root + "/mv/new")
        try Data("v".utf8).write(to: URL(fileURLWithPath: root + "/void/v.txt"))
        Thread.sleep(forTimeInterval: 0.5)

        let idx = FileIndex(root: root)
        let header = try #require(store.restore(into: idx, options: opts))
        #expect(header.lastEventId == id)
        #expect(entries(idx) == entries(before)) // stale, as saved
        let updater = try #require(IndexUpdater(index: idx, options: opts))
        let queue = DispatchQueue(label: "test.replay")
        let state = Mutex((done: false, lastId: UInt64(0), batches: 0))
        let watcher = try #require(FSEventWatcher(root: root, latency: 0.05, sinceWhen: header.lastEventId, queue: queue) { batch in
            if !batch.events.isEmpty {
                _ = updater.apply(batch.events.map { IndexChange(relPath: $0.relPath, recursive: $0.mustScanSubdirs) })
            }
            state.withLock {
                $0.batches += 1
                $0.lastId = max($0.lastId, batch.lastEventId)
                if batch.historyDone { $0.done = true }
            }
        })
        defer { watcher.stop() }
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline, !state.withLock({ $0.done }) { Thread.sleep(forTimeInterval: 0.02) }
        #expect(state.withLock { $0.done }, "history replay never finished")
        queue.sync {}
        let want = entries(walked(root, opts)), got = entries(idx)
        #expect(got == want, "missing \(Set(want).subtracting(got)) extra \(Set(got).subtracting(want))")
        #expect(state.withLock { $0.lastId } > id)
        #expect(got.contains { $0.path == "fresh/deep/er/n.txt" } && !got.contains { $0.path.hasPrefix("gone") })

        // Saved again with the new id, the next replay has nothing left to do.
        let newId = state.withLock { $0.lastId }
        #expect(store.save(idx.snapshot(), root: root, options: opts, lastEventId: newId))
        let again = FileIndex(root: root)
        #expect(store.restore(into: again, options: opts)?.lastEventId == newId)
        #expect(entries(again) == want)
    }

    // MARK: Mapped storage

    /// Loaded chunks are read in place from the file: every array is aligned for its type, and
    /// the data stays readable after the file is replaced (save = rename) or deleted.
    @Test func loadedChunksAreMappedAlignedAndOutliveTheFile() throws {
        // Odd path lengths, so the arrays after `bytes` would be misaligned without padding.
        let root = try makeTree(["a", "bb/ccc", "dddd/eeeee/ffffff.x", "日本語/が.txt"] + (0..<300).map { "n/\($0)" })
        let store = tempStore()
        defer { try? fm.removeItem(atPath: root); try? fm.removeItem(at: store.directory) }
        let opts = WalkOptions(threads: 2)
        let idx = walked(root, opts)
        #expect(store.save(idx.snapshot(), root: root, options: opts, lastEventId: 1))
        let loaded = FileIndex(root: root)
        _ = try #require(store.restore(into: loaded, options: opts))
        for c in loaded.snapshot().chunks {
            func aligned<T>(_ col: Column<T>) -> Bool { Int(bitPattern: col.base.baseAddress) % MemoryLayout<T>.alignment == 0 }
            #expect(aligned(c.starts) && aligned(c.baseOffsets) && aligned(c.sizes) && aligned(c.mtimes))
        }
        // Replaced by a new save, then deleted: the loaded index keeps its contents.
        #expect(store.save(walked(root, opts).snapshot(), root: root, options: opts, lastEventId: 2))
        store.remove(root: root, options: opts)
        #expect(entries(loaded) == entries(idx))
        #expect(SearchSession(limit: 10).search(FuzzyQuery("が"), in: loaded.snapshot()).total == 1)
    }

    /// After a fresh walk is saved, the index switches to the mapped copy: same generation (search
    /// positions stay valid), same entries, and updates keep working on top of it.
    @Test func walkedIndexSwitchesToTheSavedCopy() throws {
        let root = try makeTree(["keep/a.txt", "keep/b.txt", "x/y/z.md"] + (0..<5000).map { "gen/\($0 / 100)/f\($0)" })
        let store = tempStore()
        defer { try? fm.removeItem(atPath: root); try? fm.removeItem(at: store.directory) }
        let opts = WalkOptions(threads: 2)
        let idx = walked(root, opts)
        let updater = try #require(IndexUpdater(index: idx, options: opts))
        let before = idx.snapshot()
        let hits = SearchSession(limit: 50).search(FuzzyQuery("f42"), in: before)
        #expect(store.save(before, root: root, options: opts, lastEventId: 1))
        let mapped = try #require(store.load(root: root, options: opts)?.chunks)
        #expect(updater.useSaved(mapped))
        let after = idx.snapshot()
        #expect(after.indexID == before.indexID)
        #expect(zip(after.chunks, mapped).allSatisfy { $0 === $1 })
        #expect(entries(idx) == entries(walked(root, opts)))
        for h in hits.top { #expect(before.chunks[Int(h.chunk)].path(Int(h.index)) == after.chunks[Int(h.chunk)].path(Int(h.index))) }
        // A different shape is refused and changes nothing.
        if mapped.count > 1 { #expect(!updater.useSaved(Array(mapped.dropLast()))) }

        try Data("n".utf8).write(to: URL(fileURLWithPath: root + "/keep/new.txt"))
        _ = updater.apply([IndexChange(relPath: "keep")])
        #expect(entries(idx) == entries(walked(root, opts)))
    }
}
