import AppKit
import YAFCore

/// Builds the attributed text shown in the preview. Safe to call off the main thread
/// (only creates fonts/colors/attributed strings; nothing is attached to views).
enum TextStyler {
    nonisolated(unsafe) static let bodyFont = NSFont.systemFont(ofSize: 13)
    nonisolated(unsafe) static let monoFont = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
    static let codeBackground = NSColor.quaternaryLabelColor.withAlphaComponent(0.12)

    static func color(_ k: TokenKind) -> NSColor {
        switch k {
        case .keyword: .systemPink
        case .string: .systemRed
        case .comment: .secondaryLabelColor
        case .number: .systemPurple
        case .type: .systemTeal
        case .attribute: .systemOrange
        case .key: .systemBlue
        case .punctuation: .labelColor
        }
    }

    // MARK: Plain / code

    static func plain(_ text: String) -> NSAttributedString {
        NSAttributedString(string: text, attributes: [.font: monoFont, .foregroundColor: NSColor.labelColor])
    }

    static func code(_ text: String, language: LanguageSpec?) -> NSAttributedString {
        let s = NSMutableAttributedString(string: text, attributes: [.font: monoFont, .foregroundColor: NSColor.labelColor])
        if let language { highlight(s, range: NSRange(location: 0, length: (text as NSString).length), language: language) }
        return s
    }

    static func highlight(_ s: NSMutableAttributedString, range: NSRange, language: LanguageSpec) {
        let sub = (s.string as NSString).substring(with: range)
        s.beginEditing()
        for t in SyntaxHighlighter.tokenize(sub, language) {
            s.addAttribute(.foregroundColor, value: color(t.kind), range: NSRange(location: range.location + t.location, length: t.length))
        }
        s.endEditing()
    }

    // MARK: Markdown

