import AppKit
import YAFCore

/// The `?` key guide: a card over the window listing every key, in as many columns as fit.
/// It takes no focus; the window controller routes keys to `handle(_:)` while it is up.
final class KeyGuideView: NSView {
    var onClose: (() -> Void)?
    private let card = CardView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let closeLabel = NSTextField(labelWithString: "")
    private let scroll = NSScrollView()
    private let document = FlippedView()
    private var columnStack = NSStackView()
    private var builtColumns = 0

    private static let pad: CGFloat = 22, headerHeight: CGFloat = 46, margin: CGFloat = 24

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.withAlphaComponent(0.28).cgColor
        titleLabel.font = .systemFont(ofSize: 15, weight: .semibold)
        closeLabel.font = .systemFont(ofSize: 11)
        closeLabel.textColor = .secondaryLabelColor
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = document
        addSubview(card)
        for v in [titleLabel, closeLabel, scroll] as [NSView] { card.addSubview(v) }
        NotificationCenter.default.addObserver(self, selector: #selector(languageChanged), name: L.didChange, object: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    @objc private func languageChanged() { builtColumns = 0; needsLayout = true }

    /// Keys while the guide is up: j/k (↓↑) and ⌃d/⌃u scroll; anything else closes it.
    func handle(_ key: KeyPress) {
        let page = scroll.contentView.bounds.height
        let control = key.modifiers.contains(.control), command = key.modifiers.contains(.command)
        switch (key.special, key.character) {
        case (.down?, _): scrollBy(48)
        case (.up?, _): scrollBy(-48)
        case (.pageDown?, _): scrollBy(page / 2)
        case (.pageUp?, _): scrollBy(-page / 2)
        case (nil, "j"?) where !command, (nil, "n"?) where control && !command: scrollBy(48)
        case (nil, "k"?) where !command, (nil, "p"?) where control && !command: scrollBy(-48)
        case (nil, "d"?) where control && !command: scrollBy(page / 2)
        case (nil, "u"?) where control && !command: scrollBy(-page / 2)
        default: onClose?()
        }
    }

    private func scrollBy(_ dy: CGFloat) {
        let clip = scroll.contentView
        let maxY = max(0, document.frame.height - clip.bounds.height)
        clip.scroll(to: NSPoint(x: 0, y: min(max(clip.bounds.origin.y + dy, 0), maxY)))
        scroll.reflectScrolledClipView(clip)
    }

    override func mouseDown(with event: NSEvent) { onClose?() }
    override func rightMouseDown(with event: NSEvent) { onClose?() }

    override func layout() {
        super.layout()
        let avail = NSSize(width: bounds.width - 2 * Self.margin, height: bounds.height - 2 * Self.margin)
        let columns = avail.width >= 940 ? 3 : avail.width >= 620 ? 2 : 1
        if columns != builtColumns { build(columns: columns) }
        let width = min(avail.width, CGFloat(columns) * 320 + 2 * Self.pad)
        let inner = width - 2 * Self.pad
        let content = columnStack.fittingSize.height
        let height = min(avail.height, Self.headerHeight + content + Self.pad)
        card.frame = NSRect(x: ((bounds.width - width) / 2).rounded(), y: ((bounds.height - height) / 2).rounded(), width: width, height: height)
        titleLabel.sizeToFit(); closeLabel.sizeToFit()
        titleLabel.setFrameOrigin(NSPoint(x: Self.pad, y: height - 16 - titleLabel.frame.height))
        closeLabel.setFrameOrigin(NSPoint(x: width - Self.pad - closeLabel.frame.width, y: height - 18 - closeLabel.frame.height))
        scroll.frame = NSRect(x: Self.pad, y: 0, width: inner, height: height - Self.headerHeight)
        document.frame = NSRect(x: 0, y: 0, width: inner, height: content + Self.pad)
        columnStack.frame = NSRect(x: 0, y: 0, width: inner, height: content)
    }

    private func build(columns: Int) {
        builtColumns = columns
        titleLabel.stringValue = L.guideTitle
        closeLabel.stringValue = L.guideClose
        columnStack.removeFromSuperview()
        columnStack = NSStackView(views: L.keyGuide.columns(columns).map(Self.column))
        columnStack.orientation = .horizontal
        columnStack.alignment = .top
        columnStack.distribution = .fillEqually
        columnStack.spacing = 28
        document.addSubview(columnStack)
    }

    private static func column(_ sections: [KeyGuide.Section]) -> NSView {
        var rows: [[NSView]] = [], titles: [Int] = []
        for s in sections {
            let title = NSTextField(labelWithString: s.title)
            title.font = .systemFont(ofSize: 11, weight: .semibold)
            title.textColor = .secondaryLabelColor
            titles.append(rows.count)
            rows.append([title, NSGridCell.emptyContentView])
            for e in s.entries {
                let keys = NSTextField(labelWithString: e.keys)
                keys.font = .monospacedSystemFont(ofSize: 12, weight: .medium)
                keys.textColor = Theme.accentInk
                let text = NSTextField(labelWithString: e.text)
                text.font = .systemFont(ofSize: 12)
                text.lineBreakMode = .byTruncatingTail
                text.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
                rows.append([keys, text])
            }
        }
        let grid = NSGridView(views: rows)
        grid.rowSpacing = 5
        grid.columnSpacing = 14
        grid.column(at: 0).xPlacement = .leading
        grid.column(at: 1).xPlacement = .leading
        grid.rowAlignment = .firstBaseline
        grid.setContentHuggingPriority(.required, for: .vertical) // a shorter column must not be stretched to the tallest
        for (n, i) in titles.enumerated() {
            grid.mergeCells(inHorizontalRange: NSRange(location: 0, length: 2), verticalRange: NSRange(location: i, length: 1))
            grid.row(at: i).bottomPadding = 3
            if n > 0 { grid.row(at: i).topPadding = 16 }
        }
        return grid
    }

    // Testing hooks
    var cardFrameForTesting: NSRect { layoutSubtreeIfNeeded(); return card.frame }
    var columnCountForTesting: Int { layoutSubtreeIfNeeded(); return builtColumns }
    var scrollOffsetForTesting: CGFloat { scroll.contentView.bounds.origin.y }
    var contentHeightForTesting: CGFloat { layoutSubtreeIfNeeded(); return document.frame.height }
    var visibleHeightForTesting: CGFloat { layoutSubtreeIfNeeded(); return scroll.frame.height }
    var labelsForTesting: [String] {
        layoutSubtreeIfNeeded()
        var out: [String] = []
        func walk(_ v: NSView) { if let t = v as? NSTextField { out.append(t.stringValue) }; v.subviews.forEach(walk) }
        walk(card)
        return out
    }

    private final class FlippedView: NSView { override var isFlipped: Bool { true } }

    /// Opaque so the keys stay readable over any list or preview.
    private final class CardView: NSView {
        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            layer?.cornerRadius = Theme.cardRadius
            layer?.cornerCurve = .continuous
            layer?.borderWidth = 1
            shadow = NSShadow()
            layer?.shadowOpacity = 0.35
            layer?.shadowRadius = 30
            layer?.shadowOffset = CGSize(width: 0, height: -8)
        }
        required init?(coder: NSCoder) { fatalError() }
        override var wantsUpdateLayer: Bool { true }
        override func updateLayer() {
            effectiveAppearance.performAsCurrentDrawingAppearance {
                layer?.backgroundColor = (Theme.background.blended(withFraction: 0.07, of: .white) ?? Theme.background).withAlphaComponent(0.97).cgColor
                layer?.borderColor = Theme.line.cgColor
            }
        }
        override func mouseDown(with event: NSEvent) {} // a click on the card does not close it
    }
}
