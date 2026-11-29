import AppKit
import YAFCore

/// The shelf shared by every window (yank in one, put in another), persisted across launches,
/// plus the undo stack of pastes.
@MainActor
final class ShelfStore {
    static let shared = ShelfStore(defaultsKey: "YAFShelf")
    static let didChange = Notification.Name("YAFShelfDidChange")
    /// userInfo["folders"]: Set<String> of folders whose contents changed.
    static let filesChanged = Notification.Name("YAFFilesChanged")

    private let defaultsKey: String?
    private(set) var shelf: Shelf
    private(set) var measure: ShelfMeasure?
    private var measureGen = 0
    private(set) var undoStack: [FileJournal] = []
    /// One file operation at a time across all windows.
    var busy = false
    /// Where replaced items and undone copies go (the self-test swaps in a temp folder).
    var trash: Trasher = systemTrash

    /// `defaultsKey: nil` → not persisted (tests).
    init(defaultsKey: String?) {
        self.defaultsKey = defaultsKey
        let saved = defaultsKey.flatMap { UserDefaults.standard.stringArray(forKey: $0) } ?? []
        shelf = Shelf.restore(paths: saved)
        remeasure()
    }

    func update(_ body: (inout Shelf) -> Void) {
        let before = shelf
        body(&shelf)
        guard shelf != before else { return }
        if let defaultsKey { UserDefaults.standard.set(shelf.paths, forKey: defaultsKey) }
        remeasure()
        NotificationCenter.default.post(name: Self.didChange, object: self)
    }

    /// Recursive size / cloud-only count, off the main thread (metadata only).
    private func remeasure() {
        measureGen += 1
        let gen = measureGen, paths = shelf.paths
        measure = paths.isEmpty ? ShelfMeasure() : nil
        guard !paths.isEmpty else { return }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let m = ShelfMeasure.measure(paths)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.measureGen == gen else { return }
                    self.measure = m
                    NotificationCenter.default.post(name: Self.didChange, object: self)
                }
            }
        }
    }

    func pushUndo(_ j: FileJournal) {
        guard !j.records.isEmpty else { return }
        undoStack.append(j)
        if undoStack.count > 20 { undoStack.removeFirst() }
    }
    func popUndo() -> FileJournal? { undoStack.popLast() }

    private var whenIdle: [() -> Void] = []
    /// Runs `body` once no file operation is in flight (now, if none is).
    func onIdle(_ body: @escaping () -> Void) {
        if busy { whenIdle.append(body) } else { body() }
    }
    private func becameIdle() {
        busy = false
        let pending = whenIdle
        whenIdle.removeAll()
        pending.forEach { $0() }
    }

    /// Bookkeeping after a paste. Owned by the store so it happens even if the window that
    /// started the paste was closed meanwhile. Returns the folders whose contents changed.
    @discardableResult
    func finishPaste(_ plan: PastePlan, _ result: FileOpResult, sender: AnyObject) -> Set<String> {
        pushUndo(result.journal)
        if plan.mode == .move { update { $0.relocate(result.journal.moves) } }
        var folders: Set<String> = [plan.destination]
        if plan.mode == .move { for from in result.journal.moves.keys { folders.insert((from as NSString).deletingLastPathComponent) } }
        Self.announce(folders: folders, from: sender)
        becameIdle()
        return folders
    }

    @discardableResult
    func finishUndo(_ j: FileJournal, sender: AnyObject) -> Set<String> {
        if j.mode == .move {
            let back = Dictionary(uniqueKeysWithValues: j.moves.map { ($0.value, $0.key) })
            update { $0.relocate(back) }
        }
        var folders: Set<String> = [j.destination]
        for from in j.moves.keys { folders.insert((from as NSString).deletingLastPathComponent) }
        Self.announce(folders: folders, from: sender)
        becameIdle()
        return folders
    }

    /// Tells the other windows; `sender` has already refreshed itself.
    static func announce(folders: Set<String>, from sender: AnyObject) {
        NotificationCenter.default.post(name: filesChanged, object: sender, userInfo: ["folders": folders])
    }
}