    /// Renders Markdown with Foundation's parser (`.full` syntax gives block structure via
    /// PresentationIntent); we add the visual styling and fenced-code highlighting.
    static func markdown(_ source: String) -> NSAttributedString {
        guard let parsed = try? AttributedString(markdown: source, options: .init(
            allowsExtendedAttributes: true, interpretedSyntax: .full, failurePolicy: .returnPartiallyParsedIfPossible)) else {
            return plain(source)
        }
        let out = NSMutableAttributedString()
        var lastBlock: Int?
        var lastCell: Int?
        var codeBlocks: [(NSRange, LanguageSpec?)] = []
        var listItemsSeen = Set<Int>()
        // Tables: per table, its output range and the widest cell per column (for tab stops).
        var tableRanges: [Int: NSRange] = [:]
        var tableWidths: [Int: [Int: CGFloat]] = [:]
        var cellText: [String: NSMutableAttributedString] = [:] // "table|row|col" → accumulated cell

        for run in parsed.runs {
            var text = String(parsed[run.range].characters)
            let intent = run.presentationIntent
            let comps = intent?.components ?? []
            // Block identity: a table row groups its cells; otherwise the innermost block.
            let row = comps.first { if case .tableRow = $0.kind { return true }; if case .tableHeaderRow = $0.kind { return true }; return false }
            let block = row?.identity ?? comps.first?.identity
            if let lastBlock, block != lastBlock {
                out.append(NSAttributedString(string: "\n"))
            }
            if let cell = comps.first(where: { if case .tableCell = $0.kind { return true }; return false }) {
                if block == lastBlock, let lastCell, cell.identity != lastCell { out.append(NSAttributedString(string: "\t")) }
                lastCell = cell.identity
            } else {
                lastCell = nil
            }

            var attrs: [NSAttributedString.Key: Any] = [.font: bodyFont, .foregroundColor: NSColor.labelColor]
            let para = NSMutableParagraphStyle()
            para.paragraphSpacing = 6
            para.lineSpacing = 2
            var listDepth = 0
            var isCode = false
            var language: LanguageSpec?
            var bulletPrefix: String?

            for c in comps {
                switch c.kind {
                case .header(let level):
                    let sizes: [CGFloat] = [22, 18, 15, 14, 13, 13]
                    attrs[.font] = NSFont.systemFont(ofSize: sizes[min(level, 6) - 1], weight: level <= 2 ? .bold : .semibold)
                    para.paragraphSpacingBefore = level <= 2 ? 12 : 8
                    para.paragraphSpacing = 6
                case .codeBlock(let hint):
                    isCode = true
                    language = hint.flatMap(LanguageSpec.forFenceInfo)
                    attrs[.font] = monoFont
                    attrs[.backgroundColor] = codeBackground
                    para.paragraphSpacing = 0
                case .blockQuote:
                    attrs[.foregroundColor] = NSColor.secondaryLabelColor
                    para.headIndent += 14
                    para.firstLineHeadIndent += 14
                case .unorderedList, .orderedList:
                    listDepth += 1
                case .listItem(let ordinal):
                    // Prefix the bullet/number once, at the item's first run.
                    if !listItemsSeen.contains(c.identity) {
                        listItemsSeen.insert(c.identity)
                        let ordered = comps.contains { if case .orderedList = $0.kind { return true }; return false }
                        bulletPrefix = ordered ? "\(ordinal). " : "• " 
                    }
                case .thematicBreak:
                    text = String(repeating: "─", count: 24)
                    attrs[.foregroundColor] = NSColor.tertiaryLabelColor
                case .tableHeaderRow:
                    attrs[.font] = NSFont.systemFont(ofSize: 13, weight: .semibold)
                case .table:
                    para.paragraphSpacing = 2
                default:
                    break
                }
            }
            if listDepth > 0 {
                let indent = CGFloat(listDepth) * 18
                para.headIndent = indent + 12
                para.firstLineHeadIndent = indent
                para.paragraphSpacing = 2
            }
            if !isCode, let inline = run.inlinePresentationIntent {
                let base = attrs[.font] as? NSFont ?? bodyFont
                var traits: NSFontDescriptor.SymbolicTraits = []
                if inline.contains(.stronglyEmphasized) { traits.insert(.bold) }
                if inline.contains(.emphasized) { traits.insert(.italic) }
                if !traits.isEmpty {
                    attrs[.font] = NSFont(descriptor: base.fontDescriptor.withSymbolicTraits(base.fontDescriptor.symbolicTraits.union(traits)),
                                          size: base.pointSize) ?? base
                }
                if inline.contains(.code) {
                    attrs[.font] = NSFont.monospacedSystemFont(ofSize: base.pointSize - 1, weight: .regular)
                    attrs[.backgroundColor] = codeBackground
                }
                if inline.contains(.strikethrough) { attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            }
            if let link = run.link {
                attrs[.link] = link
                attrs[.foregroundColor] = NSColor.linkColor
            }
            if let img = run.imageURL {
                text = "🖼 " + (text.isEmpty ? img.lastPathComponent : text)
                attrs[.foregroundColor] = NSColor.secondaryLabelColor
            }
            attrs[.paragraphStyle] = para
            let start = out.length
            if let bulletPrefix {
                // The bullet always uses body styling, even when the item starts with inline code.
                out.append(NSAttributedString(string: bulletPrefix, attributes: [.font: bodyFont, .foregroundColor: NSColor.secondaryLabelColor,
                                                                                 .paragraphStyle: para]))
            }
            let piece = NSAttributedString(string: text, attributes: attrs)
            out.append(piece)
            if isCode { codeBlocks.append((NSRange(location: start, length: out.length - start), language)) }
            if let table = comps.first(where: { if case .table = $0.kind { return true }; return false }),
               let cell = comps.first(where: { if case .tableCell = $0.kind { return true }; return false }),
               case .tableCell(let col) = cell.kind {
                let r = NSRange(location: start, length: out.length - start)
                tableRanges[table.identity] = tableRanges[table.identity].map { NSUnionRange($0, r) } ?? r
                let key = "\(table.identity)|\(block ?? 0)|\(col)"
                let acc = cellText[key] ?? NSMutableAttributedString()
                acc.append(piece)
                cellText[key] = acc
                let w = acc.size().width
                tableWidths[table.identity, default: [:]][col] = max(tableWidths[table.identity]?[col] ?? 0, w)
            }
            lastBlock = block
        }
        for (range, lang) in codeBlocks {
            if let lang { highlight(out, range: range, language: lang) }
        }
        // Column positions from the widest cell of each column (capped so one long cell
        // can't push the table off screen; longer cells wrap).
        for (table, range) in tableRanges {
            let widths = tableWidths[table] ?? [:]
            var x: CGFloat = 0
            var stops: [NSTextTab] = []
            for col in 0..<max(widths.count - 1, 0) {
                x += min(widths[col] ?? 80, 280) + 28
                stops.append(NSTextTab(textAlignment: .left, location: x))
            }
            out.enumerateAttribute(.paragraphStyle, in: range) { value, r, _ in
                let p = (value as? NSParagraphStyle)?.mutableCopy() as? NSMutableParagraphStyle ?? NSMutableParagraphStyle()
                p.tabStops = stops
                p.headIndent = stops.last?.location ?? 0 // wrapped text continues under the last column
                out.addAttribute(.paragraphStyle, value: p, range: r)
            }
        }
        return out
    }
}
