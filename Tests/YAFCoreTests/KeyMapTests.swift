import Testing
@testable import YAFCore

@Suite struct KeyMapTests {
    func run(_ keys: [KeyPress]) -> [BrowserAction] {
        var km = KeyMap()
        return keys.map { km.handle($0) }
    }

    @Test func vimMotions() {
        #expect(run([KeyPress("j"), KeyPress("k"), KeyPress("G")]) == [.move(1), .move(-1), .bottom])
        #expect(run([KeyPress("g"), KeyPress("g")]) == [.none, .top])
        #expect(run([KeyPress("g"), KeyPress("j")]) == [.none, .none])
    }

    @Test func countPrefix() {
        #expect(run([KeyPress("1"), KeyPress("2"), KeyPress("j"), KeyPress("j")]) == [.none, .none, .move(12), .move(1)])
        #expect(run([KeyPress("0")]) == [.none])
    }

    @Test func searchAndArrows() {
        #expect(run([KeyPress("/")]) == [.beginSearch])
        #expect(run([KeyPress(special: .up, .command)]) == [.parent])
        #expect(run([KeyPress(special: .enter), KeyPress(special: .left)]) == [.activate, .parent])
        #expect(run([KeyPress("d", .control), KeyPress("u", .control)]) == [.page(1), .page(-1)])
        #expect(run([KeyPress(" ")]) == [.quickLook])
        #expect(run([KeyPress("v")]) == [.toggleVizMode])
        #expect(run([KeyPress("r")]) == [.forceRender])
        #expect(run([KeyPress("J"), KeyPress("K")]) == [.scrollPreview(1), .scrollPreview(-1)])
        #expect(run([KeyPress("3"), KeyPress("J")]) == [.none, .scrollPreview(3)])
    }

    @Test func shelfKeys() {
        var m = KeyMap()
        let keys: [Character] = ["y", "Y", "X", "p", "P", "u"]
        #expect(keys.map { m.handle(KeyPress($0)) } == [.toggleShelf, .shelveAll, .clearShelf, .paste(.copy), .paste(.move), .undo])
        #expect(m.handle(KeyPress("c", .command)) == .copyPath) // path copy moved to ⌘C
    }

    @Test func trashKeys() {
        #expect(run([KeyPress(special: .backspace, .command)]) == [.trash(1)])
        #expect(run([KeyPress(special: .backspace)]) == [.parent]) // plain ⌫ still goes up
        #expect(run([KeyPress("d"), KeyPress("d")]) == [.none, .trash(1)])
        #expect(run([KeyPress("d"), KeyPress("j"), KeyPress("j")]) == [.none, .none, .move(1)]) // d then anything else: dropped
        #expect(run([KeyPress("d"), KeyPress(special: .down), KeyPress("d")]) == [.none, .move(1), .none])
        var m = KeyMap()
        _ = m.handle(KeyPress("d"))
        #expect(m.hasPendingInput)
    }

    @Test func countedTrash() {
        #expect(run([KeyPress("3"), KeyPress("d"), KeyPress("d")]) == [.none, .none, .trash(3)])
        #expect(run([KeyPress("3"), KeyPress("d"), KeyPress("d"), KeyPress("d"), KeyPress("d")]).last == .trash(1)) // the count is used once
        #expect(run([KeyPress("D")]) == [.trashShelf])
    }

    @Test func fileKeys() {
        #expect(run([KeyPress("c"), KeyPress("w")]) == [.none, .rename])
        #expect(run([KeyPress("c"), KeyPress("j")]) == [.none, .none])
        #expect(run([KeyPress(special: .f2)]) == [.rename])
        #expect(run([KeyPress("a")]) == [.create])
        #expect(run([KeyPress("n", [.command, .shift])]) == [.newFolder])
        #expect(run([KeyPress("n", .command)]) == [.none]) // ⌘N is the menu's New Window
        #expect(run([KeyPress("d", .command)]) == [.duplicate])
    }

    @Test func sortKeys() {
        #expect(run([KeyPress("s"), KeyPress("n")]) == [.none, .sort(.name)])
        #expect(run([KeyPress("s"), KeyPress("s")]) == [.none, .sort(.size)])
        #expect(run([KeyPress("s"), KeyPress("m")]) == [.none, .sort(.modified)])
        #expect(run([KeyPress("s"), KeyPress("x"), KeyPress("j")]) == [.none, .none, .move(1)])
    }

