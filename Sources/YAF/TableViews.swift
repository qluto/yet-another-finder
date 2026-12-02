import AppKit
import Quartz
import UniformTypeIdentifiers
import YAFCore

/// Table that routes every key press to the controller first (so `/`, `j`, `k`
/// never hit type-select) and hosts the Quick Look panel for the responder chain.
final class KeyTableView: NSTableView {
    var keyHandler: ((NSEvent) -> Bool)?
    var copyHandler: (() -> Void)?
    weak var previewController: BrowserWindowController?

    /// Right-click: the controller builds the menu for the row under the pointer (-1 = empty space).
    var contextMenuProvider: ((Int) -> NSMenu?)?
    override func menu(for event: NSEvent) -> NSMenu? {
        contextMenuProvider?(row(at: convert(event.locationInWindow, from: nil))) ?? super.menu(for: event)
    }

    override func keyDown(with event: NSEvent) {
        if keyHandler?(event) == true { return }
        super.keyDown(with: event)
    }

    @objc func copy(_ sender: Any?) { copyHandler?() }
    /// Edit ▸ Undo (⌘Z) while the list has focus: undo the last paste.
    var undoHandler: (() -> Void)?
    @objc func undo(_ sender: Any?) { undoHandler?() }

    // Quick Look panel (QLPreviewPanelController informal protocol).
    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { true }
    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated {
            panel.dataSource = self
            panel.delegate = self
        }
    }
    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated {
            panel.dataSource = nil
            panel.delegate = nil
        }
    }
}

extension KeyTableView: @preconcurrency QLPreviewPanelDataSource, @preconcurrency QLPreviewPanelDelegate {
    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        previewController?.quickLookURL == nil ? 0 : 1
    }

    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        previewController?.quickLookURL as NSURL?
    }

    /// Keep j/k/arrows working while the panel is key.
    func previewPanel(_ panel: QLPreviewPanel!, handle event: NSEvent!) -> Bool {
        guard event.type == .keyDown else { return false }
        keyDown(with: event)
        return true
    }
}

enum KeyTranslation {
    static func keyPress(_ e: NSEvent) -> KeyPress? {
        var mods: KeyPress.Modifiers = []
        let f = e.modifierFlags
        if f.contains(.command) { mods.insert(.command) }
        if f.contains(.control) { mods.insert(.control) }
        if f.contains(.option) { mods.insert(.option) }
        if f.contains(.shift) { mods.insert(.shift) }
        let special: KeyPress.Special? = switch e.keyCode {
        case 126: .up
        case 125: .down
        case 123: .left
        case 124: .right
        case 36, 76: .enter
        case 53: .escape
        case 51: .backspace
        case 49: .space
        case 48: .tab
        case 116: .pageUp
        case 121: .pageDown
        case 115: .home
        case 119: .end
        case 120: .f2
        default: nil
        }
        if let special { return KeyPress(special: special, mods) }
        var chars = mods.contains(.command) || mods.contains(.control)
            ? e.charactersIgnoringModifiers?.lowercased()
            : e.characters
        // Caps Lock must not turn j/k into J/K (different commands); only Shift selects upper case.
        if f.contains(.capsLock) && !f.contains(.shift) { chars = chars?.lowercased() }
        guard let c = chars?.first else { return nil }
        return KeyPress(c, mods)
    }
}

enum DateFmt {
    private static let time: DateFormatter = { let f = DateFormatter(); f.dateFormat = "HH:mm"; return f }()
    private static let monthDay: DateFormatter = { let f = DateFormatter(); f.dateFormat = "M/d HH:mm"; return f }()
    private static let full: DateFormatter = { let f = DateFormatter(); f.dateFormat = "yyyy/MM/dd"; return f }()

    static func short(_ t: Int64) -> String {
        let d = Date(timeIntervalSince1970: TimeInterval(t))
        let cal = Calendar.current
        if cal.isDateInToday(d) { return L.today + " " + time.string(from: d) }
        if cal.isDate(d, equalTo: Date(), toGranularity: .year) { return monthDay.string(from: d) }
        return full.string(from: d)
    }
}

