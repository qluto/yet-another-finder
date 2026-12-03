/// A key press, decoupled from AppKit so the keyboard model is unit-testable.
public struct KeyPress: Equatable, Sendable {
    public enum Special: Equatable, Sendable {
        case up, down, left, right, enter, escape, backspace, space, tab, pageUp, pageDown, home, end, f2
    }
    public struct Modifiers: OptionSet, Equatable, Sendable {
        public let rawValue: UInt8
        public init(rawValue: UInt8) { self.rawValue = rawValue }
        public static let command = Modifiers(rawValue: 1)
        public static let control = Modifiers(rawValue: 2)
        public static let option = Modifiers(rawValue: 4)
        public static let shift = Modifiers(rawValue: 8)
    }

    public var character: Character?
    public var special: Special?
    public var modifiers: Modifiers

    public init(_ character: Character, _ modifiers: Modifiers = []) {
        self.character = character; self.special = nil; self.modifiers = modifiers
    }
    public init(special: Special, _ modifiers: Modifiers = []) {
        self.character = nil; self.special = special; self.modifiers = modifiers
    }
}

public enum BrowserAction: Equatable, Sendable {
    case none
    case move(Int)          // relative rows
    case top, bottom
    case page(Int)          // +1 / -1 half pages
    case activate           // enter directory / open file
    case parent
    case openExternally
    case quickLook
    case beginSearch
    case toggleHidden
    case copyPath
    case goHome
    case back, forward
    case revealInFinder
    case nextVisualization
    case toggleVizMode      // treemap ⇄ photo tiles
    case forceRender        // render a text preview that was suppressed for size
    case scrollPreview(Int) // J / K: half a page in the preview, focus stays in the list
    // Shelf (vim registers for files): yank onto it, put its contents here
    case toggleShelf        // y: add / remove the item under the cursor
    case shelveAll          // Y: every row shown (e.g. all search results)
    case clearShelf         // X
    case paste(PasteMode)   // p copy here / P move here (asks first)
    case undo               // u: reverse the last file operation
    case trash(Int)         // ⌘⌫ / dd / 3dd: this many rows from the cursor go to the Trash (u brings them back)
    case trashShelf         // D: everything on the shelf goes to the Trash (asks first)
    case rename             // cw / F2
    case create             // a: new file, or new folder when the name ends with "/"
    case newFolder          // A (⇧⌘N)
    case duplicate          // cp (⌘D)
    case sort(SortKey)      // sn / ss / sm (again = reverse)
    case setMark(Character) // m{a-z}: bookmark this folder
    case jumpMark(Character)// '{a-z}: go to a bookmark
    case jump               // z / ⌘P: bookmarks, frequent folders, places and volumes
    case goToPath           // `:` (⇧⌘G): type a path
    case filter             // f: narrow this folder's own entries
    case newWindow          // ⌃w n (⌘N)
    case closeWindow        // ⌃w c / ⌃w q (⌘W)
    case zoomTiles(Int)     // + / - / = : photo tiles larger, smaller, standard size (⌘+ ⌘- ⌘0)
    case help               // ?: the key guide
}

/// Normal-mode keyboard state machine (vim-like with macOS fallbacks).
/// Every action has a binding without ⌘; the ⌘ shortcuts are extras for Mac habits.
/// Text entry (search, rename, paths) is handled by a real text field so the IME works.
public struct KeyMap: Sendable {
    /// First key of a two-key command, waiting for the second.
    private enum Pending: Sendable { case g, d(Int), c, s, mark, quote, window }
    private var pending: Pending?
    private var count = 0

    public init() {}

    public var hasPendingInput: Bool { pending != nil || count > 0 }

