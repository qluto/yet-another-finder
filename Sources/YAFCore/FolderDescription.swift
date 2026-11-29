import Foundation

/// "What does this folder say about itself?" — from a manifest (name + description) and the
/// opening of its README. Reads only whitelisted file names, at most 16 KB each, never
/// symlinks or cloud-only (dataless) files.
public struct FolderDescription: Sendable, Equatable {
    public var name: String?
    public var summary: String?
    /// First prose paragraph of the README, inline Markdown stripped.
    public var excerpt: String?
    /// The file the text came from (README.md, package.json, …).
    public var sources: [String]

    public var isEmpty: Bool { name == nil && summary == nil && excerpt == nil }

    static let readLimit = 16 * 1024
    static let manifests = ["package.json", "pyproject.toml", "Cargo.toml", "go.mod", "Package.swift"]

    public static func read(folder: String, entries: [FileItem]) -> FolderDescription? {
        var d = FolderDescription(name: nil, summary: nil, excerpt: nil, sources: [])
        let byName = Dictionary(entries.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
        for m in manifests {
            guard let item = byName[m], let text = readSmall(item) else { continue }
            let (n, s) = parseManifest(m, text)
            if n == nil && s == nil { continue }
            d.name = d.name ?? n
            d.summary = d.summary ?? s
            d.sources.append(m)
            break
        }
        if let readme = entries.first(where: { isReadme($0.name) }), let text = readSmall(readme) {
            let (title, para) = parseReadme(text)
            if d.name == nil { d.name = title }
            d.excerpt = para
            if title != nil || para != nil { d.sources.append(readme.name) }
        }
        return d.isEmpty ? nil : d
    }

    /// Cache key: changes when any README / manifest in the folder is added, removed or edited.
    public static func cacheKey(folder: String, entries: [FileItem]) -> String {
        let parts = entries.filter { manifests.contains($0.name) || isReadme($0.name) }
            .sorted { $0.name < $1.name }
            .map { "\($0.name):\($0.size):\($0.mtime)" }
        return folder + "|" + parts.joined(separator: ",")
    }

    static func isReadme(_ name: String) -> Bool {
        let n = name.lowercased()
        return n == "readme" || ["readme.md", "readme.markdown", "readme.txt", "readme.rst"].contains(n)
    }

    static func readSmall(_ item: FileItem) -> String? {
        guard !item.isDirectory, !item.isSymlink, !item.isDataless else { return nil }
        var st = stat()
        guard lstat(item.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG,
              (st.st_flags & UInt32(SF_DATALESS)) == 0,
              let fh = FileHandle(forReadingAtPath: item.path) else { return nil }
        defer { try? fh.close() }
        guard let data = try? fh.read(upToCount: readLimit), !data.contains(0) else { return nil }
        return String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
    }

    static func parseManifest(_ file: String, _ text: String) -> (String?, String?) {
        func clean(_ s: String?) -> String? {
            guard let s = s?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
            return s
        }
        switch file {
        case "package.json":
            guard let obj = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else { return (nil, nil) }
            return (clean(obj["name"] as? String), clean(obj["description"] as? String))
        case "pyproject.toml":
            return (clean(tomlValue(text, "name", sections: ["project", "tool.poetry"])),
                    clean(tomlValue(text, "description", sections: ["project", "tool.poetry"])))
        case "Cargo.toml":
            return (clean(tomlValue(text, "name", sections: ["package"])), clean(tomlValue(text, "description", sections: ["package"])))
        case "go.mod":
            let line = text.split(separator: "\n").first { $0.hasPrefix("module ") }
            return (clean(line.map { String($0.dropFirst("module ".count)) }), nil)
        case "Package.swift":
            return (clean(firstMatch(#"name:\s*"([^"]+)""#, in: text)), nil)
        default:
            return (nil, nil)
        }
    }

    /// Minimal TOML reader: `key = "value"` inside one of `sections`.
    static func tomlValue(_ text: String, _ key: String, sections: [String]) -> String? {
        var current = ""
        for raw in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") && line.hasSuffix("]") {
                current = String(line.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
                continue
            }
            guard sections.contains(current), line.hasPrefix(key) else { continue }
            let rest = line.dropFirst(key.count).trimmingCharacters(in: .whitespaces)
            guard rest.hasPrefix("=") else { continue }
            return firstMatch(#"^=\s*["']([^"']*)["']"#, in: rest)
        }
        return nil
    }

    static func firstMatch(_ pattern: String, in text: String) -> String? {
        guard let re = try? NSRegularExpression(pattern: pattern),
              let m = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              m.numberOfRanges > 1, let r = Range(m.range(at: 1), in: text) else { return nil }
        return String(text[r])
    }

    /// Title = first `# ` heading; excerpt = first prose paragraph (skips badges, images, HTML,
    /// code fences, tables, front matter), inline Markdown stripped, at most ~360 characters.
    static func parseReadme(_ text: String) -> (String?, String?) {
        var title: String?
        var para: [String] = []
        var inFence = false
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if lines.first?.trimmingCharacters(in: .whitespaces) == "---",
           let end = lines.dropFirst().firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "---" }) {
            lines.removeSubrange(0...end) // YAML front matter
        }
        for raw in lines {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("```") || line.hasPrefix("~~~") { inFence.toggle(); if !para.isEmpty { break }; continue }
            if inFence { continue }
            if line.isEmpty { if !para.isEmpty { break }; continue }
            if line.hasPrefix("#") {
                if title == nil, line.hasPrefix("# ") || line.hasPrefix("#\t") {
                    title = strip(String(line.drop(while: { $0 == "#" }))).trimmingCharacters(in: .whitespaces)
                }
                if !para.isEmpty { break }
                continue
            }
            if line.hasPrefix("[![") || line.hasPrefix("![") || line.hasPrefix("<") || line.hasPrefix("|")
                || line.hasPrefix("---") || line.hasPrefix("===") || line.hasPrefix("[//]") { if !para.isEmpty { break }; continue }
            para.append(line.hasPrefix(">") ? String(line.drop(while: { $0 == ">" || $0 == " " })) : line)
        }
        var excerpt = para.isEmpty ? nil : strip(para.joined(separator: " "))
        if let e = excerpt, e.count > 360 { excerpt = String(e.prefix(357)) + "…" }
        return (title?.isEmpty == true ? nil : title, excerpt)
    }

    static func strip(_ markdown: String) -> String {
        if let a = try? AttributedString(markdown: markdown, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)) {
            return String(a.characters)
        }
        return markdown
    }
}

/// Single-child chains: `src/` that only contains `main/` that only contains `java/` … shown as
/// one row (`src/main/java`). Stops at the first folder with anything else, or at `maxDepth`.
public enum FolderChain {
    public static func collapse(_ folder: String, includeHidden: Bool, maxDepth: Int = 6) -> [String] {
        var parts: [String] = []
        var path = folder
        for _ in 0..<maxDepth {
            let (items, err) = DirectoryListing.list(path, includeHidden: includeHidden)
            guard err == 0, items.count == 1, let only = items.first,
                  only.isDirectory, !only.isPackage, !only.isDataless, !only.isSymlink else { break }
            parts.append(only.name)
            path = only.path
        }
        return parts
    }
}
