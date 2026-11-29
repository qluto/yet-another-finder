/// A key press, decoupled from AppKit so the keyboard model is unit-testable.
public struct KeyPress: Equatable, Sendable {
    public enum Special: Equatable, Sendable {
        case up, down, left, right, enter, escape, backspace, space, tab, pageUp, pageDown, home, end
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
    case undo               // u: reverse the last paste (or trash)
    case trash              // ⌘⌫ / dd: move the item under the cursor to the Trash (u brings it back)
}

/// Normal-mode keyboard state machine (vim-like with macOS fallbacks).
/// Search mode text entry is handled by a real text field so the IME works.
public struct KeyMap: Sendable {
    private var pendingG = false
    private var pendingD = false
    private var count = 0

    public init() {}

    public var hasPendingInput: Bool { pendingG || pendingD || count > 0 }

    public mutating func handle(_ key: KeyPress) -> BrowserAction {
        let n = max(count, 1)
        defer { if !(key.character?.isNumber ?? false) || key.modifiers.contains(.command) { count = 0 } }

        let wasPendingD = pendingD
        pendingD = false
        if let sp = key.special {
            pendingG = false
            switch (sp, key.modifiers.contains(.command)) {
            case (.backspace, true): return .trash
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
            }
        }
        guard let c = key.character else { return .none }

        if key.modifiers.contains(.command) {
            pendingG = false
            switch c {
            case "o": return .openExternally
            case "[": return .back
            case "]": return .forward
            case "c": return .copyPath
            case "z": return .undo
            case "f": return .beginSearch
            case "r": return .revealInFinder
            case ".", ">": return .toggleHidden
            default: return .none
            }
        }
        if key.modifiers.contains(.control) {
            pendingG = false
            switch c {
            case "d": return .page(1)
            case "u": return .page(-1)
            case "n", "j": return .move(n)
            case "p", "k": return .move(-n)
            case "o": return .back
            case "i": return .forward
            default: return .none
            }
        }

        if pendingG {
            pendingG = false
            return c == "g" ? .top : .none
        }
        if wasPendingD { return c == "d" ? .trash : .none }
        if let d = c.wholeNumberValue, (d > 0 || count > 0) {
            count = min(count * 10 + d, 9999)
            return .none
        }
        switch c {
        case "j": return .move(n)
        case "k": return .move(-n)
        case "h", "-": return .parent
        case "l": return .activate
        case "g": pendingG = true; return .none
        case "d": pendingD = true; return .none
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
}
