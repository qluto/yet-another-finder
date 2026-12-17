import AppKit
import YAFCore

/// Rendered preview for Markdown / source code / plain text. Loading, decoding and styling
/// run off the main thread; a newer request cancels older ones. Large files are shown as a
/// plain-text head with a notice instead of being rendered (press `r` or the button to force).
@MainActor
final class TextPreviewView: NSView {
    private final class Box: @unchecked Sendable { let value: NSAttributedString; init(_ v: NSAttributedString) { value = v } }

    private let info = NSTextField(labelWithString: "")
    private let banner = NSStackView()
    private let bannerLabel = NSTextField(wrappingLabelWithString: "")
    private let renderButton = NSButton(title: L.renderAnyway, target: nil, action: nil)
    private let scroll = NSScrollView()
    private let textView: NSTextView
    private let queue = DispatchQueue(label: "yaf.text", qos: .userInitiated)
    private var generation = 0
    private(set) var currentPath: String?
    var onForceRender: (() -> Void)?

    /// Timings of the last load (self-test / tuning).
    private(set) var lastTimings: (load: Double, style: Double, apply: Double) = (0, 0, 0)
    private(set) var lastDecision: RenderPolicy.Decision?
    private(set) var isLoading = false

    override init(frame: NSRect) {
        textView = NSTextView(usingTextLayoutManager: true) // TextKit 2: lays out only what is visible
        super.init(frame: frame)
        textView.isEditable = false
        textView.isSelectable = false // keep keyboard focus on the file list
        textView.drawsBackground = false
        textView.textContainerInset = NSSize(width: 14, height: 10)
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        scroll.documentView = textView
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.autohidesScrollers = true

        info.font = .systemFont(ofSize: 11)
        info.textColor = .secondaryLabelColor
        info.lineBreakMode = .byTruncatingTail
        info.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        bannerLabel.font = .systemFont(ofSize: 12)
        bannerLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        renderButton.bezelStyle = .rounded
        renderButton.controlSize = .small
        renderButton.target = self
        renderButton.action = #selector(forceRender)
        renderButton.refusesFirstResponder = true
        let icon = NSImageView(image: NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: L.warning)!)
        icon.contentTintColor = .systemOrange
        banner.setViews([icon, bannerLabel, renderButton], in: .leading)
        banner.orientation = .horizontal
        banner.spacing = 8
        banner.edgeInsets = NSEdgeInsets(top: 8, left: 12, bottom: 8, right: 12)
        banner.wantsLayer = true
        banner.layer?.backgroundColor = NSColor.systemOrange.withAlphaComponent(0.12).cgColor
        banner.isHidden = true

