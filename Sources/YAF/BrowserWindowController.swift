import AppKit
import Quartz
import Synchronization
import UniformTypeIdentifiers
import YAFCore

struct Row: Sendable {
    let item: FileItem
    /// Name in folder mode, path relative to the browsed folder in search mode.
    let display: String
    /// UTF-8 byte ranges of `display` to highlight.
    let highlights: [Range<Int>]
}

/// Search state touched only on `searchQueue`.
final class SearchBox: @unchecked Sendable {
    let latest = Atomic(0)
    private var session: SearchSession?
    private var key = ""

    func session(root: String, scope: String) -> SearchSession {
        let k = root + "\u{0}" + scope
        if let s = session, k == key { return s }
        let s = SearchSession(scope: scope, limit: 1000)
        session = s
        key = k
        return s
    }
}

@MainActor
final class BrowserWindowController: NSWindowController, NSWindowDelegate {
    enum Mode { case normal, search }

    private(set) var currentPath: String
    private var includeHidden = false
    private var mode = Mode.normal
    private var items: [FileItem] = []
    private var rows: [Row] = []
    private var keymap = KeyMap()
    private var backStack: [String] = []
    private var forwardStack: [String] = []
    private var selectionMemory: [String: String] = [:]
    private var dirSizes: [String: Int64] = [:]
    private var dirSizesComplete = false
    private var scope = ""
    private var showFolderViz = false
    /// Text files the user asked to render despite their size (`r`).
    private var forcedRender: Set<String> = []
    /// Per-folder manual choice made with `v`; absent = decide from contents.
    /// Folder preview modes, cycled with `v`. Default: tiles for photo folders, else overview.
    enum VizMode: CaseIterable { case overview, size, tiles }
    private var vizModeOverride: [String: VizMode] = [:]
    private var lastVizMode: [String: VizMode] = [:]

    private let indexer = IndexManager()
    private let searchQueue = DispatchQueue(label: "yaf.search", qos: .userInteractive)
    private let searchBox = SearchBox()
    private var query = FuzzyQuery("")
    private var searchInfo = ""
    private let statsQueue = DispatchQueue(label: "yaf.stats", qos: .userInitiated)
    private var statsGen = 0
    private var lastStatsAt: [String: (Int, Date)] = [:]
    private var previewWork: DispatchWorkItem?

    // Views
    let table = KeyTableView()
    private let pathLabel = NSTextField(labelWithString: "")
    private let indexLabel = NSTextField(labelWithString: "")
    private let statusLabel = NSTextField(labelWithString: "")
    private let slashLabel = NSTextField(labelWithString: "/")
    let searchField = NSTextField()
    let preview = PreviewPane() // internal for SelfTest
    private(set) var split: NSSplitView!
    private var previewWidth: NSLayoutConstraint!
    static let previewWidthKey = "YAFPreviewWidth"
    static let minListWidth: CGFloat = 360
    static let minPreviewWidth: CGFloat = 320

    /// Sets the preview width as if the user dragged the divider (also used by tests).
    func setPreviewWidth(_ w: CGFloat) {
        previewWidth.constant = max(Self.minPreviewWidth, w)
        UserDefaults.standard.set(Double(previewWidth.constant), forKey: Self.previewWidthKey)
    }

