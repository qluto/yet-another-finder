import AppKit
import Quartz
import SwiftUI
import YAFCore

/// Quick Look view that never steals keyboard focus from the list.
final class PassiveQLView: QLPreviewView {
    override var acceptsFirstResponder: Bool { false }
}

/// Rounded surface the preview sits on. It is content, not chrome, so it is a plain fill rather
/// than glass (glass belongs to the floating controls above the content).
final class PreviewCard: NSView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = Theme.cardRadius
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        layer?.borderWidth = 1
    }
    required init?(coder: NSCoder) { fatalError() }
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() { // re-resolved on every appearance change
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = Theme.raise.cgColor
            layer?.borderColor = Theme.line.cgColor
        }
    }
}

/// Right-hand pane: Quick Look for files, size/kind visualization for folders.
@MainActor
final class PreviewPane: NSView {
    /// What is shown lives inside this card, inset from the pane's edges.
    let card = PreviewCard()
    private var cardBottom: NSLayoutConstraint!
    /// Room left below the card for the floating bar at the bottom of the window.
    var bottomInset: CGFloat {
        get { -cardBottom.constant }
        set { cardBottom.constant = -newValue }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        card.translatesAutoresizingMaskIntoConstraints = false
        addSubview(card)
        cardBottom = card.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10)
        NSLayoutConstraint.activate([
            card.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            card.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            card.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            cardBottom,
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    enum Content: Equatable {
        case none
        case file(URL)
        case image(URL)    // still image on its own blurred backdrop
        case directory        // size mode (treemap)
        case overview(String) // folder overview (default)
        case tiles(String) // folder path
        case text(String)  // file path rendered by TextPreviewView
        case message(String)
    }

    let vizModel = VizModel()
    /// Quick Look deactivates a QLPreviewView once it leaves the view hierarchy, and setting an
    /// item on a deactivated view aborts the process. So a view lives for exactly one stretch on
    /// screen: created when file preview starts, closed and dropped when the pane switches away.
    private var ql: PassiveQLView?
    private var _vizHost: NSHostingView<VizView>?
    private var vizHost: NSHostingView<VizView> {
        if let h = _vizHost { return h }
        let h = NSHostingView(rootView: VizView(model: vizModel))
        // The pane's width belongs to the split view, not to whatever text the panel shows.
        h.sizingOptions = []
        _vizHost = h
        return h
    }
    private var _tileGrid: TileGridView?
    var tileGrid: TileGridView {
        if let v = _tileGrid { return v }
        let v = TileGridView(frame: bounds)
        _tileGrid = v
        return v
    }
    let overviewModel = OverviewModel()
    private var _overviewHost: NSHostingView<OverviewView>?
    private var overviewHost: NSHostingView<OverviewView> {
        if let h = _overviewHost { return h }
        let h = NSHostingView(rootView: OverviewView(model: overviewModel))
        h.sizingOptions = [] // never let content push the pane width
        _overviewHost = h
        return h
    }
    private var _textPreview: TextPreviewView?
    var textPreview: TextPreviewView {
        if let v = _textPreview { return v }
        let v = TextPreviewView(frame: bounds)
        v.onForceRender = onForceTextRender
        _textPreview = v
        return v
    }
    var onForceTextRender: (() -> Void)? {
        didSet { _textPreview?.onForceRender = onForceTextRender }
    }
    /// Images next to the one being shown, decoded ahead so j/k lands on a ready image.
    var imageNeighbors: [URL] = []
    private var _imagePreview: ImagePreviewView?
    var imagePreview: ImagePreviewView {
        if let v = _imagePreview { return v }
        let v = ImagePreviewView(frame: bounds)
        v.onFailure = { [weak self] url in // undecodable: let Quick Look try
            guard let self, self.content == .image(url) else { return }
            self.show(.file(url))
        }
        _imagePreview = v
        return v
    }
    private let messageLabel: NSTextField = {
        let l = NSTextField(wrappingLabelWithString: "")
        l.alignment = .center
        l.textColor = .secondaryLabelColor
        l.font = .systemFont(ofSize: 13)
        l.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return l
    }()
    private(set) var content: Content = .none

    func refreshLabelsIfLoaded() {
        _textPreview?.refreshLabels()
        _tileGrid?.updateHeader()
    }

    func teardown() {
        if let v = ql { v.close(); ql = nil }
        _imagePreview?.clearContent()
        _textPreview?.clearContent()
        _tileGrid?.clearContent()
        overviewModel.clear()
        vizModel.stats = nil
        imageNeighbors = []
        card.subviews.forEach { $0.removeFromSuperview() }
        content = .none
    }

    func show(_ new: Content) {
        guard new != content else { return }
        content = new
        let target: NSView
        switch new {
        case .file(let url):
            if let v = ql, v.superview === card {
                v.previewItem = url as NSURL
                return
            }
            let v = PassiveQLView(frame: card.bounds, style: .normal)!
            v.autostarts = true
            ql = v
            install(v)
            v.previewItem = url as NSURL // only after it is attached and active
            return
        case .image(let url):
            if imagePreview.superview !== card { install(imagePreview) }
            imagePreview.load(url, neighbors: imageNeighbors)
            return
        case .directory:
            target = vizHost
        case .tiles:
            target = tileGrid
        case .overview:
            target = overviewHost
        case .text:
            target = textPreview
        case .message(let s):
            messageLabel.stringValue = s
            target = messageLabel
        case .none:
            messageLabel.stringValue = ""
            target = messageLabel
        }
        if target.superview !== card { install(target) }
    }

    private func install(_ target: NSView) {
        if let v = ql, target !== v {
            v.close()
            ql = nil
        }
        // Drop heavy retained buffers from preview views that are no longer on screen.
        if let v = _imagePreview, target !== v { v.clearContent(); imageNeighbors = [] }
        if let v = _textPreview, target !== v { v.clearContent() }
        if let v = _tileGrid, target !== v { v.clearContent() }
        if let v = _overviewHost, target !== v { overviewModel.clear() }
        if let v = _vizHost, target !== v { vizModel.stats = nil }
        card.subviews.forEach { $0.removeFromSuperview() }
        target.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(target)
        if target === messageLabel {
            NSLayoutConstraint.activate([
                target.centerYAnchor.constraint(equalTo: card.centerYAnchor),
                target.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 24),
                target.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -24),
            ])
        } else {
            NSLayoutConstraint.activate([
                target.topAnchor.constraint(equalTo: card.topAnchor),
                target.bottomAnchor.constraint(equalTo: card.bottomAnchor),
                target.leadingAnchor.constraint(equalTo: card.leadingAnchor),
                target.trailingAnchor.constraint(equalTo: card.trailingAnchor),
            ])
        }
    }
}
