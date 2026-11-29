import Foundation

public enum TokenKind: Sendable, Equatable {
    case keyword, string, comment, number, type, attribute, key, punctuation
}

/// A highlighted span in UTF-16 offsets (directly usable as an NSRange).
public struct HighlightToken: Sendable, Equatable {
    public let location: Int
    public let length: Int
    public let kind: TokenKind
}

/// Lexer description for one language family. One pass, no regexes, no backtracking:
/// fast enough to color tens of thousands of lines and predictable on malformed input.
public struct LanguageSpec: Sendable {
    public let name: String
    var lineComments: [String] = []
    var blockComments: [(String, String)] = []
    var stringDelims: [String] = ["\"", "'"]  // longest first (e.g. """ before ")
    var keywords: Set<String> = []
    var capitalizedAreTypes = false
    var attributePrefix: Character? = nil      // @decorator / #[attr] / @Attribute
    var keysBeforeColon = false                 // JSON / YAML / TOML keys
    var backslashEscapes = true

    public static func forExtension(_ ext: String) -> LanguageSpec? {
        byExt[ext.lowercased()]
    }

    public static func forFenceInfo(_ info: String) -> LanguageSpec? {
        let k = info.split(separator: " ").first.map(String.init)?.lowercased() ?? ""
        return byExt[k] ?? byName[k]
    }

    static let python = LanguageSpec(name: "Python", lineComments: ["#"], stringDelims: ["\"\"\"", "'''", "\"", "'"],
        keywords: ["False", "None", "True", "and", "as", "assert", "async", "await", "break", "class", "continue", "def",
                   "del", "elif", "else", "except", "finally", "for", "from", "global", "if", "import", "in", "is",
                   "lambda", "match", "case", "nonlocal", "not", "or", "pass", "raise", "return", "try", "while", "with",
                   "yield", "self"], capitalizedAreTypes: true, attributePrefix: "@")
    static let swift = LanguageSpec(name: "Swift", lineComments: ["//"], blockComments: [("/*", "*/")], stringDelims: ["\"\"\"", "\""],
        keywords: ["actor", "any", "as", "associatedtype", "async", "await", "break", "case", "catch", "class", "continue",
                   "default", "defer", "deinit", "do", "else", "enum", "extension", "fallthrough", "false", "fileprivate",
                   "final", "for", "func", "guard", "if", "import", "in", "init", "inout", "internal", "is", "isolated",
                   "let", "nil", "nonisolated", "open", "operator", "override", "private", "protocol", "public", "repeat",
                   "rethrows", "return", "self", "Self", "some", "static", "struct", "subscript", "super", "switch",
                   "throw", "throws", "true", "try", "typealias", "var", "weak", "where", "while", "mutating", "lazy",
                   "consuming", "borrowing", "sending"], capitalizedAreTypes: true, attributePrefix: "@")
    static let cFamily = LanguageSpec(name: "C", lineComments: ["//"], blockComments: [("/*", "*/")],
        keywords: ["auto", "break", "case", "char", "const", "continue", "default", "do", "double", "else", "enum", "extern",
                   "float", "for", "goto", "if", "inline", "int", "long", "register", "return", "short", "signed", "sizeof",
                   "static", "struct", "switch", "typedef", "union", "unsigned", "void", "volatile", "while", "class",
                   "namespace", "template", "typename", "public", "private", "protected", "virtual", "override", "new",
                   "delete", "this", "true", "false", "nullptr", "NULL", "bool", "using", "constexpr", "auto",
                   "@interface", "@implementation", "@end", "@property", "self", "nil", "YES", "NO"],
        capitalizedAreTypes: true, attributePrefix: "#")
    static let js = LanguageSpec(name: "JavaScript", lineComments: ["//"], blockComments: [("/*", "*/")], stringDelims: ["\"", "'", "`"],
        keywords: ["async", "await", "break", "case", "catch", "class", "const", "continue", "debugger", "default", "delete",
                   "do", "else", "export", "extends", "false", "finally", "for", "from", "function", "if", "import", "in",
                   "instanceof", "let", "new", "null", "of", "return", "static", "super", "switch", "this", "throw", "true",
                   "try", "typeof", "undefined", "var", "void", "while", "with", "yield", "interface", "type", "enum",
                   "implements", "private", "public", "protected", "readonly", "as", "declare", "namespace", "keyof",
                   "abstract", "satisfies"], capitalizedAreTypes: true, attributePrefix: "@")
    static let go = LanguageSpec(name: "Go", lineComments: ["//"], blockComments: [("/*", "*/")], stringDelims: ["\"", "'", "`"],
        keywords: ["break", "case", "chan", "const", "continue", "default", "defer", "else", "fallthrough", "for", "func",
                   "go", "goto", "if", "import", "interface", "map", "package", "range", "return", "select", "struct",
                   "switch", "type", "var", "nil", "true", "false", "iota"], capitalizedAreTypes: false)
    static let rust = LanguageSpec(name: "Rust", lineComments: ["//"], blockComments: [("/*", "*/")], stringDelims: ["\""],
        keywords: ["as", "async", "await", "break", "const", "continue", "crate", "dyn", "else", "enum", "extern", "false",
                   "fn", "for", "if", "impl", "in", "let", "loop", "match", "mod", "move", "mut", "pub", "ref", "return",
                   "self", "Self", "static", "struct", "super", "trait", "true", "type", "unsafe", "use", "where", "while"],
        capitalizedAreTypes: true, attributePrefix: "#")
    static let shell = LanguageSpec(name: "Shell", lineComments: ["#"],
        keywords: ["if", "then", "else", "elif", "fi", "for", "while", "until", "do", "done", "case", "esac", "in",
                   "function", "return", "local", "export", "readonly", "set", "unset", "echo", "exit", "source", "alias"])
    static let ruby = LanguageSpec(name: "Ruby", lineComments: ["#"],
        keywords: ["alias", "and", "begin", "break", "case", "class", "def", "defined?", "do", "else", "elsif", "end",
                   "ensure", "false", "for", "if", "in", "module", "next", "nil", "not", "or", "redo", "rescue", "retry",
                   "return", "self", "super", "then", "true", "undef", "unless", "until", "when", "while", "yield",
                   "require", "attr_reader", "attr_accessor"], capitalizedAreTypes: true)
    static let lua = LanguageSpec(name: "Lua", lineComments: ["--"],
        keywords: ["and", "break", "do", "else", "elseif", "end", "false", "for", "function", "goto", "if", "in", "local",
                   "nil", "not", "or", "repeat", "return", "then", "true", "until", "while"])
    static let sql = LanguageSpec(name: "SQL", lineComments: ["--"], blockComments: [("/*", "*/")], stringDelims: ["'", "\""],
        keywords: Set(["select", "from", "where", "insert", "into", "values", "update", "set", "delete", "create", "table",
                       "drop", "alter", "index", "join", "left", "right", "inner", "outer", "on", "group", "by", "order",
                       "having", "limit", "offset", "and", "or", "not", "null", "is", "as", "distinct", "primary", "key",
                       "foreign", "references", "union", "all", "case", "when", "then", "else", "end", "with"]
            .flatMap { [$0, $0.uppercased()] }), backslashEscapes: false)
    static let json = LanguageSpec(name: "JSON", stringDelims: ["\""], keywords: ["true", "false", "null"], keysBeforeColon: true)
    static let yaml = LanguageSpec(name: "YAML", lineComments: ["#"], keywords: ["true", "false", "null", "yes", "no", "on", "off"],
                                   keysBeforeColon: true)
    static let toml = LanguageSpec(name: "TOML", lineComments: ["#"], stringDelims: ["\"\"\"", "'''", "\"", "'"],
                                   keywords: ["true", "false"], keysBeforeColon: true)
    static let css = LanguageSpec(name: "CSS", blockComments: [("/*", "*/")], keywords: ["important"], attributePrefix: "@",
                                  keysBeforeColon: true)
    static let markup = LanguageSpec(name: "HTML/XML", blockComments: [("<!--", "-->")], stringDelims: ["\"", "'"],
                                     backslashEscapes: false)

