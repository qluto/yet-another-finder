import AppKit
import SwiftUI

/// Visual tokens shared with forge-neo-mobile (its DesignSystem.swift / desktop styles.css):
/// a deep backdrop with a faint accent wash, a brand accent instead of the system one,
/// and translucent "raise" surfaces edged with a hairline.
enum Theme {
    static let accent = NSColor(srgbRed: 0x6D / 255, green: 0x78 / 255, blue: 0xFF / 255, alpha: 1)
    static let accent2 = NSColor(srgbRed: 0xA0 / 255, green: 0x6A / 255, blue: 0xFA / 255, alpha: 1)

    private static func dynamic(dark: NSColor, light: NSColor) -> NSColor {
        NSColor(name: nil) { $0.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light }
    }
    static let background = dynamic(dark: NSColor(srgbRed: 0x0B / 255, green: 0x0B / 255, blue: 0x11 / 255, alpha: 1),
                                    light: NSColor(srgbRed: 0xF2 / 255, green: 0xF2 / 255, blue: 0xF7 / 255, alpha: 1))
    /// Raised surface (cards, grouped boxes).
    static let raise = dynamic(dark: NSColor(white: 1, alpha: 0.06),
                               light: NSColor(srgbRed: 20 / 255, green: 20 / 255, blue: 50 / 255, alpha: 0.055))
    /// Hairline edge of a surface.
    static let line = dynamic(dark: NSColor(white: 1, alpha: 0.09),
                              light: NSColor(srgbRed: 20 / 255, green: 20 / 255, blue: 50 / 255, alpha: 0.11))
    /// Accent used as text on the backdrop (the raw accent is too dark on #0b0b11).
    static let accentInk = dynamic(dark: NSColor(srgbRed: 0xAA / 255, green: 0xB1 / 255, blue: 0xFF / 255, alpha: 1),
                                   light: NSColor(srgbRed: 0x4A / 255, green: 0x55 / 255, blue: 0xE0 / 255, alpha: 1))

    static let cardRadius: CGFloat = 20
    static let controlRadius: CGFloat = 12
}

extension Color {
    static let themeAccent = Color(nsColor: Theme.accent)
    static let themeAccentInk = Color(nsColor: Theme.accentInk)
    static let themeRaise = Color(nsColor: Theme.raise)
    static let themeLine = Color(nsColor: Theme.line)
}

/// Window backdrop: the base color plus the accent wash from the top-leading corner, so the
/// glass bars have some color to pick up instead of flat black.
final class BackdropView: NSView {
    private let wash = CAGradientLayer()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        wash.startPoint = CGPoint(x: 0, y: 1) // top-leading (layer y is up)
        wash.endPoint = CGPoint(x: 1, y: 0)
        wash.locations = [0, 0.45, 0.75]
        layer?.addSublayer(wash)
    }
    required init?(coder: NSCoder) { fatalError() }

    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = Theme.background.cgColor
            wash.colors = [Theme.accent.withAlphaComponent(0.12).cgColor,
                           Theme.accent2.withAlphaComponent(0.05).cgColor,
                           NSColor.clear.cgColor]
        }
    }
    override func layout() {
        super.layout()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        wash.frame = bounds
        CATransaction.commit()
    }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// List row whose selection is a rounded accent-gradient pill (dimmed when the list isn't focused).
final class AccentRowView: NSTableRowView {
    override func drawSelection(in dirtyRect: NSRect) {
        let r = bounds.insetBy(dx: 6, dy: 1)
        let path = NSBezierPath(roundedRect: r, xRadius: 7, yRadius: 7)
        if isEmphasized {
            NSGradient(starting: Theme.accent, ending: Theme.accent2)?.draw(in: path, angle: 0)
        } else {
            Theme.accent.withAlphaComponent(0.28).setFill()
            path.fill()
        }
    }
}