final class NameCell: NSTableCellView {
    private let icon = NSImageView()
    private let label = NSTextField(labelWithString: "")
    /// Accent bar on the leading edge: this item is on the shelf.
    private let shelfMark = NSView()

    init() {
        super.init(frame: .zero)
        identifier = .init("nameCell")
        shelfMark.wantsLayer = true
        shelfMark.layer?.backgroundColor = Theme.accent.cgColor
        shelfMark.layer?.cornerRadius = 1.5
        shelfMark.translatesAutoresizingMaskIntoConstraints = false
        shelfMark.isHidden = true
        addSubview(shelfMark)
        icon.translatesAutoresizingMaskIntoConstraints = false
        label.translatesAutoresizingMaskIntoConstraints = false
        label.lineBreakMode = .byTruncatingHead
        label.maximumNumberOfLines = 1
        label.usesSingleLineMode = true
        label.cell?.truncatesLastVisibleLine = true
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        addSubview(icon)
        addSubview(label)
        imageView = icon
        textField = label
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 16),
            icon.heightAnchor.constraint(equalToConstant: 16),
            label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 6),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            shelfMark.leadingAnchor.constraint(equalTo: leadingAnchor, constant: -2),
            shelfMark.widthAnchor.constraint(equalToConstant: 3),
            shelfMark.heightAnchor.constraint(equalToConstant: 16),
            shelfMark.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    var isShelvedForTesting: Bool { !shelfMark.isHidden }

    func configure(_ row: Row, searching: Bool, shelved: Bool = false) {
        shelfMark.isHidden = !shelved
        icon.image = FileIcons.icon(for: row.item)
        let font = NSFont.systemFont(ofSize: 13)
        let para = NSMutableParagraphStyle()
        para.lineBreakMode = .byTruncatingHead // keep the basename visible for deep paths
        let s = NSMutableAttributedString(string: row.display, attributes: [
            .font: font, .paragraphStyle: para, .foregroundColor: row.item.isHidden ? NSColor.secondaryLabelColor : NSColor.labelColor,
        ])
        if searching {
            // Dim the directory part, keep the basename prominent.
            if let slash = row.display.lastIndex(of: "/") {
                let dirLen = NSRange(row.display.startIndex...slash, in: row.display).length
                s.addAttribute(.foregroundColor, value: NSColor.secondaryLabelColor, range: NSRange(location: 0, length: dirLen))
            }
            let utf8 = row.display.utf8
            for r in row.highlights {
                guard r.upperBound <= utf8.count else { continue }
                let lo = utf8.index(utf8.startIndex, offsetBy: r.lowerBound)
                let hi = utf8.index(utf8.startIndex, offsetBy: r.upperBound)
                let ns = NSRange(lo..<hi, in: row.display)
                s.addAttributes([.foregroundColor: Theme.accentInk,
                                 .font: NSFont.systemFont(ofSize: 13, weight: .bold)], range: ns)
            }
        }
        label.attributedStringValue = s
        toolTip = row.item.path
    }
}

final class TextCell: NSTableCellView {
    private let label = NSTextField(labelWithString: "")

    @MainActor
    static func make(_ table: NSTableView, id: String, alignment: NSTextAlignment) -> TextCell {
        if let c = table.makeView(withIdentifier: .init(id), owner: nil) as? TextCell { return c }
        let c = TextCell()
        c.identifier = .init(id)
        c.label.alignment = alignment
        c.label.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        c.label.translatesAutoresizingMaskIntoConstraints = false
        c.addSubview(c.label)
        c.textField = c.label
        NSLayoutConstraint.activate([
            c.label.leadingAnchor.constraint(equalTo: c.leadingAnchor, constant: 2),
            c.label.trailingAnchor.constraint(equalTo: c.trailingAnchor, constant: -6),
            c.label.centerYAnchor.constraint(equalTo: c.centerYAnchor),
        ])
        return c
    }

    func set(_ text: String, color: NSColor) {
        label.stringValue = text
        label.textColor = color
    }
}
