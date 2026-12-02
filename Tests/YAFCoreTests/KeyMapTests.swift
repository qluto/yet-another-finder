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
}
