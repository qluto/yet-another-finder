import Charts
import SwiftUI
import YAFCore

@Observable @MainActor
final class VizModel {
    var title = ""
    var stats: DirectoryStats?
    var indexedEntries = 0
    /// Bumped on language change so SwiftUI re-reads the localized strings.
    var languageTick = 0
}

extension FileKind {
    var label: String { L.kind(self) }

    /// Single source of truth for kind colors (list icons, treemap, legend).
    var nsColor: NSColor {
        switch self {
        case .code: NSColor(red: 0.25, green: 0.52, blue: 0.96, alpha: 1)
        case .image: NSColor(red: 0.62, green: 0.36, blue: 0.90, alpha: 1)
        case .video: NSColor(red: 0.93, green: 0.33, blue: 0.53, alpha: 1)
        case .audio: NSColor(red: 0.96, green: 0.58, blue: 0.20, alpha: 1)
        case .document: NSColor(red: 0.16, green: 0.68, blue: 0.62, alpha: 1)
        case .archive: NSColor(red: 0.64, green: 0.48, blue: 0.33, alpha: 1)
        case .data: NSColor(red: 0.45, green: 0.62, blue: 0.35, alpha: 1)
        case .app: NSColor(red: 0.36, green: 0.40, blue: 0.86, alpha: 1)
        case .other: NSColor(white: 0.55, alpha: 1)
        }
    }

    var color: Color { Color(nsColor: nsColor) }
}

enum Fmt {
    static func bytes(_ b: Int64) -> String { b.formatted(.byteCount(style: .file).locale(L.locale)) }
    static func count(_ n: Int) -> String { n.formatted(.number.locale(L.locale)) }
    static func relative(_ t: Int64) -> String {
        Date(timeIntervalSince1970: TimeInterval(t)).formatted(.relative(presentation: .named).locale(L.locale))
    }
}

struct VizView: View {
    let model: VizModel

    var body: some View {
        let _ = model.languageTick // re-render when the language changes
        return VStack(alignment: .leading, spacing: 14) {
            header
            if let s = model.stats {
                if s.totalBytes > 0 {
                    TreemapView(children: Array(s.children.filter { $0.bytes > 0 }.prefix(80)))
                        .frame(maxWidth: .infinity, minHeight: 200, maxHeight: .infinity)
                    KindBar(kinds: s.kinds, total: s.totalBytes)
                } else {
                    Text(s.fileCount == 0 ? L.emptyFolder : L.noSizedFiles).foregroundStyle(.secondary).frame(maxWidth: .infinity, minHeight: 120)
                }
                RecentList(recent: s.recent)
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        // Child views (legend, recent list) have unchanged inputs on a language switch, so SwiftUI
        // would reuse them; a new identity forces the whole panel to re-render in the new language.
        .id(model.languageTick)
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(model.title).font(.title3.weight(.semibold)).lineLimit(1).truncationMode(.middle)
            if let s = model.stats {
                HStack(spacing: 12) {
                    Label(Fmt.bytes(s.totalBytes), systemImage: "internaldrive")
                    Label(L.files(s.fileCount), systemImage: "doc")
                    Label(L.folders(s.dirCount), systemImage: "folder")
                    if !s.complete {
                        Label(L.aggregating, systemImage: "hourglass").foregroundStyle(.orange)
                    }
                }
                .font(.callout.monospacedDigit())
                .foregroundStyle(.secondary)
                Text(L.indexedOnlyNote)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
    }
}

struct TreemapView: View {
    let children: [DirectoryStats.Child]

    var body: some View {
        Canvas { ctx, size in
            let rect = CGRect(origin: .zero, size: size)
            let rects = Treemap.layout(children.map { Double($0.bytes) }, in: rect)
            for (child, r) in zip(children, rects) {
                let cell = r.insetBy(dx: 1, dy: 1)
                guard cell.width > 1, cell.height > 1 else { continue }
                let path = Path(roundedRect: cell, cornerRadius: min(5, cell.width / 4, cell.height / 4))
                let base = child.dominantKind.color
                ctx.fill(path, with: .linearGradient(
                    Gradient(colors: [base.opacity(child.isDirectory ? 0.95 : 0.75), base.opacity(child.isDirectory ? 0.70 : 0.50)]),
                    startPoint: CGPoint(x: cell.minX, y: cell.minY), endPoint: CGPoint(x: cell.maxX, y: cell.maxY)))
                if cell.width > 56 && cell.height > 30 {
                    let name = Text((child.isDirectory ? "▸ " : "") + child.name).font(.system(size: 11, weight: .semibold)).foregroundStyle(.white)
                    let size = Text(Fmt.bytes(child.bytes)).font(.system(size: 10).monospacedDigit()).foregroundStyle(.white.opacity(0.85))
                    ctx.draw(name, in: CGRect(x: cell.minX + 6, y: cell.minY + 4, width: cell.width - 12, height: 14))
                    ctx.draw(size, in: CGRect(x: cell.minX + 6, y: cell.minY + 18, width: cell.width - 12, height: 13))
                }
            }
        }
        .accessibilityLabel(L.treemapLabel)
    }
}

struct KindBar: View {
    let kinds: [DirectoryStats.KindTotal]
    let total: Int64

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Chart(kinds) { k in
                BarMark(x: .value(L.sizeAxis, k.bytes), y: .value("", "all"))
                    .foregroundStyle(k.kind.color)
            }
            .chartXAxis(.hidden)
            .chartYAxis(.hidden)
            .chartLegend(.hidden)
            .frame(height: 16)
            .clipShape(RoundedRectangle(cornerRadius: 4))
            FlowLegend(kinds: kinds.prefix(6).map { $0 }, total: total)
        }
    }
}

struct FlowLegend: View {
    let kinds: [DirectoryStats.KindTotal]
    let total: Int64

    var body: some View {
        HStack(spacing: 12) {
            ForEach(kinds) { k in
                HStack(spacing: 4) {
                    Circle().fill(k.kind.color).frame(width: 8, height: 8)
                    Text(k.kind.label)
                    Text("\(Int((Double(k.bytes) / Double(max(total, 1)) * 100).rounded()))%").foregroundStyle(.secondary)
                }
            }
        }
        .font(.caption.monospacedDigit())
    }
}

struct RecentList: View {
    let recent: [DirectoryStats.Recent]

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(L.recentFiles).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            ForEach(recent) { r in
                HStack {
                    Text(r.path).lineLimit(1).truncationMode(.head)
                    Spacer(minLength: 8)
                    Text(Fmt.relative(r.mtime)).foregroundStyle(.secondary)
                }
                .font(.caption.monospacedDigit())
            }
        }
    }
}