/// Strip above the status bar: what's on the shelf, or the paste confirmation / progress.
/// Drag it to hand every shelved file to another app.
final class ShelfBar: NSView, NSDraggingSource {
    enum Prompt {
        case confirm(headline: String, details: [(String, Bool)], keys: String) // (text, isWarning)
        case running(text: String, fraction: Double?)
        case drop
    }

    var urls: [URL] = []
    private let icons = NSStackView()
    private let title = NSTextField(labelWithString: "")
    private let detail = NSTextField(labelWithString: "")
    private let hints = NSTextField(labelWithString: "")
    private let progress = NSProgressIndicator()
    private var iconCache: [String: NSImage] = [:]

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.controlAccentColor.withAlphaComponent(0.08).cgColor
        icons.orientation = .horizontal
        icons.spacing = -10 // a fanned stack
        title.font = .systemFont(ofSize: 12, weight: .semibold)
        title.lineBreakMode = .byTruncatingTail
        detail.font = .systemFont(ofSize: 11)
        detail.textColor = .secondaryLabelColor
        detail.lineBreakMode = .byTruncatingTail
        hints.font = .systemFont(ofSize: 11)
        hints.textColor = .secondaryLabelColor
        hints.alignment = .right
        hints.lineBreakMode = .byTruncatingHead
        for f in [title, detail, hints] {
            f.maximumNumberOfLines = 1
            f.usesSingleLineMode = true
            f.cell?.wraps = false
        }
        // When space runs out the key hints truncate first, then the details.
        title.setContentCompressionResistancePriority(NSLayoutConstraint.Priority(740), for: .horizontal)
        detail.setContentCompressionResistancePriority(NSLayoutConstraint.Priority(730), for: .horizontal)
        hints.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        progress.isIndeterminate = false
        progress.style = .bar
        progress.controlSize = .small
        progress.minValue = 0; progress.maxValue = 1
        progress.isHidden = true
        let text = NSStackView(views: [title, detail, progress])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 1
        let row = NSStackView(views: [icons, text, hints])
        row.orientation = .horizontal
        row.spacing = 12
        row.edgeInsets = NSEdgeInsets(top: 0, left: 12, bottom: 0, right: 12)
        row.translatesAutoresizingMaskIntoConstraints = false
        // Icons and text hug their content; the hint label takes the slack on the right.
        icons.setHuggingPriority(.defaultHigh, for: .horizontal)
        text.setHuggingPriority(.defaultHigh, for: .horizontal)
        hints.setContentHuggingPriority(NSLayoutConstraint.Priority(1), for: .horizontal)
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor),
            row.trailingAnchor.constraint(equalTo: trailingAnchor),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
            progress.widthAnchor.constraint(equalToConstant: 260),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    var titleText: String { title.stringValue }
    var detailText: String { detail.stringValue }
    var hintText: String { hints.stringValue }

    func render(shelf: Shelf, measure: ShelfMeasure?, prompt: Prompt?) {
        urls = shelf.items.map { URL(fileURLWithPath: $0.path) }
        // Up to 8 icons, newest on top.
        let shown = shelf.items.suffix(8)
        icons.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for item in shown {
            let img = iconCache[item.path] ?? NSWorkspace.shared.icon(forFile: item.path)
            iconCache[item.path] = img
            let v = NSImageView(image: img)
            v.imageScaling = .scaleProportionallyUpOrDown
            v.widthAnchor.constraint(equalToConstant: 30).isActive = true
            v.heightAnchor.constraint(equalToConstant: 30).isActive = true
            icons.addArrangedSubview(v)
        }
        if iconCache.count > 200 { iconCache = iconCache.filter { k, _ in shelf.contains(k) } }
        progress.isHidden = true
        detail.textColor = .secondaryLabelColor
        switch prompt {
        case .confirm(let headline, let details, let keys)?:
            title.stringValue = headline
            let s = NSMutableAttributedString()
            for (i, (text, warn)) in details.enumerated() {
                if i > 0 { s.append(NSAttributedString(string: " · ", attributes: [.foregroundColor: NSColor.secondaryLabelColor])) }
                s.append(NSAttributedString(string: text, attributes: [
                    .foregroundColor: warn ? NSColor.systemOrange : NSColor.secondaryLabelColor,
                    .font: NSFont.systemFont(ofSize: 11, weight: warn ? .medium : .regular),
                ]))
            }
            detail.attributedStringValue = s
            hints.stringValue = keys
            hints.textColor = .labelColor
        case .running(let text, let fraction)?:
            title.stringValue = text
            detail.stringValue = ""
            progress.isHidden = false
            progress.isIndeterminate = fraction == nil
            if let fraction { progress.doubleValue = fraction } else { progress.startAnimation(nil) }
            hints.stringValue = L.runningKeys
            hints.textColor = .labelColor
        case .drop?:
            title.stringValue = L.shelfDropHere
            detail.stringValue = shelf.isEmpty ? "" : L.shelfTitle(shelf.count)
            hints.stringValue = ""
        case nil:
            var head = L.shelfTitle(shelf.count)
            if let m = measure { head += " · " + Fmt.bytes(m.bytes) } else { head += " · " + L.measuring }
            title.stringValue = head
            detail.stringValue = shelf.sources.prefix(4).map { s in
                "\(((s.folder as NSString).lastPathComponent).isEmpty ? "/" : (s.folder as NSString).lastPathComponent) \(s.count)"
            }.joined(separator: " · ") + (shelf.sources.count > 4 ? " …" : "")
            hints.stringValue = L.shelfHints
            hints.textColor = .secondaryLabelColor
        }
    }

    // MARK: Drag out (all shelved files at once)

    override func hitTest(_ point: NSPoint) -> NSView? {
        frame.contains(point) ? self : nil
    }

    override func mouseDragged(with event: NSEvent) {
        guard !urls.isEmpty else { return }
        let start = convert(event.locationInWindow, from: nil)
        let items: [NSDraggingItem] = urls.enumerated().map { i, url in
            let item = NSDraggingItem(pasteboardWriter: url as NSURL)
            let img = iconCache[url.path] ?? NSWorkspace.shared.icon(forFile: url.path)
            let o = CGFloat(min(i, 6)) * 6
            item.setDraggingFrame(NSRect(x: start.x - 16 + o, y: start.y - 16 - o, width: 32, height: 32), contents: img)
            return item
        }
        beginDraggingSession(with: items, event: event, source: self)
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .outsideApplication ? [.copy, .generic] : []
    }
}

/// Accepts files dropped from other apps (Finder, browsers…) onto the bottom of the window.
final class ShelfDropZone: NSView {
    var onHover: ((Bool) -> Void)?
    var onDrop: (([URL]) -> Void)?
    weak var ignoreSource: AnyObject?

    override init(frame: NSRect) {
        super.init(frame: frame)
        registerForDraggedTypes([.fileURL])
    }
    required init?(coder: NSCoder) { fatalError() }

    private func urls(_ info: NSDraggingInfo) -> [URL] {
        guard (info.draggingSource as AnyObject?) !== ignoreSource else { return [] }
        return info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard !urls(sender).isEmpty else { return [] }
        // We only record paths; accept whatever the source offers (browsers/Mail offer copy only).
        let offered = sender.draggingSourceOperationMask
        guard let op = [NSDragOperation.link, .copy, .generic].first(where: { offered.contains($0) }) else { return [] }
        onHover?(true)
        return op
    }
    override func draggingExited(_ sender: NSDraggingInfo?) { onHover?(false) }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let u = urls(sender)
        onHover?(false)
        guard !u.isEmpty else { return false }
        onDrop?(u)
        return true
    }
}
