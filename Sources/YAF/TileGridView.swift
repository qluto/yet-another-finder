import AppKit
import YAFCore

@MainActor
enum Thumbnails {
    /// One pipeline per app: the memory cache and disk cache are shared across windows. The
    /// memory tier holds a few screenfuls of tiles (~240 KB each); the disk tier refills it fast
    /// (and the memory tier is cleared automatically when the app goes idle).
    static let shared = ThumbnailService(memoryLimitBytes: 48 << 20)
}

/// Collection view that never takes keyboard focus away from the file list.
final class PassiveCollectionView: NSCollectionView {
    override var acceptsFirstResponder: Bool { false }
    var onMagnify: ((NSEvent) -> Void)?
    // Gesture events go to the view under the pointer, so pinch works without taking focus.
    override func magnify(with event: NSEvent) { onMagnify?(event) }
}

/// Photo grid for image-heavy folders. Only visible (and about-to-be-visible) tiles request
/// thumbnails; tiles that scroll away cancel their pending work.
@MainActor
final class TileGridView: NSView {
    private let header = NSTextField(labelWithString: "")
    private let scroll = NSScrollView()
    private let grid = PassiveCollectionView()
    private let layout = PhotoGridLayout()
    private(set) var items: [FileItem] = []
    private var highlighted: String?
    private(set) var loaded = 0
    private(set) var fromCache = 0

