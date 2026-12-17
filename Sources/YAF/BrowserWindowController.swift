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
    /// Shown in the size column instead of a size (jump list: the bookmark letter).
    var tag: String? = nil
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

    /// Search closed: let go of the previous hits (kept only to refine the next keystroke; a
    /// broad query over a big index holds millions of them).
    func clear() {
        session = nil
        key = ""
    }
}

@MainActor
final class BrowserWindowController: NSWindowController, NSWindowDelegate {
    enum Mode { case normal, search }
    /// What the text field drives while `mode == .search`: every kind shows its results in the list.
    enum SearchKind {
        case recursive  // `/`: everything below this folder, from the index
        case local      // `f`: this folder's own entries
        case jump       // `z` / ⌘P: bookmarks, frequent folders, places, volumes
        case path       // ⇧⌘G: a typed path and its completions
    }
    /// One line of text typed into the bottom field; the list stays as it is.
    enum PromptKind { case rename(FileItem), create, newFolder }

    private(set) var currentPath: String
    var includeHidden = false
    var mode = Mode.normal
    var searchKind = SearchKind.recursive
    var prompt: PromptKind?
    var items: [FileItem] = []
    var rows: [Row] = []
    var sortOrder = BrowserWindowController.savedListOrder()
    let places: PlacesStore
    /// Jump list candidates, gathered when `z` opens it.
    var jumpRows: [Row] = []
    private var keymap = KeyMap()
    private var backStack: [String] = []
    private var forwardStack: [String] = []
    private var selectionMemory: [String: String] = [:]
    var dirSizes: [String: Int64] = [:]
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
    var query = FuzzyQuery("")
    private var searchInfo = ""
    private let statsQueue = DispatchQueue(label: "yaf.stats", qos: .userInitiated)
    private var statsGen = 0
    /// The folder changed on disk while search (or a paste prompt) was up: re-read it afterwards.
    private var listingStale = false
    /// True while `reloadListingIfChanged` rebuilds the rows and restores the cursor.
    private var reloadingListing = false
    /// key → (index generation, entry count, when) of the last stats computation.
    private var lastStatsAt: [String: (Int, Int, Date)] = [:]
    private var previewWork: DispatchWorkItem?
    /// NotificationCenter tokens owned by this window (removed on close / deinit).
    nonisolated(unsafe) private var observers: [NSObjectProtocol] = []
    /// Becomes true once the window has been shown on screen (stays false in headless self-tests).
    private var wasOrderedOnScreen = false
    /// Updates arrived while this window was occluded, minimized, or hidden.
    private var needsRefreshOnVisible = false

    /// True when this window cannot be seen by the user (and thus needs zero background CPU).
    var isDormant: Bool {
        guard let w = window else { return true }
        if NSApp.isHidden || w.isMiniaturized { return true }
        if wasOrderedOnScreen && (!w.isVisible || !w.occlusionState.contains(.visible)) { return true }
        return false
    }

    override func showWindow(_ sender: Any?) {
        super.showWindow(sender)
        wasOrderedOnScreen = true
        refreshVisibility()
    }

    func refreshVisibility() {
        if window?.isVisible == true { wasOrderedOnScreen = true }
        let visible = !isDormant
        indexer.setVisible(visible)
        if visible && needsRefreshOnVisible {
            needsRefreshOnVisible = false
            reloadListingIfChanged()
            indexProgressed()
        }
    }

    // Shelf
    let shelfStore: ShelfStore
    let shelfBar = ShelfBar()
    private let shelfZone = ShelfDropZone()
    /// Floating glass capsule at the bottom: shelf strip + search/status bar. Content runs under it.
    private let bottomGlass = NSGlassEffectView()
    static let barMargin: CGFloat = 10
    static let barHeight: CGFloat = 34
    static let shelfStripHeight: CGFloat = 48
    private var shelfHeight: NSLayoutConstraint!
    private var shelvedPaths: Set<String> = []
    private var dropHover = false
    enum PasteState {
        case idle
        case confirm(PastePlan)
        /// `D`: these shelved items go to the Trash once confirmed.
        case confirmTrash([String])
        case running(PasteMode, CancelToken, FileOpProgress?)
    }
    var pasteState = PasteState.idle
    /// The `?` key guide while it is up.
    private(set) var keyGuide: KeyGuideView?

    // Views
    let table = KeyTableView()
    private let pathLabel = NSTextField(labelWithString: "")
    private let indexLabel = NSTextField(labelWithString: "")
    let statusLabel = NSTextField(labelWithString: "")
    let slashLabel = NSTextField(labelWithString: "/")
    let searchField = NSTextField()
    let preview = PreviewPane() // internal for SelfTest
    private(set) var split: NSSplitView!
    private var listScroll: NSScrollView!
    private var previewWidth: NSLayoutConstraint!
    static let previewWidthKey = "YAFPreviewWidth"
    static let minListWidth: CGFloat = 360
    static let minPreviewWidth: CGFloat = 320

    /// Sets the preview width as if the user dragged the divider (also used by tests).
    func setPreviewWidth(_ w: CGFloat) {
        previewWidth.constant = max(Self.minPreviewWidth, w)
        UserDefaults.standard.set(Double(previewWidth.constant), forKey: Self.previewWidthKey)
    }

