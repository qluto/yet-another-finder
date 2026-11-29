import AppKit
import Quartz
import SwiftUI
import YAFCore

/// Quick Look view that never steals keyboard focus from the list.
final class PassiveQLView: QLPreviewView {
    override var acceptsFirstResponder: Bool { false }
}

/// Right-hand pane: Quick Look for files, size/kind visualization for folders.
@MainActor
final class PreviewPane: NSView {
    enum Content: Equatable {
        case none
        case file(URL)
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
    private lazy var vizHost: NSHostingView<VizView> = {
        let h = NSHostingView(rootView: VizView(model: vizModel))
        // The pane's width belongs to the split view, not to whatever text the panel shows.
        h.sizingOptions = []
        return h
    }()
    lazy var tileGrid = TileGridView(frame: bounds)
    let overviewModel = OverviewModel()
    private lazy var overviewHost: NSHostingView<OverviewView> = {
        let h = NSHostingView(rootView: OverviewView(model: overviewModel))
        h.sizingOptions = [] // never let content push the pane width
        return h
    }()
    lazy var textPreview = TextPreviewView(frame: bounds)
    private let messageLabel: NSTextField = {
        let l = NSTextField(wrappingLabelWithString: "")
        l.alignment = .center
        l.textColor = .secondaryLabelColor
        l.font = .systemFont(ofSize: 13)
        l.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return l
    }()
    private(set) var content: Content = .none

    func show(_ new: Content) {
        guard new != content else { return }
        content = new
        let target: NSView
        switch new {
        case .file(let url):
            if let v = ql, v.superview === self {
                v.previewItem = url as NSURL
                return
            }
            let v = PassiveQLView(frame: bounds, style: .normal)!
            v.autostarts = true
            ql = v
            install(v)
            v.previewItem = url as NSURL // only after it is attached and active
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
        if target.superview !== self { install(target) }
    }

    private func install(_ target: NSView) {
        if let v = ql, target !== v {
            v.close()
            ql = nil
        }
        subviews.forEach { $0.removeFromSuperview() }
        target.translatesAutoresizingMaskIntoConstraints = false
        addSubview(target)
        if target === messageLabel {
            NSLayoutConstraint.activate([
                target.centerYAnchor.constraint(equalTo: centerYAnchor),
                target.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 24),
                target.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -24),
            ])
        } else {
            NSLayoutConstraint.activate([
                target.topAnchor.constraint(equalTo: topAnchor),
                target.bottomAnchor.constraint(equalTo: bottomAnchor),
                target.leadingAnchor.constraint(equalTo: leadingAnchor),
                target.trailingAnchor.constraint(equalTo: trailingAnchor),
            ])
        }
    }
}