    init(path: String, select: String? = nil) {
        currentPath = path
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1240, height: 780),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.title = "YAF"
        window.minSize = NSSize(width: 700, height: 400)
        super.init(window: window)
        window.delegate = self
        buildUI()
        window.setFrameAutosaveName("YAFBrowser")
        if !window.setFrameUsingName("YAFBrowser") { window.center() }
        indexer.onProgress = { [weak self] in self?.indexProgressed() }
        NotificationCenter.default.addObserver(forName: L.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyLanguage() }
        }
        navigate(to: path, select: select, record: false)
    }

    required init?(coder: NSCoder) { fatalError() }

    // MARK: - UI

    private func buildUI() {
        guard let content = window?.contentView else { return }

        pathLabel.font = .monospacedSystemFont(ofSize: 12, weight: .medium)
        pathLabel.lineBreakMode = .byTruncatingHead
        pathLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        indexLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        indexLabel.textColor = .secondaryLabelColor
        indexLabel.alignment = .right

        let header = NSStackView(views: [pathLabel, indexLabel])
        header.orientation = .horizontal
        header.edgeInsets = NSEdgeInsets(top: 0, left: 80, bottom: 0, right: 14)

        // Table
        table.headerView = NSTableHeaderView()
        table.style = .fullWidth
        table.rowHeight = 24
        table.intercellSpacing = NSSize(width: 6, height: 0)
        table.usesAlternatingRowBackgroundColors = false
        table.allowsMultipleSelection = false
        table.allowsTypeSelect = false
        table.focusRingType = .none
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        for (id, title, width) in [("name", L.columnName, 300.0), ("size", L.columnSize, 84.0), ("date", L.columnModified, 112.0)] {
            let col = NSTableColumn(identifier: .init(id))
            col.title = title
            col.width = width
            if id == "name" { col.resizingMask = [.autoresizingMask, .userResizingMask]; col.minWidth = 160 } else { col.resizingMask = .userResizingMask }
            if id != "name" { col.headerCell.alignment = .right }
            if id == "size" { col.headerToolTip = L.columnSizeHelp }
            table.addTableColumn(col)
        }
        table.dataSource = self
        table.delegate = self
        table.doubleAction = #selector(doubleClicked)
        table.target = self
        table.keyHandler = { [weak self] e in self?.handleTableKey(e) ?? false }
        table.copyHandler = { [weak self] in self?.perform(.copyPath) }
        table.previewController = self
        preview.textPreview.onForceRender = { [weak self] in self?.perform(.forceRender) }

        let scroll = NSScrollView()
        table.autoresizingMask = [.width]
        scroll.documentView = table
        scroll.hasHorizontalScroller = false
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.autohidesScrollers = true
        // Keep size/date pinned on the right: the name column absorbs width changes.
        scroll.contentView.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification, object: scroll.contentView, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.fitColumns() }
        }

        let split = NSSplitView()
        self.split = split
        split.isVertical = true
        split.dividerStyle = .thin
        split.addArrangedSubview(scroll)
        split.addArrangedSubview(preview)
        split.delegate = self
        scroll.widthAnchor.constraint(greaterThanOrEqualToConstant: Self.minListWidth).isActive = true
        preview.widthAnchor.constraint(greaterThanOrEqualToConstant: Self.minPreviewWidth).isActive = true
        // The preview width is owned by us, not by whatever it displays: 760 beats any content
        // compression/hugging (≤ 750), so labels, Quick Look or the photo grid can't move the divider.
        // Divider drags update it (see constrainSplitPosition); window resizes go to the list.
        let saved = UserDefaults.standard.double(forKey: Self.previewWidthKey)
        previewWidth = preview.widthAnchor.constraint(equalToConstant: saved > 0 ? saved : 520)
        previewWidth.priority = NSLayoutConstraint.Priority(760)
        previewWidth.isActive = true

        // Bottom bar
        slashLabel.font = .monospacedSystemFont(ofSize: 14, weight: .bold)
        slashLabel.textColor = .controlAccentColor
        searchField.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        searchField.placeholderString = L.searchPlaceholder
        searchField.isBordered = false
        searchField.drawsBackground = false
        searchField.focusRingType = .none
        searchField.delegate = self
        searchField.cell?.usesSingleLineMode = true
        statusLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.alignment = .right
        statusLabel.setContentHuggingPriority(.required, for: .horizontal)

        let bottom = NSStackView(views: [slashLabel, searchField, statusLabel])
        bottom.orientation = .horizontal
        bottom.spacing = 6
        bottom.edgeInsets = NSEdgeInsets(top: 6, left: 12, bottom: 6, right: 12)
        let bottomBox = NSVisualEffectView()
        bottomBox.material = .titlebar
        bottomBox.addSubview(bottom)
        bottom.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            bottom.topAnchor.constraint(equalTo: bottomBox.topAnchor),
            bottom.bottomAnchor.constraint(equalTo: bottomBox.bottomAnchor),
            bottom.leadingAnchor.constraint(equalTo: bottomBox.leadingAnchor),
            bottom.trailingAnchor.constraint(equalTo: bottomBox.trailingAnchor),
        ])

        for v in [header, split, bottomBox] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(v)
        }
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: content.topAnchor),
            header.heightAnchor.constraint(equalToConstant: 32),
            header.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            split.topAnchor.constraint(equalTo: header.bottomAnchor),
            split.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            split.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            split.bottomAnchor.constraint(equalTo: bottomBox.topAnchor),
            bottomBox.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            bottomBox.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            bottomBox.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            bottomBox.heightAnchor.constraint(equalToConstant: 34),
        ])
        if ProcessInfo.processInfo.environment["YAF_DEBUG_WIDTH"] != nil {
            // Debug aid: log every preview-pane width change with what it was showing.
            preview.postsFrameChangedNotifications = true
            NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification, object: preview, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    let sel = self.selectedRow?.item.name ?? "-"
                    let content = String(String(describing: self.preview.content).suffix(60))
                    FileHandle.standardError.write(Data("[width] pane=\(Int(self.preview.frame.width)) list=\(Int(split.subviews[0].frame.width)) window=\(Int(self.window?.frame.width ?? 0)) sel=\(sel) content=\(content)\n".utf8))
                }
            }
        }
        setSearchBarActive(false)
    }

    /// Re-labels everything in place after a language switch (no reload, selection kept).
    func applyLanguage() {
        for col in table.tableColumns {
            switch col.identifier.rawValue {
            case "name": col.title = L.columnName
            case "size": col.title = L.columnSize; col.headerToolTip = L.columnSizeHelp
            default: col.title = L.columnModified
            }
        }
        table.headerView?.needsDisplay = true
        setSearchBarActive(mode == .search)
        if mode == .search {
            updateStatusForSearch(total: lastSearchStatus.total, elapsed: lastSearchStatus.elapsed,
                                  indexed: lastSearchStatus.indexed, complete: lastSearchStatus.complete)
        } else {
            statusLabel.stringValue = L.items(items.count)
        }
        updateIndexLabel()
        table.reloadData() // dates ("Today"), sizes
        preview.textPreview.refreshLabels()
        preview.tileGrid.updateHeader()
        preview.vizModel.languageTick += 1
        preview.overviewModel.languageTick += 1
        if case .message = preview.content, selectedRow?.item.isDataless == true { applyPreview() }
    }

    private func fitColumns() {
        guard let clip = table.enclosingScrollView?.contentView, let name = table.tableColumns.first,
              table.numberOfColumns > 0 else { return }
        // Shrink/grow the name column by however much the last column overshoots the visible width.
        let overshoot = table.rect(ofColumn: table.numberOfColumns - 1).maxX - clip.bounds.width
        let w = max(160, name.width - overshoot - 2)
        if abs(name.width - w) > 0.5 { name.width = w }
    }

    private func setSearchBarActive(_ active: Bool) {
        searchField.isEditable = active
        searchField.isSelectable = active
        slashLabel.textColor = active ? .controlAccentColor : .tertiaryLabelColor
        if !active {
            searchField.stringValue = ""
            searchField.placeholderString = L.keyHints
        } else {
            searchField.placeholderString = L.searchPlaceholder
        }
    }

    // MARK: - Navigation

    var selectedName: String? { selectedRow?.item.name }
    /// Self-test hook: move the cursor to a named row (and let the preview update).
    func selectForTesting(_ name: String) {
        if let i = rows.firstIndex(where: { $0.item.name == name }) { select(row: i) }
    }
    /// Self-test hook: run the (normally debounced) preview update now; returns its duration.
    @discardableResult
    func applyPreviewForTesting() -> Double {
        previewWork?.cancel()
        let t0 = Date()
        applyPreview()
        return Date().timeIntervalSince(t0)
    }
    func beginSearchForTesting(_ q: String) {
        perform(.beginSearch)
        searchField.stringValue = q
        queryChanged(q)
    }

    /// Shows `folder` (recording history if it's a different one) and selects `name` in it.
    func show(folder: String, select name: String?) {
        if folder != currentPath || name != nil {
            navigate(to: folder, select: name)
        }
    }

    private var selectedRow: Row? {
        let r = table.selectedRow
        return r >= 0 && r < rows.count ? rows[r] : nil
    }

    func navigate(to path: String, select name: String?, record: Bool = true) {
        if let sel = selectedRow, mode == .normal { selectionMemory[currentPath] = sel.item.name }
        if record && path != currentPath {
            backStack.append(currentPath)
            forwardStack.removeAll()
        }
        currentPath = path
        if mode == .search { endSearch(restore: false) }
        showFolderViz = false
        let (list, err) = DirectoryListing.list(path, includeHidden: includeHidden)
        items = list
        rows = list.map { Row(item: $0, display: $0.name, highlights: []) }
        dirSizes = [:]
        dirSizesComplete = false
        scope = indexer.ensure(for: path, includeHidden: includeHidden)
        table.reloadData()
        let target = name ?? selectionMemory[path]
        let idx = target.flatMap { t in rows.firstIndex { $0.item.name == t } } ?? 0
        select(row: rows.isEmpty ? -1 : idx)
        pathLabel.stringValue = (path as NSString).abbreviatingWithTildeInPath
        window?.title = (path as NSString).lastPathComponent
        if err != 0 {
            let hint = (err == EPERM || err == EACCES) ? L.fullDiskAccessHint : ""
            statusLabel.stringValue = L.cannotRead(String(cString: strerror(err)))
            preview.show(.message(L.cannotReadFolder + hint))
        } else {
            statusLabel.stringValue = L.items(items.count)
        }
        updateIndexLabel()
        refreshDirSizes(force: true)
    }

    private func select(row: Int) {
        guard row >= 0, row < rows.count else {
            table.deselectAll(nil)
            updatePreview()
            return
        }
        table.selectRowIndexes([row], byExtendingSelection: false)
        table.scrollRowToVisible(row)
    }

    private func parentPath(of path: String) -> String? {
        guard path != "/" else { return nil }
        let p = (path as NSString).deletingLastPathComponent
        return p.isEmpty ? "/" : p
    }

    // MARK: - Actions

    func perform(_ action: BrowserAction) {
        switch action {
        case .none: break
        case .move(let d): select(row: clamp(table.selectedRow + d))
        case .top: select(row: 0)
        case .bottom: select(row: rows.count - 1)
        case .page(let dir):
            let visible = max(1, Int(table.enclosingScrollView!.contentView.bounds.height / table.rowHeight) / 2)
            select(row: clamp(table.selectedRow + dir * visible))
        case .activate: activateSelection(openFiles: true)
        case .parent:
            if mode == .search { endSearch(restore: true); return }
            if let p = parentPath(of: currentPath) {
                navigate(to: p, select: (currentPath as NSString).lastPathComponent)
            }
        case .openExternally:
            if let r = selectedRow { NSWorkspace.shared.open(r.item.url) }
        case .quickLook: toggleQuickLook()
        case .beginSearch: beginSearch()
        case .toggleHidden:
            includeHidden.toggle()
            let sel = selectedRow?.item.name
            navigate(to: currentPath, select: sel, record: false)
            statusLabel.stringValue = includeHidden ? L.hiddenShown : L.hiddenHidden
        case .copyPath:
            if let r = selectedRow {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(r.item.path, forType: .string)
                statusLabel.stringValue = L.copiedPath((r.item.path as NSString).abbreviatingWithTildeInPath)
            }
        case .goHome: navigate(to: NSHomeDirectory(), select: nil)
        case .back:
            if let p = backStack.popLast() { forwardStack.append(currentPath); navigate(to: p, select: nil, record: false) }
        case .forward:
            if let p = forwardStack.popLast() { backStack.append(currentPath); navigate(to: p, select: nil, record: false) }
        case .revealInFinder:
            if let r = selectedRow { NSWorkspace.shared.activateFileViewerSelecting([r.item.url]) }
        case .nextVisualization:
            showFolderViz.toggle()
            updatePreview()
        case .forceRender:
            if case .text(let p) = preview.content {
                forcedRender.insert(p)
                preview.textPreview.load(path: p, format: TextLoader.format(forExtension: (p as NSString).pathExtension) ?? .plain, force: true)
            }
        case .toggleVizMode:
            guard let target = vizTarget() else { return }
            // overview → size → tiles (tiles only if the folder has photos/videos) → overview …
            let current = lastVizMode[target.path] ?? .overview
            var next = VizMode.allCases[(VizMode.allCases.firstIndex(of: current)! + 1) % VizMode.allCases.count]
            if next == .tiles, !(lastHasMedia[target.path] ?? false) { next = .overview }
            vizModeOverride[target.path] = next
            applyPreview()
        }
    }

    private func clamp(_ r: Int) -> Int { rows.isEmpty ? -1 : min(max(r, 0), rows.count - 1) }

    private func activateSelection(openFiles: Bool) {
        guard let r = selectedRow else { return }
        let it = r.item
        if it.isDirectory && !it.isPackage {
            navigate(to: it.path, select: nil)
        } else if it.isSymlink, let dest = try? FileManager.default.destinationOfSymbolicLink(atPath: it.path) {
            let resolved = dest.hasPrefix("/") ? dest : ((it.path as NSString).deletingLastPathComponent as NSString).appendingPathComponent(dest)
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: resolved, isDirectory: &isDir), isDir.boolValue {
                navigate(to: (resolved as NSString).standardizingPath, select: nil)
            } else if openFiles {
                NSWorkspace.shared.open(it.url)
            }
        } else if mode == .search {
            // Jump to the file in its folder so the surroundings are visible.
            navigate(to: (it.path as NSString).deletingLastPathComponent, select: it.name)
        } else if openFiles {
            NSWorkspace.shared.open(it.url)
        }
    }

    @objc private func doubleClicked() { activateSelection(openFiles: true) }

    private func handleTableKey(_ e: NSEvent) -> Bool {
        guard let key = KeyTranslation.keyPress(e) else { return false }
        if key.special == .escape {
            if mode == .search { endSearch(restore: true); return true }
            if showFolderViz { showFolderViz = false; updatePreview(); return true }
        }
        let action = keymap.handle(key)
        if action == .none && !keymap.hasPendingInput && key.special == nil
            && key.modifiers.isDisjoint(with: [.command, .control]) {
            return key.character != nil // swallow unmapped letters instead of beeping
        }
        perform(action)
        return true
    }

    // MARK: - Search

    private func beginSearch() {
        if mode == .search {
            window?.makeFirstResponder(searchField)
            return
        }
        mode = .search
        setSearchBarActive(true)
        window?.makeFirstResponder(searchField)
        query = FuzzyQuery("")
        searchInfo = ""
        updateStatusForSearch(total: nil, elapsed: nil)
    }

    private func endSearch(restore: Bool) {
        guard mode == .search else { return }
        mode = .normal
        searchBox.latest.add(1, ordering: .relaxed)
        let selected = selectedRow?.item
        setSearchBarActive(false)
        window?.makeFirstResponder(table)
        guard restore else { return }
        rows = items.map { Row(item: $0, display: $0.name, highlights: []) }
        table.reloadData()
        // Keep the selection if the chosen hit lives directly in this folder.
        let idx = selected.flatMap { s in rows.firstIndex { $0.item.path == s.path } } ?? selectionMemory[currentPath].flatMap { n in rows.firstIndex { $0.item.name == n } } ?? 0
        select(row: rows.isEmpty ? -1 : idx)
        statusLabel.stringValue = L.items(items.count)
    }

    private func queryChanged(_ text: String) {
        query = FuzzyQuery(text)
        runSearch()
    }

    private func runSearch() {
        guard mode == .search else { return }
        if query.isEmpty {
            searchBox.latest.add(1, ordering: .relaxed)
            rows = items.map { Row(item: $0, display: $0.name, highlights: []) }
            table.reloadData()
            select(row: rows.isEmpty ? -1 : 0)
            updateStatusForSearch(total: nil, elapsed: nil)
            return
        }
        guard let index = indexer.index else { return }
        let gen = searchBox.latest.add(1, ordering: .relaxed).newValue
        let q = query, scope = self.scope, box = searchBox
        let root = index.root
        let rootPrefix = root == "/" ? "/" : root + "/"
        let scopeDrop = scope.isEmpty ? 0 : scope.utf8.count + 1
        searchQueue.async { [weak self] in
            // Coalesce: drop requests superseded while we waited in the queue.
            guard box.latest.load(ordering: .relaxed) == gen else { return }
            let snap = index.snapshot()
            let res = box.session(root: root, scope: scope).search(q, in: snap)
            let rows: [Row] = res.top.map { hit in
                let chunk = snap.chunks[Int(hit.chunk)]
                let i = Int(hit.index)
                let rel = chunk.path(i)
                let f = chunk.flags[i]
                let display = String(decoding: rel.utf8.dropFirst(scopeDrop), as: UTF8.self)
                let name = (rel as NSString).lastPathComponent
                let item = FileItem(name: name, path: rootPrefix + rel, isDirectory: f.contains(.directory),
                                    isPackage: f.contains(.package), isSymlink: f.contains(.symlink),
                                    isHidden: f.contains(.hidden), isDataless: f.contains(.dataless),
                                    size: chunk.sizes[i], mtime: chunk.mtimes[i])
                return Row(item: item, display: display, highlights: FuzzyMatcher.matchedRanges(q, in: display))
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, box.latest.load(ordering: .relaxed) == gen, self.mode == .search else { return }
                    let previous = self.selectedRow?.item.path
                    self.rows = rows
                    self.table.reloadData()
                    let keep = previous.flatMap { p in rows.firstIndex { $0.item.path == p } }
                    // Stay on the user's pick while results stream in; otherwise take the best hit.
                    self.select(row: rows.isEmpty ? -1 : (res.refined || !snap.complete ? (keep ?? 0) : 0))
                    self.updateStatusForSearch(total: res.total, elapsed: res.elapsed, indexed: snap.entryCount, complete: snap.complete)
                }
            }
        }
    }

    private var lastSearchStatus: (total: Int?, elapsed: Double?, indexed: Int, complete: Bool) = (nil, nil, 0, true)

    private func updateStatusForSearch(total: Int?, elapsed: Double?, indexed: Int = 0, complete: Bool = true) {
        lastSearchStatus = (total, elapsed, indexed, complete)
        guard let total, let elapsed else {
            statusLabel.stringValue = L.searchHints
            return
        }
        let ms = String(format: "%.1fms", elapsed * 1000)
        statusLabel.stringValue = L.hits(total, ms) + (complete ? "" : " · " + L.indexingProgress(indexed))
    }

    // MARK: - Index progress, folder sizes, visualization

    private func indexProgressed() {
        updateIndexLabel()
        if mode == .search && !query.isEmpty { runSearch() }
        refreshDirSizes(force: false)
        if case .directory = preview.content { refreshViz(force: false) }
        if case .overview = preview.content { refreshViz(force: false) }
    }

    private func updateIndexLabel() {
        guard let idx = indexer.index else { indexLabel.stringValue = ""; return }
        let s = idx.snapshot()
        let rootName = (idx.root as NSString).abbreviatingWithTildeInPath
        indexLabel.stringValue = s.complete
            ? L.indexDone(s.entryCount, String(format: "%.2fs", s.elapsed), rootName)
            : L.indexing(s.entryCount)
    }

    /// Throttled: at most every 0.5 s while the walk is running, and once when it finishes.
    private func shouldRecompute(_ key: String, _ snap: FileIndex.Snapshot, force: Bool) -> Bool {
        if force { lastStatsAt[key] = (snap.entryCount, Date()); return true }
        if let (n, t) = lastStatsAt[key] {
            if n == snap.entryCount { return false }
            if !snap.complete && Date().timeIntervalSince(t) < 0.5 { return false }
        }
        lastStatsAt[key] = (snap.entryCount, Date())
        return true
    }

    private func refreshDirSizes(force: Bool) {
        guard let index = indexer.index else { return }
        let snap = index.snapshot()
        guard shouldRecompute("sizes:" + currentPath, snap, force: force) else { return }
        let scope = self.scope, path = currentPath
        statsQueue.async { [weak self] in
            let stats = DirectoryStats.compute(snapshot: snap, scope: scope, recentLimit: 0)
            var sizes: [String: Int64] = [:]
            for c in stats.children { sizes[c.name] = c.bytes }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.currentPath == path else { return }
                    self.dirSizes = sizes
                    self.dirSizesComplete = snap.complete
                    let col = self.table.column(withIdentifier: .init("size"))
                    if col >= 0 { self.table.reloadData(forRowIndexes: IndexSet(0..<self.rows.count), columnIndexes: [col]) }
                }
            }
        }
    }

    private func vizTarget() -> (path: String, title: String, item: FileItem?)? {
        if showFolderViz { return (currentPath, (currentPath as NSString).abbreviatingWithTildeInPath, nil) }
        guard let r = selectedRow, r.item.isDirectory, !r.item.isPackage else { return nil }
        return (r.item.path, (r.item.path as NSString).abbreviatingWithTildeInPath, r.item)
    }
    private var lastHasMedia: [String: Bool] = [:]

    private func refreshViz(force: Bool) {
        guard let target = vizTarget(), let index = indexer.index,
              let scope = IndexManager.scope(of: target.path, under: index.root) else { return }
        let snap = index.snapshot()
        guard shouldRecompute("viz:" + target.path, snap, force: force) else { return }
        statsGen += 1
        let gen = statsGen
        let model = preview.vizModel
        let overview = preview.overviewModel
        if force {
            model.title = target.title
            model.stats = nil
        }
        let path = target.path
        statsQueue.async { [weak self] in
            // Stage 2: index aggregates (counts, composition, recent) + git branch (tiny file read).
            let stats = DirectoryStats.compute(snapshot: snap, scope: scope)
            let branch = GitInfo.branch(inFolder: path)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.statsGen == gen else { return }
                    model.title = target.title
                    model.stats = stats
                    model.indexedEntries = snap.entryCount
                    if case .overview(let p) = self.preview.content, p == path {
                        overview.stats = stats
                        overview.childInfo = Dictionary(stats.children.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
                        overview.branch = branch
                    }
                }
            }
        }
    }

    /// Folder preview. Stage 1 (here, synchronous): one listing (hidden entries included, for marker
    /// files like .git) → badges, counts and children. Stage 2 (refreshViz, background): index stats.
    private func showFolder(_ target: (path: String, title: String, item: FileItem?)) {
        let ov = preview.overviewModel
        func resetOverview(_ state: OverviewModel.State) {
            if case .overview(let p) = preview.content, p == target.path {} else {
                ov.stats = nil; ov.childInfo = [:]; ov.branch = nil
            }
            ov.title = target.title
            ov.state = state
            ov.showChildren = target.path != currentPath // the list already shows the current folder
        }
        // Never list a cloud-only folder: that would materialize it.
        if target.item?.isDataless == true {
            resetOverview(.cloudOnly)
            ov.profile = nil; ov.children = []
            lastVizMode[target.path] = .overview
            preview.show(.overview(target.path))
            return
        }
        let (all, err) = DirectoryListing.list(target.path, includeHidden: true)
        if err != 0 {
            resetOverview(.noAccess)
            ov.profile = nil; ov.children = []
            lastVizMode[target.path] = .overview
            preview.show(.overview(target.path))
            return
        }
        let visible = includeHidden ? all : all.filter { !$0.isHidden }
        let hasMedia = visible.contains(where: \.isVisualMedia)
        lastHasMedia[target.path] = hasMedia
        var mode = vizModeOverride[target.path] ?? (FolderPresentation.prefersTiles(visible) ? .tiles : .overview)
        if mode == .tiles && !hasMedia { mode = .overview }
        lastVizMode[target.path] = mode
        switch mode {
        case .tiles:
            preview.tileGrid.show(items: visible.filter(\.isVisualMedia), title: target.title)
            preview.show(.tiles(target.path))
            // Browsing the shown folder itself: keep the grid on the list cursor.
            preview.tileGrid.highlight(path: target.path == currentPath ? selectedRow?.item.path : nil)
        case .size:
            preview.show(.directory)
            refreshViz(force: true)
        case .overview:
            resetOverview(.normal)
            ov.profile = FolderProfile.detect(all, includeHidden: includeHidden)
            ov.children = visible
            // "Updated" right away from the listing (newest direct child); the index refines it later.
            ov.folderMTime = max(target.item?.mtime ?? 0, visible.map(\.mtime).max() ?? 0)
            preview.show(.overview(target.path))
            refreshViz(force: true)
        }
    }

    func updatePreview() {
        previewWork?.cancel()
        // Debounce so holding j doesn't spin up a Quick Look render per row.
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.applyPreview() }
        }
        previewWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.045, execute: work)
        if QLPreviewPanel.sharedPreviewPanelExists(), QLPreviewPanel.shared().isVisible {
            QLPreviewPanel.shared().reloadData()
        }
    }

    private func applyPreview() {
        if let target = vizTarget() {
            showFolder(target)
            return
        }
        guard let r = selectedRow else { preview.show(.none); return }
        if r.item.isDataless {
            // Reading would trigger a cloud download; show metadata only.
            preview.show(.message(L.cloudOnly(r.item.name, Fmt.bytes(r.item.size))))
        } else if let format = TextPreviewView.format(for: r.item) {
            // Markdown / code / text: our renderer (with size guard) instead of Quick Look.
            if preview.content != .text(r.item.path) {
                preview.show(.text(r.item.path))
                preview.textPreview.load(path: r.item.path, format: format, force: forcedRender.contains(r.item.path))
            }
        } else {
            preview.show(.file(r.item.url))
        }
        if window?.firstResponder !== table && window?.firstResponder !== searchField.currentEditor() {
            window?.makeFirstResponder(mode == .search ? searchField : table)
        }
    }

    // MARK: - Quick Look panel

    private func toggleQuickLook() {
        let panel = QLPreviewPanel.shared()!
        if QLPreviewPanel.sharedPreviewPanelExists() && panel.isVisible {
            panel.orderOut(nil)
        } else {
            panel.makeKeyAndOrderFront(nil)
        }
    }

    var quickLookURL: URL? { selectedRow?.item.url }

    func windowWillClose(_ notification: Notification) {
        searchBox.latest.add(1, ordering: .relaxed)
    }
}

