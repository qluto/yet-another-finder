import AppKit

extension NSScrollView {
    /// Scrolls by a fraction of the visible height (negative = up), clamped to the document.
    func scroll(pages: CGFloat) {
        let clip = contentView
        guard let doc = documentView else { return }
        let maxY = max(0, doc.frame.height - clip.bounds.height)
        let y = min(max(0, clip.bounds.minY + clip.bounds.height * pages), maxY)
        clip.scroll(to: NSPoint(x: clip.bounds.minX, y: y))
        reflectScrolledClipView(clip)
    }

    var scrollOffset: CGFloat { contentView.bounds.minY }
}
