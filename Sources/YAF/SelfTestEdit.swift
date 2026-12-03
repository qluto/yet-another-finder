import AppKit
import YAFCore

extension SelfTest {
    /// `YAF --selftest-edit [outdir]` (the key guide is rendered into outdir): rename, new file/folder, duplicate, sorting, multi-trash, bookmarks,
    /// the jump list, typed paths, the folder filter and search filters, driven through the real
    /// window controller. Headless; nothing outside a temp folder is read or written (bookmarks
    /// and visits stay in memory, the Trash is a temp folder).
    static func edit(outDir: String? = nil) -> Bool {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("yaf-edit-\(UUID().uuidString)").path
        let root = base + "/tree", trashDir = base + "/trash"
        defer { try? fm.removeItem(atPath: base) }
        func file(_ p: String, bytes: Int = 1) {
            try? fm.createDirectory(atPath: ((root + "/" + p) as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            fm.createFile(atPath: root + "/" + p, contents: Data(repeating: 0x41, count: bytes))
        }
        func exists(_ p: String) -> Bool { fm.fileExists(atPath: root + "/" + p) }
        try? fm.createDirectory(atPath: trashDir, withIntermediateDirectories: true)
        file("a.txt", bytes: 10); file("b.md", bytes: 300); file("c.png", bytes: 20); file("big.bin", bytes: 5_000)
        file("dir1/x.txt", bytes: 700); file("dir1/notes.md", bytes: 5); file("dir2/y.txt", bytes: 2)
        // One file is clearly the oldest.
        try? fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -90 * 86_400)], ofItemAtPath: root + "/c.png")

        let store = ShelfStore(defaultsKey: nil)
        store.trash = { url in
            let to = URL(fileURLWithPath: trashDir + "/" + UUID().uuidString + "-" + url.lastPathComponent)
            try FileManager.default.moveItem(at: url, to: to)
            return to
        }
        let places = PlacesStore(persist: false)
        // The order is a saved preference: start from the default whatever an earlier run left.
        UserDefaults.standard.removeObject(forKey: BrowserWindowController.sortKeyKey)
        UserDefaults.standard.removeObject(forKey: BrowserWindowController.sortReversedKey)
        defer {
            UserDefaults.standard.removeObject(forKey: BrowserWindowController.sortKeyKey)
            UserDefaults.standard.removeObject(forKey: BrowserWindowController.sortReversedKey)
        }
        let c = BrowserWindowController(path: root, shelf: store, places: places)
        c.window!.setFrame(NSRect(x: 0, y: 0, width: 1240, height: 780), display: false)