// MARK: - Table

extension BrowserWindowController: NSTableViewDataSource, NSTableViewDelegate {
    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableViewSelectionDidChange(_ notification: Notification) {
        updatePreview()
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let col = tableColumn, row < rows.count else { return nil }
        let r = rows[row]
        switch col.identifier.rawValue {
        case "name":
            let cell = tableView.makeView(withIdentifier: .init("nameCell"), owner: nil) as? NameCell ?? NameCell()
            cell.configure(r, searching: mode == .search)
            return cell
        case "size":
            let cell = TextCell.make(tableView, id: "sizeCell", alignment: .right)
            if r.item.isDirectory && !r.item.isPackage {
                if mode == .normal, let b = dirSizes[r.item.name] {
                    cell.set(Fmt.bytes(b), color: dirSizesComplete ? .secondaryLabelColor : .tertiaryLabelColor)
                } else {
                    cell.set(mode == .normal && !dirSizesComplete ? "…" : "—", color: .tertiaryLabelColor)
                }
            } else {
                cell.set(Fmt.bytes(r.item.size), color: .secondaryLabelColor)
            }
            return cell
        default:
            let cell = TextCell.make(tableView, id: "dateCell", alignment: .right)
            cell.set(DateFmt.short(r.item.mtime), color: .secondaryLabelColor)
            return cell
        }
    }
}