    override init(frame: NSRect) {
        super.init(frame: frame)
        let saved = UserDefaults.standard.double(forKey: Self.sideKey)
        layout.targetSide = saved > 0 ? CGFloat(saved) : TileZoom.defaultSide
        grid.collectionViewLayout = layout
        grid.onMagnify = { [weak self] e in self?.handleMagnify(e) }
        grid.isSelectable = false
        grid.backgroundColors = [.clear]
        grid.dataSource = self
        grid.delegate = self
        grid.prefetchDataSource = self
        grid.register(TileItem.self, forItemWithIdentifier: TileItem.id)
        scroll.documentView = grid
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.autohidesScrollers = true

        header.font = .systemFont(ofSize: 13, weight: .semibold)
        header.lineBreakMode = .byTruncatingMiddle
        // Truncate instead of pushing the split view wider for long folder names.
        header.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        for v in [header, scroll] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: topAnchor, constant: 12),
            header.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            header.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
            scroll.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 10),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    private var title = ""

    func show(items newItems: [FileItem], title t: String) {
        title = t
        if newItems.map(\.path) != items.map(\.path) {
            items = newItems
            loaded = 0
            fromCache = 0
            grid.reloadData()
            grid.scroll(.zero)
        }
        updateHeader()
    }

    /// Cancels pending loads and releases tile images when detached from the preview pane.
    func clearContent() {
        refreshWork?.cancel()
        refreshWork = nil
        for (_, ticket) in prefetchTickets { ticket.cancel() }
        prefetchTickets.removeAll()
        highlighted = nil
        if !items.isEmpty {
            items = []
            grid.reloadData()
        }
    }

    /// Keeps the grid in step with the list cursor when browsing the folder shown here.
    func highlight(path: String?) {
        guard path != highlighted else { return }
        let old = highlighted
        highlighted = path
        for p in [old, path].compactMap({ $0 }) {
            if let i = items.firstIndex(where: { $0.path == p }),
               let cell = grid.item(at: IndexPath(item: i, section: 0)) as? TileItem {
                cell.isHighlightedTile = (p == path)
            }
        }
        if let p = path, let i = items.firstIndex(where: { $0.path == p }) {
            grid.animator().scrollToItems(at: [IndexPath(item: i, section: 0)], scrollPosition: .nearestHorizontalEdge)
        }
    }

    /// What the user cares about: which folder, how many photos, how big — plus a transient
    /// "loading" note only while tiles on screen are still empty. (Load counters are diagnostics,
    /// they keep growing with every zoom/scroll and mean nothing to a user.)
    func updateHeader() {
        let bytes = items.reduce(Int64(0)) { $0 + $1.size }
        var s = "\(title)   \(L.photos(items.count)) · \(Fmt.bytes(bytes))"
        if visibleBlank > 0 { s += "   " + L.loading }
        if header.stringValue != s { header.stringValue = s }
    }

    var headerText: String { header.stringValue }

    fileprivate func key(_ item: FileItem) -> ThumbnailKey {
        // Square center crops at the tile's pixel size: sharp even for panoramas/sprite sheets,
        // and the cache holds exactly what is drawn.
        let scale = window?.backingScaleFactor ?? 2
        return ThumbnailKey(path: item.path, size: item.size, mtime: item.mtime, pixels: Int(layout.grid.side * scale), square: true)
    }

    fileprivate func noteLoaded(cached: Bool) {
        loaded += 1
        if cached { fromCache += 1 }
        updateHeader()
    }

    // MARK: - Zoom

    static let sideKey = "YAFTileSide"
    var tileSide: CGFloat { layout.targetSide }
    private var refreshWork: DispatchWorkItem?

    /// ⌘+ / ⌘- / ⌘0. Anchors on the highlighted tile (or the top of the view) so it stays put.
    func zoom(by direction: Int) {
        setTileSide(TileZoom.step(from: layout.targetSide, by: direction), anchor: nil)
    }

    private func handleMagnify(_ e: NSEvent) {
        let p = grid.convert(e.locationInWindow, from: nil)
        setTileSide(TileZoom.pinch(layout.targetSide, magnification: e.magnification), anchor: p)
    }

    /// Changes the tile size keeping the tile at `anchor` (grid coordinates) at the same spot on screen.
    func setTileSide(_ side: CGFloat, anchor: CGPoint?) {
        guard abs(side - layout.targetSide) > 0.1 else { return }
        let clip = scroll.contentView
        let old = layout.grid
        let count = items.count
        // Choose the anchor tile: under the pointer, else the highlighted one if visible, else top-left visible.
        var anchorPoint = anchor ?? CGPoint(x: 1, y: clip.bounds.minY + 1)
        if anchor == nil, let h = highlighted, let i = items.firstIndex(where: { $0.path == h }),
           clip.bounds.intersects(old.frame(at: i)) {
            anchorPoint = CGPoint(x: old.frame(at: i).midX, y: old.frame(at: i).midY)
        }
        let anchorIndex = old.index(at: anchorPoint, count: count)
            ?? old.indices(in: clip.bounds, count: count).first
        let offsetOnScreen = anchorIndex.map { old.frame(at: $0).midY - clip.bounds.minY }

        layout.targetSide = side
        layout.invalidateLayout()
        grid.layoutSubtreeIfNeeded()
        if let i = anchorIndex, let offset = offsetOnScreen {
            let maxY = max(0, layout.grid.contentHeight(count: count) - clip.bounds.height)
            let y = min(max(0, layout.grid.frame(at: i).midY - offset), maxY)
            clip.scroll(to: NSPoint(x: 0, y: y))
            scroll.reflectScrolledClipView(clip)
        }
        UserDefaults.standard.set(Double(side), forKey: Self.sideKey)
        scheduleSharpRefresh()
    }

    /// After zooming settles, re-request visible tiles at the new pixel size (old images stay
    /// on screen meanwhile, so there is no blank flash).
    private func scheduleSharpRefresh() {
        refreshWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                let visible = self.grid.indexPathsForVisibleItems()
                let stale = visible.filter { ip in
                    guard let cell = self.grid.item(at: ip) as? TileItem, ip.item < self.items.count else { return false }
                    return cell.pixels != self.key(self.items[ip.item]).pixels
                }
                if !stale.isEmpty { self.grid.reloadItems(at: Set(stale)) }
                self.updateHeader()
            }
        }
        refreshWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
    }

    func scroll(pages: CGFloat) { scroll.scroll(pages: pages) }
    var scrollOffset: CGFloat { scroll.scrollOffset }

    // Self-test hooks.
    var columns: Int { layout.grid.columns }
    var clipBounds: NSRect { scroll.contentView.bounds }
    func frame(ofItem i: Int) -> NSRect { layout.grid.frame(at: i) }
    var visibleBlank: Int { grid.visibleItems().filter { ($0 as? TileItem)?.hasImage == false }.count }
    var visibleStale: Int {
        grid.indexPathsForVisibleItems().filter { ip in
            ip.item < items.count && (grid.item(at: ip) as? TileItem)?.pixels != key(items[ip.item]).pixels
        }.count
    }

    /// Tiles currently laid out on screen (for the self-test).
    var visibleCount: Int { grid.indexPathsForVisibleItems().count }
    /// Visible tiles that already show a thumbnail.
    var visibleWithImage: Int { grid.visibleItems().filter { ($0 as? TileItem)?.hasImage == true }.count }

    private var prefetchTickets: [IndexPath: ThumbnailTicket] = [:]
}