        let stack = NSStackView(views: [info, banner, scroll])
        stack.orientation = .vertical
        stack.spacing = 6
        stack.alignment = .leading
        stack.edgeInsets = NSEdgeInsets(top: 10, left: 0, bottom: 0, right: 0)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            info.leadingAnchor.constraint(equalTo: stack.leadingAnchor, constant: 14),
            info.trailingAnchor.constraint(lessThanOrEqualTo: stack.trailingAnchor, constant: -14),
            banner.leadingAnchor.constraint(equalTo: stack.leadingAnchor),
            banner.trailingAnchor.constraint(equalTo: stack.trailingAnchor),
            scroll.leadingAnchor.constraint(equalTo: stack.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: stack.trailingAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    @objc private func forceRender() { onForceRender?() }

    /// Can this item be shown here (instead of Quick Look)?
    static func format(for item: FileItem) -> TextDocument.Format? {
        guard !item.isDirectory, !item.isDataless else { return nil }
        return TextLoader.format(forExtension: item.ext)
    }

    func load(path: String, format: TextDocument.Format, force: Bool, policy: RenderPolicy = RenderPolicy(),
              completion: (@MainActor (Bool) -> Void)? = nil) {
        generation += 1
        let gen = generation
        currentPath = path
        isLoading = true
        shown = nil
        textView.textStorage?.setAttributedString(NSAttributedString())
        banner.isHidden = true
        info.stringValue = L.loading
        queue.async { [weak self] in
            let t0 = Date()
            let result = TextLoader.load(path: path, format: format)
            let t1 = Date()
            var styled: Box?
            var decision: RenderPolicy.Decision?
            var doc: TextDocument?
            if case .text(let d) = result {
                doc = d
                let dec = policy.decide(d, force: force)
                decision = dec
                switch (dec, d.format) {
                case (.render, .markdown): styled = Box(TextStyler.markdown(d.text))
                case (.render, .code(let name)):
                    styled = Box(TextStyler.code(d.text, language: LanguageSpec.forExtension((path as NSString).pathExtension)
                                                  ?? LanguageSpec.forFenceInfo(name.lowercased())))
                case (.render, .plain): styled = Box(TextStyler.plain(d.text))
                case (.suppressed, _):
                    // Only a bounded head, unstyled: cheap no matter how large the file is.
                    styled = Box(TextStyler.plain(d.head(lines: policy.headLines, bytes: TextLoader.headLimitBytes)))
                }
            }
            let t2 = Date()
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.generation == gen else { return } // superseded
                    let t3 = Date()
                    self.apply(result: result, doc: doc, decision: decision, styled: styled?.value)
                    self.lastTimings = (t1.timeIntervalSince(t0), t2.timeIntervalSince(t1), Date().timeIntervalSince(t3))
                    self.lastDecision = decision
                    self.isLoading = false
                    completion?(true)
                }
            }
        }
    }

    private var shown: (result: TextLoader.Result, doc: TextDocument?, decision: RenderPolicy.Decision?, shownLines: Int)?

    private func apply(result: TextLoader.Result, doc: TextDocument?, decision: RenderPolicy.Decision?, styled: NSAttributedString?) {
        shown = (result, doc, decision, styled.map { TextDocument.lineCount($0.string) } ?? 0)
        refreshLabels()
        guard let styled else { return }
        // Always wrap: with an unbounded container TextKit must lay out every line to find the
        // widest one (measured ~22 ms per 1,000 lines on the main thread); wrapping lays out only
        // the visible region (10,000 lines: 224 ms → 16 ms).
        textView.textStorage?.setAttributedString(styled)
        textView.scroll(.zero)
    }

    /// Info line, notice and button in the current language (also called on language change,
    /// without re-rendering the text).
    func refreshLabels() {
        renderButton.title = L.renderAnyway
        guard let shown else { return }
        switch shown.result {
        case .binary:
            info.stringValue = L.binaryNotShown
            banner.isHidden = true
            return
        case .unreadable(let e):
            info.stringValue = L.cannotRead(String(cString: strerror(e)))
            banner.isHidden = true
            return
        case .text:
            break
        }
        guard let doc = shown.doc else { return }
        let kind: String
        switch doc.format {
        case .markdown: kind = "Markdown"
        case .code(let name): kind = name
        case .plain: kind = L.plainText
        }
        let lines = doc.totalLines.map(L.lines) ?? L.linesUnknown
        info.stringValue = "\(kind) · \(lines) · \(Fmt.bytes(doc.fileBytes)) · \(doc.encodingName)" + (doc.lossy ? L.lossySuffix : "")
        if case .suppressed(let reason)? = shown.decision {
            bannerLabel.stringValue = L.suppressedBanner(reason, shownLines: shown.shownLines)
            banner.isHidden = false
        } else {
            banner.isHidden = true
        }
    }

    func clearContent() {
        generation += 1
        currentPath = nil
        isLoading = false
        shown = nil
        textView.textStorage?.setAttributedString(NSAttributedString())
        banner.isHidden = true
        info.stringValue = ""
    }

    func scroll(pages: CGFloat) { scroll.scroll(pages: pages) }
    var scrollOffset: CGFloat { scroll.scrollOffset }

    // Self-test hooks
    var bannerVisible: Bool { !banner.isHidden }
    var infoText: String { info.stringValue }
    var renderedLength: Int { textView.textStorage?.length ?? 0 }
}
