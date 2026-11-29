import AppKit
import ImageIO
import YAFCore

/// Headless regression checks that need AppKit/Quick Look (run without showing UI or taking focus):
///   YAF --selftest-preview
@MainActor
enum SelfTest {
    static func runIfRequested() {
        if let i = CommandLine.arguments.firstIndex(of: "--selftest-zoom"), CommandLine.arguments.count > i + 2 {
            exit(zoom(dir: CommandLine.arguments[i + 1], out: CommandLine.arguments[i + 2]) ? 0 : 1)
        }
        if let i = CommandLine.arguments.firstIndex(of: "--selftest-tiles"), CommandLine.arguments.count > i + 2 {
            exit(tiles(dir: CommandLine.arguments[i + 1], out: CommandLine.arguments[i + 2]) ? 0 : 1)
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
        report("header says loading while tiles are empty", blankAfterOut == 0 || duringLoad.contains("読み込み中"), "\"\(duringLoad)\"")
        report("loading note disappears when done", !grid.headerText.contains("読み込み中"), "\"\(grid.headerText)\"")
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
        report("header stays stable after many zooms", !settled.contains("サムネイル") && !settled.contains("読み込み中") && settled.contains("\(items.count) 枚"),
               "\"\(settled)\"")
        return ok
    }
}