    static let byExt: [String: LanguageSpec] = {
        var t: [String: LanguageSpec] = [:]
        func set(_ s: LanguageSpec, _ exts: [String]) { for e in exts { t[e] = s } }
        set(python, ["py", "pyi", "pyw"])
        set(swift, ["swift"])
        set(cFamily, ["c", "h", "cc", "cpp", "cxx", "hpp", "hh", "m", "mm", "java", "kt", "kts", "cs", "scala", "dart", "zig"])
        set(js, ["js", "mjs", "cjs", "jsx", "ts", "tsx", "mts", "cts"])
        set(go, ["go"])
        set(rust, ["rs"])
        set(shell, ["sh", "bash", "zsh", "fish", "command", "bashrc", "zshrc"])
        set(ruby, ["rb", "rake", "gemspec"])
        set(lua, ["lua"])
        set(sql, ["sql"])
        set(json, ["json", "jsonc", "jsonl", "geojson"])
        set(yaml, ["yaml", "yml"])
        set(toml, ["toml"])
        set(css, ["css", "scss", "sass", "less"])
        set(markup, ["html", "htm", "xml", "plist", "xib", "storyboard", "vue", "svelte"])
        return t
    }()

    static let byName: [String: LanguageSpec] = [
        "python": python, "swift": swift, "c": cFamily, "cpp": cFamily, "c++": cFamily, "java": cFamily, "kotlin": cFamily,
        "javascript": js, "typescript": js, "golang": go, "rust": rust, "shell": shell, "bash": shell, "sh": shell,
        "console": shell, "ruby": ruby, "lua": lua, "sql": sql, "json": json, "yaml": yaml, "toml": toml, "css": css,
        "html": markup, "xml": markup,
    ]
}

