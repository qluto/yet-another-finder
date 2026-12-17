import SwiftUI
import YAFCore

/// Folder overview (default for non-photo folders): "what is this folder?" at a glance and a
/// preview of what `l` would show. Stage 1 (listing) fills A+B instantly; stage 2 (index stats,
/// git branch) fills counts, composition and recent changes. Blocks have fixed heights so
/// nothing jumps while the cursor moves.
@Observable @MainActor
final class OverviewModel {
    enum State { case normal, cloudOnly, noAccess }
    var title = ""
    var state = State.normal
    var profile: FolderProfile?
    var branch: String?
    var children: [FileItem] = []
    var showChildren = true
    var stats: DirectoryStats?
    var childInfo: [String: DirectoryStats.Child] = [:]
    var folderMTime: Int64 = 0
    /// Stage 3 (after the cursor rests): manifest name/summary + README opening.
    var description: FolderDescription?
    /// Stage 2, per visible child folder: badges and a collapsed single-child chain.
    var childExtras: [String: ChildExtra] = [:]
    var languageTick = 0

    struct ChildExtra: Equatable {
        var badges: [FolderProfile.Badge]
        var chain: [String]
    }

    func clear() {
        profile = nil
        branch = nil
        children = []
        stats = nil
        childInfo = [:]
        description = nil
        childExtras = [:]
    }
}

struct OverviewView: View {
    let model: OverviewModel
    static let rowHeight: CGFloat = 21
    static let maxChildRows = 12

