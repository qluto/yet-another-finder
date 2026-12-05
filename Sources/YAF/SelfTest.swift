import AppKit
import ImageIO
import Vision
import YAFCore

/// Headless regression checks that need AppKit/Quick Look (run without showing UI or taking focus):
///   YAF --selftest-preview
@MainActor
enum SelfTest {
    static func runIfRequested() {
        if CommandLine.arguments.contains("--selftest-nav") { exit(navTiming() ? 0 : 1) }
        if let i = CommandLine.arguments.firstIndex(of: "--selftest-edit") {
            exit(edit(outDir: CommandLine.arguments.indices.contains(i + 1) ? CommandLine.arguments[i + 1] : nil) ? 0 : 1)
        }
        if CommandLine.arguments.contains("--selftest-indexpool") {
            exit(indexPool() ? 0 : 1)
        }
        if let i = CommandLine.arguments.firstIndex(of: "--selftest-overview"), CommandLine.arguments.count > i + 1 {
            exit(overview(outDir: CommandLine.arguments[i + 1]) ? 0 : 1)
        }
        if CommandLine.arguments.contains("--selftest-fsevents") {
            exit(fsevents() ? 0 : 1)
        }
        if let i = CommandLine.arguments.firstIndex(of: "--selftest-churn"), CommandLine.arguments.count > i + 2 {
            exit(churn(root: CommandLine.arguments[i + 1], scratch: CommandLine.arguments[i + 2]) ? 0 : 1)
        }
        if let i = CommandLine.arguments.firstIndex(of: "--selftest-shelf"), CommandLine.arguments.count > i + 1 {
            exit(shelf(outDir: CommandLine.arguments[i + 1]) ? 0 : 1)
        }
        if let i = CommandLine.arguments.firstIndex(of: "--selftest-language"), CommandLine.arguments.count > i + 1 {
            exit(language(outDir: CommandLine.arguments[i + 1]) ? 0 : 1)
        }
        if let i = CommandLine.arguments.firstIndex(of: "--render-file"), CommandLine.arguments.count > i + 2 {
            // Snapshot of one real file's text preview (headless).
            NSApplication.shared.setActivationPolicy(.prohibited)
            let path = CommandLine.arguments[i + 1]
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 900), styleMask: [.titled], backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: .darkAqua)
            let view = TextPreviewView(frame: window.contentView!.bounds)
            view.autoresizingMask = [.width, .height]
            window.contentView!.addSubview(view)
            var done = false
            view.load(path: path, format: TextLoader.format(forExtension: (path as NSString).pathExtension) ?? .plain, force: false) { _ in done = true }
            while !done { RunLoop.main.run(until: Date().addingTimeInterval(0.001)) }
            snapshot(window, view, CommandLine.arguments[i + 2])
            print(view.infoText, String(format: "(load+style %.1f ms)", (view.lastTimings.load + view.lastTimings.style) * 1000))
            exit(0)
        }
        if let i = CommandLine.arguments.firstIndex(of: "--selftest-text"), CommandLine.arguments.count > i + 1 {
            exit(textPreview(outDir: CommandLine.arguments[i + 1]) ? 0 : 1)
        }
        if let i = CommandLine.arguments.firstIndex(of: "--selftest-zoom"), CommandLine.arguments.count > i + 2 {
            exit(zoom(dir: CommandLine.arguments[i + 1], out: CommandLine.arguments[i + 2]) ? 0 : 1)
        }
        if let i = CommandLine.arguments.firstIndex(of: "--selftest-tiles"), CommandLine.arguments.count > i + 2 {
            exit(tiles(dir: CommandLine.arguments[i + 1], out: CommandLine.arguments[i + 2]) ? 0 : 1)
        }
        if let i = CommandLine.arguments.firstIndex(of: "--selftest-glass") {
            exit(glass(outDir: CommandLine.arguments.indices.contains(i + 1) ? CommandLine.arguments[i + 1] : nil) ? 0 : 1)
        }
        if let i = CommandLine.arguments.firstIndex(of: "--selftest-image"), CommandLine.arguments.count > i + 1 {
            exit(imagePreview(outDir: CommandLine.arguments[i + 1]) ? 0 : 1)
        }
        if CommandLine.arguments.contains("--selftest-panewidth") {
            if CommandLine.arguments.contains("--onscreen") { exit(paneWidthWalk() ? 0 : 1) }
            exit(paneWidth() && paneWidthWalk() ? 0 : 1)
        }
        if let i = CommandLine.arguments.firstIndex(of: "--selftest-icons") {
            let out = CommandLine.arguments.indices.contains(i + 1) ? CommandLine.arguments[i + 1] : "icons.png"
            exit(iconSheet(to: out) ? 0 : 1)
        }
        guard CommandLine.arguments.contains("--selftest-preview") else { return }
        NSApplication.shared.setActivationPolicy(.prohibited)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
                              styleMask: [.titled], backing: .buffered, defer: false)
        let pane = PreviewPane(frame: window.contentView!.bounds)
        window.contentView!.addSubview(pane)
        let file = URL(fileURLWithPath: #filePath)
        // file → folder viz → file: the reattached Quick Look view must not be a deactivated one.
        for i in 0..<20 {
            pane.show(.file(file))
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            pane.show(i.isMultiple(of: 2) ? .directory : .message("x"))
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        pane.show(.file(file))
        print("selftest-preview: OK")
        exit(0)
    }

    /// Verifies every SF Symbol name resolves on this OS and renders a contact sheet for eyeballing.
    static func iconSheet(to path: String) -> Bool {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let names = Set(FileIcons.symbolByExt.values).union(FileKind.allCases.map(FileIcons.symbol(for:)))
            .union(["arrow.up.forward.square", "icloud.and.arrow.down"])
        let missing = names.filter { NSImage(systemSymbolName: $0, accessibilityDescription: nil) == nil }.sorted()
        if !missing.isEmpty { print("missing symbols:", missing) }

        let samples = ["", "swift", "py", "ts", "sh", "json", "yaml", "csv", "sqlite", "txt", "log", "md", "pdf", "docx",
                       "key", "html", "css", "png", "heic", "svg", "mov", "mp3", "wav", "zip", "gz", "dmg", "pkg",
                       "ttf", "pem", "env", "bin", "pcm"]
        var items: [(String, FileItem)] = [("folder", FileItem(name: "dir", path: "/tmp/dir", isDirectory: true, isPackage: false,
                                                                isSymlink: false, isHidden: false, isDataless: false, size: 0, mtime: 0))]
        items.append(("cloud", FileItem(name: "a.pdf", path: "/tmp/a.pdf", isDirectory: false, isPackage: false, isSymlink: false,
                                        isHidden: false, isDataless: true, size: 0, mtime: 0)))
        items.append(("symlink", FileItem(name: "l", path: "/tmp/l", isDirectory: false, isPackage: false, isSymlink: true,
                                          isHidden: false, isDataless: false, size: 0, mtime: 0)))
        for e in samples {
            let name = e.isEmpty ? "noext" : "f." + e
            items.append((e.isEmpty ? "(なし)" : "." + e, FileItem(name: name, path: "/tmp/" + name, isDirectory: false, isPackage: false,
                                                                 isSymlink: false, isHidden: false, isDataless: false, size: 0, mtime: 0)))
        }
        let cols = 7, cellW = 110.0, cellH = 34.0, scale = 2.0
        let rows = (items.count + cols - 1) / cols
        let size = NSSize(width: Double(cols) * cellW, height: Double(rows) * cellH)
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * scale), pixelsHigh: Int(size.height * scale),
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return false }
        rep.size = size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSApp.appearance = NSAppearance(named: .darkAqua)
        NSAppearance(named: .darkAqua)!.performAsCurrentDrawingAppearance {
            NSColor(white: 0.13, alpha: 1).setFill()
            NSRect(origin: .zero, size: size).fill()
            let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.white]
            for (i, (label, item)) in items.enumerated() {
                let x = Double(i % cols) * cellW + 8, y = size.height - Double(i / cols + 1) * cellH + 9
                FileIcons.icon(for: item).draw(in: NSRect(x: x, y: y, width: 16, height: 16))
                (label as NSString).draw(at: NSPoint(x: x + 22, y: y), withAttributes: attrs)
            }
        }
        NSGraphicsContext.restoreGraphicsState()
        guard let png = rep.representation(using: .png, properties: [:]) else { return false }
        do { try png.write(to: URL(fileURLWithPath: path)) } catch { return false }
        print("icons: \(items.count) rendered to \(path)")
        return missing.isEmpty
    }

    /// Lays out the photo grid offscreen, measures time until the first screen of tiles has
    /// thumbnails, and writes a snapshot PNG.
    static func tiles(dir: String, out: String) -> Bool {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 640),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .darkAqua)
        let pane = PreviewPane(frame: window.contentView!.bounds)
        pane.autoresizingMask = [.width, .height]
        window.contentView!.addSubview(pane)
        let items = DirectoryListing.list(dir, includeHidden: false).items
        print("prefersTiles:", FolderPresentation.prefersTiles(items))
        let t0 = Date()
        pane.tileGrid.show(items: items.filter(\.isVisualMedia), title: (dir as NSString).lastPathComponent)
        pane.show(.tiles(dir))
        window.contentView!.layoutSubtreeIfNeeded()
        var visible = 0
        while Date().timeIntervalSince(t0) < 10 {
            RunLoop.main.run(until: Date().addingTimeInterval(0.005))
            visible = pane.tileGrid.visibleCount
            if visible > 0 && pane.tileGrid.visibleWithImage >= visible { break }
        }
        let dt = Date().timeIntervalSince(t0)
        print(String(format: "first screen: %d/%d visible tiles have thumbnails (%d loads, %d from cache) in %.0f ms",
                     pane.tileGrid.visibleWithImage, visible, pane.tileGrid.loaded, pane.tileGrid.fromCache, dt * 1000))
        guard let rep = pane.bitmapImageRepForCachingDisplay(in: pane.bounds) else { return false }
        pane.cacheDisplay(in: pane.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: out))
        return visible > 0 && pane.tileGrid.visibleWithImage >= visible
    }

    /// The preview pane must keep its width whatever it shows (long paths, photo grid, messages).
    static func paneWidth() -> Bool {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("yaf-pane-\(UUID().uuidString)").path
        defer { try? fm.removeItem(atPath: dir) }
        let long = String(repeating: "very_long_folder_name_", count: 8)
        try? fm.createDirectory(atPath: dir + "/" + long + "/" + long, withIntermediateDirectories: true)
        fm.createFile(atPath: dir + "/" + long + "/" + long + "/" + long + ".txt", contents: Data(count: 10))
        fm.createFile(atPath: dir + "/note.txt", contents: Data("hello".utf8))

        let c = BrowserWindowController(path: dir) // never shown: no focus taken
        let window = c.window!
        window.setFrame(NSRect(x: 0, y: 0, width: 1240, height: 780), display: false)
        let pane = c.preview
        func width() -> CGFloat {
            window.contentView!.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            window.contentView!.layoutSubtreeIfNeeded()
            return pane.frame.width
        }
        let index = FileIndex(root: dir)
        ParallelWalker.walk(index: index)
        c.setPreviewWidth(539)
        let baseline = width()
        var results: [(String, CGFloat)] = []
        pane.vizModel.title = "~/" + long + long
        pane.vizModel.stats = DirectoryStats.compute(snapshot: index.snapshot(), scope: "")
        pane.show(.directory); results.append(("treemap+long paths", width()))
        let tiles = (0..<5).map { FileItem(name: long + "\($0).png", path: dir + "/\($0).png", isDirectory: false, isPackage: false,
                                         isSymlink: false, isHidden: false, isDataless: false, size: 1, mtime: 1) }
        pane.tileGrid.show(items: tiles, title: "~/" + long + long)
        pane.show(.tiles(dir)); results.append(("tiles+long title", width()))
        pane.show(.message(long + long)); results.append(("message", width()))
        pane.show(.file(URL(fileURLWithPath: dir + "/note.txt"))); results.append(("quicklook", width()))
        pane.show(.directory); results.append(("treemap again", width()))
        var ok = true
        print(String(format: "baseline pane width: %.0f", baseline))
        for (name, w) in results {
            let same = abs(w - baseline) < 1
            ok = ok && same
            print(String(format: "  %-20@ %.0f %@", name as NSString, w, same ? "ok" : "CHANGED"))
        }
        return ok
    }

    /// Realistic version: drive the real controller through folders of different shapes
    /// (few/many photos, long names, mixed, empty) and check the pane width after each step.
    static func paneWidthWalk() -> Bool {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("yaf-walk-\(UUID().uuidString)").path
        defer { try? fm.removeItem(atPath: root) }
        func png(_ path: String, _ w: Int, _ h: Int, _ seed: Int) {
            let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.setFillColor(CGColor(red: CGFloat(seed % 7) / 7, green: 0.4, blue: 0.6, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
            let d = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, "public.png" as CFString, 1, nil)!
            CGImageDestinationAddImage(d, ctx.makeImage()!, nil)
            CGImageDestinationFinalize(d)
        }
        let long = String(repeating: "とても長い写真のファイル名_", count: 6)
        let shapes: [(String, () -> Void)] = [
            ("a_few_photos", { for i in 0..<5 { png(root + "/a_few_photos/p\(i).png", 300, 200, i) } }),
            ("b_many_photos", { for i in 0..<80 { png(root + "/b_many_photos/img_\(i).png", 200, 300, i) } }),
            ("c_long_names", { for i in 0..<6 { png(root + "/c_long_names/\(long)\(i).png", 400, 100, i) } }),
            ("d_one_wide_panorama", { png(root + "/d_one_wide_panorama/pano.png", 4000, 200, 1) }),
            ("e_mixed_code", { for i in 0..<10 { fm.createFile(atPath: root + "/e_mixed_code/f\(i).swift", contents: Data("x".utf8)) } }),
            ("f_empty", {}),
        ]
        for (name, make) in shapes {
            try? fm.createDirectory(atPath: root + "/" + name, withIntermediateDirectories: true)
            make()
        }
        var start = root
        if let i = CommandLine.arguments.firstIndex(of: "--root"), CommandLine.arguments.count > i + 1 {
            start = (CommandLine.arguments[i + 1] as NSString).expandingTildeInPath
        }
        let c = BrowserWindowController(path: start)
        let window = c.window!
        let onscreen = CommandLine.arguments.contains("--onscreen")
        if onscreen {
            // Visible but never key/active: no keyboard or focus taken from the user.
            NSApplication.shared.setActivationPolicy(.accessory)
            window.setFrame(NSRect(x: 120, y: 120, width: 1240, height: 780), display: true)
            window.orderFrontRegardless()
        } else {
            window.setFrame(NSRect(x: 0, y: 0, width: 1240, height: 780), display: false)
        }
        // Record every width change, including transient ones between checkpoints.
        c.preview.postsFrameChangedNotifications = true
        nonisolated(unsafe) var changes: [String] = []
        let obs = NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification, object: c.preview, queue: nil) { _ in
            MainActor.assumeIsolated {
                changes.append(String(format: "    width→%.0f while showing %@", c.preview.frame.width, "\(c.preview.content)".prefix(40) as CVarArg))
            }
        }
        defer { NotificationCenter.default.removeObserver(obs) }
        func settle() -> CGFloat {
            for _ in 0..<6 {
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
                window.contentView!.layoutSubtreeIfNeeded()
            }
            return c.preview.frame.width
        }
        // Start from a middle divider position: at the extremes a growing pane can't be observed.
        c.setPreviewWidth(539)
        let baseline = settle()
        changes.removeAll()
        var ok = true
        print(String(format: "walk baseline (%@): %.0f", onscreen ? "on screen" : "offscreen", baseline))
        func check(_ label: String) {
            let w = settle()
            let same = abs(w - baseline) < 1
            ok = ok && same
            print(String(format: "  %-32@ %.0f %@", label as NSString, w, same ? "ok" : "CHANGED"))
            for ch in changes { print(ch) }
            changes.removeAll()
        }
        if start != root {
            // Real folder: walk every row once.
            for _ in 0..<20 {
                check("select \(c.selectedName ?? "-")")
                c.perform(.move(1))
            }
            return ok
        }
        check("select " + shapes[0].0)
        for (name, _) in shapes.dropFirst() {
            c.perform(.move(1))
            check("select " + name)
        }
        c.perform(.top)
        c.perform(.activate); check("enter a_few_photos")
        c.perform(.nextVisualization); check("tab (folder tiles)")
        c.perform(.move(2)); check("move inside tiles")
        c.perform(.parent); check("back to root")
        c.perform(.move(1)); c.perform(.activate); c.perform(.nextVisualization); check("b_many_photos tiles")
        c.perform(.bottom); check("bottom of b_many_photos")
        // A divider drag must still move it, and a window resize must not change the preview width.
        _ = c.splitView(c.split, constrainSplitPosition: 600, ofSubviewAt: 0)
        let dragged = settle()
        let dragOK = abs(dragged - (c.split.bounds.width - c.split.dividerThickness - 600)) < 1
        print(String(format: "  divider drag to 600 → pane %.0f %@", dragged, dragOK ? "ok" : "FAILED"))
        var f = window.frame; f.size.width += 200
        window.setFrame(f, display: onscreen)
        let resized = settle()
        let resizeOK = abs(resized - dragged) < 1
        print(String(format: "  window +200px → pane %.0f %@", resized, resizeOK ? "ok" : "FAILED"))
        c.setPreviewWidth(539)
        return ok && dragOK && resizeOK
    }

    /// Zoom keeps the anchored tile in place, never blanks tiles, and re-requests sharp thumbnails.
    static func zoom(dir: String, out: String) -> Bool {
        NSApplication.shared.setActivationPolicy(.prohibited)
        UserDefaults.standard.removeObject(forKey: TileGridView.sideKey)
        defer { UserDefaults.standard.removeObject(forKey: TileGridView.sideKey) }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 640), styleMask: [.titled], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .darkAqua)
        let pane = PreviewPane(frame: window.contentView!.bounds)
        pane.autoresizingMask = [.width, .height]
        window.contentView!.addSubview(pane)
        let items = DirectoryListing.list(dir, includeHidden: false).items.filter(\.isVisualMedia)
        let grid = pane.tileGrid
        grid.show(items: items, title: "zoom")
        pane.show(.tiles(dir))
        func spin(_ t: Double) { RunLoop.main.run(until: Date().addingTimeInterval(t)); window.contentView!.layoutSubtreeIfNeeded() }
        func waitLoaded() { for _ in 0..<200 { spin(0.01); if grid.visibleCount > 0 && grid.visibleWithImage >= grid.visibleCount && grid.visibleStale == 0 { break } } }
        waitLoaded()
        var ok = true
        func report(_ name: String, _ cond: Bool, _ detail: String) {
            ok = ok && cond
            print("  \(cond ? "ok " : "NG ") \(name): \(detail)")
        }
        let cols0 = grid.columns
        // Anchor: highlight a tile in the middle of the screen, then zoom with the keyboard path.
        let anchor = min(items.count - 1, cols0 * 2 + 1)
        grid.highlight(path: items[anchor].path)
        spin(0.05)
        let y0 = grid.frame(ofItem: anchor).midY - grid.clipBounds.minY
        grid.zoom(by: 1)
        spin(0.02)
        let blankDuring = grid.visibleBlank
        let y1 = grid.frame(ofItem: anchor).midY - grid.clipBounds.minY
        report("⌘+ fewer columns", grid.columns < cols0, "\(cols0) → \(grid.columns) (side \(Int(grid.tileSide)))")
        report("anchored tile stays put", abs(y1 - y0) < 2 || grid.clipBounds.minY == 0, String(format: "y %.0f → %.0f", y0, y1))
        report("no blank tiles while zooming", blankDuring == 0, "\(blankDuring) blank")
        waitLoaded()
        report("re-requested at new size", grid.visibleStale == 0 && grid.visibleWithImage == grid.visibleCount, "stale \(grid.visibleStale), with image \(grid.visibleWithImage)/\(grid.visibleCount)")
        if let rep = pane.bitmapImageRepForCachingDisplay(in: pane.bounds) {
            pane.cacheDisplay(in: pane.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: out + "-in.png"))
        }
        grid.zoom(by: -1); grid.zoom(by: -1); grid.zoom(by: -1)
        spin(0.02)
        let duringLoad = grid.headerText
        report("⌘- ×3 more columns", grid.columns > cols0, "→ \(grid.columns) (side \(Int(grid.tileSide)))")
        let blankAfterOut = grid.visibleBlank
        let tFill = Date()
        waitLoaded()
        let fillMs = Date().timeIntervalSince(tFill) * 1000
        report("newly revealed tiles fill quickly", grid.visibleBlank == 0 && fillMs < 1000,
               String(format: "%d of %d were new → all filled in %.0f ms", blankAfterOut, grid.visibleCount, fillMs))
        report("header says loading while tiles are empty", blankAfterOut == 0 || duringLoad.contains(L.loading), "\"\(duringLoad)\"")
        report("loading note disappears when done", !grid.headerText.contains(L.loading), "\"\(grid.headerText)\"")
        if let rep = pane.bitmapImageRepForCachingDisplay(in: pane.bounds) {
            pane.cacheDisplay(in: pane.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: out + "-out.png"))
        }
        // Pinch path: anchored at a point.
        let before = grid.columns
        grid.setTileSide(TileZoom.pinch(grid.tileSide, magnification: 0.8), anchor: CGPoint(x: 10, y: grid.clipBounds.minY + 10))
        spin(0.02)
        report("pinch out enlarges", grid.columns < before, "\(before) → \(grid.columns)")
        grid.zoom(by: 0)
        report("⌘0 resets", grid.tileSide == TileZoom.defaultSide, "side \(Int(grid.tileSide))")
        // Header must not accumulate load counters across zooms; it settles to folder/count/size.
        waitLoaded()
        spin(0.05)
        let settled = grid.headerText
        report("header stays stable after many zooms", !settled.contains("サムネイル") && !settled.contains(L.loading) && settled.contains(L.photos(items.count)),
               "\"\(settled)\"")
        return ok
    }

    /// Measures full rendering cost by size (to pick RenderPolicy thresholds), checks the size
    /// guard, and writes snapshots of Markdown / code / suppressed previews.
    static func textPreview(outDir: String) -> Bool {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("yaf-textbench-\(UUID().uuidString)").path
        try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(atPath: dir) }
        func pythonFile(_ lines: Int) -> String {
            let block = [
                "@dataclass", "class Item(Base):", "    \"\"\"A thing with a name.\"\"\"", "    name: str = 'item'  # default",
                "    def total(self, values: list[int]) -> int:", "        return sum(v * 2 for v in values if v > 0x1F)", "",
            ]
            return (0..<lines).map { block[$0 % block.count] }.joined(separator: "\n")
        }
        func markdownFile(_ lines: Int) -> String {
            let block = [
                "## Section heading", "Some **bold** and *italic* text with `inline code` and a [link](https://example.com).",
                "", "- first item", "- second item with **emphasis**", "", "```python", "def f(x):", "    return x + 1", "```",
                "", "| a | b |", "|---|---|", "| 1 | 2 |", "", "> quoted note", "",
            ]
            return (0..<lines).map { block[$0 % block.count] }.joined(separator: "\n")
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .darkAqua)
        let view = TextPreviewView(frame: window.contentView!.bounds)
        view.autoresizingMask = [.width, .height]
        window.contentView!.addSubview(view)

        func run(_ path: String, _ format: TextDocument.Format, force: Bool) -> (Double, Double, Double, Double) {
            var done = false
            let t0 = Date()
            view.load(path: path, format: format, force: force) { _ in done = true }
            while !done { RunLoop.main.run(until: Date().addingTimeInterval(0.001)) }
            let t1 = Date()
            window.contentView!.layoutSubtreeIfNeeded()
            window.contentView!.display() // first screen layout + draw
            let draw = Date().timeIntervalSince(t1)
            let total = Date().timeIntervalSince(t0)
            return (view.lastTimings.load + view.lastTimings.style, view.lastTimings.apply, draw, total)
        }
        print("full render cost (force=true): load+style | apply on main | first draw | total")
        for (fmtName, ext, make, format) in [("Python", "py", pythonFile, TextDocument.Format.code("Python")),
                                             ("Markdown", "md", markdownFile, TextDocument.Format.markdown)] as [(String, String, (Int) -> String, TextDocument.Format)] {
            for lines in [1_000, 5_000, 10_000, 20_000, 50_000] {
                let p = dir + "/f\(lines).\(ext)"
                fm.createFile(atPath: p, contents: Data(make(lines).utf8))
                _ = run(p, format, force: true) // warm-up
                let (bg, apply, draw, total) = run(p, format, force: true)
                print(String(format: "  %-8@ %6d lines: %7.1f ms | %6.1f ms | %6.1f ms | %7.1f ms",
                             fmtName as NSString, lines, bg * 1000, apply * 1000, draw * 1000, total * 1000))
            }
        }
        // Guard behaviour with the default policy.
        var ok = true
        let big = dir + "/f50000.py"
        let (_, applyS, drawS, totalS) = run(big, .code("Python"), force: false)
        let suppressed: Bool = { if case .suppressed? = view.lastDecision { return true }; return false }()
        print(String(format: "guarded 50,000-line file: suppressed=%@ banner=%@ total %.1f ms (apply %.1f, draw %.1f)",
                     "\(suppressed)", "\(view.bannerVisible)", totalS * 1000, applyS * 1000, drawS * 1000))
        ok = ok && suppressed && view.bannerVisible
        snapshot(window, view, outDir + "/text-suppressed.png")
        _ = run(dir + "/f1000.md", .markdown, force: false)
        ok = ok && !view.bannerVisible
        snapshot(window, view, outDir + "/text-markdown.png")
        _ = run(dir + "/f1000.py", .code("Python"), force: false)
        snapshot(window, view, outDir + "/text-python.png")
        print("info line:", view.infoText)
        return ok
    }

    /// Snapshot composited on the dark window background (views draw no background of their own).
    static func snapshot(_ window: NSWindow, _ view: NSView, _ path: String) {
        window.contentView!.layoutSubtreeIfNeeded()
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        let out = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: rep.pixelsWide, pixelsHigh: rep.pixelsHigh, bitsPerSample: 8,
                                   samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        out.size = rep.size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: out)
        NSColor(white: 0.12, alpha: 1).setFill()
        NSRect(origin: .zero, size: rep.size).fill()
        rep.draw(in: NSRect(origin: .zero, size: rep.size), from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        NSGraphicsContext.restoreGraphicsState()
        try? out.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    }

    /// Switches the real window between English and Japanese in every preview state and checks
    /// that no Japanese is left in English mode (and that Japanese mode is really Japanese).
    static func language(outDir: String) -> Bool {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let saved = L.setting
        defer { L.set(saved, persist: false) }
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("yaf-lang-\(UUID().uuidString)").path
        defer { try? fm.removeItem(atPath: root) }
        try? fm.createDirectory(atPath: root + "/photos", withIntermediateDirectories: true)
        try? fm.createDirectory(atPath: root + "/src", withIntermediateDirectories: true)
        for i in 0..<6 {
            let ctx = CGContext(data: nil, width: 64, height: 48, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.setFillColor(CGColor(red: CGFloat(i) / 6, green: 0.5, blue: 0.7, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: 64, height: 48))
            let d = CGImageDestinationCreateWithURL(URL(fileURLWithPath: root + "/photos/p\(i).png") as CFURL, "public.png" as CFString, 1, nil)!
            CGImageDestinationAddImage(d, ctx.makeImage()!, nil); CGImageDestinationFinalize(d)
        }
        fm.createFile(atPath: root + "/src/main.py", contents: Data("print('hi')\n".utf8))
        fm.createFile(atPath: root + "/notes.md", contents: Data("# Notes\n\n- one\n- two\n".utf8))
        fm.createFile(atPath: root + "/big.log", contents: Data((0..<12_000).map { "line \($0)" }.joined(separator: "\n").utf8))

        L.set(.ja, persist: false)
        let c = BrowserWindowController(path: root)
        let window = c.window!
        window.setFrame(NSRect(x: 0, y: 0, width: 1240, height: 780), display: false)
        let delegate = AppDelegate()
        func spin(_ t: Double = 0.4) {
            let end = Date().addingTimeInterval(t)
            while Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)); window.contentView!.layoutSubtreeIfNeeded() }
        }
        func texts() -> [String] {
            var out: [String] = []
            func walk(_ v: NSView) {
                if !v.isHiddenOrHasHiddenAncestor {
                    if let f = v as? NSTextField { out.append(f.stringValue); out.append(f.placeholderString ?? "") }
                    if let b = v as? NSButton { out.append(b.title) }
                    if let t = v as? NSTableView { out += t.tableColumns.flatMap { [$0.title, $0.headerToolTip ?? ""] } }
                }
                v.subviews.forEach(walk)
            }
            walk(window.contentView!)
            func menu(_ m: NSMenu) { for i in m.items { out.append(i.title); if let s = i.submenu { out.append(s.title); menu(s) } } }
            menu(delegate.menuForTesting())
            return out.filter { !$0.isEmpty }
        }
        func hasJapanese(_ s: String) -> Bool {
            // U+30FB (・) is excluded: OCR reads our "·" separator as the katakana middle dot.
            s.unicodeScalars.contains { ((0x3040...0x30FF).contains($0.value) && $0.value != 0x30FB) || (0x4E00...0x9FFF).contains($0.value) }
        }
        /// What is actually drawn, read back with on-device OCR: catches SwiftUI views that
        /// weren't re-rendered (they aren't NSTextFields, so the view walk can't see them).
        func ocrPreview() -> [String] {
            let v = c.preview
            guard let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { return [] }
            v.cacheDisplay(in: v.bounds, to: rep)
            // Composite on the dark window background: white text on transparency would be unreadable to OCR.
            let w = rep.pixelsWide, h = rep.pixelsHigh
            guard let src = rep.cgImage,
                  let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return [] }
            ctx.setFillColor(CGColor(gray: 0.12, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
            ctx.draw(src, in: CGRect(x: 0, y: 0, width: w, height: h))
            guard let cg = ctx.makeImage() else { return [] }
            let req = VNRecognizeTextRequest()
            req.recognitionLanguages = ["ja-JP", "en-US"]
            req.recognitionLevel = .accurate
            try? VNImageRequestHandler(cgImage: cg).perform([req])
            return (req.results ?? []).compactMap { $0.topCandidates(1).first?.string }
        }
        var ok = true
        let states: [(String, () -> Void)] = [
            ("folder overview", { c.selectForTesting("src"); c.applyPreviewForTesting() }),
            ("size mode (treemap)", { c.selectForTesting("src"); c.applyPreviewForTesting(); c.perform(.toggleVizMode) }),
            ("markdown preview", { c.selectForTesting("notes.md") }),
            ("large file notice", { c.selectForTesting("big.log") }),
            ("photo tiles", { c.selectForTesting("photos") }),
            ("search", { c.beginSearchForTesting("main") }),
        ]
        for (name, enter) in states {
            L.set(.ja, persist: false); enter(); spin()
            // Switch live while this state is on screen.
            L.set(.en, persist: false); spin(0.2)
            let ocrEN = ocrPreview()
            let en = (texts() + ocrEN).filter(hasJapanese).filter { $0 != L.languageNameJA }
            L.set(.ja, persist: false); spin(0.2)
            let jaCount = texts().filter(hasJapanese).count
            let ocrJA = ocrPreview().filter(hasJapanese).count
            // OCR must also see Japanese in JA mode, or the OCR check itself is blind.
            let pass = en.isEmpty && jaCount > 0 && ocrJA > 0 && !ocrEN.isEmpty
            ok = ok && pass
            print("  \(pass ? "ok" : "NG") \(name): Japanese left in EN = \(en.count)\(en.isEmpty ? "" : " " + en.prefix(3).joined(separator: " | ")), JA strings = \(jaCount), OCR lines EN/JA-with-Japanese = \(ocrEN.count)/\(ocrJA)")
        }
        // Snapshots of the treemap state in both languages (SwiftUI text isn't in the view walk).
        c.perform(.parent); spin()
        c.selectForTesting("src"); spin()
        for lang in [AppLanguage.en, .ja] {
            L.set(lang, persist: false); spin(0.3)
            if let rep = window.contentView!.bitmapImageRepForCachingDisplay(in: window.contentView!.bounds) {
                window.contentView!.cacheDisplay(in: window.contentView!.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: outDir + "/lang-\(lang.rawValue).png"))
            }
        }
        return ok
    }

    /// Folder overview: badges, children in list order, two-stage filling, v cycling, shapes,
    /// and stage-1 latency (what you see while holding j).
    static func overview(outDir: String) -> Bool {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("yaf-ov-\(UUID().uuidString)").path
        defer { try? fm.removeItem(atPath: root) }
        func file(_ p: String, _ text: String = "x") {
            try? fm.createDirectory(atPath: ((root + "/" + p) as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            fm.createFile(atPath: root + "/" + p, contents: Data(text.utf8))
        }
        file("proj/Package.swift"); file("proj/README.md", "# Proj"); file("proj/Sources/App/main.swift")
        file("proj/Tests/AppTests/t.swift"); file("proj/.git/HEAD", "ref: refs/heads/main\n")
        file("containers/a/1.txt"); file("containers/b/2.txt"); file("containers/c/3.txt")
        try? fm.createDirectory(atPath: root + "/empty", withIntermediateDirectories: true)
        for i in 0..<30 { file(String(format: "many/file%02d.txt", i)) }
        for i in 0..<6 {
            let ctx = CGContext(data: nil, width: 32, height: 32, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.setFillColor(CGColor(red: 0.2, green: 0.4, blue: CGFloat(i) / 6, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: 32, height: 32))
            try? fm.createDirectory(atPath: root + "/photos", withIntermediateDirectories: true)
            let d = CGImageDestinationCreateWithURL(URL(fileURLWithPath: root + "/photos/p\(i).png") as CFURL, "public.png" as CFString, 1, nil)!
            CGImageDestinationAddImage(d, ctx.makeImage()!, nil); CGImageDestinationFinalize(d)
        }
        let c = BrowserWindowController(path: root)
        let window = c.window!
        window.setFrame(NSRect(x: 0, y: 0, width: 1240, height: 780), display: false)
        window.appearance = NSAppearance(named: .darkAqua)
        let ov = c.preview.overviewModel
        func spin(_ t: Double) {
            let end = Date().addingTimeInterval(t)
            while Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.005)); window.contentView!.layoutSubtreeIfNeeded() }
        }
        spin(0.5) // index the temp tree
        var ok = true
        func report(_ name: String, _ cond: Bool, _ detail: String) {
            ok = ok && cond
            print("  \(cond ? "ok" : "NG") \(name): \(detail)")
        }
        func select(_ name: String) -> Double {
            c.selectForTesting(name)
            return c.applyPreviewForTesting()
        }
        // Code project
        var stage1 = select("proj")
        let listed = DirectoryListing.list(root + "/proj", includeHidden: false).items.map(\.name)
        report("project badges (stage 1)", ov.profile?.badges == [.git, .swiftPackage], "\(ov.profile?.badges ?? [])")
        report("children in list order", ov.children.map(\.name) == listed, ov.children.map(\.name).joined(separator: " "))
        report("direct counts exclude hidden .git", ov.profile?.folders == 2 && ov.profile?.files == 2, "\(ov.profile?.folders ?? -1) folders, \(ov.profile?.files ?? -1) files")
        report("stage 1 is fast", stage1 < 0.01, String(format: "%.2f ms", stage1 * 1000))
        let t0 = Date()
        while ov.stats == nil && Date().timeIntervalSince(t0) < 2 { spin(0.005) }
        let stage2 = Date().timeIntervalSince(t0)
        report("stage 2 fills stats + branch", ov.stats != nil && ov.branch == "main" && ov.childInfo["Sources"]?.files == 1,
               String(format: "%.0f ms, branch=%@, Sources=%d files", stage2 * 1000, ov.branch ?? "nil", ov.childInfo["Sources"]?.files ?? -1))
        snapshot(window, c.preview, outDir + "/overview-project.png")
        // v cycle on a non-photo folder: overview → size → overview (no tiles without media)
        c.perform(.toggleVizMode)
        let m1 = c.preview.content
        c.perform(.toggleVizMode)
        let m2 = c.preview.content
        report("v cycles overview → size → overview", m1 == .directory && m2 == .overview(root + "/proj"), "\(m1) → \(m2)")
        // Photos: tiles by default; v → overview → size → tiles
        _ = select("photos")
        let p0 = c.preview.content
        c.perform(.toggleVizMode); let p1 = c.preview.content
        c.perform(.toggleVizMode); let p2 = c.preview.content
        c.perform(.toggleVizMode); let p3 = c.preview.content
        report("photo folder: tiles → overview → size → tiles",
               p0 == .tiles(root + "/photos") && p1 == .overview(root + "/photos") && p2 == .directory && p3 == .tiles(root + "/photos"),
               "\(p0) → \(p1) → \(p2) → \(p3)")
        // Shapes
        stage1 = select("containers")
        report("folder of folders", ov.profile?.shape == .folderOfFolders, "\(String(describing: ov.profile?.shape))")
        _ = select("empty")
        report("empty folder", ov.profile?.shape == .empty, "\(String(describing: ov.profile?.shape))")
        _ = select("many")
        report("children list keeps all 30 for 'and N more'", ov.children.count == 30, "\(ov.children.count)")
        // Tab: current folder itself → no children block (the list shows them)
        c.perform(.nextVisualization); _ = c.applyPreviewForTesting()
        report("tab hides children block", ov.showChildren == false && c.preview.content == .overview(root), "showChildren=\(ov.showChildren)")
        c.perform(.nextVisualization)
        // Holding j: stage-1 cost across all rows
        var worst = 0.0
        for name in ["containers", "empty", "many", "photos", "proj"] { worst = max(worst, select(name)) }
        report("worst stage-1 while moving", worst < 0.015, String(format: "%.2f ms", worst * 1000))
        // --- Fable 3 & 4 ---
        file("proj/package.json", #"{"name": "proj-web", "description": "Demo project"}"#)
        file("proj/README.md", "# Proj\n\nA small demo used by the self-test.\n")
        file("proj/web/package.json", "{}"); file("proj/web/index.ts")
        file("proj/deep/main/java/com/app/Main.java"); file("proj/deep/main/java/com/app/Util.java")
        c.perform(.parent); spin(0.1)
        c.perform(.goHome); c.navigate(to: root, select: nil); spin(0.8) // re-index with the new files
        let tableWait = Date()
        while !c.folderTableReadyForTesting && Date().timeIntervalSince(tableWait) < 5 { spin(0.02) }
        report("folder table built after indexing", c.folderTableReadyForTesting, String(format: "%.0f ms after walk", Date().timeIntervalSince(tableWait) * 1000))
        // Holding j: pass folders faster than the 180 ms dwell → no README/manifest reads for them
        c.resetDescribedFoldersForTesting()
        for name in ["containers", "empty", "many"] { _ = select(name); spin(0.03) }
        _ = select("proj")
        let t2 = Date()
        while (ov.stats == nil || ov.childExtras.isEmpty) && Date().timeIntervalSince(t2) < 2 { spin(0.005) }
        report("stage 2 from folder table", ov.stats?.complete == true && Date().timeIntervalSince(t2) < 0.2,
               String(format: "%.0f ms", Date().timeIntervalSince(t2) * 1000))
        report("child badges (web → Node.js)", ov.childExtras["web"]?.badges == [.node], "\(ov.childExtras["web"]?.badges ?? [])")
        report("single-child chain collapsed", ov.childExtras["deep"]?.chain == ["main", "java", "com", "app"], "\(ov.childExtras["deep"]?.chain ?? [])")
        spin(0.4)
        report("description after dwell", ov.description?.name == "proj-web" && ov.description?.summary == "Demo project"
               && ov.description?.excerpt == "A small demo used by the self-test.", "\(String(describing: ov.description))")
        // A folder never visited before: nothing is read until the cursor rests on it.
        file("fresh/README.md", "# Fresh\n\nNever visited.\n")
        c.navigate(to: root, select: "fresh"); _ = c.applyPreviewForTesting()
        let immediate = ov.description
        spin(0.4)
        report("no description before dwell, then read", immediate == nil && ov.description?.name == "Fresh",
               "before=\(immediate?.name ?? "nil") after=\(ov.description?.name ?? "nil")")
        _ = select("proj"); spin(0.05)
        let read = c.describedFoldersForTesting
        report("folders passed quickly were not read", !read.contains(root + "/containers") && !read.contains(root + "/many"),
               read.map { ($0 as NSString).lastPathComponent }.sorted().joined(separator: ","))
        snapshot(window, c.preview, outDir + "/overview-fable34.png")
        // J/K scroll a long text preview without moving focus
        file("long.md", (0..<400).map { "Line \($0)" }.joined(separator: "\n\n"))
        c.navigate(to: root, select: "long.md"); _ = c.applyPreviewForTesting(); spin(0.4)
        let before = c.preview.textPreview.scrollOffset
        c.perform(.scrollPreview(1)); let down = c.preview.textPreview.scrollOffset
        c.perform(.scrollPreview(-1)); let up = c.preview.textPreview.scrollOffset
        report("J/K scroll the text preview", down > before && up < down, String(format: "%.0f → %.0f → %.0f", before, down, up))
        report("focus stays on the list", window.firstResponder === c.table, "\(String(describing: type(of: window.firstResponder)))")
        // Real folder snapshot (read-only)
        let real = (("~/dev/projects" as NSString).expandingTildeInPath as String)
        if fm.fileExists(atPath: real + "/yet-another-finder") {
            let rc = BrowserWindowController(path: real)
            rc.window!.setFrame(NSRect(x: 0, y: 0, width: 1240, height: 780), display: false)
            rc.window!.appearance = NSAppearance(named: .darkAqua)
            let end = Date().addingTimeInterval(8)
            while Date() < end && rc.preview.overviewModel.stats?.complete != true {
                rc.selectForTesting("yet-another-finder"); rc.applyPreviewForTesting()
                RunLoop.main.run(until: Date().addingTimeInterval(0.3))
            }
            snapshot(rc.window!, rc.preview, outDir + "/overview-real.png")
        }
        return ok
    }

    /// Shelf end to end in a temp tree, headless: y / Y / drop, p with conflicts, P, u, esc, persistence.
    /// FSEvents: changes made by other apps show up in the listing, search and index without a
    /// re-walk; search mode and the cursor stay put. Temp folder only, never on screen.
    /// CPU cost of keeping a (large) index current while files keep changing: a window on `root`
    /// (e.g. "/"), then 15 s of writes in a new folder under `scratch`, which must lie inside the
    /// index and not be hidden. Only that new folder is written, and it is removed afterwards.
    ///   YAF --selftest-churn / ~/somewhere/visible
    static func churn(root: String, scratch: String) -> Bool {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let fm = FileManager.default
        let dir = (scratch as NSString).expandingTildeInPath + "/yaf-churn-\(UUID().uuidString)"
        guard (try? fm.createDirectory(atPath: dir, withIntermediateDirectories: false)) != nil else { print("cannot create \(dir)"); return false }
        defer { try? fm.removeItem(atPath: dir) }
        func spin(_ t: Double) {
            let end = Date().addingTimeInterval(t)
            while Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.005)) }
        }
        func cpu() -> Double {
            var u = rusage()
            getrusage(RUSAGE_SELF, &u)
            return Double(u.ru_utime.tv_sec + u.ru_stime.tv_sec) + Double(u.ru_utime.tv_usec + u.ru_stime.tv_usec) / 1e6
        }
        let c = BrowserWindowController(path: root, shelf: ShelfStore(defaultsKey: nil))
        c.window!.setFrame(NSRect(x: 0, y: 0, width: 1240, height: 780), display: false)
        let t0 = Date()
        while !(c.indexForTesting?.snapshot().complete ?? false) || c.tableBuildsForTesting == 0 {
            spin(0.1)
            if Date().timeIntervalSince(t0) > 300 { print("walk did not finish"); return false }
        }
        spin(3) // first table, initial stats
        let entries = c.indexForTesting?.snapshot().entryCount ?? 0
        let builds0 = c.tableBuildsForTesting
        let cpu0 = cpu(), w0 = Date()
        let log = dir + "/grow.log"
        fm.createFile(atPath: log, contents: nil)
        let h = FileHandle(forWritingAtPath: log)
        var n = 0
        while Date().timeIntervalSince(w0) < 15 {
            h?.seekToEndOfFile(); h?.write(Data(repeating: 0x41, count: 4096))
            fm.createFile(atPath: dir + "/f\(n % 50).o", contents: Data(count: n)); n += 1
            spin(0.05)
        }
        try? h?.close()
        let used = cpu() - cpu0, wall = Date().timeIntervalSince(w0)
        print(String(format: "churn: index %d entries (walk+table %.1fs); 15 s of writes: CPU %.2fs = %.0f%% of one core, %d table builds",
                     entries, w0.timeIntervalSince(t0), used, used / wall * 100, c.tableBuildsForTesting - builds0))
        c.window?.close()
        return true
    }

    static func fsevents() -> Bool {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("yaf-fsev-\(UUID().uuidString)").path
        defer { try? fm.removeItem(atPath: root) }
        func file(_ p: String, _ text: String = "x") {
            try? fm.createDirectory(atPath: ((root + "/" + p) as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            fm.createFile(atPath: root + "/" + p, contents: Data(text.utf8))
        }
        file("a.txt"); file("b.txt"); file("c.txt"); file("sub/deep/zebra-0.txt"); file("sub/deep/the-long-zebra-file.txt"); file("sub/other.txt")
        let store = ShelfStore(defaultsKey: nil)
        let c = BrowserWindowController(path: root, shelf: store)
        let window = c.window!
        window.setFrame(NSRect(x: 0, y: 0, width: 1240, height: 780), display: false)
        var ok = true
        func report(_ name: String, _ cond: Bool, _ detail: String) {
            ok = ok && cond
            print("  \(cond ? "ok" : "NG") \(name): \(detail)")
        }
        func spin(_ t: Double) {
            let end = Date().addingTimeInterval(t)
            while Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.005)) }
        }
        /// Waits until `cond` holds; returns the seconds it took (nil on timeout).
        func wait(_ limit: Double = 5, _ cond: () -> Bool) -> Double? {
            let t0 = Date()
            while Date().timeIntervalSince(t0) < limit {
                if cond() { return Date().timeIntervalSince(t0) }
                spin(0.01)
            }
            return nil
        }
        func ms(_ t: Double?) -> String { t.map { String(format: "%.0fms", $0 * 1000) } ?? "timeout" }
        _ = wait { c.indexForTesting?.snapshot().complete == true && c.folderTableReadyForTesting }
        spin(0.5) // let the stream settle
        let index = c.indexForTesting
        c.selectForTesting("b.txt")

        // 1. Another app adds a file to the folder on screen.
        file("a2.txt")
        let t1 = wait { c.rowNamesForTesting.contains("a2.txt") }
        report("external add shows in the listing", t1 != nil, ms(t1))
        report("cursor stays on its item", c.selectedName == "b.txt", c.selectedName ?? "nil")
        // 1b. A file added after the cursor (its row index stays the same).
        file("zz-after.txt")
        let t1b = wait { c.rowNamesForTesting.contains("zz-after.txt") }
        spin(0.3)
        report("add after the cursor keeps it", t1b != nil && c.selectedName == "b.txt", "\(c.selectedName ?? "nil") rows=\(c.rowNamesForTesting)")
        // 2. …and removes one.
        try? fm.removeItem(atPath: root + "/c.txt")
        let t2 = wait { !c.rowNamesForTesting.contains("c.txt") }
        report("external delete leaves the listing", t2 != nil, ms(t2))
        // 2b. The file under the cursor is deleted elsewhere: the cursor lands on a neighbour.
        file("b2.txt"); _ = wait { c.rowNamesForTesting.contains("b2.txt") }
        c.selectForTesting("b2.txt")
        try? fm.removeItem(atPath: root + "/b2.txt")
        let t2b = wait { !c.rowNamesForTesting.contains("b2.txt") }
        report("deleting the cursor's file moves it to a neighbour", t2b != nil && c.selectedName != nil, c.selectedName ?? "nil")
        c.selectForTesting("b.txt")

        // 3. During a search, a new match deep down appears; search mode and the pick are kept.
        c.beginSearchForTesting("zebra")
        _ = wait { c.rowNamesForTesting.count == 2 }
        // Pick the hit that is not on top, so "jump to the best hit" would be visible.
        let pick = "the-long-zebra-file.txt" // ranks below zebra-*: never the best hit
        c.selectForTesting(pick)
        file("sub/deep/zebra-1.txt")
        let t3 = wait { c.rowNamesForTesting.contains("zebra-1.txt") }
        report("new match appears in open search", t3 != nil, "\(ms(t3)) rows=\(c.rowNamesForTesting)")
        report("still searching, cursor kept", c.isSearchingForTesting && c.selectedName == pick, "\(c.selectedName ?? "nil") (picked \(pick))")
        report("index patched, not re-walked", c.indexForTesting === index, "relisted=\(c.lastIndexUpdateForTesting?.relisted ?? [])")
        if let u = c.lastIndexUpdateForTesting { print(String(format: "    update took %.2fms", u.seconds * 1000)) }

        // 4. A whole folder disappears: its files leave the index.
        try? fm.removeItem(atPath: root + "/sub")
        let t4 = wait { !c.rowNamesForTesting.contains { $0.hasPrefix("zebra") } }
        report("deleted folder's files leave search", t4 != nil, "\(ms(t4)) rows=\(c.rowNamesForTesting)")
        c.endSearchForTesting()
        spin(0.2)

        // 5. YAF's own trash: patched at once, same index; the FSEvents echo changes nothing.
        c.selectForTesting("a.txt")
        store.trash = { url in
            let to = URL(fileURLWithPath: root + "/../yaf-fsev-trash-\(UUID().uuidString)")
            try FileManager.default.moveItem(at: url, to: to)
            return to
        }
        c.perform(.trash(1))
        let t5 = wait { !c.rowNamesForTesting.contains("a.txt") }
        spin(1.0) // the echo
        report("own trash updates list and index in place", t5 != nil && c.indexForTesting === index, ms(t5))
        c.perform(.undo)
        _ = wait { c.rowNamesForTesting.contains("a.txt") }
        report("undo comes back", c.rowNamesForTesting.contains("a.txt"), "\(c.rowNamesForTesting)")
        let leftovers = (try? fm.contentsOfDirectory(atPath: root + "/..").filter { $0.hasPrefix("yaf-fsev-trash-") }) ?? []
        for l in leftovers { try? fm.removeItem(atPath: root + "/../" + l) }

        // 6. A file that keeps growing (download, log, build): index work stays throttled.
        spin(1.2)
        let builds0 = c.tableBuildsForTesting
        let log = FileHandle(forWritingAtPath: { file("grow.log"); return root + "/grow.log" }())
        let t6 = Date()
        var n = 0
        while Date().timeIntervalSince(t6) < 4 {
            log?.seekToEndOfFile(); log?.write(Data(repeating: 0x41, count: 4096))
            file("build/out-\(n).o"); n += 1 // a build also keeps adding files
            spin(0.05)
        }
        try? log?.close()
        spin(1.5)
        let builds = c.tableBuildsForTesting - builds0
        report("4 s of writes: table rebuilt at most ~once a second", builds >= 1 && builds <= 6, "\(builds) rebuilds")
        let outs = c.indexForTesting?.snapshot().chunks.reduce(0) { acc, ch in acc + (0..<ch.count).filter { ch.path($0).hasPrefix("build/out-") }.count } ?? -1
        report("…all \(n) new files indexed", outs == n, "\(outs)")
        let size = c.indexForTesting?.snapshot().chunks.lazy.compactMap { ch in (0..<ch.count).first { ch.path($0) == "grow.log" }.map { ch.sizes[$0] } }.first
        let real = (try? fm.attributesOfItem(atPath: root + "/grow.log")[.size] as? Int64) ?? -1
        report("…and the index ends up with the final size", size == real, "index=\(size ?? -1) disk=\(real)")
        window.close()
        return ok
    }

    static func shelf(outDir: String) -> Bool {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("yaf-shelf-\(UUID().uuidString)").path
        defer { try? fm.removeItem(atPath: root) }
        func file(_ p: String, _ text: String = "x") {
            try? fm.createDirectory(atPath: ((root + "/" + p) as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            fm.createFile(atPath: root + "/" + p, contents: Data(text.utf8))
        }
        func exists(_ p: String) -> Bool { fm.fileExists(atPath: root + "/" + p) }
        func ls(_ p: String) -> [String] { ((try? fm.contentsOfDirectory(atPath: root + "/" + p)) ?? []).filter { !$0.hasPrefix(".") }.sorted() }
        file("a/one.txt", "from a"); file("a/two.txt"); file("a/zzz.txt")
        file("b/one.txt", "from b"); file("b/dir/x.txt")
        file("dst/one.txt", "original")
        let store = ShelfStore(defaultsKey: nil)
        let trashDir = root + "/.trash"
        try? fm.createDirectory(atPath: trashDir, withIntermediateDirectories: true)
        store.trash = { url in // never the user's real Trash
            let to = URL(fileURLWithPath: trashDir + "/" + UUID().uuidString + "-" + url.lastPathComponent)
            try FileManager.default.moveItem(at: url, to: to)
            return to
        }
        let c = BrowserWindowController(path: root + "/a", shelf: store)
        let window = c.window!
        window.setFrame(NSRect(x: 0, y: 0, width: 1240, height: 780), display: false)
        window.appearance = NSAppearance(named: .darkAqua)
        func spin(_ t: Double) {
            let end = Date().addingTimeInterval(t)
            while Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.005)); window.contentView!.layoutSubtreeIfNeeded() }
        }
        func waitIdle() {
            let t0 = Date()
            while Date().timeIntervalSince(t0) < 5 {
                if case .idle = c.pasteState, !store.busy { break }
                spin(0.01)
            }
            spin(0.05)
        }
        var ok = true
        func report(_ name: String, _ cond: Bool, _ detail: String) {
            ok = ok && cond
            print("  \(cond ? "ok" : "NG") \(name): \(detail)")
        }
        spin(0.3)
        report("bar hidden while the shelf is empty", c.shelfBar.isHidden, "hidden=\(c.shelfBar.isHidden)")
        // y twice: gathers a run of rows (cursor advances after each add)
        c.selectForTesting("one.txt")
        c.perform(.toggleShelf); c.perform(.toggleShelf)
        report("y y shelves one.txt and two.txt", store.shelf.paths == [root + "/a/one.txt", root + "/a/two.txt"], store.shelf.paths.map { ($0 as NSString).lastPathComponent }.joined(separator: ","))
        report("cursor advanced past shelved rows", c.selectedName == "zzz.txt", c.selectedName ?? "nil")
        report("shelved rows are marked", c.isRowMarkedForTesting("one.txt") && !c.isRowMarkedForTesting("zzz.txt"), "")
        // Y on another folder: everything shown
        c.navigate(to: root + "/b", select: nil)
        c.perform(.shelveAll)
        report("Y adds every row", store.shelf.count == 4, "\(store.shelf.count) items")
        report("bar visible with count", !c.shelfBar.isHidden && c.shelfBar.titleText.hasPrefix(L.shelfTitle(4)), c.shelfBar.titleText)
        let tm = Date()
        while store.measure == nil && Date().timeIntervalSince(tm) < 2 { spin(0.01) }
        report("measured recursively", store.measure?.files == 4, "\(store.measure?.files ?? -1) files, \(store.measure?.bytes ?? -1) bytes")
        c.renderShelf()
        snapshot(window, window.contentView!, outDir + "/shelf-bar.png")
        report("grip shown on the plain shelf strip", !c.shelfBar.grip.isHidden && c.shelfBar.grip.frame.width > 0, "frame=\(c.shelfBar.grip.frame)")
        // Dragging out fades every YAF window and lets the mouse through; the drag end restores them.
        c.shelfBar.hideWindowsForDrag()
        spin(0.25)
        report("drag out hides the window", window.alphaValue == 0 && window.ignoresMouseEvents && c.shelfBar.hiddenForDrag.contains(window),
               "alpha=\(window.alphaValue) ignores=\(window.ignoresMouseEvents)")
        c.shelfBar.restoreWindowsAfterDrag()
        spin(0.25)
        report("drag end brings it back", window.alphaValue == 1 && !window.ignoresMouseEvents && c.shelfBar.hiddenForDrag.isEmpty,
               "alpha=\(window.alphaValue) ignores=\(window.ignoresMouseEvents)")
        // A second window on dst shares the shelf and sees pasted files.
        let c2 = BrowserWindowController(path: root + "/dst", shelf: store)
        // p with conflicts: confirm first
        c.navigate(to: root + "/dst", select: nil)
        c.perform(.paste(.copy))
        var planConflicts = -1
        if case .confirm(let plan) = c.pasteState { planConflicts = plan.conflicts }
        report("p asks first (2 names already here)", planConflicts == 2 && ls("dst") == ["one.txt"], "conflicts=\(planConflicts) dst=\(ls("dst"))")
        report("confirmation shows conflicts + keys", c.shelfBar.detailText.contains(L.conflicts(2)) && c.shelfBar.hintText == L.confirmKeysConflict,
               c.shelfBar.detailText)
        snapshot(window, window.contentView!, outDir + "/shelf-confirm.png")
        report("no grip while confirming", c.shelfBar.grip.isHidden, "")
        // esc cancels without touching anything
        _ = c.handlePasteKey(KeyPress(special: .escape))
        report("esc cancels", { if case .idle = c.pasteState { return true }; return false }() && ls("dst") == ["one.txt"], "\(ls("dst"))")
        // ⏎ = keep both
        c.perform(.paste(.copy)); _ = c.handlePasteKey(KeyPress(special: .enter)); waitIdle()
        report("⏎ copies, keeping both", ls("dst") == ["dir", "one 2.txt", "one 3.txt", "one.txt", "two.txt"], ls("dst").joined(separator: ","))
        report("original untouched", (try? String(contentsOfFile: root + "/dst/one.txt", encoding: .utf8)) == "original", "")
        report("list refreshed + first pasted item selected", c.rowNamesForTesting.contains("one 2.txt") && c.selectedName == "one 2.txt", c.selectedName ?? "nil")
        report("other window refreshed", c2.rowNamesForTesting.contains("one 3.txt"), c2.rowNamesForTesting.joined(separator: ","))
        report("status offers undo", c.statusTextForTesting == L.pasted(.copy, 4), c.statusTextForTesting)
        // u
        c.perform(.undo); waitIdle()
        report("u removes the copies (to the Trash)", ls("dst") == ["one.txt"] && ls(".trash").count == 4, ls(".trash").joined(separator: ","))
        // R = replace (old goes to the Trash; undo brings it back)
        let small = Shelf.Item(path: root + "/a/one.txt", isDirectory: false)
        store.update { $0.clear(); $0.add(small) }
        c.perform(.paste(.copy)); _ = c.handlePasteKey(KeyPress("R")); waitIdle()
        report("R replaces", (try? String(contentsOfFile: root + "/dst/one.txt", encoding: .utf8)) == "from a", ls("dst").joined(separator: ","))
        c.perform(.undo); waitIdle()
        report("u restores the replaced file", (try? String(contentsOfFile: root + "/dst/one.txt", encoding: .utf8)) == "original", "")
        // P = move; shelf follows the files; u moves them back
        store.update { $0.clear(); $0.add(contentsOf: [Shelf.Item(path: root + "/a/two.txt", isDirectory: false), Shelf.Item(path: root + "/b/dir", isDirectory: true)]) }
        c.perform(.paste(.move)); _ = c.handlePasteKey(KeyPress(special: .enter)); waitIdle()
        report("P moves", !exists("a/two.txt") && exists("dst/two.txt") && exists("dst/dir/x.txt"), ls("dst").joined(separator: ","))
        report("shelf follows moved files", store.shelf.paths == [root + "/dst/two.txt", root + "/dst/dir"], store.shelf.paths.map { ($0 as NSString).lastPathComponent }.joined(separator: ","))
        c.perform(.paste(.move))
        report("moving again into the same folder is refused", { if case .idle = c.pasteState { return true }; return false }(), c.statusTextForTesting)
        c.perform(.undo); waitIdle()
        report("u moves them back", exists("a/two.txt") && exists("b/dir/x.txt") && !exists("dst/two.txt"), "")
        report("shelf follows the undo", store.shelf.paths == [root + "/a/two.txt", root + "/b/dir"], "")
        // "/" filter → Y shelves exactly the hits
        store.update { $0.clear() }
        c.navigate(to: root, select: nil); spin(0.4)
        c.beginSearchForTesting("one")
        let ts = Date()
        // (the root listing also has 3 rows: wait for the hits themselves)
        while c.rowNamesForTesting != ["one.txt", "one.txt", "one.txt"] && Date().timeIntervalSince(ts) < 3 { spin(0.02) }
        window.makeFirstResponder(c.table) // Tab from the search field
        c.perform(.shelveAll)
        report("/ then Y shelves the search hits", Set(store.shelf.paths) == [root + "/a/one.txt", root + "/b/one.txt", root + "/dst/one.txt"],
               store.shelf.paths.map { String($0.dropFirst(root.count)) }.joined(separator: ","))
        store.update { $0.clear(); $0.add(contentsOf: [Shelf.Item(path: root + "/a/two.txt", isDirectory: false), Shelf.Item(path: root + "/b/dir", isDirectory: true)]) }
        // ⌘Z from the Edit menu reaches the list
        c.navigate(to: root + "/dst", select: nil)
        c.perform(.paste(.copy)); _ = c.handlePasteKey(KeyPress(special: .enter)); waitIdle()
        let beforeUndo = ls("dst")
        window.makeFirstResponder(c.table)
        let handled = window.firstResponder?.tryToPerform(Selector(("undo:")), with: nil) ?? false // menu path
        waitIdle()
        report("⌘Z (undo:) undoes the paste", handled && beforeUndo.contains("two.txt") && ls("dst") == ["one.txt"], "\(beforeUndo) → \(ls("dst"))")
        // A window closed mid-operation: bookkeeping still happens (busy cleared, undo recorded)
        do {
            let cw = BrowserWindowController(path: root + "/dst", shelf: store)
            cw.perform(.paste(.copy)); _ = cw.handlePasteKey(KeyPress(special: .enter))
        } // cw released here, before the background copy reports back
        let tw = Date()
        while store.busy && Date().timeIntervalSince(tw) < 3 { spin(0.02) }
        report("closing the window mid-paste doesn't wedge the shelf", !store.busy && store.undoStack.count >= 1 && ls("dst").contains("two.txt"),
               "busy=\(store.busy) undo=\(store.undoStack.count)")
        c.perform(.undo); waitIdle()
        // drop from another app
        c.shelve(urls: [URL(fileURLWithPath: root + "/a/zzz.txt")])
        report("drop adds", store.shelf.count == 3 && store.shelf.contains(root + "/a/zzz.txt"), "\(store.shelf.count)")
        // ⌘⌫ / dd: trash the item under the cursor (our fake Trash), u brings it back
        c.navigate(to: root + "/a", select: "zzz.txt")
        let before = ls("a")
        c.perform(.trash(1)); waitIdle()
        report("⌘⌫ trashes the cursor item", !exists("a/zzz.txt") && ls(".trash").contains { $0.hasSuffix("-zzz.txt") }, "a=\(ls("a"))")
        report("trashed item leaves the shelf", !store.shelf.contains(root + "/a/zzz.txt") && store.shelf.count == 2, "\(store.shelf.count)")
        report("cursor moves to a neighbor", c.selectedName == before.filter { $0 != "zzz.txt" }.last, c.selectedName ?? "nil")
        report("status says it is undoable", c.statusTextForTesting == L.trashed("zzz.txt"), c.statusTextForTesting)
        c.perform(.undo); waitIdle()
        report("u puts it back from the Trash", ls("a") == before && c.selectedName == "zzz.txt", "a=\(ls("a")) sel=\(c.selectedName ?? "nil")")
        report("undo message names the Trash", c.statusTextForTesting.hasPrefix(L.restoredFromTrash(1)), c.statusTextForTesting)
        // persistence
        let key = "YAFShelfSelfTest-\(UUID().uuidString)"
        let p1 = ShelfStore(defaultsKey: key)
        p1.update { $0.add(contentsOf: store.shelf.items) }
        let p2 = ShelfStore(defaultsKey: key)
        UserDefaults.standard.removeObject(forKey: key)
        report("shelf persists across launches", p2.shelf.paths == store.shelf.paths, "\(p2.shelf.count) items")
        // X
        c.perform(.clearShelf); spin(0.05)
        report("X empties and hides the bar", store.shelf.isEmpty && c.shelfBar.isHidden, "")
        report("nothing to undo", { c.perform(.undo); return c.statusTextForTesting == L.nothingToUndo }(), c.statusTextForTesting)
        _ = c2
        return ok
    }

    /// Floating glass bar: the list runs under it, yet the last row and the preview card stay
    /// clear of it, with and without the shelf strip. (Glass itself can't be captured off screen:
    /// cacheDisplay draws it as an opaque fill, so this checks geometry, not pixels.)
    static func glass(outDir: String?) -> Bool {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("yaf-glass-\(UUID().uuidString)").path
        defer { try? fm.removeItem(atPath: root) }
        try? fm.createDirectory(atPath: root, withIntermediateDirectories: true)
        for i in 0..<80 { fm.createFile(atPath: root + String(format: "/f%02d.txt", i), contents: Data("x".utf8)) }
        let store = ShelfStore(defaultsKey: nil)
        let c = BrowserWindowController(path: root, shelf: store)
        let window = c.window!
        window.setFrame(NSRect(x: 0, y: 0, width: 1240, height: 780), display: false)
        func spin(_ t: Double = 0.3) {
            let end = Date().addingTimeInterval(t)
            while Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)); window.contentView!.layoutSubtreeIfNeeded() }
        }
        var ok = true
        func report(_ name: String, _ cond: Bool, _ detail: String) {
            ok = ok && cond
            print("  \(cond ? "ok" : "NG") \(name): \(detail)")
        }
        func inWindow(_ v: NSView, _ r: NSRect) -> NSRect { v.convert(r, to: nil) }
        func check(_ label: String) {
            let bar = inWindow(c.floatingBarForTesting, c.floatingBarForTesting.bounds)
            let list = inWindow(c.split.subviews[0], c.split.subviews[0].bounds)
            report("\(label): list runs under the bar", list.minY <= bar.minY, "list.minY=\(Int(list.minY)) bar=\(Int(bar.minY))…\(Int(bar.maxY))")
            c.selectForTesting("f79.txt"); spin(0.2)
            let row = inWindow(c.table, c.table.rect(ofRow: 79))
            let clip = inWindow(c.table.enclosingScrollView!.contentView, c.table.enclosingScrollView!.contentView.bounds)
            report("\(label): last row visible above the bar", row.minY >= bar.maxY - 0.5 && row.maxY <= clip.maxY + 0.5,
                   "row=\(Int(row.minY))…\(Int(row.maxY)) bar.maxY=\(Int(bar.maxY))")
            let card = inWindow(c.preview.card, c.preview.card.bounds)
            report("\(label): preview card clear of the bar", card.minY >= bar.maxY, "card.minY=\(Int(card.minY)) bar.maxY=\(Int(bar.maxY))")
        }
        spin()
        c.selectForTesting("f03.txt"); spin(0.1)
        let rv = c.table.rowView(atRow: 3, makeIfNecessary: true)
        report("selection drawn by the accent row view", rv is AccentRowView && rv?.isSelected == true,
               "\(rv.map { String(describing: type(of: $0)) } ?? "nil") selected=\(rv?.isSelected ?? false) selectionStyle=\(c.table.selectionHighlightStyle.rawValue)")
        if let outDir {
            window.makeFirstResponder(c.table) // emphasized selection
            spin(0.1)
            snapshot(window, window.contentView!, outDir + "/glass-window.png")
        }
        check("no shelf")
        store.update { $0.add(Shelf.Item(path: root + "/f00.txt", isDirectory: false)) }
        c.renderShelf(); spin()
        report("shelf strip makes the bar taller", c.floatingBarForTesting.frame.height > BrowserWindowController.barHeight + 1,
               "height=\(Int(c.floatingBarForTesting.frame.height))")
        check("with shelf")
        return ok
    }

    /// Still images: own view on a blurred backdrop (forge-neo-mobile style), fitted in the card,
    /// small ones at actual size, undecodable ones handed to Quick Look; GIFs stay with Quick Look.
    static func imagePreview(outDir: String) -> Bool {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("yaf-img-\(UUID().uuidString)").path
        defer { try? fm.removeItem(atPath: root) }
        try? fm.createDirectory(atPath: root, withIntermediateDirectories: true)
        func png(_ name: String, _ w: Int, _ h: Int) {
            let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            let g = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                               colors: [CGColor(red: 1, green: 0.45, blue: 0.1, alpha: 1), CGColor(red: 0.1, green: 0.6, blue: 0.9, alpha: 1)] as CFArray,
                               locations: [0, 1])!
            ctx.drawLinearGradient(g, start: .zero, end: CGPoint(x: w, y: h), options: [])
            let d = CGImageDestinationCreateWithURL(URL(fileURLWithPath: root + "/" + name) as CFURL, "public.png" as CFString, 1, nil)!
            CGImageDestinationAddImage(d, ctx.makeImage()!, nil); CGImageDestinationFinalize(d)
        }
        png("a-wide.png", 1600, 1000)
        png("b-small.png", 64, 48)
        fm.createFile(atPath: root + "/c-broken.png", contents: Data("not an image".utf8))
        fm.createFile(atPath: root + "/d-anim.gif", contents: Data("GIF89a".utf8))
        let c = BrowserWindowController(path: root)
        let window = c.window!
        window.setFrame(NSRect(x: 0, y: 0, width: 1240, height: 780), display: false)
        window.appearance = NSAppearance(named: .darkAqua)
        func spin(_ t: Double) {
            let end = Date().addingTimeInterval(t)
            while Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)); window.contentView!.layoutSubtreeIfNeeded() }
        }
        func waitLoaded() {
            let t0 = Date()
            while !c.preview.imagePreview.isLoaded && Date().timeIntervalSince(t0) < 3 { spin(0.02) }
            spin(0.05)
        }
        var ok = true
        func report(_ name: String, _ cond: Bool, _ detail: String) {
            ok = ok && cond
            print("  \(cond ? "ok" : "NG") \(name): \(detail)")
        }
        spin(0.3)
        let iv = c.preview.imagePreview
        let scale = window.backingScaleFactor
        c.selectForTesting("a-wide.png"); c.applyPreviewForTesting(); waitLoaded()
        report("PNG uses the image view", c.preview.content == .image(URL(fileURLWithPath: root + "/a-wide.png")) && iv.isLoaded, "\(c.preview.content)")
        let r = iv.imageRect, box = iv.bounds.insetBy(dx: ImagePreviewView.inset, dy: ImagePreviewView.inset)
        report("large image fits the card, aspect kept", box.contains(r) && abs(r.width / r.height - 1.6) < 0.02 && (abs(r.width - box.width) < 1 || abs(r.height - box.height) < 1),
               "rect=\(r.integral) box=\(box.integral)")
        snapshot(window, c.preview, outDir + "/image-wide.png")
        c.selectForTesting("b-small.png"); c.applyPreviewForTesting(); waitLoaded()
        let rs = iv.imageRect
        report("small image at actual size", abs(rs.width - 64 / scale) < 1 && abs(rs.height - 48 / scale) < 1, "rect=\(rs.size) scale=\(scale)")
        c.selectForTesting("c-broken.png"); c.applyPreviewForTesting()
        let t0 = Date()
        while c.preview.content != .file(URL(fileURLWithPath: root + "/c-broken.png")) && Date().timeIntervalSince(t0) < 3 { spin(0.02) }
        report("undecodable image falls back to Quick Look", c.preview.content == .file(URL(fileURLWithPath: root + "/c-broken.png")), "\(c.preview.content)")
        c.selectForTesting("a-wide.png"); c.applyPreviewForTesting(); waitLoaded()
        report("back to a good image after a failure", iv.isLoaded && c.preview.content == .image(URL(fileURLWithPath: root + "/a-wide.png")), "\(c.preview.content)")
        c.selectForTesting("d-anim.gif"); c.applyPreviewForTesting(); spin(0.1)
        report("GIF stays with Quick Look", c.preview.content == .file(URL(fileURLWithPath: root + "/d-anim.gif")), "\(c.preview.content)")

        // Speed: holding j over big PNGs (no subsampled decode) must not build a backlog.
        let big = (0..<10).map { String(format: "e-big%02d.png", $0) }
        for (i, name) in big.enumerated() { noisyPNG(root + "/" + name, 4000, 2500, seed: i) }
        c.navigate(to: root, select: nil); spin(0.3)
        let t1 = Date()
        _ = ImagePreviewView.decodeForTesting(URL(fileURLWithPath: root + "/" + big[0]), maxPixels: 1024)
        let single = Date().timeIntervalSince(t1)
        for name in big { c.selectForTesting(name); c.applyPreviewForTesting(); spin(0.033) } // ~ key repeat
        let last = URL(fileURLWithPath: root + "/" + big.last!)
        let t2 = Date()
        while !(iv.isLoaded && iv.url == last) && Date().timeIntervalSince(t2) < 10 { spin(0.005) }
        let latency = Date().timeIntervalSince(t2)
        report("holding j: last image shows without a backlog", iv.isLoaded && iv.url == last && latency < single * 2 + 0.06,
               String(format: "%.0f ms after the last key (one decode = %.0f ms)", latency * 1000, single * 1000))
        // Resting on an image prefetches its neighbors: the next one is there immediately.
        c.selectForTesting(big[4]); c.applyPreviewForTesting()
        let t3 = Date()
        while !(iv.isLoaded && iv.url == URL(fileURLWithPath: root + "/" + big[4])) && Date().timeIntervalSince(t3) < 5 { spin(0.005) }
        spin(single * 3 + 0.1) // time for the neighbors
        c.selectForTesting(big[5]); c.applyPreviewForTesting()
        report("next image is ready immediately (prefetched)", iv.isLoaded && iv.url == URL(fileURLWithPath: root + "/" + big[5]), "loaded=\(iv.isLoaded)")
        c.selectForTesting(big[4]); c.applyPreviewForTesting()
        report("previous image comes back from the cache", iv.isLoaded && iv.url == URL(fileURLWithPath: root + "/" + big[4]), "loaded=\(iv.isLoaded)")
        return ok
    }

    /// A PNG that doesn't compress away (so decoding costs what a real photo PNG costs).
    static func noisyPNG(_ path: String, _ w: Int, _ h: Int, seed: Int) {
        var rng = UInt64(seed + 1) &* 0x9E3779B97F4A7C15
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        for i in stride(from: 0, to: bytes.count, by: 4) {
            rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17
            bytes[i] = UInt8(truncatingIfNeeded: rng); bytes[i + 1] = UInt8(truncatingIfNeeded: rng >> 8)
            bytes[i + 2] = UInt8(truncatingIfNeeded: (i / 4) % w); bytes[i + 3] = 255
        }
        let ctx = CGContext(data: &bytes, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let d = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, "public.png" as CFString, 1, nil)!
        CGImageDestinationAddImage(d, ctx.makeImage()!, nil); CGImageDestinationFinalize(d)
    }
}