    public mutating func handle(_ key: KeyPress) -> BrowserAction {
        let n = max(count, 1)
        defer { if !(key.character?.isNumber ?? false) || key.modifiers.contains(.command) { count = 0 } }
        let was = pending
        pending = nil

        if let sp = key.special {
            switch (sp, key.modifiers.contains(.command)) {
            case (.backspace, true): return .trash(1)
            case (.up, true): return .parent
            case (.down, true): return .activate
            case (.down, false): return .move(n)
            case (.up, false): return .move(-n)
            case (.left, _), (.backspace, _): return .parent
            case (.right, _), (.enter, _): return .activate
            case (.space, _): return .quickLook
            case (.escape, _): return .none
            case (.pageDown, _): return .page(1)
            case (.pageUp, _): return .page(-1)
            case (.home, _): return .top
            case (.end, _): return .bottom
            case (.tab, _): return .nextVisualization
            case (.f2, _): return .rename
            }
        }
        guard let c = key.character else { return .none }
        if case .window = was {
            // ⌃w then n / c / q, with or without ⌃ still held (as in vim).
            switch c {
            case "n": return .newWindow
            case "c", "q": return .closeWindow
            default: return .none
            }
        }
        if key.modifiers.contains(.command) {
            let shift = key.modifiers.contains(.shift)
            switch c {
            case "o": return .openExternally
            case "[": return .back
            case "]": return .forward
            case "c": return .copyPath
            case "z": return .undo
            case "f": return .beginSearch
            case "r": return .revealInFinder
            case ".", ">": return .toggleHidden
            case "n": return shift ? .newFolder : .none
            case "g": return shift ? .goToPath : .none
            case "d": return .duplicate
            case "p": return .jump
            default: return .none
            }
        }
        if key.modifiers.contains(.control) {
            switch c {
            case "d": return .page(1)
            case "u": return .page(-1)
            case "n", "j": return .move(n)
            case "p", "k": return .move(-n)
            case "o": return .back
            case "i": return .forward
            case "w": pending = .window; return .none
            default: return .none
            }
        }
        switch was {
        case .g:
            switch c {
            case "g": return .top
            case "y": return .copyPath   // "go yank": the path, not the file (y is the shelf)
            case "h": return .goHome
            default: return .none
            }
        case .d(let rows): return c == "d" ? .trash(rows) : .none
        case .c:
            switch c {
            case "w": return .rename
            case "p": return .duplicate  // like the shell's cp
            default: return .none
            }
        case .s:
            switch c {
            case "n": return .sort(.name)
            case "s": return .sort(.size)
            case "m": return .sort(.modified)
            default: return .none
            }
        case .mark: return Self.isMark(c) ? .setMark(c) : .none
        case .quote: return Self.isMark(c) ? .jumpMark(c) : .none
        case .window, nil: break
        }
        if let d = c.wholeNumberValue, (d > 0 || count > 0) {
            count = min(count * 10 + d, 9999)
            return .none
        }
        switch c {
        case "j": return .move(n)
        case "k": return .move(-n)
        case "h": return .parent
        case "l": return .activate
        case "g": pending = .g; return .none
        case "d": pending = .d(n); return .none
        case "c": pending = .c; return .none
        case "s": pending = .s; return .none
        case "m": pending = .mark; return .none
        case "'": pending = .quote; return .none
        case "G": return .bottom
        case "/": return .beginSearch
        case ".": return .toggleHidden
        case "o": return .openExternally
        case "y": return .toggleShelf
        case "Y": return .shelveAll
        case "X": return .clearShelf
        case "p": return .paste(.copy)
        case "P": return .paste(.move)
        case "u": return .undo
        case "D": return .trashShelf
        case "a": return .create
        case "A": return .newFolder
        case ":": return .goToPath
        case "+": return .zoomTiles(1)
        case "-": return .zoomTiles(-1)
        case "=": return .zoomTiles(0)
        case "?": return .help
        case "f": return .filter
        case "z": return .jump
        case "~": return .goHome
        case "H": return .back
        case "L": return .forward
        case "R": return .revealInFinder
        case " ": return .quickLook
        case "v": return .toggleVizMode
        case "r": return .forceRender
        case "J": return .scrollPreview(n)
        case "K": return .scrollPreview(-n)
        default: return .none
        }
    }

    /// Bookmark names: one ASCII letter.
    static func isMark(_ c: Character) -> Bool { c.isASCII && c.isLetter }
}