    init(path: String, select: String? = nil, shelf: ShelfStore = .shared, places: PlacesStore = .shared) {
        currentPath = path
        shelfStore = shelf
        self.places = places
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1240, height: 780),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.title = "YAF"
        window.backgroundColor = Theme.background
        window.minSize = NSSize(width: 700, height: 400)
        super.init(window: window)
        window.delegate = self
        buildUI()
        window.setFrameAutosaveName("YAFBrowser")
        if !window.setFrameUsingName("YAFBrowser") { window.center() }
        indexer.onProgress = { [weak self] in self?.indexProgressed() }
        indexer.onFocusChanged = { [weak self] in self?.reloadListingIfChanged() }
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: L.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.applyLanguage() }
        })
        observers.append(nc.addObserver(forName: ShelfStore.didChange, object: shelf, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.renderShelf() }
        })
        observers.append(nc.addObserver(forName: ShelfStore.filesChanged, object: nil, queue: .main) { [weak self] n in
            let folders = n.userInfo?["folders"] as? Set<String> ?? []
            let sender = (n.object as AnyObject?).map(ObjectIdentifier.init)
            MainActor.assumeIsolated {
                guard let self, sender != ObjectIdentifier(self) else { return }
                self.filesChanged(folders, select: nil)
            }
        })
        for name in [NSWindow.didChangeOcclusionStateNotification,
                     NSWindow.didMiniaturizeNotification,
                     NSWindow.didDeminiaturizeNotification] {
            observers.append(nc.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshVisibility() }
            })
        }
        navigate(to: path, select: select, record: false)
        places.visit(path)
        renderShelf()
        updateSortIndicators()
    }

    deinit {
        for tok in observers { NotificationCenter.default.removeObserver(tok) }
    }

    required init?(coder: NSCoder) { fatalError() }

    // MARK: - UI

    private func buildUI() {
        guard let content = window?.contentView else { return }
        let backdrop = BackdropView()
        backdrop.frame = content.bounds
        backdrop.autoresizingMask = [.width, .height]
        content.addSubview(backdrop)

        pathLabel.font = .monospacedSystemFont(ofSize: 12, weight: .medium)
        pathLabel.lineBreakMode = .byTruncatingHead
        pathLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        indexLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        indexLabel.textColor = .secondaryLabelColor
        indexLabel.alignment = .right

        // Path + index state in a glass pill beside the traffic lights (the toolbar layer).
        let headerRow = NSStackView(views: [pathLabel, indexLabel])
        headerRow.orientation = .horizontal
        headerRow.edgeInsets = NSEdgeInsets(top: 0, left: 12, bottom: 0, right: 12)
        let headerGlass = NSGlassEffectView()
        headerGlass.cornerRadius = 13
        headerGlass.contentView = headerRow
        let header = NSView()
        header.addSubview(headerGlass)
        for (v, parent) in [(headerGlass, header), (headerRow, headerGlass)] as [(NSView, NSView)] {
            v.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                v.topAnchor.constraint(equalTo: parent.topAnchor, constant: parent === header ? 3 : 0),
                v.bottomAnchor.constraint(equalTo: parent.bottomAnchor, constant: parent === header ? -3 : 0),
                v.leadingAnchor.constraint(equalTo: parent.leadingAnchor, constant: parent === header ? 80 : 0),
                v.trailingAnchor.constraint(equalTo: parent.trailingAnchor, constant: parent === header ? -Self.barMargin : 0),
            ])
        }

        // Table
        table.headerView = NSTableHeaderView()
        table.style = .fullWidth
        table.rowHeight = 24
        table.intercellSpacing = NSSize(width: 6, height: 0)
        table.usesAlternatingRowBackgroundColors = false
        table.backgroundColor = .clear // the list sits on the window background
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
        table.undoHandler = { [weak self] in self?.perform(.undo) }
        table.previewController = self
        table.contextMenuProvider = { [weak self] row in self?.contextMenu(forRow: row) }
        table.setDraggingSourceOperationMask([.copy, .link, .generic], forLocal: false) // rows drag out to other apps
        preview.onForceTextRender = { [weak self] in self?.perform(.forceRender) }

        let scroll = NSScrollView()
        listScroll = scroll
        scroll.automaticallyAdjustsContentInsets = false // bottom inset is ours (floating bar)
        table.autoresizingMask = [.width]
        scroll.documentView = table
        scroll.hasHorizontalScroller = false
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.autohidesScrollers = true
        // Keep size/date pinned on the right: the name column absorbs width changes.
        scroll.contentView.postsFrameChangedNotifications = true
        observers.append(NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification, object: scroll.contentView, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.fitColumns() }
        })

        let split = GapSplitView()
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
        slashLabel.textColor = Theme.accentInk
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
        let bottomBox = NSView()
        bottomBox.addSubview(bottom)
        bottom.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            bottom.topAnchor.constraint(equalTo: bottomBox.topAnchor),
            bottom.bottomAnchor.constraint(equalTo: bottomBox.bottomAnchor),
            bottom.leadingAnchor.constraint(equalTo: bottomBox.leadingAnchor),
            bottom.trailingAnchor.constraint(equalTo: bottomBox.trailingAnchor),
        ])

        // Shelf strip + status bar share a drop zone for files dragged in from other apps.
        for v in [shelfBar, bottomBox] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            shelfZone.addSubview(v)
        }
        shelfHeight = shelfBar.heightAnchor.constraint(equalToConstant: 0)
        NSLayoutConstraint.activate([
            shelfBar.topAnchor.constraint(equalTo: shelfZone.topAnchor),
            shelfBar.leadingAnchor.constraint(equalTo: shelfZone.leadingAnchor),
            shelfBar.trailingAnchor.constraint(equalTo: shelfZone.trailingAnchor),
            shelfHeight,
            bottomBox.topAnchor.constraint(equalTo: shelfBar.bottomAnchor),
            bottomBox.leadingAnchor.constraint(equalTo: shelfZone.leadingAnchor),
            bottomBox.trailingAnchor.constraint(equalTo: shelfZone.trailingAnchor),
            bottomBox.bottomAnchor.constraint(equalTo: shelfZone.bottomAnchor),
        ])
        shelfBar.isHidden = true
        shelfZone.ignoreSource = shelfBar
        shelfZone.onHover = { [weak self] on in self?.dropHover = on; self?.renderShelf() }
        shelfZone.onDrop = { [weak self] urls in self?.shelve(urls: urls) }
        bottomGlass.cornerRadius = Self.barHeight / 2
        bottomGlass.contentView = shelfZone
        for v in [header, split, bottomGlass] as [NSView] {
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
            split.bottomAnchor.constraint(equalTo: content.bottomAnchor), // runs under the floating bar
            bottomGlass.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: Self.barMargin),
            bottomGlass.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -Self.barMargin),
            bottomGlass.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -Self.barMargin),
            shelfZone.topAnchor.constraint(equalTo: bottomGlass.topAnchor),
            shelfZone.bottomAnchor.constraint(equalTo: bottomGlass.bottomAnchor),
            shelfZone.leadingAnchor.constraint(equalTo: bottomGlass.leadingAnchor),
            shelfZone.trailingAnchor.constraint(equalTo: bottomGlass.trailingAnchor),
            bottomBox.heightAnchor.constraint(equalToConstant: Self.barHeight),
        ])
        updateBarClearance(shelfVisible: false)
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
        configureInputBar()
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
        configureInputBar()
        if mode == .search, searchKind != .recursive {
            runSearch(keepSelection: true)
        } else if mode == .search {
            updateStatusForSearch(total: lastSearchStatus.total, elapsed: lastSearchStatus.elapsed,
                                  indexed: lastSearchStatus.indexed, complete: lastSearchStatus.complete)
        } else {
            statusLabel.stringValue = L.items(items.count)
        }
        updateIndexLabel()
        table.reloadData() // dates ("Today"), sizes
        preview.refreshLabelsIfLoaded()
        preview.vizModel.languageTick += 1
        preview.overviewModel.languageTick += 1
        renderShelf()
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

    /// Label, placeholder and editability of the bottom field for the current state.
    func configureInputBar() {
        let word: String?
        let placeholder: String
        if let prompt {
            switch prompt {
            case .rename: word = L.inputRename
            case .create: word = L.inputCreate
            case .newFolder: word = L.inputNewFolder
            }
            placeholder = { if case .create = prompt { return L.createPlaceholder }; return "" }()
        } else if mode == .search {
            switch searchKind {
            case .recursive: word = nil; placeholder = L.searchPlaceholder
            case .local: word = L.inputFilter; placeholder = L.filterPlaceholder
            case .jump: word = L.inputJump; placeholder = L.jumpPlaceholder
            case .path: word = L.inputPath; placeholder = L.pathPlaceholder
            }
        } else {
            word = nil; placeholder = L.keyHints
        }
        let active = mode == .search || prompt != nil
        searchField.isEditable = active
        searchField.isSelectable = active
        slashLabel.stringValue = word ?? "/"
        slashLabel.font = word == nil ? .monospacedSystemFont(ofSize: 14, weight: .bold) : .systemFont(ofSize: 12, weight: .semibold)
        slashLabel.textColor = active ? Theme.accentInk : .tertiaryLabelColor
        searchField.placeholderString = placeholder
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
    var folderTableReadyForTesting: Bool { indexer.table != nil }
    func setVisibleForTesting(_ v: Bool) { indexer.setVisible(v) }
    var describedFoldersForTesting: Set<String> { describedFolders }
    func resetDescribedFoldersForTesting() { describedFolders.removeAll() }
    var rowNamesForTesting: [String] { rows.map(\.item.name) }
    func isRowMarkedForTesting(_ name: String) -> Bool {
        guard let i = rows.firstIndex(where: { $0.item.name == name }) else { return false }
        return (table.view(atColumn: 0, row: i, makeIfNecessary: true) as? NameCell)?.isShelvedForTesting ?? false
    }
    var statusTextForTesting: String { statusLabel.stringValue }
    var isSearchingForTesting: Bool { mode == .search }
    func endSearchForTesting() { endSearch(restore: true) }
    var indexForTesting: FileIndex? { indexer.index }
    var lastIndexUpdateForTesting: IndexUpdateResult? { indexer.lastUpdate }
    var tableBuildsForTesting: Int { indexer.tableBuildsForTesting }
    func beginSearchForTesting(_ q: String) {
        perform(.beginSearch)
        searchField.stringValue = q
        queryChanged(q)
    }
    /// Self-test hook: type into whatever the bottom field is doing (search of any kind, or a prompt).
    func typeForTesting(_ text: String) {
        searchField.stringValue = text
        if prompt == nil { queryChanged(text) }
    }
    /// Self-test hook: ⏎ in the bottom field.
    func submitForTesting() { submitInput(openExternally: false) }
    var rowDisplaysForTesting: [String] { rows.map(\.display) }
    var rowTagsForTesting: [String?] { rows.map(\.tag) }
    var inputLabelForTesting: String { slashLabel.stringValue }
    var inputTextForTesting: String { searchField.stringValue }
    var selectedRangeForTesting: NSRange? { searchField.currentEditor()?.selectedRange }

    /// Shows `folder` (recording history if it's a different one) and selects `name` in it.
    func show(folder: String, select name: String?) {
        if folder != currentPath || name != nil {
            navigate(to: folder, select: name)
        }
    }

    var selectedRow: Row? {
        let r = table.selectedRow
        return r >= 0 && r < rows.count ? rows[r] : nil
    }

    func navigate(to path: String, select name: String?, record: Bool = true) {
        if let sel = selectedRow, mode == .normal {
            if selectionMemory.count > 500 { selectionMemory.removeAll() }
            selectionMemory[currentPath] = sel.item.name
        }
        if prompt != nil { endPrompt() }
        let moved = path != currentPath
        if record && moved {
            backStack.append(currentPath)
            if backStack.count > 200 { backStack.removeFirst(backStack.count - 200) }
            forwardStack.removeAll()
        }
        currentPath = path
        if moved { places.visit(path) }
        if mode == .search { endSearch(restore: false) }
        showFolderViz = false
        // Name order is what the lister returns; any other order skips its (costly) name sort.
        let byName = sortOrder == ListOrder()
        let (list, err) = DirectoryListing.list(path, includeHidden: includeHidden, sorted: byName)
        listingStale = false
        dirSizes = [:]
        dirSizesComplete = false
        scope = indexer.ensure(for: path, includeHidden: includeHidden)
        if sortOrder.key == .size, let index = indexer.index, let t = indexer.table,
           let stats = t.stats(scope: scope, recentLimit: 0) {
            // Ordering by size needs the folder sizes now (a table lookup), or every folder would
            // start at the bottom and jump into place a moment later. A table that is one update
            // behind is close enough (stats keep using it until the next one is built).
            for c in stats.children { dirSizes[c.name] = c.bytes }
            dirSizesComplete = t.indexID == index.snapshot().indexID
        }
        items = byName ? list : sortOrder.sort(list, folderSizes: dirSizes)
        rows = items.map { Row(item: $0, display: $0.name, highlights: []) }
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
        if moved { NotificationCenter.default.post(name: Self.didNavigate, object: self) }
    }
    /// Posted after the window shows a different folder (the app saves the session).
    static let didNavigate = Notification.Name("YAFDidNavigate")

    func select(row: Int) {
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
        case .beginSearch: beginSearch(.recursive)
        case .filter: beginSearch(.local)
        case .jump: beginSearch(.jump)
        case .goToPath: beginSearch(.path)
        case .rename: beginRename()
        case .create: beginPrompt(.create)
        case .newFolder: beginPrompt(.newFolder)
        case .duplicate: duplicateSelected()
        case .sort(let key): applySort(sortOrder.choosing(key))
        case .setMark(let c): setMark(c)
        case .jumpMark(let c): jumpToMark(c)
        case .trashShelf: beginTrashShelf()
        case .help: toggleKeyGuide()
        case .newWindow: NSApp.sendAction(#selector(AppDelegate.newWindow(_:)), to: nil, from: self)
        case .closeWindow: window?.performClose(nil)
        case .zoomTiles(let d): if case .tiles = preview.content { preview.tileGrid.zoom(by: d) }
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
        case .scrollPreview(let n):
            switch preview.content {
            case .text: preview.textPreview.scroll(pages: CGFloat(n) * 0.5)
            case .tiles: preview.tileGrid.scroll(pages: CGFloat(n) * 0.5)
            default: break // overview fits the pane; Quick Look scrolls itself with the mouse
            }
        case .forceRender:
            if case .text(let p) = preview.content {
                forcedRender.insert(p)
                preview.textPreview.load(path: p, format: TextLoader.format(forExtension: (p as NSString).pathExtension) ?? .plain, force: true)
            }
        case .toggleShelf:
            guard let r = selectedRow else { return }
            var added = false
            shelfStore.update { added = $0.toggle(Shelf.Item(r.item)) }
            let n = shelfStore.shelf.count
            statusLabel.stringValue = added ? L.shelfAdded(r.item.name, n) : L.shelfRemoved(r.item.name, n)
            if added { select(row: clamp(table.selectedRow + 1)) } // y y y … gathers a run of rows
        case .shelveAll:
            var added = 0
            let new = rows.map { Shelf.Item($0.item) }
            shelfStore.update { added = $0.add(contentsOf: new) }
            statusLabel.stringValue = L.shelfAddedMany(added, shelfStore.shelf.count)
        case .clearShelf:
            guard !shelfStore.shelf.isEmpty else { return }
            shelfStore.update { $0.clear() }
            statusLabel.stringValue = L.shelfCleared
        case .paste(let m): beginPaste(m)
        case .undo: undoLastPaste()
        case .trash(let n): trashSelected(count: n)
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

    func clamp(_ r: Int) -> Int { rows.isEmpty ? -1 : min(max(r, 0), rows.count - 1) }

    func activateSelection(openFiles: Bool) {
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
        return handleKey(key)
    }

    /// A key pressed while the list has the focus.
    func handleKey(_ key: KeyPress) -> Bool {
        if let keyGuide {
            // ? toggles; the guide scrolls with j/k and closes on anything else.
            if key.character == "?" { toggleKeyGuide() } else { keyGuide.handle(key) }
            return true
        }
        if handlePasteKey(key) { return true }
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

    // MARK: - Key guide

    func toggleKeyGuide() {
        if let keyGuide {
            keyGuide.removeFromSuperview()
            self.keyGuide = nil
            return
        }
        guard let content = window?.contentView else { return }
        let guide = KeyGuideView(frame: content.bounds)
        guide.autoresizingMask = [.width, .height]
        guide.onClose = { [weak self] in if self?.keyGuide != nil { self?.toggleKeyGuide() } }
        content.addSubview(guide)
        keyGuide = guide
        window?.makeFirstResponder(table) // keys go through the list's handler
    }

    // MARK: - Search

    func beginSearch(_ kind: SearchKind) {
        if keyGuide != nil { toggleKeyGuide() }
        if prompt != nil { endPrompt() }
        if mode == .search {
            if kind == searchKind { window?.makeFirstResponder(searchField); return }
            endSearch(restore: true) // switching, e.g. from `/` results to `z`
        }
        mode = .search
        searchKind = kind
        searchField.stringValue = ""
        configureInputBar()
        window?.makeFirstResponder(searchField)
        query = FuzzyQuery("")
        searchInfo = ""
        switch kind {
        case .recursive:
            updateStatusForSearch(total: nil, elapsed: nil)
        case .local:
            runSearch()
        case .jump:
            jumpRows = gatherJumpRows()
            runSearch()
        case .path:
            // Start from where we are, ready to be edited or extended.
            let here = (currentPath as NSString).abbreviatingWithTildeInPath
            searchField.stringValue = here.hasSuffix("/") ? here : here + "/"
            searchField.currentEditor()?.selectedRange = NSRange(location: (searchField.stringValue as NSString).length, length: 0)
            runSearch()
        }
    }

    func endSearch(restore: Bool) {
        guard mode == .search else { return }
        mode = .normal
        searchKind = .recursive
        jumpRows = []
        searchBox.latest.add(1, ordering: .relaxed)
        let box = searchBox
        searchQueue.async { box.clear() }
        let selected = selectedRow?.item
        searchField.stringValue = ""
        configureInputBar()
        window?.makeFirstResponder(table)
        guard restore else { return }
        rows = items.map { Row(item: $0, display: $0.name, highlights: []) }
        table.reloadData()
        // Keep the selection if the chosen hit lives directly in this folder.
        let idx = selected.flatMap { s in rows.firstIndex { $0.item.path == s.path } } ?? selectionMemory[currentPath].flatMap { n in rows.firstIndex { $0.item.name == n } } ?? 0
        select(row: rows.isEmpty ? -1 : idx)
        statusLabel.stringValue = L.items(items.count)
        if listingStale { reloadListingIfChanged() } // changed while the search was open
    }

    func queryChanged(_ text: String) {
        query = FuzzyQuery(text)
        runSearch()
    }

    /// - Parameter keepSelection: the index changed underneath (walk progress or a file change):
    ///   stay on the user's pick instead of jumping to the best hit.
    func runSearch(keepSelection: Bool = false) {
        guard mode == .search else { return }
        if searchKind != .recursive { runListSearch(keepSelection: keepSelection); return }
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
                    self.select(row: rows.isEmpty ? -1 : (res.refined || keepSelection || !snap.complete ? (keep ?? 0) : 0))
                    self.updateStatusForSearch(total: res.total, elapsed: res.elapsed, indexed: snap.entryCount, complete: snap.complete)
                }
            }
        }
    }

    private var lastSearchStatus: (total: Int?, elapsed: Double?, indexed: Int, complete: Bool) = (nil, nil, 0, true)

    func updateStatusForSearch(total: Int?, elapsed: Double?, indexed: Int = 0, complete: Bool = true) {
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
        if isDormant { needsRefreshOnVisible = true; return }
        updateIndexLabel()
        if mode == .search && searchKind == .recursive && !query.isEmpty { runSearch(keepSelection: true) }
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

    /// What folder stats are computed from. Once the index is complete that is its folder table
    /// (a lookup), even when the table is an update behind: a newer one follows, and a full scan
    /// of a whole-disk index costs as much as building the table. A scan only while walking.
    private func statsTable(_ snap: FileIndex.Snapshot) -> FolderTable? {
        snap.complete ? indexer.table : nil
    }

    /// Throttled: at most every 0.5 s while the walk is running, and once when it finishes; after
    /// that, once per new folder table.
    private func shouldRecompute(_ key: String, _ snap: FileIndex.Snapshot, table: FolderTable?, force: Bool) -> Bool {
        // Same generation and count = same content (the walk only appends within a generation).
        let source = table.map { ($0.indexID, -1) } ?? (snap.indexID, snap.entryCount)
        if lastStatsAt.count > 500 { lastStatsAt.removeAll() }
        if force { lastStatsAt[key] = (source.0, source.1, Date()); return true }
        if let (gen, n, t) = lastStatsAt[key] {
            if gen == source.0 && n == source.1 { return false }
            if !snap.complete && Date().timeIntervalSince(t) < 0.5 { return false }
        }
        lastStatsAt[key] = (source.0, source.1, Date())
        return true
    }

    private func refreshDirSizes(force: Bool) {
        guard let index = indexer.index else { return }
        let snap = index.snapshot()
        let table = statsTable(snap)
        guard shouldRecompute("sizes:" + currentPath, snap, table: table, force: force) else { return }
        let scope = self.scope, path = currentPath
        statsQueue.async { [weak self] in
            let stats = table?.stats(scope: scope, recentLimit: 0) ?? DirectoryStats.compute(snapshot: snap, scope: scope, recentLimit: 0)
            var sizes: [String: Int64] = [:]
            for c in stats.children { sizes[c.name] = c.bytes }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.currentPath == path else { return }
                    self.dirSizes = sizes
                    self.dirSizesComplete = snap.complete
                    if self.sortOrder.key == .size { self.resortItems() }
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
        let table = statsTable(snap)
        guard shouldRecompute("viz:" + target.path, snap, table: table, force: force) else { return }
        statsGen += 1
        let gen = statsGen
        let model = preview.vizModel
        let overview = preview.overviewModel
        if force {
            model.title = target.title
            model.stats = nil
        }
        let path = target.path
        // Child folders shown in the overview (first rows only), for badges / chain collapse.
        let childDirs: [FileItem] = {
            guard case .overview(let p) = preview.content, p == path, overview.showChildren else { return [] }
            return overview.children.prefix(OverviewView.maxChildRows)
                .filter { $0.isDirectory && !$0.isPackage && !$0.isDataless && !$0.isSymlink }
        }()
        let hidden = includeHidden
        statsQueue.async { [weak self] in
            // Stage 2: index aggregates (from the folder table once the index is complete — a
            // lookup instead of a full scan), git branch, and per-child badges / chains.
            // (A folder newer than the table is not in it yet: scanned, once per table.)
            let stats = table?.stats(scope: scope) ?? DirectoryStats.compute(snapshot: snap, scope: scope)
            let branch = GitInfo.branch(inFolder: path)
            var extras: [String: OverviewModel.ChildExtra] = [:]
            for child in childDirs {
                let entries = DirectoryListing.list(child.path, includeHidden: true).items
                let badges = FolderProfile.detect(entries, includeHidden: hidden).badges
                let chain = FolderChain.collapse(child.path, includeHidden: hidden)
                if !badges.isEmpty || !chain.isEmpty { extras[child.name] = .init(badges: badges, chain: chain) }
            }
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
                        if !childDirs.isEmpty { overview.childExtras = extras }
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
                ov.stats = nil; ov.childInfo = [:]; ov.branch = nil; ov.childExtras = [:]; ov.description = nil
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
        if lastHasMedia.count > 500 { lastHasMedia.removeAll() }
        if lastVizMode.count > 500 { lastVizMode.removeAll() }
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
            scheduleDescription(for: target.path, entries: all)
        }
    }

    private var descriptionWork: DispatchWorkItem?
    /// Shared across windows and bounded so multiple open windows don't duplicate README caches.
    private static var descriptionCache: [String: FolderDescription?] = [:] // key: folder + README/manifest size·mtime
    private var describedFolders: Set<String> = []                    // folders whose files were actually read

    /// Stage 3: only when the cursor rests (180 ms) do we open README / manifests — holding `j`
    /// over many folders never reads files.
    private func scheduleDescription(for path: String, entries: [FileItem]) {
        descriptionWork?.cancel()
        let key = FolderDescription.cacheKey(folder: path, entries: entries)
        if let cached = Self.descriptionCache[key] { preview.overviewModel.description = cached; return }
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, case .overview(let p) = self.preview.content, p == path else { return }
                self.statsQueue.async { [weak self] in
                    let desc = FolderDescription.read(folder: path, entries: entries)
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            guard let self else { return }
                            if Self.descriptionCache.count > 500 { Self.descriptionCache.removeAll() } // bounded
                            Self.descriptionCache[key] = desc
                            self.describedFolders.insert(path)
                            if case .overview(let p) = self.preview.content, p == path { self.preview.overviewModel.description = desc }
                        }
                    }
                }
            }
        }
        descriptionWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18, execute: work)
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
        } else if ImagePreviewView.handles(r.item.url) {
            let i = table.selectedRow
            preview.imageNeighbors = [i + 1, i - 1, i + 2].compactMap { j in
                guard j >= 0, j < rows.count, !rows[j].item.isDataless, ImagePreviewView.handles(rows[j].item.url) else { return nil }
                return rows[j].item.url
            }
            preview.show(.image(r.item.url))
        } else {
            preview.show(.file(r.item.url))
        }
        if window?.firstResponder !== table && window?.firstResponder !== searchField.currentEditor() {
            window?.makeFirstResponder(mode == .search || prompt != nil ? searchField : table)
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
        previewWork?.cancel(); previewWork = nil
        descriptionWork?.cancel(); descriptionWork = nil
        searchBox.latest.add(1, ordering: .relaxed)
        let box = searchBox
        searchQueue.async { box.clear() }
        for tok in observers { NotificationCenter.default.removeObserver(tok) }
        observers.removeAll()
        preview.teardown()
        items = []; rows = []; jumpRows = []; dirSizes = [:]
        selectionMemory = [:]; lastStatsAt = [:]; lastVizMode = [:]; lastHasMedia = [:]
        indexer.shutdown()
    }
}

