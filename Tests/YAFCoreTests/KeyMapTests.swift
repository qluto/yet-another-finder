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
        #expect(run([KeyPress(special: .backspace, .command)]) == [.trash])
        #expect(run([KeyPress(special: .backspace)]) == [.parent]) // plain ⌫ still goes up
        #expect(run([KeyPress("d"), KeyPress("d")]) == [.none, .trash])
        #expect(run([KeyPress("d"), KeyPress("j"), KeyPress("j")]) == [.none, .none, .move(1)]) // d then anything else: dropped
        #expect(run([KeyPress("d"), KeyPress(special: .down), KeyPress("d")]) == [.none, .move(1), .none])
        var m = KeyMap()
        _ = m.handle(KeyPress("d"))
        #expect(m.hasPendingInput)
    }
}