// MARK: - Search field

extension BrowserWindowController: NSTextFieldDelegate {
    func controlTextDidChange(_ obj: Notification) {
        // Don't filter on half-composed IME text (e.g. romaji before kana conversion).
        if let editor = searchField.currentEditor() as? NSTextView, editor.hasMarkedText() { return }
        queryChanged(searchField.stringValue)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy sel: Selector) -> Bool {
        switch sel {
        case #selector(NSResponder.moveDown(_:)): perform(.move(1)); return true
        case #selector(NSResponder.moveUp(_:)): perform(.move(-1)); return true
        case #selector(NSResponder.scrollPageDown(_:)), #selector(NSResponder.pageDown(_:)): perform(.page(1)); return true
        case #selector(NSResponder.scrollPageUp(_:)), #selector(NSResponder.pageUp(_:)): perform(.page(-1)); return true
        case #selector(NSResponder.insertNewline(_:)):
            if NSApp.currentEvent?.modifierFlags.contains(.command) == true {
                perform(.openExternally)
            } else {
                activateSelection(openFiles: false)
            }
            return true
        case #selector(NSResponder.cancelOperation(_:)): endSearch(restore: true); return true
        case #selector(NSResponder.insertTab(_:)):
            window?.makeFirstResponder(table) // keep results, drive them with j/k
            return true
        default: return false
        }
    }
}