extension TileGridView: NSCollectionViewDataSource, NSCollectionViewDelegate, NSCollectionViewPrefetching {
    func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int { items.count }

    func collectionView(_ collectionView: NSCollectionView, itemForRepresentedObjectAt indexPath: IndexPath) -> NSCollectionViewItem {
        let cell = collectionView.makeItem(withIdentifier: TileItem.id, for: indexPath) as! TileItem
        let item = items[indexPath.item]
        cell.configure(item, highlighted: item.path == highlighted)
        if item.isDataless {
            cell.setPlaceholder(symbol: "icloud.and.arrow.down")
            return cell
        }
        let key = key(item)
        cell.pixels = key.pixels
        // Memory hits render synchronously: no placeholder flash when scrolling back.
        if let img = Thumbnails.shared.cached(key) {
            cell.setImage(img)
            noteLoaded(cached: true)
            return cell
        }
        // Another size already in memory (e.g. right after zooming): show it until the sharp one arrives.
        if let interim = Thumbnails.shared.cachedAnySize(key) {
            cell.setImage(interim)
        } else {
            cell.setPlaceholder(symbol: nil)
        }
        cell.ticket = Thumbnails.shared.request(key) { [weak cell, weak self] img, source in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let cell, cell.path == key.path else { return }
                    if let img { cell.setImage(img) } else { cell.setPlaceholder(symbol: "photo") }
                    self?.noteLoaded(cached: source != .generated)
                }
            }
        }
        return cell
    }

    func collectionView(_ collectionView: NSCollectionView, didEndDisplaying item: NSCollectionViewItem, forRepresentedObjectAt indexPath: IndexPath) {
        (item as? TileItem)?.ticket?.cancel()
    }

    func collectionView(_ collectionView: NSCollectionView, prefetchItemsAt indexPaths: [IndexPath]) {
        for ip in indexPaths where ip.item < items.count {
            let it = items[ip.item]
            guard !it.isDataless else { continue }
            // Low priority: warms the cache for the next screenful without delaying visible tiles.
            prefetchTickets[ip] = Thumbnails.shared.request(key(it), highPriority: false) { _, _ in }
        }
    }

    func collectionView(_ collectionView: NSCollectionView, cancelPrefetchingForItemsAt indexPaths: [IndexPath]) {
        for ip in indexPaths { prefetchTickets.removeValue(forKey: ip)?.cancel() }
    }
}

/// Photos-style square grid (2pt gaps, edge to edge), driven by `PhotoGrid` from the core.
final class PhotoGridLayout: NSCollectionViewLayout {
    var targetSide: CGFloat = 110
    var gap: CGFloat = 2
    private(set) var grid = PhotoGrid(width: 1)
    private var count = 0

    override func prepare() {
        super.prepare()
        guard let cv = collectionView else { return }
        let width = cv.enclosingScrollView?.contentView.bounds.width ?? cv.bounds.width
        grid = PhotoGrid(width: width, targetSide: targetSide, gap: gap)
        count = cv.numberOfSections > 0 ? cv.numberOfItems(inSection: 0) : 0
    }