    var body: some View {
        let _ = model.languageTick
        return VStack(alignment: .leading, spacing: 14) {
            header
            switch model.state {
            case .cloudOnly: message(L.cloudOnlyFolder, symbol: "icloud")
            case .noAccess: message(L.noAccess, symbol: "lock")
            case .normal:
                if model.profile?.shape == .empty {
                    message(L.emptyFolder, symbol: "folder")
                } else {
                    if model.showChildren { children }
                    composition
                    recent
                    if let d = model.description { describe(d) }
                    sizeMap
                }
            }
            Spacer(minLength: 0)
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .id(model.languageTick)
    }

    // A: identity
    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(model.title).font(.title3.weight(.semibold)).lineLimit(1).truncationMode(.middle)
            HStack(spacing: 6) {
                ForEach(model.profile?.badges ?? [], id: \.self) { b in
                    badge(b == .git ? (model.branch.map { "git: \($0)" } ?? "git") : L.badge(b))
                }
                Spacer(minLength: 8)
                Text(L.updated(Fmt.relative(updated))).foregroundStyle(.secondary)
            }
            .font(.callout)
            .frame(height: 20)
            HStack(spacing: 6) {
                if let p = model.profile { Text(L.overviewCounts(folders: p.folders, files: p.files)) }
                if let s = model.stats, s.complete {
                    Text(L.below(s.fileCount, Fmt.bytes(s.totalBytes))).foregroundStyle(.secondary)
                } else if let s = model.stats, s.fileCount > 0 {
                    Text(L.belowPartial(s.fileCount)).foregroundStyle(.tertiary)
                } else if model.state == .normal {
                    Text(L.belowCounting).foregroundStyle(.tertiary)
                }
            }
            .font(.callout.monospacedDigit())
        }
    }

    private var updated: Int64 { max(model.folderMTime, model.stats?.recent.first?.mtime ?? 0) }

    private func badge(_ text: String) -> some View {
        Text(text)
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 7).padding(.vertical, 2)
            .background(Capsule().fill(Color.themeAccent.opacity(0.18)))
            .foregroundStyle(Color.themeAccentInk)
    }

    // B: what `l` would show, in the same order as the list
    private var children: some View {
        let rows = model.children.count > Self.maxChildRows ? Self.maxChildRows - 1 : model.children.count
        return VStack(alignment: .leading, spacing: 0) {
            ForEach(model.children.prefix(rows), id: \.path) { item in
                HStack(spacing: 6) {
                    Image(nsImage: FileIcons.icon(for: item)).resizable().frame(width: 14, height: 14)
                    name(item)
                    ForEach(model.childExtras[item.name]?.badges.prefix(2).map { $0 } ?? [], id: \.self) { b in
                        miniBadge(L.badge(b))
                    }
                    Spacer(minLength: 8)
                    Text(detail(item)).foregroundStyle(.secondary).monospacedDigit()
                    Text(Fmt.relative(mtime(item))).foregroundStyle(.tertiary).frame(width: 96, alignment: .trailing)
                }
                .font(.callout)
                .frame(height: Self.rowHeight)
            }
            if model.children.count > rows {
                Text(L.andMore(model.children.count - rows)).font(.callout).foregroundStyle(.secondary).frame(height: Self.rowHeight)
            }
        }
        .frame(height: CGFloat(min(model.children.count, Self.maxChildRows)) * Self.rowHeight, alignment: .top)
    }

    /// Child name; a single-child chain is shown as one path (`src/main/java/`).
    private func name(_ item: FileItem) -> some View {
        let isDir = item.isDirectory && !item.isPackage
        let chain = model.childExtras[item.name]?.chain ?? []
        let rest = Text(chain.isEmpty ? "" : chain.joined(separator: "/") + "/").foregroundStyle(.secondary)
        return Text("\(item.name + (isDir ? "/" : ""))\(rest)")
            .lineLimit(1).truncationMode(.middle)
    }

    private func miniBadge(_ text: String) -> some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 5).padding(.vertical, 1)
            .background(Capsule().fill(Color.themeAccent.opacity(0.15)))
            .foregroundStyle(Color.themeAccentInk)
            .lineLimit(1)
            .fixedSize()
    }

    // E: what the folder says about itself (README / manifest), read only after the cursor rests.
    private func describe(_ d: FolderDescription) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if let name = d.name { Text(name).font(.callout.weight(.semibold)).lineLimit(1) }
                if let summary = d.summary { Text(summary).font(.callout).foregroundStyle(.secondary).lineLimit(1) }
                Spacer(minLength: 6)
                Text(d.sources.joined(separator: " · ")).font(.caption2).foregroundStyle(.tertiary).lineLimit(1)
            }
            if let excerpt = d.excerpt {
                Text(excerpt).font(.callout).foregroundStyle(.secondary).lineLimit(4).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: Theme.controlRadius, style: .continuous).fill(Color.themeRaise)
            .stroke(Color.themeLine, lineWidth: 1))
    }

    private func detail(_ item: FileItem) -> String {
        if item.isDirectory && !item.isPackage {
            return model.childInfo[item.name].map { L.childFiles($0.files) } ?? ""
        }
        return Fmt.bytes(item.size)
    }

    private func mtime(_ item: FileItem) -> Int64 {
        if item.isDirectory, let c = model.childInfo[item.name], c.newest > 0 { return max(c.newest, item.mtime) }
        return item.mtime
    }

    // C: composition by file count (one thin bar + top 3)
    private var composition: some View {
        let kinds = (model.stats?.kinds ?? []).filter { $0.files > 0 }.sorted { $0.files > $1.files }
        let total = max(kinds.reduce(0) { $0 + $1.files }, 1)
        return VStack(alignment: .leading, spacing: 5) {
            GeometryReader { geo in
                HStack(spacing: 1) {
                    if kinds.isEmpty {
                        Rectangle().fill(Color.secondary.opacity(0.15))
                    } else {
                        ForEach(kinds) { k in
                            Rectangle().fill(k.kind.color)
                                .frame(width: max(2, geo.size.width * CGFloat(k.files) / CGFloat(total)))
                        }
                    }
                }
            }
            .frame(height: 6)
            .clipShape(RoundedRectangle(cornerRadius: 3))
            HStack(spacing: 10) {
                ForEach(kinds.prefix(3)) { k in
                    HStack(spacing: 4) {
                        Circle().fill(k.kind.color).frame(width: 7, height: 7)
                        Text("\(k.kind.label) \(Int((Double(k.files) / Double(total) * 100).rounded()))%")
                    }
                }
                if !kinds.isEmpty { Text(L.byCount).foregroundStyle(.tertiary) }
            }
            .font(.caption.monospacedDigit())
            .frame(height: 14)
        }
    }

    // D: where things are moving
    private var recent: some View {
        let limit = model.showChildren ? 4 : 8
        let items = Array((model.stats?.recent ?? []).prefix(limit))
        return VStack(alignment: .leading, spacing: 3) {
            Text(L.recentChanges).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            ForEach(items) { r in
                HStack {
                    Text(r.path).lineLimit(1).truncationMode(.head)
                    Spacer(minLength: 8)
                    Text(Fmt.relative(r.mtime)).foregroundStyle(.secondary)
                }
                .font(.caption.monospacedDigit())
                .frame(height: 16)
            }
            if model.stats?.complete == true && items.isEmpty {
                Text(L.noRecentFiles).font(.caption).foregroundStyle(.tertiary).frame(height: 16)
            }
        }
        .frame(height: 20 + CGFloat(limit) * 19, alignment: .top)
    }

    // Size, always visible but secondary: a compact treemap filling the space left at the bottom
    // (blocks above have fixed heights, so its frame doesn't move while the cursor moves).
    private var sizeMap: some View {
        let kids = Array((model.stats?.children ?? []).filter { $0.bytes > 0 }.prefix(40))
        return VStack(alignment: .leading, spacing: 5) {
            Text(L.sizeBreakdown(model.stats.map { Fmt.bytes($0.totalBytes) } ?? "…"))
                .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                .lineLimit(1).truncationMode(.tail)
            ZStack {
                RoundedRectangle(cornerRadius: 5).fill(Color.secondary.opacity(0.08))
                if !kids.isEmpty { TreemapView(children: kids) }
            }
            .frame(minHeight: 70, maxHeight: .infinity)
        }
        .frame(maxHeight: .infinity, alignment: .top)
    }

    private func message(_ text: String, symbol: String) -> some View {
        Label(text, systemImage: symbol)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, minHeight: 80, alignment: .leading)
    }
}