// MARK: - Split view

extension BrowserWindowController: NSSplitViewDelegate {
    /// Called while the user drags the divider: move our width constraint along with it.
    func splitView(_ splitView: NSSplitView, constrainSplitPosition proposedPosition: CGFloat, ofSubviewAt dividerIndex: Int) -> CGFloat {
        let maxPos = splitView.bounds.width - splitView.dividerThickness - Self.minPreviewWidth
        let pos = min(max(proposedPosition, Self.minListWidth), maxPos)
        setPreviewWidth(splitView.bounds.width - splitView.dividerThickness - pos)
        return pos
    }
}

// MARK: - Tile zoom (View menu: ⌘+ / ⌘- / ⌘0)

extension BrowserWindowController: NSMenuItemValidation {
    private var tilesShown: Bool {
        if case .tiles = preview.content { return true }
        return false
    }

    @objc func zoomTilesIn(_ sender: Any?) { if tilesShown { preview.tileGrid.zoom(by: 1) } }
    @objc func zoomTilesOut(_ sender: Any?) { if tilesShown { preview.tileGrid.zoom(by: -1) } }
    @objc func zoomTilesReset(_ sender: Any?) { if tilesShown { preview.tileGrid.zoom(by: 0) } }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(zoomTilesIn(_:)), #selector(zoomTilesOut(_:)), #selector(zoomTilesReset(_:)): return tilesShown
        default: return true
        }
    }
}
