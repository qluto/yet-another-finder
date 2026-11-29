import Foundation

/// Text loaded for preview, plus what is needed to decide how much rendering is safe.
public struct TextDocument: Sendable {
    public enum Format: Sendable, Equatable { case markdown, code(String), plain }

    public let text: String
    public let format: Format
    public let fileBytes: Int64
    /// Total line count when known (exact for files ≤ `countLimitBytes`), else nil.
    public let totalLines: Int?
    /// Only the head of the file was read.
    public let truncated: Bool
    public let longestLine: Int
    public let encodingName: String
    /// Some bytes were invalid in every candidate encoding and were replaced.
    public var lossy = false

    /// The first `lines` lines, capped at `bytes` (never splitting a UTF-8 sequence): what is shown
    /// as plain text when rendering is suppressed.
    public func head(lines: Int, bytes: Int) -> String {
        let data = TextLoader.cutAfterLines(Data(text.utf8), lines)
        let capped = data.count > bytes ? TextLoader.cutAfterLines(data.prefix(bytes), Int.max) : data
        return String(decoding: capped, as: UTF8.self)
    }

    /// Lines as an editor counts them: a trailing newline doesn't start another line.
    public static func lineCount(_ s: String) -> Int {
        let nl = s.utf8.reduce(into: 0) { if $1 == 10 { $0 += 1 } }
        return s.utf8.last == 10 || s.isEmpty ? max(nl, 1) : nl + 1
    }
}

/// How much to render. Thresholds come from measurements:
/// highlighting + layout stay interactive up to these sizes on an M-series Mac.
public struct RenderPolicy: Sendable {
    public var maxLines = 10_000
    public var maxBytes: Int64 = 1_500_000
    /// A single line longer than this makes text layout crawl (minified JS, base64 blobs).
    public var maxLineLength = 5_000
    /// When rendering is suppressed, show this many lines as plain text.
    public var headLines = 2_000

    public init() {}

    /// Why rendering was suppressed (worded by the UI in the current language, see `L.reason`).
    public enum Reason: Sendable, Equatable {
        case tooManyLines(total: Int, max: Int)
        case tooLarge(bytes: Int64)
        case longLine(chars: Int)
    }

    public enum Decision: Sendable, Equatable {
        case render
        case suppressed(Reason)
    }

    public func decide(_ doc: TextDocument, force: Bool) -> Decision {
        if force { return .render }
        if let total = doc.totalLines, total > maxLines { return .suppressed(.tooManyLines(total: total, max: maxLines)) }
        if doc.totalLines == nil || doc.fileBytes > maxBytes { return .suppressed(.tooLarge(bytes: doc.fileBytes)) }
        if doc.longestLine > maxLineLength { return .suppressed(.longLine(chars: doc.longestLine)) }
        return .render
    }
}

public enum TextLoader {
    /// Extensions rendered by the text viewer instead of Quick Look.
    public static func format(forExtension ext: String) -> TextDocument.Format? {
        let e = ext.lowercased()
        if e == "md" || e == "markdown" || e == "mdx" { return .markdown }
        if let spec = LanguageSpec.forExtension(e) { return .code(spec.name) }
        if ["txt", "log", "text", "csv", "tsv", "ini", "cfg", "conf", "env", "gitignore", "dockerignore", "properties",
            "lock", "srt", "vtt", "diff", "patch", ""].contains(e) { return .plain }
        return nil
    }

    public static let readLimitBytes = 2_000_000      // never read more than this for display
    public static let headLimitBytes = 256_000        // plain-text head shown when rendering is suppressed
    public static let countLimitBytes: Int64 = 64 << 20 // count all lines of files up to this size

    public enum Result: Sendable {
        case text(TextDocument)
        case binary
        case unreadable(Int32)
    }

    /// Reads at most `readLimitBytes`, detects binary data (NUL bytes) and the encoding
    /// (UTF-8, then Japanese legacy encodings), and counts lines without loading huge files.
    public static func load(path: String, format: TextDocument.Format) -> Result {
        guard let fh = FileHandle(forReadingAtPath: path) else { return .unreadable(errno) }
        defer { try? fh.close() }
        let size = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber)?.int64Value ?? 0
        let head = (try? fh.read(upToCount: readLimitBytes)) ?? Data()
        if head.prefix(8192).contains(0) { return .binary }
        let truncatedRead = Int64(head.count) < size

        var totalLines: Int?
        if !truncatedRead {
            totalLines = countLines(head)
        } else if size <= countLimitBytes {
            // Count the rest by streaming memchr over 1 MB blocks (no decoding, no big allocation).
            var count = countLines(head) - 1
            while let block = try? fh.read(upToCount: 1 << 20), !block.isEmpty { count += newlines(block) }
            totalLines = count + 1
        }

        let data = head
        let (text, encoding) = decode(data)
        let longest = longestLine(data)
        var doc = TextDocument(text: text, format: format, fileBytes: size, totalLines: totalLines,
                               truncated: data.count < Int(size), longestLine: longest,
                               encodingName: encoding == "UTF-8?" ? "UTF-8" : encoding)
        doc.lossy = encoding == "UTF-8?"
        return .text(doc)
    }

    static func newlines(_ d: Data) -> Int {
        d.withUnsafeBytes { raw -> Int in
            guard var p = raw.baseAddress else { return 0 }
            let end = p + raw.count
            var n = 0
            while p < end, let hit = memchr(p, 10, end - p) {
                n += 1
                p = UnsafeRawPointer(hit) + 1
            }
            return n
        }
    }

    static func countLines(_ d: Data) -> Int {
        let nl = newlines(d)
        return d.last == 10 || d.isEmpty ? max(nl, 1) : nl + 1
    }

    static func cutAfterLines(_ d: Data, _ lines: Int) -> Data {
        var seen = 0
        for (i, b) in d.enumerated() where b == 10 {
            seen += 1
            if seen == lines { return d.prefix(i + 1) }
        }
        // No line boundary within the limit: back off to a UTF-8 boundary.
        var end = d.count
        while end > 0, end > d.count - 4, (d[d.startIndex + end - 1] & 0xC0) == 0x80 { end -= 1 }
        if end > 0, d[d.startIndex + end - 1] >= 0xC0 { end -= 1 }
        return d.prefix(end)
    }

    static func longestLine(_ d: Data) -> Int {
        var longest = 0, cur = 0
        for b in d {
            if b == 10 { longest = max(longest, cur); cur = 0 } else { cur += 1 }
        }
        return max(longest, cur)
    }

    static func decode(_ d: Data) -> (String, String) {
        if let s = String(data: d, encoding: .utf8) { return (s, "UTF-8") }
        for (enc, name) in [(String.Encoding.shiftJIS, "Shift_JIS"), (.japaneseEUC, "EUC-JP"), (.iso2022JP, "ISO-2022-JP")] {
            if let s = String(data: d, encoding: enc) { return (s, name) }
        }
        return (String(decoding: d, as: UTF8.self), "UTF-8?")
    }
}