    override var collectionViewContentSize: NSSize {
        NSSize(width: grid.width, height: grid.contentHeight(count: count))
    }

    override func layoutAttributesForElements(in rect: NSRect) -> [NSCollectionViewLayoutAttributes] {
        grid.indices(in: rect, count: count).map { attributes($0) }
    }

    override func layoutAttributesForItem(at indexPath: IndexPath) -> NSCollectionViewLayoutAttributes? {
        indexPath.item < count ? attributes(indexPath.item) : nil
    }

    override func shouldInvalidateLayout(forBoundsChange newBounds: NSRect) -> Bool {
        abs(newBounds.width - grid.width) > 0.5
    }

    private func attributes(_ i: Int) -> NSCollectionViewLayoutAttributes {
        let a = NSCollectionViewLayoutAttributes(forItemWith: IndexPath(item: i, section: 0))
        a.frame = grid.frame(at: i)
        return a
    }
}

final class TileItem: NSCollectionViewItem {
    static let id = NSUserInterfaceItemIdentifier("tile")
    private let imageLayer = CALayer()
    private let borderLayer = CALayer()
    private let placeholder = NSImageView()
    private let videoBadge = NSImageView()
    private(set) var path = ""
    var ticket: ThumbnailTicket?
    /// Pixel bucket this tile's thumbnail was requested at.
    var pixels = 0
    var hasImage: Bool { imageLayer.contents != nil }

    var isHighlightedTile = false {
        didSet { borderLayer.isHidden = !isHighlightedTile }
    }

    override func loadView() {
        let v = NSView()
        v.wantsLayer = true
        v.layer?.backgroundColor = NSColor.quaternaryLabelColor.cgColor
        imageLayer.contentsGravity = .resizeAspectFill // square crop, like Photos
        imageLayer.masksToBounds = true
        v.layer?.addSublayer(imageLayer)
        borderLayer.borderColor = Theme.accent.cgColor
        borderLayer.borderWidth = 3
        borderLayer.isHidden = true
        v.layer?.addSublayer(borderLayer)
        placeholder.contentTintColor = .tertiaryLabelColor
        videoBadge.image = NSImage(systemSymbolName: "play.fill", accessibilityDescription: L.video)
        videoBadge.contentTintColor = .white
        videoBadge.shadow = {
            let sh = NSShadow()
            sh.shadowColor = .black.withAlphaComponent(0.6)
            sh.shadowBlurRadius = 3
            return sh
        }()
        for s in [placeholder, videoBadge] as [NSView] {
            s.translatesAutoresizingMaskIntoConstraints = false
            v.addSubview(s)
        }
        NSLayoutConstraint.activate([
            placeholder.centerXAnchor.constraint(equalTo: v.centerXAnchor),
            placeholder.centerYAnchor.constraint(equalTo: v.centerYAnchor),
            videoBadge.leadingAnchor.constraint(equalTo: v.leadingAnchor, constant: 6),
            videoBadge.bottomAnchor.constraint(equalTo: v.bottomAnchor, constant: -5),
        ])
        view = v
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.frame = view.bounds
        borderLayer.frame = view.bounds
        CATransaction.commit()
    }

    func configure(_ item: FileItem, highlighted: Bool) {
        ticket?.cancel()
        ticket = nil
        path = item.path
        view.toolTip = item.name
        videoBadge.isHidden = FileKind.classify(ext: item.ext) != .video
        isHighlightedTile = highlighted
    }

    func setImage(_ img: CGImage) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        imageLayer.contents = img
        CATransaction.commit()
        placeholder.isHidden = true
    }

    func setPlaceholder(symbol: String?) {
        imageLayer.contents = nil
        placeholder.isHidden = symbol == nil
        if let symbol { placeholder.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        ticket?.cancel()
        ticket = nil
        imageLayer.contents = nil
    }
}
