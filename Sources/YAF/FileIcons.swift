import AppKit
import UniformTypeIdentifiers
import YAFCore

/// List icons: SF Symbols per file type, tinted with the same kind colors as the
/// treemap/legend, so a column of files reads at a glance. Folders and apps keep
/// their familiar Finder icons.
@MainActor
enum FileIcons {
    private static var cache: [String: NSImage] = [:]
    private static var appCache: [String: NSImage] = [:]
    private static let maxAppIcons = 128

    /// Renders a potentially huge multi-resolution `.icns` icon down to a compact 16pt bitmap
    /// so browsing `/Applications` does not retain 1024px representations in memory.
    static func smallCopy(_ src: NSImage, pointSize: CGFloat = 16) -> NSImage {
        let size = NSSize(width: pointSize, height: pointSize)
        return NSImage(size: size, flipped: false) { rect in
            src.draw(in: rect)
            return true
        }
    }

    /// Extension → SF Symbol. Anything unlisted falls back to the symbol of its kind.
    static let symbolByExt: [String: String] = {
        var t: [String: String] = [:]
        func set(_ symbol: String, _ exts: [String]) { for e in exts { t[e] = symbol } }
        set("swift", ["swift"])
        set("terminal", ["sh", "zsh", "bash", "fish", "command"])
        set("curlybraces", ["json", "yaml", "yml", "toml", "plist", "xml", "jsonl"])
        set("tablecells", ["csv", "tsv", "xls", "xlsx", "numbers", "parquet"])
        set("cylinder", ["sqlite", "sqlite3", "db"])
        set("doc.plaintext", ["txt", "log"])
        set("doc.richtext", ["pdf", "rtf", "doc", "docx", "pages", "epub"])
        set("doc.text", ["md", "markdown"])
        set("rectangle.on.rectangle.angled", ["key", "ppt", "pptx"])
        set("globe", ["html", "htm"])
        set("paintbrush", ["css", "scss", "sass"])
        set("externaldrive", ["dmg", "iso", "img"])
        set("shippingbox", ["pkg"])
        set("textformat", ["ttf", "otf", "woff", "woff2"])
        set("lock", ["pem", "p12", "cer", "crt"])
        set("gearshape", ["conf", "cfg", "ini", "env"])
        return t
    }()

    static func symbol(for kind: FileKind) -> String {
        switch kind {
        case .code: "chevron.left.forwardslash.chevron.right"
        case .image: "photo"
        case .video: "film"
        case .audio: "waveform"
        case .document: "doc.text"
        case .archive: "doc.zipper"
        case .data: "cylinder.split.1x2"
        case .app: "app"
        case .other: "doc"
        }
    }

    static func icon(for item: FileItem) -> NSImage {
        if item.isDirectory && !item.isPackage { return cached("#folder") { smallCopy(NSWorkspace.shared.icon(for: .folder)) } }
        if item.isPackage && item.ext == "app" {
            if let hit = appCache[item.path] { return hit }
            if appCache.count >= maxAppIcons { appCache.removeAll() }
            let img = smallCopy(NSWorkspace.shared.icon(forFile: item.path))
            appCache[item.path] = img
            return img
        }
        if item.isSymlink { return cached("#symlink") { tinted("arrow.up.forward.square", .secondaryLabelColor) } }
        if item.isDataless { return cached("#dataless") { tinted("icloud.and.arrow.down", .secondaryLabelColor) } }
        let ext = item.ext
        return cached("ext:" + ext) {
            let kind = FileKind.classify(ext: ext, isPackage: item.isPackage)
            return tinted(symbolByExt[ext] ?? symbol(for: kind), kind.nsColor)
        }
    }

    private static func cached(_ key: String, _ make: () -> NSImage) -> NSImage {
        if let i = cache[key] { return i }
        let img = make()
        img.size = NSSize(width: 16, height: 16)
        cache[key] = img
        return img
    }

    static func tinted(_ name: String, _ color: NSColor) -> NSImage {
        let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .medium)
            .applying(NSImage.SymbolConfiguration(paletteColors: [color]))
        let base = NSImage(systemSymbolName: name, accessibilityDescription: nil)
            ?? NSImage(systemSymbolName: "doc", accessibilityDescription: nil)!
        return base.withSymbolConfiguration(config) ?? base
    }
}