        var ok = true
        func report(_ name: String, _ cond: Bool, _ detail: String = "") {
            ok = ok && cond
            print("  \(cond ? "ok" : "NG") \(name)\(detail.isEmpty ? "" : ": " + detail)")
        }
        func spin(_ t: Double) {
            let end = Date().addingTimeInterval(t)
            while Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.005)) }
        }
        func wait(_ limit: Double = 5, _ cond: () -> Bool) -> Bool {
            let t0 = Date()
            while Date().timeIntervalSince(t0) < limit {
                if cond() { return true }
                spin(0.01)
            }
            return false
        }
        var names: [String] { c.rowNamesForTesting }
        _ = wait { c.indexForTesting?.snapshot().complete == true && c.folderTableReadyForTesting }

        // 1. Rename: the field holds the name with the stem selected; ⏎ renames; u undoes.
        c.selectForTesting("a.txt")
        c.perform(.rename)
        report("rename prompt opens with the name", c.inputLabelForTesting == L.inputRename && c.inputTextForTesting == "a.txt",
               "label=\(c.inputLabelForTesting) text=\(c.inputTextForTesting)")
        report("…and the part before the extension selected", c.selectedRangeForTesting == NSRange(location: 0, length: 1),
               "\(String(describing: c.selectedRangeForTesting))")
        c.typeForTesting("renamed.txt")
        c.submitForTesting()
        report("⏎ renames and keeps the cursor on it", exists("renamed.txt") && !exists("a.txt") && c.selectedName == "renamed.txt"
               && c.inputLabelForTesting == "/", "sel=\(c.selectedName ?? "nil") rows=\(names)")
        c.perform(.undo)
        report("u renames it back", wait { exists("a.txt") && !exists("renamed.txt") && names.contains("a.txt") && !store.busy }, c.statusTextForTesting)

        // 2. A taken name is refused, nothing is replaced, and the prompt stays open.
        c.selectForTesting("a.txt")
        c.perform(.rename)
        c.typeForTesting("b.md")
        c.submitForTesting()
        let bSize = (try? fm.attributesOfItem(atPath: root + "/b.md")[.size] as? Int) ?? -1
        report("renaming onto an existing name is refused", exists("a.txt") && bSize == 300 && c.inputLabelForTesting == L.inputRename
               && c.statusTextForTesting == L.nameTaken("b.md"), c.statusTextForTesting)
        c.typeForTesting("x/y")
        c.submitForTesting()
        report("a name with / is refused", c.statusTextForTesting == L.nameProblem(.containsSlash) && c.inputLabelForTesting == L.inputRename)
        c.endPrompt()
        report("esc closes the prompt", c.inputLabelForTesting == "/" && c.inputTextForTesting.isEmpty)

        // 3. New file, new folder (trailing slash), ⇧⌘N.
        c.perform(.create)
        c.typeForTesting("new.txt")
        c.submitForTesting()
        report("a creates an empty file and selects it", exists("new.txt") && c.selectedName == "new.txt", c.statusTextForTesting)
        c.perform(.create)
        c.typeForTesting("made/")
        c.submitForTesting()
        var isDir: ObjCBool = false
        report("a name ending in / makes a folder", fm.fileExists(atPath: root + "/made", isDirectory: &isDir) && isDir.boolValue && c.selectedName == "made")
        c.perform(.newFolder)
        report("⇧⌘N proposes a free name", c.inputTextForTesting == L.untitledFolder, c.inputTextForTesting)
        c.submitForTesting()
        report("…and creates it", exists(L.untitledFolder) && c.selectedName == L.untitledFolder)
        c.perform(.create)
        c.typeForTesting("b.md")
        c.submitForTesting()
        report("creating over an existing name is refused", c.statusTextForTesting == L.nameTaken("b.md")
               && ((try? fm.attributesOfItem(atPath: root + "/b.md")[.size] as? Int) ?? -1) == 300)
        c.endPrompt()
        c.perform(.undo) // the untitled folder
        report("u removes what was created", wait { !exists(L.untitledFolder) && !store.busy }, c.statusTextForTesting)

        // 4. Duplicate.
        c.selectForTesting("b.md")
        c.perform(.duplicate)
        report("⌘D makes \"b 2.md\" and selects it", wait { exists("b 2.md") && c.selectedName == "b 2.md" && !store.busy }, "sel=\(c.selectedName ?? "nil") \(c.statusTextForTesting)")
        c.perform(.undo)
        report("u removes the duplicate", wait { !exists("b 2.md") && !store.busy })

        // 5. Sorting keeps the cursor on its item.
        c.selectForTesting("c.png")
        c.perform(.sort(.size))
        report("ss: largest first, folders by their contents", wait { Array(names.prefix(3)) == ["big.bin", "dir1", "b.md"] }, "\(names)")
        report("…cursor stays on its item", c.selectedName == "c.png", c.selectedName ?? "nil")
        c.perform(.sort(.size))
        report("ss again: smallest first", names.last == "big.bin" || names.suffix(2).contains("big.bin"), "\(names)")
        c.perform(.sort(.modified))
        report("sm: newest first, the 90-day-old file last", names.last == "c.png", "\(names)")
        c.navigate(to: root + "/dir1", select: nil)
        report("the order carries into other folders", names == ["x.txt", "notes.md"] || names == ["notes.md", "x.txt"], "\(names)")
        c.perform(.sort(.size))
        report("…and applies there", names == ["x.txt", "notes.md"], "\(names)")
        c.navigate(to: root, select: nil)
        report("ordering by size: folder sizes are there when the folder opens", Array(names.prefix(2)) == ["big.bin", "dir1"], "\(names)")
        c.perform(.sort(.name))
        report("sn: folders first, then names", Array(names.prefix(3)) == ["dir1", "dir2", "made"] && names.contains("a.txt"), "\(names)")

        // 6. 2dd, then D for the shelf.
        c.selectForTesting("a.txt")
        c.perform(.trash(2))
        report("2dd trashes two rows", wait { !exists("a.txt") && !exists("b.md") && !store.busy }, "\(names)")
        report("…and says so", c.statusTextForTesting == L.trashedMany(2), c.statusTextForTesting)
        c.perform(.undo)
        report("u brings both back", wait { exists("a.txt") && exists("b.md") && !store.busy })
        store.update { $0.add(contentsOf: [Shelf.Item(path: root + "/new.txt", isDirectory: false), Shelf.Item(path: root + "/dir2/y.txt", isDirectory: false)]) }
        c.perform(.trashShelf)
        report("D asks first", { if case .confirmTrash(let p) = c.pasteState { return p.count == 2 }; return false }() && exists("new.txt"))
        _ = c.handlePasteKey(KeyPress(special: .escape))
        report("esc leaves everything alone", { if case .idle = c.pasteState { return true }; return false }() && exists("new.txt") && store.shelf.count == 2)
        c.perform(.trashShelf)
        _ = c.handlePasteKey(KeyPress(special: .enter))
        report("⏎ trashes the shelved items from both folders", wait { !exists("new.txt") && !exists("dir2/y.txt") && store.shelf.isEmpty && !store.busy })
        c.perform(.undo)
        report("u restores them", wait { exists("new.txt") && exists("dir2/y.txt") && !store.busy })

        // 7. Bookmarks.
        c.navigate(to: root + "/dir2", select: nil)
        c.perform(.setMark("b"))
        c.navigate(to: root, select: nil)
        c.perform(.jumpMark("b"))
        report("mb / 'b: set a bookmark and go back to it", c.currentPath == root + "/dir2")
        c.perform(.jumpMark("q"))
        report("an unset bookmark says so", c.statusTextForTesting == L.markUnset("q") && c.currentPath == root + "/dir2")

        // 8. Jump list: bookmarks first, then visited folders; typing narrows; ⏎ goes.
        c.navigate(to: root, select: nil)
        c.perform(.jump)
        report("z lists the bookmark first, then visited folders", c.inputLabelForTesting == L.inputJump && names.first == "dir2"
               && c.rowTagsForTesting.first == "'b" && names.contains("dir1") && !c.rowDisplaysForTesting.contains { $0.hasSuffix("/tree") },
               "\(names) tags=\(c.rowTagsForTesting)")
        c.typeForTesting("dir1")
        report("typing narrows it", names == ["dir1"], "\(names)")
        c.submitForTesting()
        report("⏎ goes there and closes the list", c.currentPath == root + "/dir1" && c.inputLabelForTesting == "/" && !c.isSearchingForTesting)
        try? fm.removeItem(atPath: root + "/made")
        c.perform(.jump)
        report("a folder that no longer exists is left out", !names.contains("made"), "\(names)")
        c.endSearchForTesting()

        // 9. Typed path with completion.
        c.navigate(to: root, select: nil)
        c.perform(.goToPath)
        let here = (root as NSString).abbreviatingWithTildeInPath + "/"
        report("⇧⌘G starts from this folder", c.inputLabelForTesting == L.inputPath && c.inputTextForTesting == here && names.contains("dir1"), c.inputTextForTesting)
        c.typeForTesting(root + "/DI")
        report("typing lists what completes it (any case)", names == ["dir1", "dir2"], "\(names)")
        c.perform(.move(1))
        c.completePath()
        report("tab completes to the selected entry", c.inputTextForTesting == here + "dir2/" && names == ["y.txt"], "\(c.inputTextForTesting) \(names)")
        c.submitForTesting()
        report("⏎ goes to the typed folder", c.currentPath == root + "/dir2" && !c.isSearchingForTesting)
        c.perform(.goToPath)
        c.typeForTesting(root + "/dir1/x.txt")
        c.submitForTesting()
        report("a file path opens its folder with the file selected", c.currentPath == root + "/dir1" && c.selectedName == "x.txt")
        c.perform(.goToPath)
        c.typeForTesting(base + "/no-such-folder/zz")
        c.submitForTesting()
        report("a path that leads nowhere says so and stays", c.isSearchingForTesting && names.isEmpty
               && c.statusTextForTesting == L.pathNotFound(base + "/no-such-folder/zz"), c.statusTextForTesting)
        c.endSearchForTesting()

        // 10. Folder filter and search filters.
        c.navigate(to: root, select: nil)
        c.perform(.filter)
        report("f starts with every entry", c.inputLabelForTesting == L.inputFilter && names.count == c.rowNamesForTesting.count && names.contains("big.bin"))
        c.typeForTesting("ext:md")
        report("ext: narrows this folder only", names == ["b.md"], "\(names)") // dir1/notes.md is not listed
        c.typeForTesting("dir")
        report("words narrow by name", names == ["dir1", "dir2"], "\(names)")
        c.submitForTesting()
        report("⏎ on a folder enters it", c.currentPath == root + "/dir1")
        c.navigate(to: root, select: nil)
        c.beginSearchForTesting("ext:md")
        report("/ ext:md searches below the folder", wait { Set(names) == ["b.md", "notes.md"] }, "\(names)")
        c.typeForTesting(">600")
        report("/ >600 lists by size, largest first", wait { names == ["big.bin", "x.txt"] }, "\(names)")
        c.typeForTesting("old:30d")
        report("/ old:30d finds the old file", wait { names == ["c.png"] }, "\(names)")
        c.endSearchForTesting()

        // 11. Context menu and dragging a row out.
        c.selectForTesting("a.txt")
        let rowIndex = names.firstIndex(of: "big.bin") ?? 0
        let menu = c.contextMenu(forRow: rowIndex)
        let titles = menu?.items.map(\.title) ?? []
        report("right-click selects the row and offers the file actions", c.selectedName == "big.bin"
               && [L.ctxOpen, L.ctxRename, L.ctxDuplicate, L.ctxTrash, L.ctxNewFolder].allSatisfy(titles.contains), "\(titles)")
        let empty = c.contextMenu(forRow: -1)?.items.map(\.title) ?? []
        report("right-click on empty space offers only new items", empty == [L.ctxNewFolder, L.ctxNewFile], "\(empty)")
        let writer = c.tableView(c.table, pasteboardWriterForRow: rowIndex) as? NSURL
        report("rows can be dragged out as file URLs", writer?.path == root + "/big.bin", writer?.path ?? "nil")

        // 12. Opening a big folder: what ordering costs (the list must stay instant).
        for i in 0..<5_000 { file("many/file-\(i).dat", bytes: i % 97) }
        func openMany() -> Double {
            c.navigate(to: root, select: nil)
            let t0 = Date()
            c.navigate(to: root + "/many", select: nil)
            return Date().timeIntervalSince(t0) * 1000
        }
        let byName = (0..<3).map { _ in openMany() }.min()!
        c.perform(.sort(.size))
        let bySize = (0..<3).map { _ in openMany() }.min()!
        c.perform(.sort(.name))
        print(String(format: "    open 5,000 files: by name %.1f ms, by size %.1f ms", byName, bySize))
        report("ordering by size opens a big folder no slower than by name", bySize <= byName * 1.2 + 2, String(format: "%.1f vs %.1f ms", bySize, byName))

        // 13. The key guide.
        c.navigate(to: root, select: nil)
        c.selectForTesting("big.bin")
        _ = c.handleKey(KeyPress("?"))
        let guide = c.keyGuide
        let texts = guide?.labelsForTesting ?? []
        let all = L.keyGuide.sections.flatMap { [$0.title] + $0.entries.flatMap { [$0.keys, $0.text] } }
        report("? shows the key guide with every section and key", guide != nil && all.allSatisfy(texts.contains), "\(texts.count) labels, \(all.count) expected")
        let cardFrame = guide?.cardFrameForTesting ?? .zero
        report("…in three columns, inside the window, nothing cut off", guide?.columnCountForTesting == 3
               && c.window!.contentView!.bounds.insetBy(dx: 20, dy: 20).contains(cardFrame)
               && (guide?.contentHeightForTesting ?? 1e9) <= (guide?.visibleHeightForTesting ?? 0) + 0.5,
               "card=\(cardFrame) content=\(guide?.contentHeightForTesting ?? -1) visible=\(guide?.visibleHeightForTesting ?? -1)")
        if let outDir, let guide {
            try? fm.createDirectory(atPath: outDir, withIntermediateDirectories: true)
            snapshot(c.window!, guide, outDir + "/keyguide.png")
        }
        _ = c.handleKey(KeyPress("j"))
        report("keys go to the guide, not the list", c.selectedName == "big.bin" && c.keyGuide != nil)
        // The window's smallest size: fewer columns, and the rest is reached by scrolling.
        let small = KeyGuideView(frame: NSRect(x: 0, y: 0, width: 700, height: 400))
        report("at the smallest window size it uses two columns and scrolls", small.columnCountForTesting == 2
               && small.contentHeightForTesting > small.visibleHeightForTesting && small.bounds.contains(small.cardFrameForTesting),
               "cols=\(small.columnCountForTesting) content=\(small.contentHeightForTesting) visible=\(small.visibleHeightForTesting)")
        small.handle(KeyPress("j"))
        report("j scrolls it", small.scrollOffsetForTesting == 48, "\(small.scrollOffsetForTesting)")
        var closed = false
        small.onClose = { closed = true }
        small.handle(KeyPress("q"))
        report("another key asks to close", closed)
        _ = c.handleKey(KeyPress("?"))
        report("? closes it", c.keyGuide == nil && guide?.superview == nil)
        _ = c.handleKey(KeyPress("?"))
        _ = c.handleKey(KeyPress(special: .escape))
        report("esc closes it", c.keyGuide == nil)
        _ = c.handleKey(KeyPress("?"))
        _ = c.handleKey(KeyPress("d"))
        _ = c.handleKey(KeyPress("d"))
        report("another key only closes it (the first d is not half of dd)", c.keyGuide == nil && exists("big.bin") && c.selectedName == "big.bin")
        _ = c.handleKey(KeyPress(special: .escape))

        c.window!.close()
        print(ok ? "selftest-edit: OK" : "selftest-edit: FAILED")
        return ok
    }
}