public enum SyntaxHighlighter {
    /// Tokenizes `text` (works on UTF-16 so offsets map 1:1 to NSRange). O(n).
    public static func tokenize(_ text: String, _ spec: LanguageSpec) -> [HighlightToken] {
        let u = Array(text.utf16)
        let n = u.count
        var out: [HighlightToken] = []
        out.reserveCapacity(n / 8)
        let lineComments = spec.lineComments.map { Array($0.utf16) }
        let blocks = spec.blockComments.map { (Array($0.0.utf16), Array($0.1.utf16)) }
        let strings = spec.stringDelims.map { Array($0.utf16) }
        let attr = spec.attributePrefix.map { UInt16($0.asciiValue!) }

        @inline(__always) func starts(_ p: [UInt16], at i: Int) -> Bool {
            guard i + p.count <= n else { return false }
            for k in 0..<p.count where u[i + k] != p[k] { return false }
            return true
        }
        @inline(__always) func isIdentStart(_ c: UInt16) -> Bool {
            (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c == 95 || c >= 0x80
        }
        @inline(__always) func isIdent(_ c: UInt16) -> Bool { isIdentStart(c) || (c >= 48 && c <= 57) }
        @inline(__always) func isDigit(_ c: UInt16) -> Bool { c >= 48 && c <= 57 }
        func emit(_ s: Int, _ e: Int, _ k: TokenKind) { if e > s { out.append(HighlightToken(location: s, length: e - s, kind: k)) } }
        /// For key detection: is the next non-space char a ':' (and not '::')?
        func colonFollows(_ i: Int) -> Bool {
            var j = i
            while j < n, u[j] == 32 || u[j] == 9 { j += 1 }
            return j < n && u[j] == 58 && !(j + 1 < n && u[j + 1] == 58)
        }

        var i = 0
        var lineStart = true
        while i < n {
            let c = u[i]
            if c == 10 { lineStart = true; i += 1; continue }
            if c == 32 || c == 9 || c == 13 { i += 1; continue }

            // Comments
            if let lc = lineComments.first(where: { starts($0, at: i) }) {
                let s = i
                i += lc.count
                while i < n && u[i] != 10 { i += 1 }
                emit(s, i, .comment)
                continue
            }
            if let (open, close) = blocks.first(where: { starts($0.0, at: i) }) {
                let s = i
                i += open.count
                while i < n && !starts(close, at: i) { i += 1 }
                i = min(n, i + close.count)
                emit(s, i, .comment)
                continue
            }
            // Strings (longest delimiter first)
            if let d = strings.first(where: { starts($0, at: i) }) {
                let s = i
                i += d.count
                let multiLine = d.count == 3 || d == [96] // """ ''' `
                while i < n {
                    if spec.backslashEscapes && u[i] == 92 { i += 2; continue }
                    if starts(d, at: i) { i += d.count; break }
                    if u[i] == 10 && !multiLine { break } // unterminated: stop at end of line
                    i += 1
                }
                i = min(i, n)
                emit(s, i, spec.keysBeforeColon && colonFollows(i) ? .key : .string)
                lineStart = false
                continue
            }
            // Numbers
            if isDigit(c) || (c == 46 && i + 1 < n && isDigit(u[i + 1])) {
                let s = i
                i += 1
                while i < n, isIdent(u[i]) || u[i] == 46 { i += 1 } // 0x1F, 1_000, 3.14e10
                emit(s, i, .number)
                lineStart = false
                continue
            }
            // Attributes / decorators / preprocessor
            if let a = attr, c == a, i + 1 < n, isIdentStart(u[i + 1]) || u[i + 1] == 91 /* #[ */ {
                let s = i
                i += 1
                if u[i] == 91 { while i < n && u[i] != 93 && u[i] != 10 { i += 1 }; i = min(n, i + 1) }
                else { while i < n && (isIdent(u[i]) || u[i] == 46) { i += 1 } }
                emit(s, i, .attribute)
                lineStart = false
                continue
            }
            // Markup tag names: <div, </div, <?xml
            if spec.name == "HTML/XML", c == 60 {
                i += 1
                if i < n, u[i] == 47 || u[i] == 63 || u[i] == 33 { i += 1 }
                let s = i
                while i < n, isIdent(u[i]) || u[i] == 45 || u[i] == 58 { i += 1 }
                emit(s, i, .keyword)
                continue
            }
            // Identifiers / keywords / types / keys
            if isIdentStart(c) || c == 36 /* $ */ {
                let s = i
                i += 1
                while i < n, isIdent(u[i]) || u[i] == 45 && spec.name == "CSS" || u[i] == 63 && spec.name == "Ruby" { i += 1 }
                let word = String(utf16CodeUnits: Array(u[s..<i]), count: i - s)
                if spec.keysBeforeColon && (lineStart || spec.name == "CSS" || spec.name == "JSON") && colonFollows(i) {
                    emit(s, i, .key)
                } else if spec.keywords.contains(word) {
                    emit(s, i, .keyword)
                } else if spec.capitalizedAreTypes, c >= 65 && c <= 90, i - s > 1 {
                    emit(s, i, .type)
                }
                lineStart = false
                continue
            }
            // YAML list dash keeps "line start" semantics for the key after it.
            if c == 45 && spec.keysBeforeColon && lineStart { i += 1; continue }
            lineStart = false
            i += 1
        }
        return out
    }
}