// MARK: - Table

extension BrowserWindowController: NSTableViewDataSource, NSTableViewDelegate {
    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableViewSelectionDidChange(_ notification: Notification) {
        if reloadingListing { return }
        updatePreview()
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { AccentRowView() }

    /// Rows can be dragged to other apps (and onto the shelf at the bottom).
    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> (any NSPasteboardWriting)? {
        row < rows.count ? rows[row].item.url as NSURL : nil
    }

    /// Clicking a column header sorts by it (again = reverse), like `sn` / `ss` / `sm`.
    func tableView(_ tableView: NSTableView, didClick tableColumn: NSTableColumn) {
        switch tableColumn.identifier.rawValue {
        case "name": perform(.sort(.name))
        case "size": perform(.sort(.size))
        default: perform(.sort(.modified))
        }
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let col = tableColumn, row < rows.count else { return nil }
        let r = rows[row]
        switch col.identifier.rawValue {
        case "name":
            let cell = tableView.makeView(withIdentifier: .init("nameCell"), owner: nil) as? NameCell ?? NameCell()
            cell.configure(r, searching: mode == .search, shelved: shelvedPaths.contains(r.item.path))
            return cell
        case "size":
            let cell = TextCell.make(tableView, id: "sizeCell", alignment: .right)
            // Folder sizes are known for the entries of the folder on screen only.
            let listing = mode == .normal || searchKind == .local
            if let tag = r.tag {
                cell.set(tag, color: Theme.accentInk)
            } else if searchKind == .jump && mode == .search {
                cell.set("", color: .tertiaryLabelColor)
            } else if r.item.isDirectory && !r.item.isPackage {
                if listing, let b = dirSizes[r.item.name] {
                    cell.set(Fmt.bytes(b), color: dirSizesComplete ? .secondaryLabelColor : .tertiaryLabelColor)
                } else {
                    cell.set(listing && !dirSizesComplete ? "…" : "—", color: .tertiaryLabelColor)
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
        if prompt != nil {
            // A plain line of text: only ⏎ and esc are ours; arrows move the insertion point.
            switch sel {
            case #selector(NSResponder.insertNewline(_:)): submitInput(openExternally: false); return true
            case #selector(NSResponder.cancelOperation(_:)): endPrompt(); return true
            case #selector(NSResponder.insertTab(_:)), #selector(NSResponder.insertBacktab(_:)): return true
            default: return false
            }
        }
        switch sel {
        case #selector(NSResponder.moveDown(_:)): perform(.move(1)); return true
        case #selector(NSResponder.moveUp(_:)): perform(.move(-1)); return true
        case #selector(NSResponder.scrollPageDown(_:)), #selector(NSResponder.pageDown(_:)): perform(.page(1)); return true
        case #selector(NSResponder.scrollPageUp(_:)), #selector(NSResponder.pageUp(_:)): perform(.page(-1)); return true
        case #selector(NSResponder.insertNewline(_:)):
            submitInput(openExternally: NSApp.currentEvent?.modifierFlags.contains(.command) == true)
            return true
        case #selector(NSResponder.cancelOperation(_:)): endSearch(restore: true); return true
        case #selector(NSResponder.insertTab(_:)):
            if searchKind == .path {
                completePath()
            } else {
                window?.makeFirstResponder(table) // keep results, drive them with j/k
            }
            return true
        default: return false
        }
    }

    /// ⏎ in the bottom field.
    func submitInput(openExternally: Bool) {
        if prompt != nil { commitPrompt(); return }
        guard mode == .search else { return }
        if openExternally {
            perform(.openExternally)
        } else if searchKind == .path {
            commitPath()
        } else {
            activateSelection(openFiles: false)
        }
    }

    /// The field lost focus (a click in the list) in the middle of a rename / new item: give up on it.
    func controlTextDidEndEditing(_ obj: Notification) {
        if prompt != nil { endPrompt(refocus: false) }
    }
}

// MARK: - Split view

/// The panes are separated by a gap (the preview is an inset card), not a drawn line.
final class GapSplitView: NSSplitView {
    override var dividerColor: NSColor { .clear }
}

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

// MARK: - Shelf: y / Y / X, p / P with confirmation, u

extension BrowserWindowController {
    func renderShelf() {
        let shelf = shelfStore.shelf
        let newPaths = Set(shelf.paths)
        if newPaths != shelvedPaths {
            shelvedPaths = newPaths
            table.reloadData(forRowIndexes: IndexSet(integersIn: 0..<rows.count), columnIndexes: [0])
        }
        let prompt: ShelfBar.Prompt?
        switch pasteState {
        case .idle: prompt = dropHover ? .drop : nil
        case .confirm(let plan): prompt = confirmPrompt(plan)
        case .confirmTrash(let paths):
            let size = shelfStore.measure.map { Fmt.bytes($0.bytes) } ?? L.measuring
            prompt = .confirm(headline: L.trashShelfHeadline(paths.count), details: [(size, false)], keys: L.confirmKeysPlain)
        case .running(let m, _, let p):
            let total = shelfStore.measure?.bytes ?? 0
            let done = p?.itemsDone ?? 0, items = p?.itemsTotal ?? 0
            var text = L.running(m, done, items)
            if let p, total > 0, p.bytesDone > 0 { text += " · \(Fmt.bytes(p.bytesDone)) / \(Fmt.bytes(total))" }
            if let p, !p.current.isEmpty { text += " · " + p.current }
            let fraction: Double? = total > 0 && (p?.bytesDone ?? 0) > 0
                ? min(1, Double(p!.bytesDone) / Double(total))
                : items > 0 ? Double(done) / Double(items) : nil
            prompt = .running(text: text, fraction: fraction)
        }
        let visible = !shelf.isEmpty || prompt != nil
        shelfBar.isHidden = !visible
        shelfHeight.constant = visible ? Self.shelfStripHeight : 0
        bottomGlass.tintColor = visible ? Theme.accent.withAlphaComponent(0.18) : nil
        updateBarClearance(shelfVisible: visible)
        shelfBar.render(shelf: shelf, measure: shelfStore.measure, prompt: prompt)
    }

    /// Keeps the last row and the preview card clear of the floating bar (its height is known:
    /// the bar plus the shelf strip when shown).
    private func updateBarClearance(shelfVisible: Bool) {
        let clearance = Self.barMargin + Self.barHeight + (shelfVisible ? Self.shelfStripHeight : 0) + 6
        listScroll.contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: clearance, right: 0)
        listScroll.scrollerInsets = NSEdgeInsets(top: 0, left: 0, bottom: clearance, right: 0)
        preview.bottomInset = clearance
    }
    var floatingBarForTesting: NSView { bottomGlass }

    /// Files dropped from another app.
    func shelve(urls: [URL]) {
        let items = urls.map { u in
            var isDir: ObjCBool = false
            FileManager.default.fileExists(atPath: u.path, isDirectory: &isDir)
            return Shelf.Item(path: u.standardizedFileURL.path, isDirectory: isDir.boolValue)
        }
        var added = 0
        shelfStore.update { added = $0.add(contentsOf: items) }
        statusLabel.stringValue = L.shelfAddedMany(added, shelfStore.shelf.count)
    }

    private func confirmPrompt(_ plan: PastePlan) -> ShelfBar.Prompt {
        let dest = (plan.destination as NSString).lastPathComponent
        var details: [(String, Bool)] = []
        let sameVolume = plan.mode == .move && plan.entries.allSatisfy { e in
            e.blocked != nil || Self.device(e.source) == Self.device(plan.destination)
        }
        if sameVolume {
            details.append((L.sameVolumeMove, false))
        } else if let m = shelfStore.measure {
            let free = (try? URL(fileURLWithPath: plan.destination)
                .resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage ?? 0
            if free > 0 {
                let pct = Double(m.bytes) / Double(free)
                let pctText = pct < 0.001 ? "<0.1%" : String(format: "%.1f%%", pct * 100)
                details.append((L.spaceUse(Fmt.bytes(m.bytes), Fmt.bytes(free), pctText), pct > 0.9))
                if m.bytes > free { details.append((L.notEnoughSpace, true)) }
            } else {
                details.append((Fmt.bytes(m.bytes), false))
            }
            if m.datalessFiles > 0 { details.append((L.cloudDownload(m.datalessFiles, Fmt.bytes(m.datalessBytes)), true)) }
        } else {
            details.append((L.measuring, false))
        }
        if plan.conflicts > 0 { details.append((L.conflicts(plan.conflicts), true)) }
        if plan.blocked > 0 { details.append((L.notApplicable(plan.blocked), true)) }
        return .confirm(headline: L.pasteHeadline(plan.mode, plan.actionable, dest), details: details,
                        keys: plan.conflicts > 0 ? L.confirmKeysConflict : L.confirmKeysPlain)
    }

    private static func device(_ path: String) -> dev_t? {
        var st = stat()
        return lstat(path, &st) == 0 ? st.st_dev : nil
    }

    func beginPaste(_ mode: PasteMode) {
        guard case .idle = pasteState else { return }
        guard !shelfStore.busy else { statusLabel.stringValue = L.busy; return }
        guard !shelfStore.shelf.isEmpty else { statusLabel.stringValue = L.shelfEmpty; return }
        let plan = PastePlan.make(items: shelfStore.shelf.items, into: currentPath, mode: mode)
        guard plan.actionable > 0 else { statusLabel.stringValue = L.nothingToPaste(plan.blocked); return }
        pasteState = .confirm(plan)
        renderShelf()
    }

    /// Keys while a paste is waiting for confirmation or running. Returns true if consumed.
    func handlePasteKey(_ key: KeyPress) -> Bool {
        switch pasteState {
        case .idle: return false
        case .running(_, let token, _):
            if key.special == .escape { token.cancel() }
            return true // the list stays put while files move
        case .confirm(let plan):
            if key.special == .escape {
                pasteState = .idle; renderShelf()
            } else if key.special == .enter {
                runPaste(plan, .keepBoth)
            } else if plan.conflicts > 0, let c = key.character, c == "R" || c == "S" {
                runPaste(plan, c == "R" ? .replace : .skip)
            }
            return true
        case .confirmTrash(let paths):
            if key.special == .escape {
                pasteState = .idle; renderShelf()
            } else if key.special == .enter {
                pasteState = .idle; renderShelf()
                trash(paths: paths, selectAfter: nil)
            }
            return true
        }
    }

    func runPaste(_ plan: PastePlan, _ policy: ConflictPolicy) {
        let steps = plan.steps(policy)
        guard !steps.isEmpty, !shelfStore.busy else {
            if shelfStore.busy { statusLabel.stringValue = L.busy } // another window started one
            pasteState = .idle; renderShelf(); return
        }
        let token = CancelToken()
        pasteState = .running(plan.mode, token, nil)
        shelfStore.busy = true
        renderShelf()
        let throttle = ProgressThrottle()
        let trash = shelfStore.trash
        let store = shelfStore
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = FileOperator.run(steps, mode: plan.mode, destination: plan.destination, cancel: token,
                                          trash: trash, progress: { p in
                guard throttle.shouldSend() else { return }
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self, case .running(let m, let t, _) = self.pasteState, t === token else { return }
                        self.pasteState = .running(m, t, p)
                        self.renderShelf()
                    }
                }
            })
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    let folders = store.finishPaste(plan, result, sender: self ?? store)
                    self?.finishPaste(plan, result, folders)
                }
            }
        }
    }

    private func finishPaste(_ plan: PastePlan, _ result: FileOpResult, _ folders: Set<String>) {
        pasteState = .idle
        var msg = L.pasted(plan.mode, result.journal.targets.count)
        if let f = result.failures.first {
            msg += L.failed(result.failures.count, "\((f.path as NSString).lastPathComponent): \(f.message)")
        }
        if result.cancelled { msg += L.cancelledSuffix }
        filesChanged(folders, select: result.journal.targets.first.map { ($0 as NSString).lastPathComponent })
        renderShelf()
        statusLabel.stringValue = msg
    }

    /// ⌘⌫ / dd / 3dd: rows from the cursor go to the Trash (no prompt, like Finder; u restores them).
    func trashSelected(count: Int = 1) {
        let i = table.selectedRow
        guard i >= 0, i < rows.count else { return }
        let end = min(i + max(count, 1), rows.count)
        let neighbor = (end < rows.count ? rows[end] : i > 0 ? rows[i - 1] : nil)?.item.name
        trash(paths: rows[i..<end].map(\.item.path), selectAfter: neighbor)
    }

    func trash(paths: [String], selectAfter neighbor: String?) {
        guard !paths.isEmpty else { return }
        guard case .idle = pasteState, !shelfStore.busy else { statusLabel.stringValue = L.busy; return }
        let folder = (paths[0] as NSString).deletingLastPathComponent
        let firstName = (paths[0] as NSString).lastPathComponent
        shelfStore.busy = true
        let trash = shelfStore.trash
        let store = shelfStore
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = FileOperator.trash(paths, in: folder, trash: trash)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    let folders = store.finishTrash(result, sender: self ?? store)
                    guard let self else { return }
                    self.filesChanged(folders, select: neighbor)
                    let done = result.journal.records.count
                    var msg = paths.count == 1 ? L.trashed(firstName) : L.trashedMany(done)
                    if let f = result.failures.first {
                        msg = paths.count == 1 ? L.trashFailed(firstName, f.message)
                            : msg + L.failed(result.failures.count, "\((f.path as NSString).lastPathComponent): \(f.message)")
                    }
                    self.statusLabel.stringValue = msg
                }
            }
        }
    }

    func undoLastPaste() {
        guard case .idle = pasteState, !shelfStore.busy else { statusLabel.stringValue = L.busy; return }
        guard let j = shelfStore.popUndo() else { statusLabel.stringValue = L.nothingToUndo; return }
        shelfStore.busy = true
        let trash = shelfStore.trash
        let store = shelfStore
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let failures = FileOperator.undo(j, trash: trash)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    let folders = store.finishUndo(j, sender: self ?? store)
                    guard let self else { return }
                    let restored = j.trashedCount
                    // Put the cursor back on what came out of the Trash.
                    let back: String? = restored > 0 ? j.records.compactMap {
                        if case .trashed(let o, _) = $0, (o as NSString).deletingLastPathComponent == self.currentPath { return (o as NSString).lastPathComponent }
                        return nil
                    }.first : nil
                    self.filesChanged(folders, select: back)
                    var msg = restored > 0 ? L.restoredFromTrash(restored) : L.undone(j.mode, j.targets.count)
                    if j.records.count == 1, case .moved(let from, let to) = j.records[0],
                       (from as NSString).deletingLastPathComponent == (to as NSString).deletingLastPathComponent {
                        msg = L.renameUndone((from as NSString).lastPathComponent)
                    }
                    if let f = failures.first {
                        msg += L.failed(failures.count, "\((f.path as NSString).lastPathComponent): \(f.message)")
                    }
                    self.statusLabel.stringValue = msg
                }
            }
        }
    }

    /// The folder on screen changed on disk (FSEvents): re-read it in place. Unlike `navigate`, this
    /// keeps search mode, the folder view and the preview; nothing happens if the listing is the same.
    func reloadListingIfChanged() {
        if isDormant { needsRefreshOnVisible = true; return }
        guard mode == .normal, case .idle = pasteState else { listingStale = true; return }
        listingStale = false
        let byName = sortOrder == ListOrder()
        let (raw, err) = DirectoryListing.list(currentPath, includeHidden: includeHidden, sorted: byName)
        let list = byName ? raw : sortOrder.sort(raw, folderSizes: dirSizes)
        guard err == 0, list != items else { return }
        replaceItems(list)
        statusLabel.stringValue = L.items(items.count)
        refreshDirSizes(force: false)
    }

    /// Shows `list` as the folder's rows, keeping the cursor on the same item (or its old
    /// position). The preview is left alone unless the item under the cursor changed.
    private func replaceItems(_ list: [FileItem]) {
        let old = selectedRow?.item
        let oldRow = table.selectedRow
        items = list
        rows = list.map { Row(item: $0, display: $0.name, highlights: []) }
        // reloadData drops the selection when the row count changes; restore it without the
        // preview reacting to the interim states.
        reloadingListing = true
        table.reloadData()
        let row = old.flatMap { o in rows.firstIndex { $0.item.name == o.name } } ?? min(max(oldRow, 0), rows.count - 1)
        if rows.indices.contains(row) {
            table.selectRowIndexes([row], byExtendingSelection: false)
            table.scrollRowToVisible(row)
        } else {
            table.deselectAll(nil)
        }
        reloadingListing = false
        if selectedRow?.item != old { updatePreview() }
    }

    /// The sort order or the folder sizes it depends on changed: reorder in place.
    func resortItems() {
        let sorted = sortOrder.sort(items, folderSizes: dirSizes)
        guard sorted != items else { return }
        if mode == .normal {
            replaceItems(sorted)
        } else {
            items = sorted // shown again when the search ends
            if searchKind == .local { runSearch(keepSelection: true) }
        }
    }

    /// Something changed on disk under these folders: refresh the listing and re-index if affected.
    func filesChanged(_ folders: Set<String>, select name: String?) {
        guard let root = indexer.index?.root ?? Optional(currentPath) else { return }
        let rootPrefix = root == "/" ? "/" : root + "/"
        let touchesIndex = folders.contains { $0 == root || $0.hasPrefix(rootPrefix) }
        let touchesView = folders.contains { $0 == currentPath || $0.hasPrefix(currentPath == "/" ? "/" : currentPath + "/") }
        // Patch just those folders into the index (FSEvents would too, a moment later).
        if touchesIndex { indexer.refresh(folders: folders) }
        guard touchesView else { return }
        if mode == .search { endSearch(restore: false) }
        navigate(to: currentPath, select: name ?? selectedRow?.item.name, record: false)
    }
}

/// At most ~20 UI updates per second from a busy copy.
final class ProgressThrottle: @unchecked Sendable {
    private let lock = NSLock()
    private var last = Date.distantPast
    func shouldSend() -> Bool {
        lock.lock(); defer { lock.unlock() }
        let now = Date()
        guard now.timeIntervalSince(last) > 0.05 else { return false }
        last = now
        return true
    }
}