    @Test func marksAndJumps() {
        #expect(run([KeyPress("m"), KeyPress("a")]) == [.none, .setMark("a")])
        #expect(run([KeyPress("'"), KeyPress("a")]) == [.none, .jumpMark("a")])
        #expect(run([KeyPress("m"), KeyPress("1")]) == [.none, .none]) // letters only
        #expect(run([KeyPress("m"), KeyPress("j"), KeyPress("j")]) == [.none, .setMark("j"), .move(1)])
        #expect(run([KeyPress("z")]) == [.jump])
        #expect(run([KeyPress("p", .command)]) == [.jump])
        #expect(run([KeyPress("g", [.command, .shift])]) == [.goToPath])
        #expect(run([KeyPress("f")]) == [.filter])
        #expect(run([KeyPress("f", .command)]) == [.beginSearch])
    }

    /// Everything reachable with ⌘ also has a binding without it.
    @Test func vimBindingsWithoutCommand() {
        #expect(run([KeyPress("c"), KeyPress("p")]) == [.none, .duplicate])
        #expect(run([KeyPress("A")]) == [.newFolder])
        #expect(run([KeyPress(":")]) == [.goToPath])
        #expect(run([KeyPress("g"), KeyPress("y")]) == [.none, .copyPath])
        #expect(run([KeyPress("g"), KeyPress("h")]) == [.none, .goHome])
        #expect(run([KeyPress("+"), KeyPress("-"), KeyPress("=")]) == [.zoomTiles(1), .zoomTiles(-1), .zoomTiles(0)])
        #expect(run([KeyPress("w", .control), KeyPress("n")]) == [.none, .newWindow])
        #expect(run([KeyPress("w", .control), KeyPress("n", .control)]) == [.none, .newWindow])
        #expect(run([KeyPress("w", .control), KeyPress("c")]) == [.none, .closeWindow])
        #expect(run([KeyPress("w", .control), KeyPress("q")]) == [.none, .closeWindow])
        #expect(run([KeyPress("w", .control), KeyPress("j"), KeyPress("j")]) == [.none, .none, .move(1)])
        #expect(run([KeyPress("h")]) == [.parent]) // h is the way up; - is not reserved for it
    }

    /// Every key the guide lists as plainly typed does something, in both languages' guides.
    @Test func keyGuideListsOnlyWorkingKeys() {
        #expect(run([KeyPress("?")]) == [.help])
        let guide = L.keyGuide
        #expect(guide.sections.count == 6)
        var checked = 0
        for section in guide.sections where section.title != guide.sections[2].title { // not "while typing"
            for entry in section.entries {
                for token in entry.keys.components(separatedBy: " / ") {
                    var keys: [KeyPress] = []
                    switch token {
                    case "⏎": keys = [KeyPress(special: .enter)]
                    case "space": keys = [KeyPress(special: .space)]
                    case "tab": keys = [KeyPress(special: .tab)]
                    case "m a–z": keys = [KeyPress("m"), KeyPress("a")]
                    case "' a–z": keys = [KeyPress("'"), KeyPress("a")]
                    default:
                        for part in token.split(separator: " ") {
                            if part.hasPrefix("⌃") { keys.append(KeyPress(part.last!, .control)) } else { keys += part.map { KeyPress($0) } }
                        }
                    }
                    let actions = run(keys)
                    #expect(actions.last != BrowserAction.none, "\(token) does nothing")
                    #expect(actions.dropLast().allSatisfy { $0 == .none }, "\(token) acts before its last key")
                    checked += 1
                }
            }
        }
        #expect(checked >= 45)
    }

    @Test func keyGuideColumns() {
        let guide = L.keyGuide
        for n in 1...3 {
            let cols = guide.columns(n)
            #expect(cols.count == n)
            #expect(cols.flatMap { $0 } == guide.sections) // order kept, nothing lost
            #expect(cols.allSatisfy { !$0.isEmpty })
        }
        let heights = guide.columns(3).map { $0.reduce(0) { $0 + $1.entries.count + 2 } }
        #expect(heights.max()! - heights.min()! <= 8, "\(heights)")
    }
}
